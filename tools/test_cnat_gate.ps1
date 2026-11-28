# Offline regression checks. Guest commands are mocked, including probes run by the optional shell.
param([string]$OfflineShell)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
. (Join-Path $PSScriptRoot 'cnat_tui.ps1')
$errors = $null
$launcher = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'start_cnat_checked.ps1'), [ref]$null, [ref]$errors
)
if ($errors.Count) { throw $errors[0].Message }
$functions = $launcher.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)
foreach ($fn in $functions) { . ([scriptblock]::Create($fn.Extent.Text)) }
$shellScripts = 'guardRules','guardState'
foreach ($assignment in $launcher.FindAll({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -in $shellScripts
}, $false)) {
    . ([scriptblock]::Create($assignment.Extent.Text))
}

$script:count = 0
function Assert-Pass([string]$Name, [bool]$Condition) {
    if (-not $Condition) { throw "Failed: $Name" }
    $script:count++
    Write-Output "[PASS] $Name"
}
function Assert-Rejected([string]$Name, [scriptblock]$Operation, [string]$ErrorPattern) {
    $rejected = $false
    try { $null = & $Operation } catch {
        if ($ErrorPattern -and $_.Exception.Message -notmatch $ErrorPattern) { throw "Failed: $Name. Unexpected error: $($_.Exception.Message)" }
        $rejected = $true
    }
    Assert-Pass $Name $rejected
}

$nl = [string][char]10
$fixtureName = 'cnat-gate-fixture-' + [Guid]::NewGuid().ToString('N')
$fixtureParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$privateDir = Join-Path $fixtureParent $fixtureName
try {
    [void][IO.Directory]::CreateDirectory($privateDir)
} catch [UnauthorizedAccessException] {
    $fixtureParent = $CnatRoot
    $privateDir = Join-Path $fixtureParent $fixtureName
    [void][IO.Directory]::CreateDirectory($privateDir)
}
$natFile = Join-Path $privateDir 'nat.conf'
$badNat = Join-Path $privateDir 'bad.conf'
$sectionNat = Join-Path $privateDir 'section.conf'
$badVmx = Join-Path $privateDir 'unrecognized.vmx'
try {
    [IO.File]::WriteAllText($natFile, '[incomingtcp]' + $nl + '[incomingudp]' + $nl + '# none')
    [IO.File]::WriteAllText($badNat, '[incomingtcp]' + $nl + '[incomingudp]' + $nl + 'invalid=value')
    [IO.File]::WriteAllText($sectionNat, '[incomingtcp]' + $nl)
    [IO.File]::WriteAllText($badVmx, 'ethernet2.present = TRUE')
    Assert-Pass 'structured empty VMware list' (@(ConvertFrom-CnatVmList 'Total running VMs: 0').Count -eq 0)
    Assert-Rejected 'failed VMware list is unknown, not off' { ConvertFrom-CnatVmList 'fixture: unavailable' }
    Assert-Rejected 'VMware count must match returned VMX paths' { ConvertFrom-CnatVmList 'Total running VMs: 1' }
    Assert-Rejected 'duplicate evidence field' { Read-CnatFields ('NICS=1' + $nl + 'NICS=10') }
    Assert-Rejected 'missing NAT file' { Get-CnatInboundMappingCount (Join-Path $privateDir 'absent.conf') }
    Assert-Rejected 'missing inbound section' { Get-CnatInboundMappingCount $sectionNat }
    Assert-Rejected 'unrecognized inbound mapping' { Get-CnatInboundMappingCount $badNat }
    Assert-Pass 'valid empty inbound sections' ((Get-CnatInboundMappingCount $natFile) -eq 0)
    Assert-Rejected 'uninterpretable VMX entries must never be silently skipped' { Get-CnatVmxMap $badVmx }
    $quoted = Invoke-CnatNative $CnatWindowsPs @('-NoProfile','-Command','Write-Output "argument with spaces"')
    Assert-Pass 'native output and argument boundaries are preserved' ($quoted.Code -eq 0 -and $quoted.Text -ceq 'argument with spaces')
    $hung = Invoke-CnatNative $CnatWindowsPs @('-NoProfile','-Command','Start-Sleep -Seconds 8') 1
    Assert-Pass 'a hung native child has a bounded timeout' ($hung.Code -eq 124)
    Assert-Pass 'canonical public IPv4' (Test-PublicIp '1.1.1.1')
    Assert-Pass 'private and ambiguous addresses rejected' (-not (Test-PublicIp '127.0.0.1') -and -not (Test-PublicIp '1.1.1'))

    $gitExecutable = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $gitRepo = Join-Path $privateDir 'reviewed repository'
    $gitOrigin = Join-Path $privateDir 'bare origin'
    $gitPeer = Join-Path $privateDir 'publisher'
    [void][IO.Directory]::CreateDirectory($gitRepo)
    $emptyGitConfig = Join-Path $privateDir 'empty.gitconfig'
    [IO.File]::WriteAllText($emptyGitConfig,'')
    $savedGitEnvironment = @{
        GIT_CONFIG_GLOBAL=$env:GIT_CONFIG_GLOBAL; GIT_CONFIG_NOSYSTEM=$env:GIT_CONFIG_NOSYSTEM
        TMP=$env:TMP; TEMP=$env:TEMP
    }
    try {
        $env:GIT_CONFIG_GLOBAL = $emptyGitConfig
        $env:GIT_CONFIG_NOSYSTEM = '1'
        $env:TMP = $privateDir
        $env:TEMP = $privateDir
        $fixtureGitEnvironment = @{
            GIT_ALLOW_PROTOCOL='file'; GIT_TERMINAL_PROMPT='0'; GIT_DIR=$null; GIT_WORK_TREE=$null
            GIT_OBJECT_DIRECTORY=$null; GIT_ALTERNATE_OBJECT_DIRECTORIES=$null
            GIT_COMMON_DIR=$null; GIT_INDEX_FILE=$null; GIT_CONFIG=$null
            GIT_CONFIG_COUNT=$null; GIT_CONFIG_PARAMETERS=$null
        }
        function Invoke-FixtureGit([string]$Directory, [string[]]$Arguments) {
            $fixtureGitEnvironment['GIT_CEILING_DIRECTORIES'] = Split-Path $Directory -Parent
            $result = Invoke-CnatNative $gitExecutable (
                @('-C',$Directory,'-c','core.fsmonitor=false','-c','core.hooksPath=/dev/null',
                    '-c','user.name=C-NAT Fixture','-c','user.email=cnat-fixture@example.invalid',
                    '-c','commit.gpgsign=false') + $Arguments
            ) 25 $fixtureGitEnvironment
            if ($result.Code -ne 0) { throw "Fixture Git command failed (exit=$($result.Code)): $($result.Text)" }
            $result.StdOut.Trim()
        }
        function New-FixtureGitRevision([string]$Directory,[string]$Message,[string]$ParentCommit) {
            $tree = Invoke-FixtureGit $Directory @('write-tree')
            $arguments = @('commit-tree',$tree,'-m',$Message)
            if ($ParentCommit) { $arguments += @('-p',$ParentCommit) }
            $revision = Invoke-FixtureGit $Directory $arguments
            $null = Invoke-FixtureGit $Directory @('update-ref','refs/heads/main',$revision)
            $revision
        }
        function Get-FixtureGitSnapshot {
            (Get-ChildItem -LiteralPath $gitRepo -Force -Recurse -File | Sort-Object FullName |
                Get-FileHash -Algorithm SHA256 | ForEach-Object { "$($_.Path) $($_.Hash)" }) -join $nl
        }

        . (Join-Path $PSScriptRoot 'cnat_git_baseline.ps1')
        Assert-Rejected 'Git baseline rejects a non-repository directory' {
            Test-CnatGitBaseline $gitRepo
        } 'verifying the repository root|intended working tree'
        $null = Invoke-FixtureGit $gitRepo @('init','--quiet','--template=','--initial-branch=main')
        Assert-Rejected 'Git baseline requires a resolvable HEAD' { Test-CnatGitBaseline $gitRepo } 'resolving HEAD'
        $gitTools = Join-Path $gitRepo 'tools'
        [void][IO.Directory]::CreateDirectory($gitTools)
        [void][IO.Directory]::CreateDirectory((Join-Path $gitRepo 'gateway_bundle\bin'))
        foreach ($file in 'check_cnat_live.ps1','cnat_launch_common.ps1','cnat_git_baseline.ps1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $gitTools
        }
        $denyVM = @'
function Get-CnatRunning { throw 'Offline fixture forbids VMware access.' }
function Invoke-CnatControl { throw 'Offline fixture forbids VMware control.' }
function Invoke-CnatGuest { throw 'Offline fixture forbids guest access.' }
$CnatVmrun = Join-Path $PSScriptRoot 'offline-fixture-no-vmrun.exe'
'@
        [IO.File]::AppendAllText((Join-Path $gitTools 'cnat_launch_common.ps1'),$nl + $denyVM + $nl)
        $toolFile = Join-Path $gitTools 'reviewed.txt'
        $bundleFile = Join-Path $gitRepo 'gateway_bundle\policy.nft'
        $ignoreFile = Join-Path $gitRepo '.gitignore'
        [IO.File]::WriteAllText($toolFile,'tool baseline')
        [IO.File]::WriteAllText($bundleFile,'gateway baseline')
        [IO.File]::WriteAllText((Join-Path $gitRepo 'gateway_bundle\bin\mihomo'),'ignored fixture binary')
        [IO.File]::WriteAllText($ignoreFile,'/gateway_bundle/bin/mihomo' + $nl)
        [IO.File]::WriteAllText((Join-Path $gitRepo '.gitattributes'),('* -text' + $nl + 'tools/reviewed.txt filter=fixture' + $nl))
        $null = Invoke-FixtureGit $gitRepo @('add','--all')
        $originalHead = New-FixtureGitRevision $gitRepo 'Reviewed baseline'

        Assert-Pass 'Git baseline accepts a clean repo with the ignored Mihomo binary' (
            (Test-CnatGitBaseline $gitRepo).GitBaseline -ceq 'Clean'
        )
        $null = Invoke-FixtureGit $gitRepo @('config','--local','filter.fixture.clean','echo unexpected-filter-execution >&2; cat')
        Assert-Pass 'Git baseline checks working files without executing a configured clean filter' (
            (Test-CnatGitBaseline $gitRepo).GitBaseline -ceq 'Clean'
        )
        $null = Invoke-FixtureGit $gitRepo @('config','--local','--unset','filter.fixture.clean')
        Assert-Rejected 'Git baseline refuses to treat a repo subdirectory as the baseline root' {
            Test-CnatGitBaseline $gitTools
        } 'verifying the repository root|intended working tree'
        [IO.File]::WriteAllText($bundleFile,'unstaged gateway change')
        Assert-Rejected 'Git baseline reports an unstaged tracked path' {
            Test-CnatGitBaseline $gitRepo
        } 'gateway_bundle/policy\.nft'
        [IO.File]::WriteAllText($bundleFile,'gateway baseline')
        [IO.File]::WriteAllText($toolFile,'staged tool change')
        $null = Invoke-FixtureGit $gitRepo @('add','--','tools/reviewed.txt')
        Assert-Rejected 'Git baseline reports a staged-only path' {
            Test-CnatGitBaseline $gitRepo
        } 'tools/reviewed\.txt'
        [IO.File]::WriteAllText($toolFile,'tool baseline')
        $null = Invoke-FixtureGit $gitRepo @('add','--','tools/reviewed.txt')
        $extra = Join-Path $gitTools 'untracked file.txt'
        [IO.File]::WriteAllText($extra,'untracked')
        Assert-Rejected 'Git baseline reports untracked paths with spaces' {
            Test-CnatGitBaseline $gitRepo
        } 'tools/untracked file\.txt'
        Remove-Item -LiteralPath $extra
        [IO.File]::AppendAllText($ignoreFile,'# changed policy' + $nl)
        Assert-Rejected 'Git baseline includes ignore policy' { Test-CnatGitBaseline $gitRepo } '\.gitignore'
        [IO.File]::WriteAllText($ignoreFile,'/gateway_bundle/bin/mihomo' + $nl)
        $null = Invoke-FixtureGit $gitRepo @('update-index','--assume-unchanged','--','tools/reviewed.txt')
        Assert-Rejected 'Git baseline rejects an assume-unchanged entry' { Test-CnatGitBaseline $gitRepo } 'assume-unchanged'
        $null = Invoke-FixtureGit $gitRepo @('update-index','--no-assume-unchanged','--','tools/reviewed.txt')
        [IO.File]::WriteAllText((Join-Path $gitRepo 'outside-scope.txt'),'untracked outside scope')

        $standalone = Join-Path $gitTools 'check_cnat_live.ps1'
        $noGuestEnvironment = @{ CNAT_GW_PASS=$null; CNAT_WORK_PASS=$null }
        $gitOnly = Invoke-CnatNative $CnatWindowsPs (
            @('-NoProfile','-ExecutionPolicy','Bypass','-File',$standalone,'-GitOnly')
        ) 40 $noGuestEnvironment
        Assert-Pass 'GitOnly defaults to local verification without VM credentials or vmrun' (
            $gitOnly.Code -eq 0 -and $gitOnly.Text -match 'Clean'
        )
        Assert-Rejected 'remote verification requires configured origin' {
            Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        } 'resolving configured origin'

        $null = Invoke-FixtureGit $privateDir @('init','--bare','--quiet','--template=','--initial-branch=main',$gitOrigin)
        $null = Invoke-FixtureGit $gitRepo @('remote','add','origin',$gitOrigin)
        Assert-Rejected 'remote verification fails closed when origin has no main branch' {
            Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        } 'fetching origin/main'
        $null = Invoke-FixtureGit $gitOrigin @('fetch','--quiet','--no-tags',$gitRepo,'refs/heads/main:refs/heads/main')
        $originalBytes = Get-FixtureGitSnapshot
        $aligned = Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        Assert-Pass 'remote mode accepts matching main and preserves worktree and .git bytes' (
            $aligned.GitBaseline -ceq 'Aligned' -and $aligned.LocalCommit -ceq $aligned.RemoteCommit -and
            (Get-FixtureGitSnapshot) -ceq $originalBytes
        )
        $gitOnlyRemote = Invoke-CnatNative $CnatWindowsPs (
            @('-NoProfile','-ExecutionPolicy','Bypass','-File',$standalone,'-GitOnly','-VerifyRemoteOrigin')
        ) 85 $noGuestEnvironment
        Assert-Pass 'GitOnly can verify a local bare origin without VM credentials' (
            $gitOnlyRemote.Code -eq 0 -and $gitOnlyRemote.Text -match 'Aligned'
        )
        $null = Invoke-FixtureGit $privateDir @('clone','--quiet','--no-tags','--branch','main',$gitOrigin,$gitPeer)
        [IO.File]::WriteAllText((Join-Path $gitPeer 'outside.txt'),'changed outside scope')
        $null = Invoke-FixtureGit $gitPeer @('add','--','outside.txt')
        $peerHead = New-FixtureGitRevision $gitPeer 'Outside baseline' $originalHead
        $null = Invoke-FixtureGit $gitOrigin @('fetch','--quiet','--no-tags',$gitPeer,'refs/heads/main:refs/heads/main')
        Assert-Rejected 'remote mode requires commit alignment even if scoped paths match' {
            Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        } 'no scoped paths differ'
        [IO.File]::WriteAllText((Join-Path $gitPeer 'gateway_bundle\policy.nft'),'new remote policy')
        $null = Invoke-FixtureGit $gitPeer @('add','--','gateway_bundle/policy.nft')
        $originHead = New-FixtureGitRevision $gitPeer 'Remote policy change' $peerHead
        $null = Invoke-FixtureGit $gitOrigin @('fetch','--quiet','--no-tags',$gitPeer,'refs/heads/main:refs/heads/main')
        $mismatchPattern = '(?s)' + $originalHead.Substring(0,12) + '.*' + $originHead.Substring(0,12) + '.*gateway_bundle/policy\.nft'
        Assert-Rejected 'remote drift reports both commits and exact scoped paths' {
            Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        } $mismatchPattern
        Assert-Pass 'remote drift leaves HEAD, scoped files, refs, index and other .git bytes intact' (
            (Invoke-FixtureGit $gitRepo @('rev-parse','HEAD')) -ceq $originalHead -and
            (Get-FixtureGitSnapshot) -ceq $originalBytes
        )
        Assert-Pass 'remote Git verification cleans up its temporary storage' (
            @(Get-ChildItem -LiteralPath $privateDir -Directory -Filter 'cnat-git-baseline-*').Count -eq 0
        )
    } finally {
        foreach ($key in $savedGitEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($key,$savedGitEnvironment[$key],'Process')
        }
    }

    . (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
    $ny = Resolve-CnatUsageTimeZone 'America/New_York'
    $winter = Get-CnatUsageRecordTimes ([DateTimeOffset]'2025-01-15T12:00:00Z') $ny
    $summer = Get-CnatUsageRecordTimes ([DateTimeOffset]'2025-07-15T12:00:00Z') $ny
    Assert-Pass 'New York node timezone uses winter and daylight offsets on Windows PowerShell' (
        $winter.Node -ceq '2025-01-15T07:00:00.0000000-05:00' -and $summer.Node -ceq '2025-07-15T08:00:00.0000000-04:00' -and
        $winter.Beijing.EndsWith('+08:00') -and $summer.Beijing.EndsWith('+08:00')
    )
    foreach ($case in @(
        @{Zone='Asia/Tokyo'; Winter=9; Summer=9}, @{Zone='Europe/London'; Winter=0; Summer=1},
        @{Zone='Asia/Shanghai'; Winter=8; Summer=8}, @{Zone='Asia/Singapore'; Winter=8; Summer=8},
        @{Zone='America/Los_Angeles'; Winter=-8; Summer=-7}, @{Zone='Europe/Berlin'; Winter=1; Summer=2},
        @{Zone='Asia/Kathmandu'; Winter=5.75; Summer=5.75}, @{Zone='Etc/GMT+3'; Winter=-3; Summer=-3}
    )) {
        $zone = Resolve-CnatUsageTimeZone $case.Zone
        Assert-Pass "node timezone $($case.Zone) retains its own offsets" (
            $zone.GetUtcOffset([DateTimeOffset]'2025-01-15T12:00:00Z').TotalHours -eq $case.Winter -and
            $zone.GetUtcOffset([DateTimeOffset]'2025-07-15T12:00:00Z').TotalHours -eq $case.Summer
        )
    }
    Assert-Rejected 'unknown IANA zone fails rather than using the host timezone' {
        Resolve-CnatUsageTimeZone 'Antarctica/Fixture_Unknown'
    } 'timezone is unavailable'
    $utc = Resolve-CnatUsageTimeZone 'Etc/UTC'
    foreach ($case in @(
        @{Name='opening 00:00 is included'; Start='2025-06-01T00:00Z'; End='2025-06-01T00:00Z'; Reason='start_in_window'},
        @{Name='closing 06:00 is excluded'; Start='2025-06-01T06:00Z'; End='2025-06-01T06:00Z'; Reason='outside_window'},
        @{Name='23:30 to 02:00'; Start='2025-06-01T23:30Z'; End='2025-06-02T02:00Z'; Reason='end_in_window'},
        @{Name='23:30 to 07:00 spans 00-06'; Start='2025-06-01T23:30Z'; End='2025-06-02T07:00Z'; Reason='overlap'},
        @{Name='09:00 to 18:00'; Start='2025-06-01T09:00Z'; End='2025-06-01T18:00Z'; Reason='outside_window'},
        @{Name='exactly 00:00 at end'; Start='2025-06-01T23:30Z'; End='2025-06-02T00:00Z'; Reason='end_in_window'}
    )) {
        Assert-Pass "night window handles $($case.Name)" ((Get-CnatUsageNightReason $case.Start $case.End $utc) -ceq $case.Reason)
    }
    Assert-Pass 'custom 23:00 to 06:00 window wraps through midnight' (
        (Get-CnatUsageNightReason '2025-06-01T22:30Z' '2025-06-02T07:00Z' $utc 23 6) -ceq 'overlap' -and
        (Get-CnatUsageNightReason '2025-06-02T05:00Z' '2025-06-02T06:00Z' $utc 23 6) -ceq 'start_in_window' -and
        (Get-CnatUsageNightReason '2025-06-02T06:00Z' '2025-06-02T22:30Z' $utc 23 6) -ceq 'outside_window'
    )
    Assert-Rejected 'equal night boundaries are rejected as ambiguous configuration' {
        Get-CnatUsageNightReason '2025-06-01T01:00Z' '2025-06-01T02:00Z' $utc 4 4
    } 'distinct local'
    Assert-Pass 'NY spring gap never counts a nonexistent 02:00-03:00 window' (
        (Get-CnatUsageNightReason '2025-03-09T06:45Z' '2025-03-09T07:15Z' $ny 2 3) -ceq 'outside_window'
    )
    Assert-Pass 'NY fall fold counts both distinct 01:30 local instants' (
        (Get-CnatUsageNightReason '2025-11-02T05:30Z' '2025-11-02T05:30Z' $ny 1 2) -ceq 'start_in_window' -and
        (Get-CnatUsageNightReason '2025-11-02T06:30Z' '2025-11-02T06:30Z' $ny 1 2) -ceq 'start_in_window'
    )
    $lordHowe = Resolve-CnatUsageTimeZone 'Australia/Lord_Howe'
    Assert-Pass 'a half-hour spring gap still counts the valid part of a local window' (
        (Get-CnatUsageNightReason '2025-10-04T15:25Z' '2025-10-04T16:15Z' $lordHowe 2 3) -ceq 'overlap'
    )

    $habitPath = Join-Path $privateDir '.cnat-usage-habits.jsonl'
    $habitFixture = @{ HistoryPath=$habitPath; NoNotification=$true }
    $script:habitNotifications = 0
    function Send-CnatUsageNotification { $script:habitNotifications++ }
    $oldSession = (Start-CnatUsageSession @habitFixture -NodeTimeZone Etc/UTC -AtUtc '2025-06-01T02:00Z').Session
    $oneWeekLater = Start-CnatUsageSession @habitFixture -NodeTimeZone Etc/UTC -AtUtc '2025-06-08T02:01Z'
    $usage = Read-CnatUsageHistory $habitPath
    Assert-Pass 'stale active becomes unclosed without fabricating an end or duration' (
        $usage.Records.Count -eq 2 -and $usage.Records[0].status -ceq 'unclosed' -and
        $usage.Records[0].startUtc -ceq $oldSession.startUtc -and $usage.Records[0].startBeijing -ceq $oldSession.startBeijing -and
        $usage.Records[0].startNodeLocal -ceq $oldSession.startNodeLocal -and $usage.Records[0].lateNight -and
        $usage.Records[0].lateNightReason -ceq 'start_in_window' -and
        $null -eq $usage.Records[0].endUtc -and $null -eq $usage.Records[0].durationMinutes -and $usage.Records[1].status -ceq 'active'
    )
    Assert-Pass 'rolling window excludes starts older than 168 hours' ($oneWeekLater.Recent.Count -eq 1)
    Assert-Pass 'rolling window includes an exact 168-hour cutoff' (
        @(Get-CnatRecentNightSessions $usage.Records ([DateTimeOffset]'2025-06-08T02:00Z') 7 1 6).Count -eq 1
    )
    $secondNight = Start-CnatUsageSession @habitFixture -NodeTimeZone Etc/UTC -AtUtc '2025-06-09T02:00Z'
    Assert-Pass 'two recent late-night sessions do not alert' ($secondNight.Recent.Count -eq 2 -and -not $secondNight.Alert)
    $thirdNight = Start-CnatUsageSession @habitFixture -NodeTimeZone Etc/UTC -AtUtc '2025-06-10T02:00Z'
    Assert-Pass 'third recent late-night session alerts at start and unattended mode suppresses the toast' (
        $thirdNight.Recent.Count -eq 3 -and $thirdNight.Alert -and $thirdNight.Session.alertedAtStart -and $script:habitNotifications -eq 0
    )
    $closedNight = Stop-CnatUsageSession @habitFixture -StopReason normal -AtUtc '2025-06-10T03:00Z'
    Assert-Pass 'stopping an already alerted session does not duplicate the advisory' (
        $closedNight.Session.status -ceq 'closed' -and $closedNight.Session.durationMinutes -eq 60 -and
        $closedNight.Session.stopReason -ceq 'normal' -and -not $closedNight.Session.alertedAtStop
    )
    $crossing = Start-CnatUsageSession @habitFixture -NodeTimeZone Etc/UTC -AtUtc '2025-06-11T23:30Z'
    $crossed = Stop-CnatUsageSession @habitFixture -StopReason abnormal_cleanup -AtUtc '2025-06-12T02:00Z'
    Assert-Pass 'abnormal stop alerts when an initially daytime session newly overlaps late night' (
        -not $crossing.Alert -and $crossed.Alert -and $crossed.Session.alertedAtStop -and
        $crossed.Session.stopReason -ceq 'abnormal_cleanup' -and $crossed.Session.durationMinutes -eq 150
    )
    $lockedStart = Start-CnatUsageSession @habitFixture -NodeTimeZone America/New_York -AtUtc '2025-11-02T05:30Z'
    Assert-Rejected 'clock rollback cannot fabricate a negative duration' {
        Stop-CnatUsageSession @habitFixture -StopReason normal -AtUtc '2025-11-02T04:30Z'
    } 'end precedes'
    $lockedStop = Stop-CnatUsageSession @habitFixture -StopReason normal -AtUtc '2025-11-02T06:30Z'
    Assert-Pass 'duration across the fall fold is based on UTC rather than identical wall clock times' (
        $lockedStop.Session.durationMinutes -eq 60 -and
        $lockedStop.Session.startNodeLocal.EndsWith('-04:00') -and $lockedStop.Session.endNodeLocal.EndsWith('-05:00')
    )
    Assert-Pass 'stop without an active session is idempotent' (
        $null -eq (Stop-CnatUsageSession @habitFixture -StopReason normal -AtUtc '2025-11-02T07:30Z')
    )
    [IO.File]::AppendAllText($habitPath,('{"bad":' + $nl + '{"schema":1}' + $nl))
    $tolerant = Read-CnatUsageHistory $habitPath
    Assert-Pass 'partial JSON and malformed records are ignored while valid history remains readable' (
        $tolerant.Skipped -eq 2 -and $tolerant.Records.Count -eq 6
    )
    $null = Start-CnatUsageSession @habitFixture -NodeTimeZone Asia/Tokyo -AtUtc '2025-11-25T23:00Z'
    $normalized = Read-CnatUsageHistory $habitPath
    Assert-Pass 'atomic rewrite preserves valid records and includes only allowed fields' (
        $normalized.Records.Count -eq 7 -and $normalized.Skipped -eq 0 -and
        @(Compare-Object $CnatUsageFields @($normalized.Records[0].PSObject.Properties.Name)).Count -eq 0 -and
        @(Get-ChildItem -LiteralPath $privateDir -File -Filter '.cnat-usage-*.tmp').Count -eq 0
    )

    $oversizedPath = Join-Path $privateDir 'oversized.jsonl'
    $oversized = [IO.File]::Create($oversizedPath)
    try { $oversized.SetLength($CnatUsageMaxBytes + 1) } finally { $oversized.Dispose() }
    Assert-Rejected 'usage history read size is bounded' { Read-CnatUsageHistory $oversizedPath } 'read limit'
    $linkedTarget = Join-Path $privateDir 'link-target'
    [void][IO.Directory]::CreateDirectory($linkedTarget)
    $linkPath = Join-Path $privateDir 'junction.jsonl'
    $null = New-Item -ItemType Junction -Path $linkPath -Target $linkedTarget
    try {
        Assert-Rejected 'history file destination rejects a Windows reparse point' { Read-CnatUsageHistory $linkPath } 'file is a reparse point'
        Assert-Rejected 'history path rejects a parent reparse point' {
            Start-CnatUsageSession -NodeTimeZone Etc/UTC -HistoryPath (Join-Path $linkPath 'nested.jsonl') -NoNotification
        } 'cannot traverse a reparse point'
    } finally {
        # Delete the junction itself before recursively cleaning the fixture directory.
        [IO.Directory]::Delete($linkPath)
    }
    $historyCli = Join-Path $PSScriptRoot 'show_cnat_habits.ps1'
    $beforeShow = (Get-FileHash -LiteralPath $habitPath -Algorithm SHA256).Hash
    $summary = & $historyCli -HistoryPath $habitPath -Last 3 6>&1 | Out-String
    Assert-Pass 'history CLI displays node-only visual charts, summary, and recent rows read-only' (
        $summary -match '全部\s+7\s+' -and $summary -match 'Average closed duration 90 min' -and
        $summary -match 'StartNodeLocal.*EndNodeLocal' -and $summary -notmatch 'StartBeijing|北京时间' -and
        $summary -match '节点作息竖向柱状图' -and $summary -match '四窗口节点分布对比' -and
        $summary -match '▲现在|现在\([0-9]{2}:[0-9]{2}\)▲' -and $summary -match '夜间进度' -and
        (Get-FileHash -LiteralPath $habitPath -Algorithm SHA256).Hash -ceq $beforeShow
    )
    $distributionAt = [DateTimeOffset]'2026-12-20T12:00Z'
    $distributionRecords = @(foreach ($instant in @('2026-09-11T06:00Z','2026-11-05T18:00Z','2026-12-05T10:00Z','2026-12-18T07:00Z')) {
        $record = $oldSession | Select-Object -Property $CnatUsageFields
        $times = Get-CnatUsageRecordTimes ([DateTimeOffset]$instant) $ny
        $record.sessionId = [Guid]::NewGuid().ToString('N')
        $record.status = 'unclosed'
        $record.startUtc = $times.Utc
        $record.startBeijing = $times.Beijing
        $record.startNodeLocal = $times.Node
        $record.nodeTimeZone = 'America/New_York'
        $record.lateNightReason = Get-CnatUsageRecordNightReason $record 1 6
        $record.lateNight = $record.lateNightReason -cne 'outside_window'
        $record
    })
    $distribution = Get-CnatUsageDistribution $distributionRecords $distributionAt -Days 30
    Assert-Pass 'history distribution keeps all-time, 90d, 30d and 7d in order' (
        ($distribution.Windows.Days -join ',') -ceq '0,90,30,7' -and
        ($distribution.Windows.Total -join ',') -ceq '4,3,2,1' -and
        ($distribution.Windows.LateNight -join ',') -ceq '3,2,2,1' -and $distribution.AlertLateNight -eq 2
    )
    $bucketExpectations = @(
        @{Days=0; Node='2=2,5=1,13=1'; Beijing='2=1,14=1,15=1,18=1'}
        @{Days=90; Node='2=1,5=1,13=1'; Beijing='2=1,15=1,18=1'}
        @{Days=30; Node='2=1,5=1'; Beijing='15=1,18=1'}
        @{Days=7; Node='2=1'; Beijing='15=1'}
    )
    for ($i=0; $i -lt $bucketExpectations.Count; $i++) {
        $window = $distribution.Windows[$i]
        $expected = $bucketExpectations[$i]
        $nodeBuckets = @(0..23 | Where-Object { $window.NodeHours[$_] } | ForEach-Object { "$_=$($window.NodeHours[$_])" })
        $beijingBuckets = @(0..23 | Where-Object { $window.BeijingHours[$_] } | ForEach-Object { "$_=$($window.BeijingHours[$_])" })
        Assert-Pass "distribution $($expected.Days)d has exact nonzero node and Beijing hourly buckets" (
            ($nodeBuckets -join ',') -ceq $expected.Node -and ($beijingBuckets -join ',') -ceq $expected.Beijing
        )
    }
    $atCutoff = Get-CnatUsageDistribution $distributionRecords ([DateTimeOffset]'2026-12-25T07:00Z')
    $beforeLastStart = Get-CnatUsageDistribution $distributionRecords ([DateTimeOffset]'2026-12-18T06:59:59Z')
    Assert-Pass 'fixed 7d distribution includes its exact UTC cutoff and excludes future starts' (
        $atCutoff.Windows[-1].Total -eq 1 -and $beforeLastStart.Windows[-1].Total -eq 0 -and
        $beforeLastStart.Windows[0].Total -eq 4 -and $beforeLastStart.AlertLateNight -eq 0
    )

    $holidayCases = @(
        @{Zone='America/New_York'; Date='2026-11-26'; Region='US'; Name='Thanksgiving Day'}
        @{Zone='America/New_York'; Date='2026-11-27'; Region='US'; Name='Black Friday'}
        @{Zone='America/New_York'; Date='2026-12-25'; Region='US'; Name='Christmas Day'}
        @{Zone='America/Los_Angeles'; Date='2026-05-25'; Region='US'; Name='Memorial Day'}
        @{Zone='Pacific/Honolulu'; Date='2026-09-07'; Region='US'; Name='Labor Day'}
        @{Zone='America/Indiana/Knox'; Date='2026-07-04'; Region='US'; Name='Independence Day'}
        @{Zone='America/Adak'; Date='2026-11-26'; Region='US'; Name='Thanksgiving Day'}
        @{Zone='Asia/Tokyo'; Date='2026-05-04'; Region='JP'; Name='Golden Week'}
        @{Zone='Japan'; Date='2026-01-12'; Region='JP'; Name='Coming of Age Day'}
        @{Zone='Europe/London'; Date='2026-05-04'; Region='UK'; Name='Early May Bank Holiday'}
        @{Zone='GB'; Date='2026-08-31'; Region='UK'; Name='Summer Bank Holiday'}
        @{Zone='America/Toronto'; Date='2026-10-12'; Region='CA'; Name='Canadian Thanksgiving'}
        @{Zone='America/Vancouver'; Date='2026-05-18'; Region='CA'; Name='Victoria Day'}
        @{Zone='Europe/Berlin'; Date='2026-10-03'; Region='DE'; Name='German Unity Day'}
        @{Zone='Europe/Paris'; Date='2026-07-14'; Region='FR'; Name='Bastille Day'}
        @{Zone='Europe/Amsterdam'; Date='2026-05-01'; Region='NL'; Name='Labour Day'}
        @{Zone='Asia/Singapore'; Date='2026-08-09'; Region='SG'; Name='National Day'}
        @{Zone='Australia/Sydney'; Date='2026-04-25'; Region='AU'; Name='ANZAC Day'}
        @{Zone='Australia/Melbourne'; Date='2026-12-26'; Region='AU'; Name='Boxing Day'}
        @{Zone='Africa/Nairobi'; Date='2026-12-25'; Region='Generic'; Name='Christmas Day'}
    )
    foreach ($case in $holidayCases) {
        $calendar = Get-CnatNodeCalendar $case.Zone ([DateTimeOffset]($case.Date + 'T12:00Z'))
        Assert-Pass "$($case.Zone) sees $($case.Name) on $($case.Date)" (
            $calendar.Region -ceq $case.Region -and $case.Name -cin $calendar.TodayHolidays.Name
        )
    }
    $generic = Get-CnatNodeCalendar Africa/Nairobi '2026-11-26T12:00Z'
    Assert-Pass 'generic and Canadian calendars omit US Thanksgiving' (
        $generic.TodayHolidays.Count -eq 0 -and (Get-CnatNodeCalendar America/Toronto '2026-11-26T12:00Z').TodayHolidays.Count -eq 0
    )
    $yearEnd = Get-CnatNodeCalendar America/New_York '2026-12-29T15:00Z'
    Assert-Pass 'upcoming holidays cross the local year boundary in chronological order' (
        $yearEnd.UpcomingHolidays.Count -eq 2 -and $yearEnd.UpcomingHolidays[0].Date -eq [DateTime]'2026-12-31' -and
        $yearEnd.UpcomingHolidays[0].DaysAway -eq 2 -and $yearEnd.UpcomingHolidays[1].Date -eq [DateTime]'2027-01-01' -and
        $yearEnd.UpcomingHolidays[1].DaysAway -eq 3
    )
    $shortLookahead = Get-CnatNodeCalendar America/New_York '2026-12-29T15:00Z' -HolidayLookaheadDays 2
    $noLookahead = Get-CnatNodeCalendar Etc/UTC '2026-12-31T15:00Z' -HolidayLookaheadDays 0
    Assert-Pass 'the lookahead includes its last day and zero keeps only today' (
        $shortLookahead.UpcomingHolidays.Count -eq 1 -and $shortLookahead.UpcomingHolidays[0].DaysAway -eq 2 -and
        $noLookahead.TodayHolidays.Count -eq 1 -and $noLookahead.UpcomingHolidays.Count -eq 0
    )
    $goldenWeek = Get-CnatNodeCalendar Asia/Tokyo '2026-04-28T12:00Z'
    Assert-Pass 'Golden Week is announced once as upcoming and ends after May 5' (
        $goldenWeek.UpcomingHolidays.Count -eq 1 -and $goldenWeek.UpcomingHolidays[0].Name -ceq 'Golden Week' -and
        (Get-CnatNodeCalendar Asia/Tokyo '2026-05-06T12:00Z').TodayHolidays.Count -eq 0
    )
    $friday = Get-CnatNodeCalendar America/New_York '2026-11-28T02:00Z'
    Assert-Pass 'Beijing Saturday can still be New York Friday and Black Friday' (
        $friday.Beijing.DayOfWeek -eq 'Saturday' -and $friday.Node.DayOfWeek -eq 'Friday' -and
        $friday.Node.Hour -eq 21 -and -not $friday.IsWeekend -and $friday.TodayHolidays[0].Name -ceq 'Black Friday'
    )
    $sunday = Get-CnatNodeCalendar America/New_York '2026-11-30T01:00Z'
    $saturday = Get-CnatNodeCalendar America/New_York '2026-11-28T14:00Z'
    Assert-Pass 'New York Saturday and Sunday are weekend even when Beijing has reached Monday' (
        $saturday.IsWeekend -and $saturday.Node.DayOfWeek -eq 'Saturday' -and $sunday.IsWeekend -and
        $sunday.Beijing.DayOfWeek -eq 'Monday' -and $sunday.Node.DayOfWeek -eq 'Sunday' -and $sunday.Node.Hour -eq 20
    )

    $briefingPath = Join-Path $privateDir 'briefing.jsonl'
    $recentTokyo = $normalized.Records[-1]
    Write-CnatUsageHistory $briefingPath @($recentTokyo,$normalized.Records[0])
    [IO.File]::AppendAllText($briefingPath,'{"nodeTimeZone":"Europe/London"}' + $nl)
    $briefingHash = (Get-FileHash -LiteralPath $briefingPath).Hash
    $notificationsBefore = $script:habitNotifications
    $briefing = Write-CnatUsageBriefing -HistoryPath $briefingPath -AtUtc '2026-11-26T14:00Z' 3>&1 6>&1 | Out-String
    $override = Write-CnatUsageBriefing -HistoryPath $briefingPath -NodeTimeZone America/New_York -AtUtc '2026-11-26T14:00Z' 3>&1 6>&1 | Out-String
    $friPreview = ((Write-CnatUsageBriefing -HistoryPath $briefingPath -NodeTimeZone America/New_York -AtUtc '2026-11-27T15:00Z' 3>&1 6>&1) | ForEach-Object {
        if ($_.MessageData -is [Management.Automation.HostInformationMessage]) {
            if ($_.MessageData.NoNewLine) { $_.MessageData.Message } else { $_.MessageData.Message + "`n" }
        } else { "$_`n" }
    }) -join ''
    $satWeekend = ((Write-CnatUsageBriefing -HistoryPath $briefingPath -NodeTimeZone America/New_York -AtUtc '2026-11-28T15:00Z' 3>&1 6>&1) | ForEach-Object {
        if ($_.MessageData -is [Management.Automation.HostInformationMessage]) {
            if ($_.MessageData.NoNewLine) { $_.MessageData.Message } else { $_.MessageData.Message + "`n" }
        } else { "$_`n" }
    }) -join ''
    Assert-Pass 'briefing shows weekend preview on node Friday and weekend notice on node Saturday' (
        $friPreview -match '周末预告.*明天就是节点当地周末（周六）' -and $satWeekend -match '节点周末.*今天是节点当地周六'
    )
    Assert-Pass 'briefing renders node-only visual charts, uses newest valid record, and respects explicit override' (
        $briefing -match 'UTC\+09:00 \(Asia/Tokyo\)' -and $override -match 'UTC-05:00 \(America/New_York\)' -and
        $override -match '节点作息竖向柱状图' -and $override -match '四窗口节点分布对比' -and
        $override -match 'Thanksgiving Day' -and $override -match 'Black Friday' -and $override -match 'Claude' -and
        $override -notmatch '北京时间' -and
        (Get-FileHash -LiteralPath $briefingPath).Hash -ceq $briefingHash -and
        $script:habitNotifications -eq $notificationsBefore
    )
    $earlyAlertPath = Join-Path $privateDir 'early-alert.jsonl'
    $null = Start-CnatUsageSession -HistoryPath $earlyAlertPath -NodeTimeZone America/New_York -AtUtc '2026-11-24T07:00Z' -NoNotification
    $null = Start-CnatUsageSession -HistoryPath $earlyAlertPath -NodeTimeZone America/New_York -AtUtc '2026-11-25T07:00Z' -NoNotification
    $notificationsBefore = $script:habitNotifications
    $earlyOut = Write-CnatUsageBriefing -HistoryPath $earlyAlertPath -NodeTimeZone America/New_York -AtUtc '2026-11-26T07:00Z' -EnableEarlyAlert -PassThru 3>&1 6>&1
    $earlyText = ($earlyOut | Where-Object { $_ -isnot [pscustomobject] -or $null -eq $_.EarlyAlert } | Out-String)
    $earlyObj = $earlyOut | Where-Object { $null -ne $_.EarlyAlert } | Select-Object -Last 1
    Assert-Pass 'early alert fires before visual chart and sends one toast when projected night count hits threshold' (
        $earlyObj.EarlyAlert -and $script:habitNotifications -eq ($notificationsBefore + 1) -and
        $earlyText -match '(?s)LATE-NIGHT 提前提醒.*第 3 / 3 次.*节点作息竖向柱状图.*四窗口节点分布对比' -and
        $earlyText -notmatch '北京'
    )
    $recordedAfterEarly = Start-CnatUsageSession -HistoryPath $earlyAlertPath -NodeTimeZone America/New_York -AtUtc '2026-11-26T07:00Z' -AlreadyAlerted
    Assert-Pass 'AlreadyAlerted marks alertedAtStart without firing a duplicate second toast' (
        $recordedAfterEarly.Session.alertedAtStart -and -not $recordedAfterEarly.Alert -and
        $script:habitNotifications -eq ($notificationsBefore + 1)
    )
    $summary = & $historyCli -HistoryPath $habitPath -NodeTimeZone Europe/London -Days 30 -HolidayLookaheadDays 0 -Last 7 6>&1 | Out-String -Width 180
    Assert-Pass 'history viewer shows node-only visual windows, custom alert window, node clock and recent end details' (
        $summary -match '(?s)节点作息竖向柱状图.*全部.*近 90 天.*近 30 天.*近 7 天.*夜间提醒窗口 30 天.*当前节点时间.*Europe/London' -and
        $summary -notmatch '北京时间|StartBeijing' -and
        $summary -match 'EndNodeLocal.*DurationMin.*LateNight.*Status' -and
        $summary -match '2025-06-10 03:00 \+00:00.*60.*True.*closed'
    )
    Assert-Rejected 'history reset requires explicit Force' { & $historyCli -HistoryPath $habitPath -Reset } 'requires both'
    $null = & $historyCli -HistoryPath $habitPath -Reset -Force -WhatIf
    Assert-Pass 'history reset honors WhatIf without changing bytes' ((Get-FileHash -LiteralPath $habitPath -Algorithm SHA256).Hash -ceq $beforeShow)
    $null = & $historyCli -HistoryPath $habitPath -Reset -Force -Confirm:$false
    Assert-Pass 'confirmed reset clears only the fixture history' ((Read-CnatUsageHistory $habitPath).Records.Count -eq 0)
    Remove-Item Function:\Send-CnatUsageNotification

    $bundleSource = Join-Path $CnatRoot 'gateway_bundle'
    $fixtureBundle = Join-Path $privateDir 'gateway_bundle'
    $nftRelative = 'etc\cnat\nftables.nft'
    $mihomoRelative = 'etc\mihomo\config.yaml.template'
    $fixtureNft = Join-Path $fixtureBundle $nftRelative
    $fixtureMihomo = Join-Path $fixtureBundle $mihomoRelative
    $actual = Get-CnatReviewedEntryPolicy $bundleSource
    $actualDefault = Resolve-CnatExpectedEntryPolicy $bundleSource '' 0
    Assert-Pass "current bundle and launcher defaults agree ($($actual.Ip):$($actual.Port))" (
        $actualDefault.Ip -ceq $actual.Ip -and $actualDefault.Port -eq $actual.Port
    )
    $nftText = @'
define ANYTLS_PORT = 8443
table inet cnat {
    set allowed_anytls_v4 {
        type ipv4_addr
        elements = { 93.184.216.34 }
    }
}
'@
    $mihomoText = @'
proxies:
  - name: EXIT-ANYTLS
    type: anytls
    server: 93.184.216.34
    port: 8443
'@
    foreach ($file in $fixtureNft,$fixtureMihomo) { [void][IO.Directory]::CreateDirectory((Split-Path $file -Parent)) }
    function Set-EntryFixture([string]$Nft, [string]$Mihomo) {
        [IO.File]::WriteAllText($fixtureNft,$Nft)
        [IO.File]::WriteAllText($fixtureMihomo,$Mihomo)
    }
    function Get-EntryFixtureHashes {
        ((Get-FileHash -LiteralPath $fixtureNft,$fixtureMihomo -Algorithm SHA256).Hash -join ':')
    }

    Set-EntryFixture $nftText $mihomoText
    $reviewed = Get-CnatReviewedEntryPolicy $fixtureBundle
    Assert-Pass 'matching policy files resolve the single fixture entry' ($reviewed.Ip -ceq '93.184.216.34' -and $reviewed.Port -eq 8443)
    Assert-Rejected 'nft and Mihomo entry IPv4 mismatch' {
        [IO.File]::WriteAllText($fixtureMihomo,$mihomoText.Replace($reviewed.Ip,'1.1.1.1'))
        Get-CnatReviewedEntryPolicy $fixtureBundle
    } 'disagree'
    Set-EntryFixture $nftText ($mihomoText.Replace('port: 8443','port: 8444'))
    Assert-Rejected 'nft and Mihomo entry port mismatch' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'disagree'
    Set-EntryFixture $nftText ($mihomoText.Replace('port: 8443','port: 0'))
    Assert-Rejected 'zero proxy port' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'decimal port'
    Set-EntryFixture ($nftText.Replace('= 8443','= 65536')) ($mihomoText.Replace('port: 8443','port: 65536'))
    Assert-Rejected 'port above 65535' { Get-CnatReviewedEntryPolicy $fixtureBundle } '1\.\.65535'
    Remove-Item -LiteralPath $fixtureMihomo
    Assert-Rejected 'missing bundle policy file' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'requires gateway_bundle'
    Set-EntryFixture ($nftText.Replace($reviewed.Ip,($reviewed.Ip + ', 1.1.1.1'))) $mihomoText
    Assert-Rejected 'multiple nft entry addresses' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'one IPv4 element'
    Set-EntryFixture ($nftText.Replace($reviewed.Ip,'')) $mihomoText
    Assert-Rejected 'empty nft entry set' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'one IPv4 element'
    Set-EntryFixture $nftText ($mihomoText.Replace('    type: anytls','  - name: other' + $nl + '    type: anytls'))
    Assert-Rejected 'extra Mihomo proxy' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'one EXIT-ANYTLS'
    Set-EntryFixture $nftText ($mihomoText.Replace('    server: ' + $reviewed.Ip,'    type-override: none'))
    Assert-Rejected 'missing Mihomo server' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'specify one IPv4 server'
    Set-EntryFixture $nftText ($mihomoText + $nl + '"proxies": []')
    Assert-Rejected 'quoted YAML key cannot shadow the reviewed proxy' { Get-CnatReviewedEntryPolicy $fixtureBundle } 'unquoted top-level'
    foreach ($ip in '10.1.2.3','001.1.1.1','203.0.113.53','203.0.113.1') {
        Set-EntryFixture ($nftText.Replace($reviewed.Ip,$ip)) ($mihomoText.Replace($reviewed.Ip,$ip))
        Assert-Rejected "reject invalid reviewed entry $ip" { Get-CnatReviewedEntryPolicy $fixtureBundle } 'canonical public IPv4'
    }

    $rotated = '8.8.4.4'
    Set-EntryFixture ($nftText.Replace($reviewed.Ip,$rotated).Replace('= 8443','= 9443')) ($mihomoText.Replace($reviewed.Ip,$rotated).Replace('port: 8443','port: 9443'))
    $defaultEntry = Resolve-CnatExpectedEntryPolicy $fixtureBundle '' 0
    Assert-Pass 'launcher defaults to rotated reviewed address and port' ($defaultEntry.Ip -ceq $rotated -and $defaultEntry.Port -eq 9443)
    Assert-Pass 'launcher accepts explicitly matching entry parameters' ((Resolve-CnatExpectedEntryPolicy $fixtureBundle $rotated 9443).Ip -ceq $rotated)
    Assert-Rejected 'launcher rejects explicit mismatched entry IP' {
        Resolve-CnatExpectedEntryPolicy $fixtureBundle $reviewed.Ip 9443
    } 'Rotate the gateway and gateway_bundle together'
    Assert-Rejected 'launcher rejects explicit mismatched entry port' {
        Resolve-CnatExpectedEntryPolicy $fixtureBundle $rotated 8443
    } 'Rotate the gateway and gateway_bundle together'
    $launcherText = $launcher.Extent.Text
    Assert-Pass 'launcher uses the reviewed-policy resolver before VMware discovery' (
        $launcherText -match '(?s)\$entryPolicy = Resolve-CnatExpectedEntryPolicy .*?\$ExpectedEntryIp = \$entryPolicy.Ip.*?\$ExpectedEntryPort = \$entryPolicy.Port.*?\$running = @\(Get-CnatRunning\)'
    )

    $syncScript = Join-Path $PSScriptRoot 'sync_cnat_entry_ip.ps1'
    $syncAst = [Management.Automation.Language.Parser]::ParseFile($syncScript,[ref]$null,[ref]$errors)
    if ($errors.Count) { throw $errors[0].Message }
    foreach ($fn in $syncAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $nftRotationFixture = "# Scope fixture: $($reviewed.Ip)" + $nl + $nftText
    $mihomoRotationFixture = "# Scope fixture: $($reviewed.Ip)" + $nl + $mihomoText
    Set-EntryFixture $nftRotationFixture $mihomoRotationFixture
    $beforeRotation = Get-EntryFixtureHashes
    Assert-Rejected 'rotation rejects private IPv4 before writing candidates' {
        Invoke-CnatEntryIpSync -BundlePath $fixtureBundle -NewIp 10.0.0.1 -Approve { $true }
    } 'canonical public IPv4'
    $fixtureTools = Join-Path $privateDir 'tools'
    [void][IO.Directory]::CreateDirectory($fixtureTools)
    Copy-Item -LiteralPath $syncScript -Destination $fixtureTools
    $commonFixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'cnat_launch_common.ps1')) + $nl +
        "function Invoke-CnatGuest { throw 'Offline test forbids guest calls.' }" + $nl +
        '$CnatVmrun = Join-Path $PSScriptRoot offline-vmrun-does-not-exist.exe'
    [IO.File]::WriteAllText((Join-Path $fixtureTools 'cnat_launch_common.ps1'),$commonFixture)
    Copy-Item -LiteralPath (Join-Path $bundleSource $nftRelative) -Destination $fixtureNft
    Copy-Item -LiteralPath (Join-Path $bundleSource $mihomoRelative) -Destination $fixtureMihomo
    $dryRunHashes = Get-EntryFixtureHashes
    $dryIp = if ($actual.Ip -eq $rotated) { '1.1.1.1' } else { $rotated }
    $null = & (Join-Path $fixtureTools 'sync_cnat_entry_ip.ps1') -NewEntryIp $dryIp -UpdateLiveGateway -WhatIf
    Assert-Pass 'rotation CLI dry run validates copied bundle candidates and skips guest and local commit' (
        (Get-EntryFixtureHashes) -ceq $dryRunHashes
    )
    Set-EntryFixture $nftRotationFixture $mihomoRotationFixture
    Assert-Rejected 'gateway refresh failure prevents local replacement' {
        Invoke-CnatEntryIpSync -BundlePath $fixtureBundle -NewIp $rotated -Approve { $true } -RefreshGateway { throw 'fixture rejection' }
    } 'local bundle was left unchanged.*fixture rejection'
    Assert-Pass 'gateway failure leaves both local policy hashes unchanged' ((Get-EntryFixtureHashes) -ceq $beforeRotation)
    $null = Invoke-CnatEntryIpSync -BundlePath $fixtureBundle -NewIp $rotated -Approve {
        param($old,$new)
        if ($old.Ip -cne $reviewed.Ip -or $new.Ip -cne $rotated -or $new.Port -ne $old.Port) { throw 'Unexpected candidate policy.' }
        $true
    } -RefreshGateway {
        param($ip)
        if ($ip -cne $rotated -or (Get-EntryFixtureHashes) -cne $beforeRotation) { throw 'Local write preceded gateway refresh.' }
    }
    $committedPolicy = Get-CnatReviewedEntryPolicy $fixtureBundle
    Assert-Pass 'rotation commits both verified candidates after the gateway callback' ($committedPolicy.Ip -ceq $rotated -and $committedPolicy.Port -eq 8443)
    Assert-Pass 'rotation changes only the policy IP tokens and preserves matching text elsewhere' (
        [IO.File]::ReadAllText($fixtureNft) -ceq $nftRotationFixture.Replace(('elements = { ' + $reviewed.Ip),('elements = { ' + $rotated)) -and
        [IO.File]::ReadAllText($fixtureMihomo) -ceq $mihomoRotationFixture.Replace(('server: ' + $reviewed.Ip),('server: ' + $rotated))
    )
    Set-EntryFixture $nftRotationFixture $mihomoRotationFixture
    function Replace-CnatEntryFile([string]$Source,[string]$Destination,[string]$Backup) {
        if ($Destination -eq $fixtureMihomo) { throw 'fixture second replacement failure' }
        [IO.File]::Replace($Source,$Destination,$Backup)
    }
    Assert-Rejected 'failed second local replacement rolls back the first' {
        Invoke-CnatEntryIpSync -BundlePath $fixtureBundle -NewIp $rotated -Approve { $true }
    } 'were restored.*fixture second replacement failure'
    Assert-Pass 'local rollback restores both original byte hashes' ((Get-EntryFixtureHashes) -ceq $beforeRotation)
    Assert-Pass 'rotation removes candidate directories after success, dry run and clean rollback' (
        @(Get-ChildItem -LiteralPath $privateDir -Force -Directory -Filter '.cnat-entry-*').Count -eq 0
    )

    $zeroAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'run_codex_zero_escape_suite.ps1'),[ref]$null,[ref]$errors)
    if ($errors.Count) { throw $errors[0].Message }
    foreach ($fn in $zeroAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Num','Get-B1InventoryVerdict'},$false)) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $cleanInventory = @'
INVENTORY_UID=0
CONFIRMED_OPENVPN_PACKAGES=0
PROXY_REVIEW_CANDIDATES=0
FIND_RC=0
KERNEL_WIREGUARD_ARTIFACT /usr/lib/modules/example/kernel/drivers/net/wireguard
WIREGUARD_LOADED_MODULES=0
WIREGUARD_LINK_RC=0
WIREGUARD_INTERFACES=0
GNOME_USER_BUS=1
GNOME_PROXY_MODE_VERIFIED=1
'@
    Assert-Pass 'B.1 allows reported stock artifacts when runtime and desktop checks pass' ((Get-B1InventoryVerdict $cleanInventory $true).State -ceq 'PASS')
    $gdmInventory = $cleanInventory.Replace('GNOME_USER_BUS=1','GNOME_USER_BUS=0')
    $gdmVerdict = Get-B1InventoryVerdict $gdmInventory $true
    Assert-Pass 'B.1 GDM-only stays inconclusive and identifies the missing live GNOME bus' (
        $gdmVerdict.State -ceq 'INCONCLUSIVE' -and $gdmVerdict.Detail -match 'live GNOME user bus not observed'
    )
    Assert-Pass 'B.1 fails for confirmed OpenVPN packages at the GDM screen' (
        (Get-B1InventoryVerdict ($gdmInventory.Replace('CONFIRMED_OPENVPN_PACKAGES=0','CONFIRMED_OPENVPN_PACKAGES=1')) $true).State -ceq 'FAIL'
    )
    Assert-Pass 'B.1 fails for a loaded WireGuard module at the GDM screen' (
        (Get-B1InventoryVerdict ($gdmInventory.Replace('WIREGUARD_LOADED_MODULES=0','WIREGUARD_LOADED_MODULES=1')) $true).State -ceq 'FAIL'
    )
    Assert-Pass 'B.1 rejects a loaded WireGuard module or interface' (
        (Get-B1InventoryVerdict ($cleanInventory.Replace('WIREGUARD_LOADED_MODULES=0','WIREGUARD_LOADED_MODULES=1')) $true).State -ceq 'FAIL' -and
        (Get-B1InventoryVerdict ($cleanInventory.Replace('WIREGUARD_INTERFACES=0','WIREGUARD_INTERFACES=1')) $true).State -ceq 'FAIL'
    )
    Assert-Pass 'B.1 cannot pass when WireGuard interface enumeration fails' (
        (Get-B1InventoryVerdict ($cleanInventory.Replace('WIREGUARD_LINK_RC=0','WIREGUARD_LINK_RC=1')) $true).State -ceq 'INCONCLUSIVE'
    )

    Assert-Pass 'share mode defaults to readonly and continues to accept -ReadOnly' (
        (Resolve-CnatShareMode) -ceq 'readonly' -and (Resolve-CnatShareMode -ReadOnly) -ceq 'readonly'
    )
    Assert-Pass 'share writable mode requires explicit opt-in' ((Resolve-CnatShareMode -Writable) -ceq 'writable')
    Assert-Rejected 'share rejects conflicting access flags' { Resolve-CnatShareMode -ReadOnly -Writable } 'at most one'
    $sensitiveFolder = Join-Path $privateDir 'sensitive'
    $markers = @('.env','.env.local','.mcp.json','CLAUDE.md','.claude\settings.json','.claude\settings.local.json',
        '.ssh\id_rsa','nested\id_ed25519','nested\sample.pem','nested\sample.key')
    foreach ($relative in $markers) {
        $file = Join-Path $sensitiveFolder $relative
        [void][IO.Directory]::CreateDirectory((Split-Path $file -Parent))
        [IO.File]::WriteAllText($file,'fixture')
    }
    $sensitivePaths = @(Get-CnatShareSensitivePaths $sensitiveFolder)
    Assert-Pass 'share inspection finds all root, nested and hidden markers by relative path' (
        (Compare-Object ($markers + '.ssh' | Sort-Object) ($sensitivePaths | Sort-Object)).Count -eq 0
    )
    Assert-Rejected 'share refuses sensitive content by default with clean-copy guidance' {
        Assert-CnatShareContent $sensitiveFolder
    } '(?s)\.env.*Stage a clean working copy'
    Assert-CnatShareContent $sensitiveFolder -AllowSensitive
    Assert-Pass 'explicit sensitive-content override is accepted' $true

    $repo = Join-Path $privateDir 'repo'
    $code = Join-Path $repo 'src'
    $metadata = Join-Path $repo '.GIT\hooks'
    foreach ($path in $code,$metadata) { [void][IO.Directory]::CreateDirectory($path) }
    $bare = Join-Path $privateDir 'bare'
    foreach ($path in (Join-Path $bare 'objects\sub'),(Join-Path $bare 'refs')) { [void][IO.Directory]::CreateDirectory($path) }
    [IO.File]::WriteAllText((Join-Path $bare 'HEAD'),'ref: refs/heads/main')
    $noVm = { throw 'Offline fixture must not call VMware.' }
    Assert-Rejected 'a .git metadata subtree is denied even with the explicit override' {
        Add-CnatVerifiedShare -Vmx 'fixture.vmx' -Alias fixture -Path $metadata -AllowSensitive -VmCommand $noVm
    } 'inside version-control metadata'
    foreach ($marker in '.hg','.sl','.jj') {
        $subtree = Join-Path $privateDir "vcs-metadata\$marker\internal"
        [void][IO.Directory]::CreateDirectory($subtree)
        Assert-Rejected "a share rooted inside $marker is denied" { Resolve-CnatShareDirectory $subtree } 'inside version-control metadata'
    }
    Assert-Rejected 'a bare Git root is never shared directly' { Resolve-CnatShareDirectory $bare } 'bare Git repository'
    Assert-Rejected 'a directory inside a bare Git root is never shared directly' {
        Resolve-CnatShareDirectory (Join-Path $bare 'objects\sub')
    } 'bare Git repository'
    Assert-Rejected 'writable repo root is blocked before VMware can publish it' {
        Add-CnatVerifiedShare -Vmx 'fixture.vmx' -Alias fixture -Path $repo -Writable -VmCommand $noVm
    } '(?s)\.GIT.*commands to run on the host'
    Assert-Rejected 'read-only repository hot-add still requires explicit review' { Assert-CnatShareContent $repo } 'version-control paths'
    Assert-Rejected 'writable repo subtree is blocked even without local Git metadata' {
        Assert-CnatShareContent $code -Writable
    } 'inside a version-controlled working tree'
    Assert-CnatShareContent $repo -Writable -AllowSensitive
    Assert-CnatShareContent $code
    Assert-Pass 'explicit repo override and clean read-only subdirectory remain available' $true
    $nested = Join-Path $privateDir 'nested-vcs'
    foreach ($marker in '.githooks','.husky','mirror\objects','mirror\refs','linked') {
        [void][IO.Directory]::CreateDirectory((Join-Path $nested $marker))
    }
    [IO.File]::WriteAllText((Join-Path $nested 'mirror\HEAD'),'ref: refs/heads/main')
    [IO.File]::WriteAllText((Join-Path $nested 'linked\.git'),'gitdir: outside-fixture')
    Assert-Pass 'bounded scan finds hook directories, worktree metadata, and nested bare layouts' (
        @(Get-CnatShareSensitivePaths $nested).Count -eq 4 -and
        @('.githooks','.husky','mirror','linked\.git' | Where-Object { $_ -notin @(Get-CnatShareSensitivePaths $nested) }).Count -eq 0
    )
    Assert-Rejected 'nested hook or worktree metadata requires explicit review' { Assert-CnatShareContent $nested -Writable } 'version-control paths'
    Assert-Rejected 'a hook directory as the share root still requires explicit review' {
        Assert-CnatShareContent (Join-Path $nested '.githooks') -Writable
    } 'inside a Git hook directory'

    $shareVmx = Join-Path $privateDir 'share.vmx'
    $shareDirectory = Join-Path $privateDir 'clean folder'
    [void][IO.Directory]::CreateDirectory($shareDirectory)
    $noShares = 'sharedFolder.maxNum = "0"'
    $shareCalls = [Collections.Generic.List[string]]::new()
    $shareCommand = {
        param([string[]]$Arguments)
        $action = $Arguments[0]
        $shareCalls.Add($action)
        switch ($action) {
            'addSharedFolder' {
                $data = @(
                    'sharedFolder.maxNum = "1"'
                    ('sharedFolder0.guestName = "{0}"' -f $Arguments[2])
                    ('sharedFolder0.hostPath = "{0}"' -f $Arguments[3])
                    'sharedFolder0.enabled = "TRUE"'
                    'sharedFolder0.writeAccess = "TRUE"'
                ) -join $nl
                [IO.File]::WriteAllText($shareVmx,$data)
            }
            'setSharedFolderState' {
                if ($shareScenario -eq 'set-fails') { throw 'fixture setSharedFolderState failed' }
                if ($shareScenario -eq 'correct-state' -and $Arguments[4] -eq 'readonly') {
                    $data = [IO.File]::ReadAllText($shareVmx).Replace('writeAccess = "TRUE"','writeAccess = "FALSE"')
                    [IO.File]::WriteAllText($shareVmx,$data)
                }
            }
            'removeSharedFolder' {
                if ($shareScenario -ne 'residual') { [IO.File]::WriteAllText($shareVmx,$noShares) }
            }
        }
    }
    $shareArgs = @{ Vmx=$shareVmx; Alias='sample'; Path=$shareDirectory; VmCommand=$shareCommand }
    [IO.File]::WriteAllText($shareVmx,$noShares)
    $shareScenario = 'correct-state'
    $shareResult = Add-CnatVerifiedShare @shareArgs
    Assert-Pass 'share add verifies readonly alias, path and permissions' ($shareResult -match '^SHARE_ADDED:.*\(readonly\)$')
    $shareResult = Add-CnatVerifiedShare @shareArgs
    Assert-Pass 'repeated identical share add is idempotent' ($shareResult -match '^SHARE_VERIFIED:')
    Assert-Rejected 'share configuration cannot be silently replaced under an existing alias' {
        Add-CnatVerifiedShare @shareArgs -Writable
    } 'Remove it explicitly'
    foreach ($scenario in 'set-fails','unverified') {
        [IO.File]::WriteAllText($shareVmx,$noShares)
        $shareCalls.Clear()
        $shareScenario = $scenario
        Assert-Rejected "share rollback verified when $scenario" { Add-CnatVerifiedShare @shareArgs } 'Rollback verified'
        Assert-Pass "share rollback removes failed $scenario alias" (
            ($shareCalls -join ',') -ceq 'enableSharedFolders,addSharedFolder,setSharedFolderState,removeSharedFolder' -and
            @(Get-CnatShareSlots (Get-CnatVmxMap $shareVmx)).Count -eq 0
        )
    }
    $shareCalls.Clear()
    $shareScenario = 'residual'
    Assert-Rejected 'failed share rollback reports residual and attempts containment' {
        Add-CnatVerifiedShare @shareArgs
    } 'Rollback failed.*disabled as containment'
    Assert-Pass 'failed rollback calls the shared-folder disable action' ($shareCalls[-1] -ceq 'disableSharedFolders')
    Assert-Pass 'disabled shares with residual VMX records still warn about cold boot' (
        (Write-CnatShareCleanupStatus (Get-CnatVmxMap $shareVmx) 3>&1) -match 'requires zero configured shares'
    )

    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'vmctl.ps1') -Destination $fixtureTools
    $fixtureVmctl = Join-Path $fixtureTools 'vmctl.ps1'
    foreach ($action in 'start','resume') {
        foreach ($target in 'work','all') {
            Assert-Rejected "raw $action $target requires explicit opt-in" {
                & $fixtureVmctl $action $target
            } 'start_cnat_checked.ps1'
            Assert-CnatRawStartAllowed $action $target -AllowUncheckedStart
        }
    }
    Assert-CnatRawStartAllowed start gw
    Assert-Pass 'raw gateway start and explicitly authorized maintenance starts remain available' $true
    $acceptanceScript = Join-Path $PSScriptRoot 'run_acceptance_suite.ps1'
    Assert-Pass 'controlled launcher and acceptance resume supply the maintenance flag' (
        $launcherText.Contains("@('start','work','-AllowUncheckedStart')") -and
        (-not [IO.File]::Exists($acceptanceScript) -or [IO.File]::ReadAllText($acceptanceScript).Contains('resume all -AllowUncheckedStart'))
    )


    # Single-file share and Windows CLI fixtures. No real VMware commands.
    . (Join-Path $PSScriptRoot 'cnat_file_stage.ps1')
    . (Join-Path $PSScriptRoot 'cnat_cli_common.ps1')
    . (Join-Path $PSScriptRoot 'cnat_agy_inspector.ps1')
    . (Join-Path $PSScriptRoot 'cnat_dir_stage.ps1')
    $reviewNotifications = [Collections.Generic.List[object]]::new()
    function Send-CnatReviewNotification([string]$Title,[string]$Message,[switch]$NoNotification) {
        if (-not $NoNotification) { $reviewNotifications.Add(@{Title=$Title; Message=$Message}) }
    }
    $outbound = Join-Path $privateDir 'outbound files'
    $stageRoot = Join-Path $privateDir 'file stages'
    [void][IO.Directory]::CreateDirectory($outbound)
    $sample = Join-Path $outbound 'sample.txt'
    $other = Join-Path $outbound 'sibling.txt'
    [IO.File]::WriteAllText($sample, 'fixture source')
    [IO.File]::WriteAllText($other, 'fixture sibling')
    $beforeHash = (Get-FileHash -LiteralPath $sample).Hash
    $beforeTime = [datetime]::new(2024,7,11,12,0,0,[DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc($sample,$beforeTime)

    $sensitiveNames = '.env','.env.local','.mcp.json','CLAUDE.md','id_rsa.pub','id_ed25519-test',
        'a.pem','a.key','a.pfx','a.p12','a.kdbx','a.ovpn','.npmrc','.pypirc','.netrc','desktop.ini','Thumbs.db'
    $sensitiveDirs = '.ssh','.aws','.kube','.docker','.gnupg','.claude','.vscode','.idea'
    foreach ($name in $sensitiveNames) {
        $bad = Join-Path $outbound $name
        [IO.File]::WriteAllText($bad,'offline fixture')
        Assert-Rejected "single-file inspection denies $name" { Resolve-CnatShareFile $bad } 'sensitive filename'
        Assert-Pass "explicit review allows $name" ((Resolve-CnatShareFile $bad -AllowSensitive) -ieq $bad)
    }
    foreach ($name in $sensitiveDirs) {
        $folder = Join-Path $outbound $name
        [void][IO.Directory]::CreateDirectory($folder)
        $bad = Join-Path $folder 'input.txt'
        [IO.File]::WriteAllText($bad,'offline fixture')
        Assert-Rejected "single-file inspection denies a source below $name" { Resolve-CnatShareFile $bad } 'sensitive directory'
        Assert-Pass "explicit review permits a file below $name" ((Resolve-CnatShareFile $bad -AllowSensitive) -ieq $bad)
    }
    $found = @(Get-CnatShareSensitivePaths $outbound)
    foreach ($name in '.vscode','.idea','desktop.ini','Thumbs.db','.aws','.kube','.docker','.gnupg',
        '.npmrc','.pypirc','.netrc','a.pfx','a.p12','a.kdbx','a.ovpn') {
        Assert-Pass "directory inspection includes $name" ($name -in $found)
    }
    foreach ($name in 'vms','.git','.hg','.sl','.jj','.husky','.githooks','bare','gateway_bundle\etc\mihomo') {
        $folder = Join-Path $outbound $name
        [void][IO.Directory]::CreateDirectory($folder)
        $leafName = 'input.txt'
        if ($name -eq 'bare') {
            [IO.File]::WriteAllText((Join-Path $folder 'HEAD'),'ref: refs/heads/main')
            [void][IO.Directory]::CreateDirectory((Join-Path $folder 'objects'))
            [void][IO.Directory]::CreateDirectory((Join-Path $folder 'refs'))
        }
        if ($name -like 'gateway_bundle*') { $leafName = 'config.yaml' }
        $bad = Join-Path $folder $leafName
        [IO.File]::WriteAllText($bad,'offline fixture')
        if ($name -like 'gateway_bundle*') {
            Assert-Rejected 'single-file inspection protects the Mihomo config' { Resolve-CnatShareFile $bad } 'sensitive'
        } else {
            Assert-Rejected "single-file inspection always denies $name" {
                $CnatRoot = $outbound
                Resolve-CnatShareFile $bad -AllowSensitive
            } 'forbidden|version-control'
        }
    }
    Assert-Rejected 'single-file inspection rejects directories' { Resolve-CnatShareFile $outbound } 'regular file'
    Assert-Rejected 'single-file inspection rejects missing files' { Resolve-CnatShareFile (Join-Path $outbound 'missing') }
    foreach ($invalid in '','.','..','../x','a/b','a\b','a:b',' a','a ',("a" + [char]0),("a" + [char]127),('x' * 129)) {
        Assert-Rejected 'invalid guest filename is rejected' { Assert-CnatSafeGuestFileName $invalid } 'filename'
    }
    Assert-CnatSafeGuestFileName ('x' * 128)
    Assert-CnatSafeGuestFileName '报告 1.txt'
    Assert-Pass 'guest filenames allow Unicode, spaces within names and 128 characters' $true

    $junction = Join-Path $privateDir 'linked outbound'
    $null = New-Item -Path $junction -ItemType Junction -Value $outbound
    try {
        Assert-Rejected 'single-file inspection rejects a linked ancestor' {
            Resolve-CnatShareFile (Join-Path $junction 'sample.txt')
        } 'reparse point'
        Assert-Rejected 'staging refuses linked ancestors even for new stage roots' {
            New-CnatStagedFile stage $sample -StageRoot (Join-Path $junction 'new-stage') -CopyOnly
        } 'reparse point'
        Assert-Rejected '--here refuses linked directories' { Resolve-CnatHereGuestPath $junction @{} } 'symbolic link'
    } finally { [IO.Directory]::Delete($junction,$false) }

    $inspectionCount = [Collections.Generic.List[object]]::new()
    $deny = { param($payload) $inspectionCount.Add($payload); @{ Allowed=$false; Findings=@('fixture'); Reason='blocked' } }
    Assert-Rejected 'deterministic sensitivity check precedes inspector' {
        Invoke-CnatOutboundCheck -FilePath (Join-Path $outbound '.env') -Inspector $deny
    } 'sensitive filename'
    Assert-Rejected 'deterministic size check precedes inspector' {
        Invoke-CnatOutboundCheck -FilePath $sample -MaxBytes 1 -Inspector $deny
    } 'byte limit'
    Assert-Pass 'deterministic blocks never invoke the inspector' ($inspectionCount.Count -eq 0)
    $denied = Invoke-CnatOutboundCheck -FilePath $sample -Inspector $deny
    Assert-Pass 'inspector block preserves findings and passes canonical file metadata' (
        -not $denied.Allowed -and $denied.Reason -ceq 'blocked' -and $denied.Findings[0] -ceq 'fixture' -and
        $inspectionCount[0].FilePath -ieq $sample -and $inspectionCount[0].Kind -ceq 'file' -and
        $inspectionCount[0].SizeBytes -eq [IO.FileInfo]::new($sample).Length
    )
    Assert-Rejected 'stager fails closed on an inspector block' {
        New-CnatStagedFile denied $sample -StageRoot $stageRoot -Inspector $deny
    } 'refused'
    $replacement = { param($payload) @{ Allowed=$true; OutputPath=$other } }
    Assert-Rejected 'inspector cannot redirect to a deterministically forbidden file' {
        Invoke-CnatOutboundCheck -FilePath $sample -Inspector { @{ OutputPath=(Join-Path $outbound '.env') } }
    } 'sensitive filename'
    $text = Invoke-CnatOutboundCheck -TextContent '中文' -MaxBytes 6 -Inspector {
        param($payload)
        if ($payload.Kind -cne 'text' -or $payload.SizeBytes -ne 6) { throw 'Wrong inspector payload.' }
        @{ OutputText='clear' }
    }
    Assert-Pass 'inspector text transform and UTF-8 byte count' ($text.Allowed -and $text.OutputText -ceq 'clear')
    Assert-Rejected 'outbound checks bound the transformed text as well' {
        Invoke-CnatOutboundCheck -TextContent 'x' -MaxBytes 1 -Inspector { @{ OutputText='中文' } }
    } 'byte limit'

    $staged = New-CnatStagedFile review $sample -GuestName '报告.txt' -StageRoot $stageRoot -CopyOnly -NormalizeTimestamp
    $contents = @(Get-ChildItem -LiteralPath $staged.StagedDir -Force)
    $status = @(Get-CnatStagedFiles $stageRoot)
    Assert-Pass 'staging isolates exactly one file and keeps the manifest outside the share' (
        $contents.Count -eq 1 -and $contents[0].Name -ceq '报告.txt' -and
        (Split-Path $staged.ManifestPath -Parent) -ieq (Join-Path $stageRoot '.manifest') -and
        [IO.File]::ReadAllText($staged.StagedFile) -ceq 'fixture source'
    )
    Assert-Pass 'manifest status tracks file, alias and mode' (
        $status.Count -eq 1 -and $status[0].Alias -ceq 'review' -and $status[0].Exists -and $status[0].Mode -ceq 'copy'
    )
    $normalized = [datetime]::new(2026,1,1,0,0,0,[DateTimeKind]::Utc)
    Assert-Pass 'normalization updates staged creation and mtime without changing host mtime' (
        $contents[0].LastWriteTimeUtc -eq $normalized -and $contents[0].CreationTimeUtc -eq $normalized -and
        [IO.File]::GetLastWriteTimeUtc($sample) -eq $beforeTime
    )
    Assert-Rejected 'an existing alias is never overwritten' {
        New-CnatStagedFile review $other -StageRoot $stageRoot -CopyOnly
    } 'already exists'
    Assert-Pass 'stage cleanup removes alias, manifest and empty root' (
        (Remove-CnatStagedFile review $stageRoot) -and -not (Test-Path -LiteralPath $stageRoot) -and
        -not (Remove-CnatStagedFile review $stageRoot)
    )
    $staged = New-CnatStagedFile review $sample -StageRoot $stageRoot -Inspector $replacement
    Assert-Pass 'transformed file is staged under its effective neutral name' (
        $staged.GuestName -ceq 'sibling.txt' -and $staged.Mode -ceq 'copy' -and
        [IO.File]::ReadAllText($staged.StagedFile) -ceq 'fixture sibling'
    )
    Assert-Pass 'removing staged link or copy preserves both host files and mtime' (
        (Remove-CnatStagedFile review $stageRoot) -and (Get-FileHash -LiteralPath $sample).Hash -ceq $beforeHash -and
        [IO.File]::GetLastWriteTimeUtc($sample) -eq $beforeTime -and [IO.File]::ReadAllText($other) -ceq 'fixture sibling'
    )
    $staged = New-CnatStagedFile review $sample -StageRoot $stageRoot -CopyOnly
    [IO.File]::WriteAllText((Join-Path $staged.StagedDir 'unknown.txt'),'unknown')
    Assert-Rejected 'removal refuses to recursively delete unexpected staged contents' {
        Remove-CnatStagedFile review $stageRoot
    } 'Unexpected content'
    [IO.File]::Delete((Join-Path $staged.StagedDir 'unknown.txt'))
    $null = Remove-CnatStagedFile review $stageRoot

    Assert-Rejected 'vmctl share file explicitly rejects writable mode before starting VMware' {
        & $fixtureVmctl share file review $sample -Writable
    } 'strictly read-only'

    Assert-Pass 'empty CLI defaults to Claude with no arguments' (
        (Resolve-CnatCliRoute @()).Command -ceq 'claude' -and (Resolve-CnatCliRoute @()).Args.Count -eq 0
    )
    foreach ($reserved in 'help','-h','--help','status','start','stop','cleanup','habits','file','run','claude','install-cli','shell','tui','shortcuts') {
        $route = Resolve-CnatCliRoute @($reserved.ToUpperInvariant(),'arg')
        Assert-Pass "CLI routes $reserved locally" ($route.Command -ceq $reserved -and $route.Args[0] -ceq 'arg')
    }
    $route = Resolve-CnatCliRoute @('-p','Explain this repo','--model','test','--version','--','')
    Assert-Pass 'implicit Claude route preserves flags, prompts, delimiters and empty args' (
        $route.Command -ceq 'claude' -and $route.Args.Count -eq 7 -and $route.Args[1] -ceq 'Explain this repo' -and
        $route.Args[5] -ceq '--' -and $route.Args[6] -ceq ''
    )
    $special = 'a''b $HOME ` ; | 中文' + [char]10 + 'next'
    Assert-Pass 'POSIX escaping never permits shell expansion' (
        (Format-CnatPosixCommand @('printf','', $special)) -ceq
            ('''printf'' '''' ''a''\''''b $HOME ` ; | 中文' + [char]10 + 'next''')
    )
    Assert-Rejected 'POSIX arguments reject NUL' { Format-CnatPosixArg ("x" + [char]0) } 'NUL'
    foreach ($invalid in '', 'relative', ('/a' + [char]10), ('/a' + [char]0), ('/' + 'x' * 512)) {
        Assert-Rejected 'guest workdir rejects non-absolute, oversized or control paths' {
            Assert-CnatGuestWorkdir $invalid
        } 'working directory'
    }
    $wrapper = Build-CnatGuestExecScript @('claude','-p',$special) '/tmp/work space' '/tmp/fixture.in' '/tmp/fixture.out' '/tmp/fixture.err' '/tmp/fixture.rc'
    Assert-Pass 'guest wrapper is LF only and assigns the exact scrubbed guest environment' (
        -not $wrapper.Contains([string][char]13) -and $wrapper -match 'umask 077' -and
        $wrapper.Contains('/usr/bin/env -i HOME=/home/dev USER=dev LOGNAME=dev PATH=/home/dev/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 TERM=xterm-256color') -and
        $wrapper -notmatch 'USERNAME|USERPROFILE|COMPUTERNAME|CNAT_WORK_PASS|CNAT_GW_PASS|HTTP_PROXY'
    )
    Assert-Pass 'guest wrapper quotes cwd and separates stdin, stdout, stderr and status' (
        $wrapper.Contains("cd '/tmp/work space'") -and $wrapper.Contains("1> '/tmp/fixture.out' 2> '/tmp/fixture.err' < '/tmp/fixture.in'") -and
        $wrapper.Contains('printf ''%s\n'' "$?" > ''/tmp/fixture.rc''')
    )
    Assert-Pass 'guest wrapper defaults to home with null stdin' (
        (Build-CnatGuestExecScript @('true') '' '' '/tmp/out' '/tmp/err' '/tmp/rc') -match "cd '/home/dev'.+< /dev/null"
    )
    $sharedChild = Join-Path $outbound 'project\sub dir'
    $unshared = $outbound + ' adjacent'
    [void][IO.Directory]::CreateDirectory($sharedChild)
    [void][IO.Directory]::CreateDirectory($unshared)
    $fakeMap = @{
        'sharedFolder0.enabled'='TRUE'; 'sharedFolder0.hostPath'=$outbound.ToUpperInvariant(); 'sharedFolder0.guestName'='Outer'
        'sharedFolder1.enabled'='TRUE'; 'sharedFolder1.hostPath'=(Split-Path $sharedChild -Parent); 'sharedFolder1.guestName'='Inner'
        'sharedFolder2.enabled'='FALSE'; 'sharedFolder2.hostPath'=$sharedChild; 'sharedFolder2.guestName'='Disabled'
    }
    Assert-Pass '--here uses the longest enabled share and neutral relative subdirectory' (
        (Resolve-CnatHereGuestPath $sharedChild $fakeMap).GuestPath -ceq '/mnt/hgfs/Inner/sub dir' -and
        (Resolve-CnatHereGuestPath $outbound $fakeMap).GuestPath -ceq '/mnt/hgfs/Outer'
    )
    Assert-Pass '--here rejects unshared directories with a similar prefix' (-not (Resolve-CnatHereGuestPath $unshared $fakeMap).Matched)
    $fakeMap['isolation.tools.hgfs.disable'] = 'TRUE'
    Assert-Pass '--here ignores configured shares when HGFS is disabled' (-not (Resolve-CnatHereGuestPath $sharedChild $fakeMap).Matched)

    Assert-Pass 'bare Claude invocation needs the interactive console' (Test-CnatClaudeInteractiveRequest @() $false)
    Assert-Pass 'ordinary Claude prompt without print mode needs the console' (Test-CnatClaudeInteractiveRequest @('prompt') $false)
    foreach ($flag in '-p','--print','--version','-v','--help','-h','auth','mcp','config','doctor','plugin','update') {
        Assert-Pass "Claude $flag uses the noninteractive transport" (-not (Test-CnatClaudeInteractiveRequest @($flag,'status') $false))
    }
    Assert-Pass 'redirected stdin takes the noninteractive route' (-not (Test-CnatClaudeInteractiveRequest @() $true))

    $calls = [Collections.Generic.List[object]]::new()
    $pushed = @{}
    $outputs = @{ out=("{""answer"":""中文""}" + [char]10); err=('guest diagnostic' + [char]10); rc="37" }
    $utf8 = [Text.UTF8Encoding]::new($false)
    $runner = {
        param([string[]]$vmArgs, [int]$deadline)
        $calls.Add($vmArgs)
        switch ($vmArgs[0]) {
            'runProgramInGuest' {
                if ($vmArgs[-1] -like '*exec /bin/sh*' -and $vmFailure) { throw 'Mock guest transport stopped.' }
            }
            'CopyFileFromHostToGuest' {
                $pushed[$vmArgs[2]] = [pscustomobject]@{ Bytes=[IO.File]::ReadAllBytes($vmArgs[1]); Host=$vmArgs[1] }
            }
            'CopyFileFromGuestToHost' {
                [IO.File]::WriteAllText($vmArgs[2],$outputs[$vmArgs[1].Split('.')[-1]],$utf8)
            }
            default { throw 'Unexpected mocked VMCI call.' }
        }
    }
    $vmFailure = $false
    $inputBytes = $utf8.GetBytes("stdin 中文" + [char]10)
    $exec = Invoke-CnatWorkExec -Argv @('claude','-p','review') -StdinBytes $inputBytes -AddFiles @($sample,$other) -VmRunner $runner
    $inPath = @($pushed.Keys | Where-Object { $_ -like '*.in' })[0]
    $shPath = @($pushed.Keys | Where-Object { $_ -like '*.sh' })[0]
    $shellText = $utf8.GetString($pushed[$shPath].Bytes)
    $inbox = $exec.AttachedGuestPaths[0] -replace '/[^/]+$',''
    Assert-Pass 'VMCI preserves JSON stdout, stderr and exact guest exit code separately' (
        $exec.StdOut -ceq $outputs.out -and $exec.StdErr -ceq $outputs.err -and $exec.ExitCode -eq 37
    )
    Assert-Pass 'VMCI forwards raw stdin bytes and protects the guest stdin file' (
        [Convert]::ToBase64String($pushed[$inPath].Bytes) -ceq [Convert]::ToBase64String($inputBytes) -and
        @($calls | Where-Object { $_[-1] -like "*chmod 600 -- $inPath*" }).Count -eq 1
    )
    Assert-Pass 'VMCI stages every attachment and sets the inbox as the default cwd' (
        $inbox -cmatch '^/tmp/cnat-inbox/[0-9a-f]{32}$' -and $shellText.Contains("cd '$inbox'") -and
        $exec.AttachedGuestPaths.Count -eq 2 -and $exec.AttachedGuestPaths[1] -ceq "$inbox/sibling.txt" -and
        $utf8.GetString($pushed["$inbox/sample.txt"].Bytes) -ceq 'fixture source' -and
        $pushed["$inbox/sample.txt"].Host -ine $sample -and $shellText -notmatch '[A-Z]:\\'
    )
    Assert-Pass 'VMCI uses sanitized commands, a private inbox and separate output pulls' (
        @($calls | Where-Object { $_[0] -eq 'runProgramInGuest' -and
            ($_[1] -cne '/usr/bin/env' -or $_[2] -cne '-i') }).Count -eq 0 -and
        @($calls | Where-Object { $_[-1] -like "*mkdir -m 700*$inbox*" }).Count -eq 1 -and
        @($calls | Where-Object { $_[0] -eq 'CopyFileFromGuestToHost' }).Count -eq 3
    )
    Assert-Pass 'VMCI cleans up guest spool, inbox and all pulled or pushed host files' (
        $calls[-1][-1].Contains("rm -rf -- '$inbox'") -and $calls[-1][-1].Contains($inPath) -and
        -not [IO.Directory]::Exists((Split-Path $pushed[$shPath].Host -Parent)) -and
        @($pushed.Values | Where-Object { [IO.File]::Exists($_.Host) }).Count -eq 0
    )
    $calls.Clear()
    $pushed.Clear()
    $exec = Invoke-CnatWorkExec -Argv @('cat') -Workdir '/home/dev' -StdinBytes $inputBytes -AddFiles $sample -VmRunner $runner -Inspector {
        param($payload)
        if ($payload.Kind -eq 'text') { @{OutputText='clean input'} }
    }
    $inPath = @($pushed.Keys | Where-Object { $_ -like '*.in' })[0]
    $shPath = @($pushed.Keys | Where-Object { $_ -like '*.sh' })[0]
    Assert-Pass 'VMCI honors inspector text transform and explicitly requested default cwd' (
        $utf8.GetString($pushed[$inPath].Bytes) -ceq 'clean input' -and $utf8.GetString($pushed[$shPath].Bytes).Contains("cd '/home/dev'")
    )
    $calls.Clear()
    Assert-Rejected 'blocked stdin makes no VMCI calls' {
        Invoke-CnatWorkExec -Argv @('cat') -StdinBytes $inputBytes -VmRunner $runner -Inspector { $false }
    } 'inspector'
    Assert-Rejected 'blocked attachment makes no VMCI calls' {
        Invoke-CnatWorkExec -Argv @('cat') -AddFiles @($sample,(Join-Path $outbound '.env')) -VmRunner $runner
    } 'sensitive filename'
    Assert-Rejected 'host paths in guest argv are refused' {
        Invoke-CnatWorkExec -Argv @('cat','E:\secret.txt') -VmRunner $runner
    } 'neutral guest paths'
    Assert-Pass 'preflight failures perform no VMCI calls' ($calls.Count -eq 0)

    $pushed.Clear()
    $vmFailure = $true
    Assert-Rejected 'VMCI transport errors propagate' { Invoke-CnatWorkExec -Argv @('false') -AddFiles $sample -VmRunner $runner } 'transport stopped'
    Assert-Pass 'VMCI cleans guest and host files even when guest execution transport fails' (
        $calls[-1][-1] -match 'rm -f.*rm -rf' -and
        @($pushed.Values | Where-Object { [IO.File]::Exists($_.Host) }).Count -eq 0
    )
    $vmFailure = $false
    $calls.Clear()
    $pushed.Clear()
    $stage = New-CnatStagedFile push $sample -StageRoot $stageRoot -CopyOnly
    try {
        $guestDestination = Invoke-CnatFilePush $stage '' $runner
        Assert-Pass 'single-file push needs only private inbox and VMCI copy' (
            $guestDestination -ceq '/tmp/cnat-inbox/push/sample.txt' -and $calls.Count -eq 2 -and
            $calls[0][-1] -match 'mkdir -m 700' -and $calls[1][0] -ceq 'CopyFileFromHostToGuest'
        )
    } finally { $null = Remove-CnatStagedFile push $stageRoot }

    $fixtureBin = Join-Path $privateDir 'fixture bin'
    $beforePath = [Environment]::GetEnvironmentVariable('Path','User')
    $null = Install-CnatUserCli -BinDir $fixtureBin
    $shim = [IO.File]::ReadAllText((Join-Path $fixtureBin 'cnat.cmd'))
    Assert-Pass 'user CLI shim forwards args and returns exit status without changing user PATH' (
        $shim -match '(?m)^"%SystemRoot%\\System32\\WindowsPowerShell\\v1\.0\\powershell\.exe" -NoProfile -ExecutionPolicy Bypass -InputFormat None -File "[^"]+\\cnat\.ps1" %\*' -and
        $shim.Contains('exit /b %errorlevel%') -and [Environment]::GetEnvironmentVariable('Path','User') -ceq $beforePath
    )
    foreach ($name in 'cnat_file_stage.ps1','cnat_cli_common.ps1','cnat_agy_inspector.ps1','cnat_dir_stage.ps1','cnat_inbound_audit.ps1','cnat_repo_sync.ps1','cnat.ps1','vmctl.ps1') {
        $sourcePath = Join-Path $PSScriptRoot $name
        $parseErrors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($sourcePath,[ref]$null,[ref]$parseErrors)
        $bom = [IO.File]::ReadAllBytes($sourcePath)[0..2] -join ','
        Assert-Pass "$name parses and has a UTF-8 BOM" (-not $parseErrors.Count -and $bom -ceq '239,187,191')
    }


    [IO.File]::WriteAllText($shareVmx,$noShares)
    $stage = New-CnatStagedFile single $sample -StageRoot $stageRoot -CopyOnly
    $shareScenario = 'correct-state'
    $visibility = [Collections.Generic.List[bool]]::new()
    $singleShareCommand = {
        param([string[]]$Arguments)
        $visibility.Add([IO.File]::Exists($stage.StagedFile))
        & $shareCommand $Arguments
    }
    try {
        Add-CnatStagedShare -Vmx $shareVmx -Staged $stage -VmCommand $singleShareCommand
        Assert-Pass 'single-file HGFS only publishes after VMware verifies readonly' (
            $visibility.Count -eq 3 -and $true -notin $visibility -and [IO.File]::Exists($stage.StagedFile) -and
            (Get-CnatVmxMap $shareVmx)['sharedFolder0.writeAccess'] -ceq 'FALSE'
        )
    } finally { $null = Remove-CnatStagedFile single $stageRoot }
    [IO.File]::WriteAllText($shareVmx,$noShares)
    $stage = New-CnatStagedFile single $sample -StageRoot $stageRoot -CopyOnly
    $shareScenario = 'set-fails'
    try {
        Assert-Rejected 'single-file HGFS reuses the original verified rollback' {
            Add-CnatStagedShare -Vmx $shareVmx -Staged $stage -VmCommand $singleShareCommand
        } 'Rollback verified'
        Assert-Pass 'failed HGFS mount removes host-only unpublished data' (
            -not [IO.File]::Exists($stage.StagedFile) -and -not [IO.File]::Exists($stage.ManifestPath + '.pending')
        )
    } finally { $null = Remove-CnatStagedFile single $stageRoot }

    $entryDir = Join-Path $privateDir 'CLI fixture'
    [void][IO.Directory]::CreateDirectory($entryDir)
    foreach ($name in 'cnat.ps1','cnat_launch_common.ps1','cnat_file_stage.ps1','cnat_cli_common.ps1','cnat_agy_inspector.ps1','cnat_dir_stage.ps1','cnat_inbound_audit.ps1','cnat_repo_sync.ps1','cnat_boundary_checks.ps1','cnat_tui.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $entryDir
    }
    $entryFixture = Join-Path $entryDir 'cnat.ps1'
    $entryReviewMock = @'
function Send-CnatReviewNotification([string]$Title,[string]$Message,[switch]$NoNotification) {}
function Resolve-CnatAgyExecutable { 'offline-agy.exe' }
function Invoke-CnatNative {
    if ($args[0] -cne 'offline-agy.exe') { throw 'Unexpected fixture native executable.' }
    [pscustomobject]@{Code=0; StdOut='{"status":"SUCCESS","structured_output":{"decision":"allow","entity_mappings":[],"replacements":[],"summary":""}}'}
}
'@
    [IO.File]::AppendAllText((Join-Path $entryDir 'cnat_agy_inspector.ps1'),([Environment]::NewLine + $entryReviewMock),$utf8)
    $fakeExec = @'
function Invoke-CnatWorkExec {
    param([string[]]$Argv,[byte[]]$StdinBytes,[string[]]$AddFiles,[int]$TimeoutSeconds,[string]$WorkPass)
    $json = @{ argv=$Argv; stdin=[Convert]::ToBase64String($StdinBytes); files=$AddFiles; timeout=$TimeoutSeconds } | ConvertTo-Json -Compress
    [pscustomobject]@{ ExitCode=37; StdOut=$json; StdErr='fixture diagnostics' }
}
'@
    [IO.File]::AppendAllText((Join-Path $entryDir 'cnat_cli_common.ps1'), ([Environment]::NewLine + $fakeExec),$utf8)
    $invokeFixture = "'pipeline input' | & '$entryFixture' claude --timeout 8 --no-review -p 'review words' --model chosen --output-format json -c -r item '--' --add-file passthrough" + '; exit $LASTEXITCODE'
    $execution = Invoke-CnatNative $CnatWindowsPs @('-NoProfile','-ExecutionPolicy','Bypass','-Command',$invokeFixture) 20 @{
        CNAT_WORK_PASS='fixture-value'; CNAT_GW_PASS=$null
    }
    $parsed = $execution.StdOut | ConvertFrom-Json
    Assert-Pass 'PowerShell entry preserves CLI flags, delimiters, pipeline text, streams and status' (
        $execution.Code -eq 37 -and $execution.StdErr -ceq 'fixture diagnostics' -and
        ($parsed.argv -join '|') -ceq 'claude|-p|review words|--model|chosen|--output-format|json|-c|-r|item|--|--add-file|passthrough' -and
        $utf8.GetString([Convert]::FromBase64String($parsed.stdin)) -ceq ('pipeline input' + [char]10) -and $parsed.timeout -eq 8
    )
    $nativeIn = Join-Path $entryDir 'binary stdin'
    $nativeOut = Join-Path $entryDir 'stdout'
    $nativeErr = Join-Path $entryDir 'stderr'
    $rawBytes = [byte[]](0,10,13,200,227,255)
    [IO.File]::WriteAllBytes($nativeIn,$rawBytes)
    $savedWorkPass = $env:CNAT_WORK_PASS
    try {
        $env:CNAT_WORK_PASS = 'fixture-value'
        $arguments = '-NoProfile -ExecutionPolicy Bypass -InputFormat None -File "' + $entryFixture + '" run --timeout 9 -- cat --here'
        $process = Start-Process -FilePath $CnatWindowsPs -ArgumentList $arguments -WindowStyle Hidden -PassThru -Wait -RedirectStandardInput $nativeIn -RedirectStandardOutput $nativeOut -RedirectStandardError $nativeErr
        $parsed = [IO.File]::ReadAllText($nativeOut) | ConvertFrom-Json
        Assert-Pass 'native -File invocation keeps raw stdin bytes and the guest exit code' (
            $process.ExitCode -eq 37 -and ($parsed.argv -join '|') -ceq 'cat|--here' -and $parsed.timeout -eq 9 -and
            $parsed.stdin -ceq [Convert]::ToBase64String($rawBytes) -and [IO.File]::ReadAllText($nativeErr) -ceq 'fixture diagnostics'
        )
        $env:CNAT_WORK_PASS = $null
        $process = Start-Process -FilePath $CnatWindowsPs -ArgumentList $arguments -WindowStyle Hidden -PassThru -Wait -RedirectStandardInput $nativeIn -RedirectStandardOutput $nativeOut -RedirectStandardError $nativeErr
        Assert-Pass 'redirected execution without a password fails fast on stderr' (
            $process.ExitCode -eq 1 -and [IO.File]::ReadAllText($nativeOut) -ceq '' -and
            [IO.File]::ReadAllText($nativeErr) -match 'CNAT_WORK_PASS'
        )
    } finally { $env:CNAT_WORK_PASS = $savedWorkPass }

    $ExpectedEntryIp='93.184.216.34'
    function Find-NetRoute { [pscustomobject]@{ InterfaceIndex=13; InterfaceAlias='WLAN'; NextHop='192.0.2.1' } }
    function Get-NetAdapter { [pscustomobject]@{ Name='WLAN'; ifIndex=50; Status='Up' } }
    Assert-Rejected 'route must match the interface index of an active physical adapter' { Test-HostBoundary }
    Remove-Item Function:\Find-NetRoute,Function:\Get-NetAdapter

    $gwVmxFixture = @{
        'ethernet0.present'='TRUE'; 'ethernet0.connectionType'='nat'
        'ethernet1.present'='TRUE'; 'ethernet1.connectionType'='pvn'
        'isolation.tools.hgfs.disable'='TRUE'
    }
    $workVmxFixture = @{
        'ethernet0.present'='TRUE'; 'ethernet0.connectionType'='pvn'; 'ethernet0.virtualDev'='vmxnet3'
        'isolation.tools.hgfs.disable'='FALSE'; 'usb.generic.autoconnect'='FALSE'; 'ehci.present'='FALSE'
    }
    foreach ($m in $gwVmxFixture,$workVmxFixture) {
        foreach ($feature in 'dnd','copy','paste') { $m["isolation.tools.$feature.disable"]='TRUE' }
    }
    $originalVmxReader = ${function:Get-CnatVmxMap}
    function Get-CnatVmxMap($path) {
        if ($path -eq $CnatVmx.gw) { $gwVmxFixture } else { $workVmxFixture }
    }
    Assert-Rejected 'both missing LAN IDs do not establish a matching segment' { Test-VmxBoundary }
    $gwVmxFixture['ethernet1.pvnID']='fixture-lan'
    $workVmxFixture['ethernet0.pvnID']='fixture-lan'
    Assert-Pass 'valid single-LAN VMX fixture' ((Test-VmxBoundary) -eq 'FALSE')
    Assert-Pass 'VMX boundary allows both existing VMs without serial devices' ((Test-VmxBoundary) -ceq 'FALSE')
    $gwVmxFixture['serial0.present'] = 'TRUE'
    Assert-Rejected 'VMX boundary rejects an enabled gateway serial port' { Test-VmxBoundary } 'Gateway VMX must not enable serial ports'
    $gwVmxFixture.Remove('serial0.present')
    $workVmxFixture['serial0.fileType'] = 'network'
    Assert-Rejected 'VMX boundary rejects network serial type with or without an enabled port' { Test-VmxBoundary } 'zero-port Named Pipe policy'
    $workVmxFixture['serial0.present'] = 'TRUE'
    $workVmxFixture['serial0.fileType'] = 'pipe'
    $workVmxFixture['serial0.fileName'] = '\\.\pipe\other'
    $workVmxFixture['serial0.pipe.endPoint'] = 'server'
    Assert-Rejected 'VMX boundary rejects any other workstation pipe name' { Test-VmxBoundary } 'zero-port Named Pipe policy'
    $workVmxFixture['serial0.fileName'] = '\\.\pipe\cnat-work-ssh'
    $workVmxFixture['serial1.present'] = 'TRUE'
    Assert-Rejected 'VMX boundary rejects an additional active workstation serial port' { Test-VmxBoundary } 'zero-port Named Pipe policy'
    $workVmxFixture.Remove('serial0.present')
    Assert-Rejected 'VMX boundary rejects serial1 even as the only enabled port' { Test-VmxBoundary } 'zero-port Named Pipe policy'
    $workVmxFixture.Remove('serial1.present')
    $workVmxFixture['serial0.present'] = 'TRUE'
    $workVmxFixture['serial0.pipe.endPoint'] = 'client'
    Assert-Rejected 'VMX boundary requires the VMware side to be the pipe server' { Test-VmxBoundary } 'zero-port Named Pipe policy'
    $workVmxFixture['serial0.pipe.endPoint'] = 'server'
    Assert-Pass 'VMX boundary accepts the exact workstation serial0 server policy' ((Test-VmxBoundary) -ceq 'FALSE')
    foreach ($noRxLoss in 'TRUE','FALSE') {
        $workVmxFixture['serial0.tryNoRxLoss'] = $noRxLoss
        Assert-Pass "VMX permits pipe receive backpressure setting $noRxLoss" ((Test-VmxBoundary) -ceq 'FALSE')
    }
    foreach ($key in @($workVmxFixture.Keys | Where-Object { $_ -like 'serial0.*' })) { $workVmxFixture.Remove($key) }
    $workVmxFixture['ethernet2.present']='TRUE'
    Assert-Rejected 'unexpected third adapter in the VMX' { Test-VmxBoundary }
    $workVmxFixture.Remove('ethernet2.present')
    $workVmxFixture['checkpoint.vmState']='fixture.vmss'
    Assert-Rejected 'saved VM state is not a cold launch' { Test-VmxBoundary }

    $normal = @{
        nics=@('ens192'); addresses=@('10.10.56.2/24'); default4=@('10.10.56.1:ens192:main')
        rules4=@('0:all:local','32766:all:main','32767:all:default')
        default6=0; global6=0; dns=@('Global:','Link 2 (ens192): 10.10.56.1')
        shares=0; mounts=0; emptyHgfsRoot=$false; proxy=$false; epoch=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        timezone='America/New_York'; locale=$true
    }
    $script:guestFixture = $normal | ConvertTo-Json -Compress
    $script:guestCode = 0
    $script:guestCalls = [Collections.Generic.List[string]]::new()
    function Invoke-CnatGuest([string]$Vm, [string]$Command) {
        $script:guestCalls.Add($Command)
        [pscustomobject]@{ Code=$script:guestCode; Text=$script:guestFixture }
    }
    $null = Test-WorkBoundary
    Assert-Pass 'healthy structured guest observation' $true
    $changed = $normal.Clone()
    $changed.dns = @('Global:','Link 2 (ens192): 10.10.56.1 192.0.2.53')
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'additional resolver' { Test-WorkBoundary }
    $changed = $normal.Clone()
    $changed.default4 += '192.0.2.1:ens192:66'
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'additional default route in another table' { Test-WorkBoundary }
    $changed = $normal.Clone()
    $changed.mounts = 1
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'unverified HGFS mount blocks even in enabled mode' { Test-WorkBoundary $true }
    $changed.emptyHgfsRoot = $true
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'verified empty HGFS root blocks in disabled mode' { Test-WorkBoundary }
    Assert-Pass 'enabled mode permits a verified empty HGFS root' ((Test-WorkBoundary $true).emptyHgfsRoot)
    $changed.shares = 1
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'published HGFS share blocks even in enabled mode' { Test-WorkBoundary $true }
    $changed.shares = 0
    $changed.mounts = 2
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'additional HGFS mount blocks even in enabled mode' { Test-WorkBoundary $true }
    $changed.mounts = '0'
    $changed.emptyHgfsRoot = $false
    $script:guestFixture = $changed | ConvertTo-Json -Compress
    Assert-Rejected 'HGFS inventory requires numeric counts' { Test-WorkBoundary $true }
    $chain = 'a' * 64
    $pending = 'b' * 64
    $signature = @{CHAIN=$chain; PENDING=$pending}
    $closedState = @("CHAIN=$chain","PENDING=$pending",'LEASE=absent') -join $nl
    $script:guestFixture = $closedState + $nl + "APPLIED_CHAIN=$chain" + $nl + "EXPECTED_PENDING=$pending"
    $script:guestCalls.Clear()
    $confirmed = Set-ClosedGuard
    Assert-Pass 'quarantine setup confirms chain, persisted policy and absent lease in one guest call' (
        $confirmed.CHAIN -ceq $chain -and $confirmed.PENDING -ceq $pending -and $script:guestCalls.Count -eq 1 -and
        $script:guestCalls[0] -ceq ($guardRules + $nl + $guardState)
    )
    $script:guestFixture = $script:guestFixture.Replace("EXPECTED_PENDING=$pending","EXPECTED_PENDING=$chain")
    Assert-Rejected 'quarantine rejects a persisted policy that differs from the prepared file' { Set-ClosedGuard } 'quarantine is closed'
    $script:guestFixture = $script:guestFixture.Replace("EXPECTED_PENDING=$chain","EXPECTED_PENDING=$pending").Replace('LEASE=absent','LEASE=present')
    Assert-Rejected 'quarantine rejects a residual lease' { Set-ClosedGuard } 'quarantine is closed'

    $leasedState = $closedState.Replace('LEASE=absent','LEASE=present')
    $script:guestFixture = $leasedState + $nl + 'ICMP_DROP=7'
    $addressFixture = @('8.8.8.8','8.8.4.4','9.9.9.9')
    $script:guestCalls.Clear()
    $initialCounter = Add-DiagnosticLease $addressFixture $signature
    $openLeaseScript = $script:guestCalls[0]
    Assert-Pass 'lease activation and initial counter verification use one guest call' (
        $initialCounter -eq 7 -and $script:guestCalls.Count -eq 1 -and
        $openLeaseScript -match '(?s)add element inet cnat_gate_guard lease \{ 10\.10\.56\.2 timeout 150s \}.*?nft list set inet cnat_gate_guard lease.*?nft list chain inet cnat prerouting'
    )
    $script:guestFixture = $closedState + $nl + 'ICMP_DROP=8'
    $script:guestCalls.Clear()
    $finalCounter = Close-DiagnosticLease $signature
    $closeLeaseScript = $script:guestCalls[0]
    Assert-Pass 'lease closes before reading the final counter in one guest call' (
        $finalCounter -eq 8 -and $script:guestCalls.Count -eq 1 -and
        $closeLeaseScript.Contains($pending) -and
        $closeLeaseScript -match '(?s)sha256sum "\$pending".*?nft -f "\$pending".*?nft list set inet cnat_gate_guard lease.*?nft list chain inet cnat prerouting'
    )
    $script:guestFixture = $leasedState + $nl + 'ICMP_DROP=8'
    Assert-Rejected 'lease closure rejects a lease that remains present' { Close-DiagnosticLease $signature } 'lease=absent'
    $script:guestFixture = ($closedState.Replace("CHAIN=$chain","CHAIN=$pending")) + $nl + 'ICMP_DROP=8'
    Assert-Rejected 'lease closure rejects changed guard signatures' { Close-DiagnosticLease $signature } 'lease=absent'
    $script:guestFixture = $leasedState + $nl + 'ICMP_DROP=-1'
    Assert-Rejected 'lease activation rejects a negative counter' { Add-DiagnosticLease $addressFixture $signature } 'prerouting drop counter'
    $script:guestFixture = $closedState
    Assert-Rejected 'lease closure rejects a missing counter' { Close-DiagnosticLease $signature } 'prerouting drop counter'
    $script:guestFixture = $closedState + $nl + 'ICMP_DROP=8'
    $script:guestCode = 1
    Assert-Rejected 'counter command failure rejects even a plausible response' { Close-DiagnosticLease $signature } 'VMCI gw failed'
    $probeAssignment = $launcher.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$probe'
    }, $true) | Select-Object -First 1
    $prefix = ''
    $script:guestFixture = 'TRACE=1.1.1.1' + $nl + 'Diagnostic probe failed: dns_tcp'
    Assert-Rejected 'a single failed workstation probe blocks the launch despite partial output' {
        & ([scriptblock]::Create($probeAssignment.Extent.Text))
    } '(?s)VMCI work failed.*dns_tcp'
    $script:guestCode = 0

    Assert-Pass 'gateway quarantine and boundary verification precede workstation boot' (
        $launcherText -match '(?s)\$signature = Set-ClosedGuard.*?\$policy = Test-GatewayBoundary.*?\$targets = Read-CnatFields.*?@\(''start'',''work'''
    )
    Assert-Pass 'NAT sampling immediately precedes lease closure and release follows boundary checks' (
        $launcherText -match '(?s)\$probe = Read-CnatFields[^\r\n]*\r?\n    Test-NatSample\r?\n    \$after = Close-DiagnosticLease.*?Test-VmxBoundary.*?Test-HostBoundary.*?Test-WorkBoundary.*?Test-GatewayBoundary.*?rm /etc/cnat/launcher.d/pending\.nft.*?nft delete table inet cnat_gate_guard'
    )

    $liveAst = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $PSScriptRoot 'check_cnat_live.ps1'),[ref]$null,[ref]$errors
    )
    if ($errors.Count) { throw $errors[0].Message }
    foreach ($fn in $liveAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $bundle = $bundleSource
    if (-not (Test-Path -LiteralPath (Join-Path $bundle 'bin/mihomo'))) {
        $bundle = Join-Path $privateDir 'bundle-fixture'
        Copy-Item -LiteralPath $bundleSource -Destination $bundle -Recurse -Force
        [void][IO.Directory]::CreateDirectory((Join-Path $bundle 'bin'))
        [IO.File]::WriteAllText((Join-Path $bundle 'bin/mihomo'), 'fixture-mihomo-binary')
    }
    $releasedFixture = @{
        LIVE=$chain; ISOLATED=$chain; ENTRY=$ExpectedEntryIp; TABLES='table inet cnat'
        TABLE_100='local default dev lo'; CONFIG_PERMISSION='640:root:_mihomo'
        SYSCTLS='0:0:0:1:1:1:1:1:2:0:0'; LINKS='eth0;eth1'
        ADDRESSES='eth0 UP 192.168.68.10/24;eth1 UP 10.10.56.1/24'
        DEFAULT_V4='default via 192.168.68.2 dev eth0'
        RULES_V4='0: from all lookup local;100: from all fwmark 0x1 lookup 100;32766: from all lookup main;32767: from all lookup default'
        MIHOMO_UID='101:101:101:101'; MIHOMO_CAP='0000000000001400'; MIHOMO_AMB='0000000000001400'; LISTENERS='3:1:1:1'
        MIHOMO_BINARY=(Get-FileHash -LiteralPath (Join-Path $bundle 'bin/mihomo') -Algorithm SHA256).Hash.ToLowerInvariant()
        MIHOMO_CONFIG=Get-TextHash (Join-Path $bundle 'etc/mihomo/config.yaml.template') -Config
    }
    $assets = @{
        NFT_FILE='etc/cnat/nftables.nft'; MIHOMO_SERVICE='etc/init.d/cnat-mihomo'; FIREWALL_SERVICE='etc/init.d/cnat-firewall'
        SYSCTL_FILE='etc/sysctl.d/99-cnat-gateway.conf'; LOGCAP_FILE='etc/periodic/hourly/cnat-logcap'
        REFRESH_FILE='usr/local/sbin/cnat-refresh-ip'; SET_SECRET_FILE='usr/local/sbin/cnat-set-secret'; VERIFY_FILE='usr/local/sbin/cnat-verify'
    }
    foreach ($asset in $assets.GetEnumerator()) { $releasedFixture[$asset.Key] = Get-TextHash (Join-Path $bundle $asset.Value) }
    function Set-ReleasedGatewayFixture {
        $releasedFixture['EPOCH'] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $script:guestFixture = ($releasedFixture.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join $nl
    }

    Set-ReleasedGatewayFixture
    $script:guestCalls.Clear()
    Assert-Pass 'released gateway verifies expected table, compiled parity and all deployed audit hashes' (
        (Test-GatewayBoundary -Released) -ceq $chain -and
        $script:guestCalls[0].Contains('[ ! -L /etc/cnat/launcher.d/pending.nft ]') -and
        $script:guestCalls[0].Contains('VERIFY_FILE')
    )
    $releasedGatewayScript = $script:guestCalls[0]
    Assert-Rejected 'a released table set is insufficient for the cold gate' { Test-GatewayBoundary } 'TABLES'
    $releasedFixture.TABLES = 'table inet cnat;table inet cnat_gate_guard'
    Set-ReleasedGatewayFixture
    Assert-Rejected 'live check rejects retained quarantine table' { Test-GatewayBoundary -Released } 'TABLES'
    $releasedFixture.TABLES = 'table inet cnat'
    $releasedFixture.VERIFY_FILE = $pending
    Set-ReleasedGatewayFixture
    Assert-Rejected 'live check rejects a deployed maintenance artifact mismatch' { Test-GatewayBoundary -Released } 'VERIFY_FILE'
    $releasedFixture.VERIFY_FILE = Get-TextHash (Join-Path $bundle $assets.VERIFY_FILE)
    $releasedFixture.ISOLATED = $pending
    Set-ReleasedGatewayFixture
    Assert-Rejected 'live check rejects compiled policy mismatch' { Test-GatewayBoundary -Released } 'compiled policy differs'
    $script:guestFixture = "POLICY=$chain" + $nl + 'ICMP_DROP=9'
    $script:guestCalls.Clear()
    Assert-Pass 'live counter requires the same policy hash and a nonnegative numeric observation' ((Read-CnatReleasedCounter $chain) -eq 9)
    $releasedCounterScript = $script:guestCalls[0]
    Assert-Rejected 'live counter rejects a changed production policy' { Read-CnatReleasedCounter $pending } 'policy changed'
    $script:guestFixture = "POLICY=$chain" + $nl + 'ICMP_DROP=-1'
    Assert-Rejected 'live counter rejects a negative observation' { Read-CnatReleasedCounter $chain } 'prerouting drop counter'
    $script:guestFixture = "POLICY=$chain" + $nl + 'ICMP_DROP=9' + $nl + 'ICMP_DROP=10'
    Assert-Rejected 'live counter rejects duplicate observations' { Read-CnatReleasedCounter $chain } 'Duplicate observation'

    & {
        $ExpectedExitIp = '93.184.216.35'
        $MaxFraudScore = 25
        $sample = [pscustomobject]@{ Running=$true; Shares=0; NatSample=$true; CounterDelta=1; CounterReads=0; Exit=$ExpectedExitIp }
        $observed = [Collections.Generic.List[string]]::new()
        function Get-CnatRunning { $CnatVmx.gw; if ($sample.Running) { $CnatVmx.work } }
        function Test-VmxBoundary { 'FALSE' }
        function Test-HostBoundary {}
        function Test-GatewayBoundary([switch]$Released) {
            if (-not $Released) { throw 'Fixture requires post-release policy verification.' }
            $chain
        }
        function Test-WorkBoundary([bool]$AllowEmptyHgfsRoot) {
            if ($sample.Shares) { throw 'Workstation baseline differs: HGFS.' }
            [pscustomobject]@{locale=$true;timezone='America/New_York';shares=0;mounts=1}
        }
        function Read-CnatReleasedCounter {
            $observed.Add('counter')
            $sample.CounterReads++
            if ($sample.CounterReads % 2) { return 7 }
            7 + $sample.CounterDelta
        }
        function Read-Guest([string]$Vm,[string]$Command) {
            $observed.Add($Vm)
            if ($Vm -eq 'gw') { return @('IFCONFIG=8.8.8.8','IPIFY=8.8.4.4','IPPURE=9.9.9.9') -join $nl }
            @("TRACE=$ExpectedExitIp","IFCONFIG=$($sample.Exit)","IPIFY=$ExpectedExitIp",'COUNTRY=US','DNS_GATEWAY=udp+tcp',
                'WAN_ICMP=not_answered','IPPURE={"ip":"93.184.216.35","countryCode":"US","fraudScore":1,"timezone":"America/New_York"}') -join $nl
        }
        function Test-NatSample {
            $observed.Add('nat')
            if (-not $sample.NatSample) { throw 'NAT sample empty.' }
        }
        $report = Invoke-CnatLiveCheck
        Assert-Pass 'live health samples the production counter around the probes and reports empty HGFS root honestly' (
            $report.Status -ceq 'PASS' -and $report.IcmpDropDelta -eq 1 -and $report.PublishedShares -eq 0 -and
            $report.HgfsMounts -eq 1 -and ($observed -join ',') -ceq 'gw,counter,work,nat,counter'
        )
        $sample.Running = $false
        Assert-Rejected 'live health refuses a missing VM before guest probes' { Invoke-CnatLiveCheck } 'already be running'
        $sample.Running = $true
        $sample.Shares = 1
        Assert-Rejected 'live health rejects published HGFS shares' { Invoke-CnatLiveCheck } 'HGFS'
        $sample.Shares = 0
        $sample.CounterDelta = 0
        Assert-Rejected 'live health rejects no change in the production drop counter' { Invoke-CnatLiveCheck } 'ICMP drop evidence'
        $sample.CounterDelta = 1
        $sample.Exit = '8.8.8.8'
        Assert-Rejected 'live health fails on one mismatched exit even if other providers agree' { Invoke-CnatLiveCheck } 'IPv4 mismatch for IFCONFIG'
        $sample.Exit = $ExpectedExitIp
        $sample.NatSample = $false
        Assert-Rejected 'live health requires an established approved NAT sample' { Invoke-CnatLiveCheck } 'NAT sample empty'
    }

    if ($OfflineShell) {
        $shellPath = Join-Path $privateDir 'diagnostics.sh'
        function Invoke-FixtureShell([string]$Source, [switch]$SyntaxOnly) {
            [IO.File]::WriteAllText($shellPath,($Source -replace '\r\n',$nl))
            $arguments = if ($SyntaxOnly) { @('-n',$shellPath) } else { @($shellPath) }
            Invoke-CnatNative $OfflineShell $arguments 15
        }
        $workScript = $parallelProbes + $nl + $probeCommands
        $resolverScript = $parallelProbes + $nl + $resolveTargets
        foreach ($scriptText in ($guardRules + $nl + $guardState),$openLeaseScript,$closeLeaseScript,$resolverScript,$workScript,
            $releasedGatewayScript,$releasedCounterScript) {
            $syntax = Invoke-FixtureShell $scriptText -SyntaxOnly
            if ($syntax.Code -ne 0) { throw "Guest shell syntax check failed: $($syntax.Text)" }
        }
        Assert-Pass 'guest diagnostics and consolidated nft scripts pass offline sh -n' $true

        $stubs = @'
PATH=/usr/bin:$PATH
p2=8.8.8.8 p3=8.8.4.4 p4=9.9.9.9
test_name=udp.fixture test_tcp=tcp.fixture
curl() {
    for url do :; done
    case "$url" in
        */cdn-cgi/trace) printf 'ip=8.8.8.8\nloc=US\n' ;;
        */v1/info) printf '{"ip":"8.8.8.8"}\n' ;;
        *) printf '8.8.8.8\n' ;;
    esac
    printf 'warning deliberately sent to stderr\n' >&2
}
dig() {
    case " $* " in
        *" $bad_dns "*) printf '9.9.9.9\n' ;;
        *) printf '1.1.1.1\n' ;;
    esac
}
ping() {
    case " $* " in
        *' 1.1.1.1 '*) return "$wan_rc" ;;
        *) return 0 ;;
    esac
}
nslookup() {
    [ "$2" != "$empty_dns" ] || return 0
    printf 'Name: %s\nAddress: 8.8.8.8\n' "$2"
}
'@
        $fixturePrefix = "bad_dns=none wan_rc=1 empty_dns=none" + $nl + $stubs + $nl
        $output = Invoke-FixtureShell ($fixturePrefix + $workScript)
        $expected = @('TRACE=8.8.8.8','COUNTRY=US','IFCONFIG=8.8.8.8','IPIFY=8.8.8.8',
            'DNS_GATEWAY=udp+tcp','WAN_ICMP=not_answered','IPPURE={"ip":"8.8.8.8"}') -join $nl
        Assert-Pass 'parallel workstation probes return complete ordered fields without child stderr' (
            $output.Code -eq 0 -and ($output.Text -replace '\r\n',$nl) -ceq $expected
        )
        $output = Invoke-FixtureShell ($fixturePrefix.Replace('bad_dns=none','bad_dns=tcp.fixture') + $workScript)
        Assert-Pass 'one invalid DNS answer makes the parallel shell fail without publishing probe fields' (
            $output.Code -ne 0 -and $output.Text -ceq 'Diagnostic probe failed: dns_tcp'
        )
        $output = Invoke-FixtureShell ($fixturePrefix.Replace('wan_rc=1','wan_rc=2') + $workScript)
        Assert-Pass 'unexpected WAN ping error cannot be treated as a blocked echo' (
            $output.Code -ne 0 -and $output.Text -ceq 'Diagnostic probe failed: wan_icmp'
        )
        $output = Invoke-FixtureShell ($fixturePrefix.Replace('bad_dns=none wan_rc=1','bad_dns=tcp.fixture wan_rc=2') + $workScript)
        Assert-Pass 'a failed worker does not prevent waiting for later workers' (
            $output.Code -ne 0 -and ($output.Text -replace '\r\n',$nl) -ceq
                (@('Diagnostic probe failed: dns_tcp','Diagnostic probe failed: wan_icmp') -join $nl)
        )

        $counterStub = @'
set -eu
PATH=/usr/bin:$PATH
nft() {
    [ "$*" = 'list chain inet cnat prerouting' ]
    printf '    counter packets 8 bytes 336 drop\n'
    if [ "$duplicate" = 1 ]; then printf '    counter packets 9 bytes 378 drop\n'; fi
}
'@
        $output = Invoke-FixtureShell ('duplicate=0' + $nl + $counterStub + $nl + $icmpCounter)
        Assert-Pass 'counter shell emits the one observed drop counter' ($output.Code -eq 0 -and $output.Text -ceq 'ICMP_DROP=8')
        $output = Invoke-FixtureShell ('duplicate=1' + $nl + $counterStub + $nl + $icmpCounter)
        Assert-Pass 'counter shell rejects ambiguous observations' ($output.Code -ne 0 -and -not $output.Text)
        $output = Invoke-FixtureShell ($fixturePrefix + $resolverScript)
        Assert-Pass 'parallel gateway resolutions preserve the ordered address fields' (
            $output.Code -eq 0 -and ($output.Text -replace '\r\n',$nl) -ceq (@('IFCONFIG=8.8.8.8','IPIFY=8.8.8.8','IPPURE=8.8.8.8') -join $nl)
        )
        $output = Invoke-FixtureShell ($fixturePrefix.Replace('empty_dns=none','empty_dns=api.ipify.org') + $resolverScript)
        Assert-Pass 'one empty gateway answer makes the parallel resolver fail without publishing fields' (
            $output.Code -ne 0 -and $output.Text -ceq 'Diagnostic probe failed: ipify'
        )
    }

    $browserTool = Join-Path $PSScriptRoot 'check_workstation_browser.ps1'
    $browserAst = [Management.Automation.Language.Parser]::ParseFile($browserTool,[ref]$null,[ref]$errors)
    if ($errors.Count) { throw $errors[0].Message }
    $verdictFunction = $browserAst.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-CnatBrowserVerdict'
    }, $false)
    . ([scriptblock]::Create($verdictFunction.Extent.Text))
    $browserFixture = @'
{
    "schema":1, "timeZone":"America/New_York", "language":"en-US", "languages":["en-US","en"],
    "platform":"Linux x86_64", "userAgent":"Mozilla/5.0 (X11; Linux x86_64) Chrome/123.0.0.0",
    "clientHints":{"platform":"Linux","mobile":false,"brands":[{"brand":"Google Chrome","version":"123"}]},
    "webgl":{"renderer":"ANGLE (VMware, SVGA3D)","vendor":"VMware","readback":true},"canvas2d":true,"ice":null
}
'@
    $browserJson = Join-Path $privateDir 'browser.json'
    [IO.File]::WriteAllText($browserJson,$browserFixture)
    $browserResult = & $browserTool -ObservationPath $browserJson
    Assert-Pass 'real browser evaluator entry point accepts a matching VMware observation offline' (
        $browserResult.Status -ceq 'PASS' -and $browserResult.Renderer -ceq 'VMware'
    )
    foreach ($renderer in 'SwiftShader','llvmpipe') {
        $observation = $browserFixture.Replace('ANGLE (VMware, SVGA3D)',$renderer) | ConvertFrom-Json
        $browserResult = Get-CnatBrowserVerdict $observation
        Assert-Pass "$renderer is identified as software fallback" (
            $browserResult.Status -ceq 'FAIL' -and $browserResult.Renderer -ceq 'Software' -and 'SoftwareRenderer' -in $browserResult.Failures
        )
    }
    $observation = $browserFixture | ConvertFrom-Json
    $observation.clientHints.brands[0].version = '124'
    $observation.clientHints.platform = 'Windows'
    Assert-Pass 'browser evaluator rejects inconsistent UA and Client Hints' (
        'ClientHintsMismatch' -in (Get-CnatBrowserVerdict $observation).Failures
    )
    $observation = $browserFixture | ConvertFrom-Json
    $observation.timeZone = 'Asia/Shanghai'
    $observation.language = 'zh-CN'
    $observation.platform = 'Win32'
    $browserResult = Get-CnatBrowserVerdict $observation
    Assert-Pass 'browser evaluator rejects timezone, language and desktop platform mismatches' (
        $browserResult.Status -ceq 'FAIL' -and $browserResult.Failures.Count -eq 3
    )
    $observation = $browserFixture | ConvertFrom-Json
    $observation.clientHints = $null
    $observation.webgl.renderer = ''
    $browserResult = Get-CnatBrowserVerdict $observation
    Assert-Pass 'hidden renderer and absent Client Hints produce a warning instead of an attestation' (
        $browserResult.Status -ceq 'WARN' -and $browserResult.Warnings.Count -eq 2
    )
    $observation.webgl.readback = $false
    $observation.canvas2d = $false
    $browserResult = Get-CnatBrowserVerdict $observation
    Assert-Pass 'failed WebGL shader and Canvas readbacks both count as failures' (
        'WebGlReadback' -in $browserResult.Failures -and 'CanvasReadback' -in $browserResult.Failures
    )
    $observation = $browserFixture | ConvertFrom-Json
    $observation.ice = [pscustomobject]@{ status='complete'; host=1; srflx=1; prflx=0; relay=0; other=0 }
    Assert-Pass 'unexpected candidate types in the local ICE test produce a warning' (
        'UnexpectedLocalIceType' -in (Get-CnatBrowserVerdict $observation).Warnings
    )
    $auditHtml = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'cnat_browser_audit.html'))
    $auditJs = [regex]::Match($auditHtml,'(?s)<script>(.*?)</script>').Groups[1].Value
    $digest = [Security.Cryptography.SHA256]::Create()
    try { $pageHash = [Convert]::ToBase64String($digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($auditJs))) }
    finally { $digest.Dispose() }
    Assert-Pass 'browser page pins its script and defines no external resources or ICE servers' (
        $auditHtml.Contains("default-src 'none'; script-src 'sha256-$pageHash'") -and
        $auditJs.Contains('iceServers: []') -and $auditHtml -notmatch 'https?://|stun:|turn:'
    )

    if ($OfflineShell) {
        $inventoryAssignment = $browserAst.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$browserInventory'
        },$false)
        . ([scriptblock]::Create($inventoryAssignment.Extent.Text))
        $syntax = Invoke-FixtureShell $browserInventory -SyntaxOnly
        Assert-Pass 'Chrome inventory shell passes offline sh -n' ($syntax.Code -eq 0)
    }

    $scoreNode = $launcher.FindAll({
        param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Confirm-Gate'
    },$true) | Where-Object { $_.CommandElements[1].Value -eq 'IPPure 声誉' } | Select-Object -First 1
    if (-not $scoreNode) { throw 'Score predicate missing.' }
    $reputation = [pscustomobject]@{ip='93.184.216.35';countryCode='US'}
    $ExpectedExitIp='93.184.216.35'
    $MaxFraudScore=25
    $score=-1
    Assert-Rejected 'negative reputation score' { & ([scriptblock]::Create($scoreNode.Extent.Text)) }
    $score=$false
    Assert-Rejected 'boolean reputation score' { & ([scriptblock]::Create($scoreNode.Extent.Text)) }
    $guiBranch = $launcher.FindAll({
        param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
            $n.Clauses[0].Item1.Extent.Text -eq '-not $HeadlessWork'
    },$true) | Select-Object -First 1
    if (-not $guiBranch) { throw 'GUI verification branch missing.' }
    $HeadlessWork=$false
    function Start-Process { throw 'fixture: VMware executable could not be opened' }
    Assert-Rejected 'GUI failure blocks release' { & ([scriptblock]::Create($guiBranch.Extent.Text)) }
    function Start-Process {}
    function Get-Process {}
    Assert-Rejected 'a GUI request with no target console cannot pass' { Open-WorkstationConsole 0 }
    function Get-Process {
        [pscustomobject]@{SessionId=[Diagnostics.Process]::GetCurrentProcess().SessionId; MainWindowHandle=1;
            MainWindowTitle='C-NAT-Workstation - VMware Workstation'}
    }
    Assert-Pass 'a confirmed console supplies the visible VM title' ((Open-WorkstationConsole 0) -ceq 'C-NAT-Workstation - VMware Workstation')
    Remove-Item Function:\Start-Process,Function:\Get-Process

    function Set-ClosedGuard { throw 'fixture: VMCI unavailable' }
    function Get-CnatRunning { throw 'fixture: VMware state unavailable' }
    Assert-Pass 'failed quarantine and unavailable VMware state are reported unconfirmed' (-not (Confirm-ShutdownOrGuard))

    $cleanupTool = Join-Path $PSScriptRoot 'cleanup_cnat_abnormal.ps1'
    $cleanupErrors = $null
    $cleanupAst = [Management.Automation.Language.Parser]::ParseFile($cleanupTool, [ref]$null, [ref]$cleanupErrors)
    Assert-Pass 'abnormal cleanup script parses cleanly' ($cleanupErrors.Count -eq 0)
    foreach ($fn in $cleanupAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $script:cleanupState = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [void]$script:cleanupState.Add($CnatVmx.gw)
    [void]$script:cleanupState.Add($CnatVmx.work)
    $script:cleanupCalls = [Collections.Generic.List[string]]::new()
    function Get-CnatRunning { @($script:cleanupState) }
    function Get-CnatToolsState([string]$VmxPath) { 'installed' }
    function Invoke-CnatControl([string[]]$Arguments, [int]$TimeoutSeconds = 180) {
        $cmd = $Arguments -join ' '
        $script:cleanupCalls.Add($cmd)
        if ($cmd -eq 'stop work -Hard') { [void]$script:cleanupState.Remove($CnatVmx.work); return [pscustomobject]@{Code=0;Text='WORK_STOP_MODE=hard'} }
        if ($cmd -eq 'stop gw -AllowHardFallback') { return [pscustomobject]@{Code=1;Text='soft failed'} }
        if ($cmd -eq 'stop gw -Hard') { [void]$script:cleanupState.Remove($CnatVmx.gw); return [pscustomobject]@{Code=0;Text='GW_STOP_MODE=hard'} }
        throw "Unexpected cleanup control command: $cmd"
    }
    Stop-CnatAbnormalStack -NoPauseMode
    Assert-Pass 'abnormal cleanup hard-stops unresponsive workstation before gateway and falls back to hard gateway stop' (
        $script:cleanupState.Count -eq 0 -and
        ($script:cleanupCalls -join ' | ') -ceq 'stop work -Hard | stop gw -AllowHardFallback | stop gw -Hard'
    )
    [void]$script:cleanupState.Add($CnatVmx.gw)
    [void]$script:cleanupState.Add($CnatVmx.work)
    $script:cleanupCalls.Clear()
    function Invoke-CnatControl([string[]]$Arguments, [int]$TimeoutSeconds = 180) {
        $script:cleanupCalls.Add(($Arguments -join ' '))
        [pscustomobject]@{Code=0;Text='work still listed'}
    }
    Assert-Rejected 'abnormal cleanup refuses to stop gateway if workstation remains running' {
        Stop-CnatAbnormalStack -NoPauseMode
    } '中止关闭网关'
    Assert-Pass 'gateway stop was never invoked while workstation stayed running' (
        @($script:cleanupCalls | Where-Object { $_ -like 'stop gw*' }).Count -eq 0
    )

    $lockFixtureDir = Join-Path $privateDir 'vmware-lock-fixture'
    [void][IO.Directory]::CreateDirectory($lockFixtureDir)
    $fixtureVmx = Join-Path $lockFixtureDir 'C-NAT-Workstation.vmx'
    [IO.File]::WriteAllText($fixtureVmx, '.encoding = "UTF-8"')
    $fixtureVmxLock = "$fixtureVmx.lck"
    $fixtureDiskLock = Join-Path $lockFixtureDir 'C-NAT-Workstation-000006.vmdk.lck'
    $script:mockAliveLocks = @{}
    function Test-CnatLockHolderAlive([int]$ProcessId, [long]$StartFileTime, [string]$ExeName) {
        $script:mockAliveLocks.ContainsKey("$ProcessId|$StartFileTime|$ExeName")
    }

    [void][IO.Directory]::CreateDirectory($fixtureVmxLock)
    [IO.File]::WriteAllText((Join-Path $fixtureVmxLock 'M22438.lck'), 'uuid=38-18 7452-134400889296307433(vmware.exe) 1 X 134400889296307433 lc=1')
    $script:mockAliveLocks = @{ '7452|134400889296307433|vmware.exe' = $true }
    $uiLockRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -AllowCleanStale -WaitSeconds 0
    Assert-Pass 'live vmware.exe UI tab lock does not block cold boot and is not deleted' (
        $uiLockRes.Blockers.Count -eq 0 -and $uiLockRes.Infos.Count -eq 1 -and $uiLockRes.Cleaned.Count -eq 0 -and
        (Test-Path -LiteralPath $fixtureVmxLock)
    )

    [IO.File]::WriteAllText((Join-Path $fixtureVmxLock 'M22438.lck'), 'uuid=38-18 50784-134400999999999999(vmware-vmx.exe) 1 X 134400999999999999 lc=2')
    $script:mockAliveLocks = @{ '50784|134400999999999999|vmware-vmx.exe' = $true }
    $vmxLockRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -AllowCleanStale -WaitSeconds 0
    Assert-Pass 'live vmware-vmx.exe lock still blocks cold boot and is never deleted' (
        $vmxLockRes.Blockers.Count -eq 1 -and $vmxLockRes.Blockers[0] -match 'vmware-vmx\.exe, PID=50784' -and
        (Test-Path -LiteralPath $fixtureVmxLock)
    )

    $script:mockAliveLocks = @{}
    $staleHoldRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -WaitSeconds 0
    Assert-Pass 'stale lock is reported without deleting unless AllowCleanStale is granted' (
        $staleHoldRes.Blockers.Count -eq 1 -and $staleHoldRes.Cleaned.Count -eq 0 -and (Test-Path -LiteralPath $fixtureVmxLock)
    )
    $staleCleanRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -AllowCleanStale -WaitSeconds 0
    Assert-Pass 'confirmed stale lock directory is removed when AllowCleanStale is granted' (
        $staleCleanRes.Blockers.Count -eq 0 -and $staleCleanRes.Cleaned.Count -eq 1 -and -not (Test-Path -LiteralPath $fixtureVmxLock)
    )

    [void][IO.Directory]::CreateDirectory($fixtureDiskLock)
    [IO.File]::WriteAllText((Join-Path $fixtureDiskLock 'M11111.lck'), 'uuid=38-18 7452-134400889296307433(vmware.exe) 1 X 134400889296307433 lc=3')
    $script:mockAliveLocks = @{ '7452|134400889296307433|vmware.exe' = $true }
    $diskLockRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -AllowCleanStale -WaitSeconds 0
    Assert-Pass 'live disk vmdk.lck lock always blocks even if held by vmware.exe' (
        $diskLockRes.Blockers.Count -eq 1 -and (Test-Path -LiteralPath $fixtureDiskLock)
    )
    Remove-Item -LiteralPath $fixtureDiskLock -Recurse -Force

    [void][IO.Directory]::CreateDirectory($fixtureVmxLock)
    [IO.File]::WriteAllText((Join-Path $fixtureVmxLock 'unexpected.txt'), 'not a lock')
    $unknownLockRes = Resolve-CnatVmwareLocks -VmxPaths @($fixtureVmx) -AllowCleanStale -WaitSeconds 0
    Assert-Pass 'unrecognized file inside lock directory fails closed without deletion' (
        $unknownLockRes.Blockers.Count -eq 1 -and $unknownLockRes.Cleaned.Count -eq 0 -and (Test-Path -LiteralPath $fixtureVmxLock)
    )
    Remove-Item -LiteralPath $fixtureVmxLock -Recurse -Force

    $habitHookDir = Join-Path $privateDir 'habit-hook-fixture'
    [void][IO.Directory]::CreateDirectory($habitHookDir)
    $throwingTracker = Join-Path $habitHookDir 'cnat_usage_habits.ps1'
    [IO.File]::WriteAllText($throwingTracker,'$script:habitAttempted = $true; throw "Fixture tracker failure."')
    $launchBody = $launcher.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] } | Select-Object -First 1
    $launchStatements = @($launchBody.Body.Statements)
    $vmxGate = $launchBody.Body.Find({ param($node)
        $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text.StartsWith("Confirm-Gate '宿主机和 VMX 基线'")
    }, $false)
    $credentialLoop = $launchBody.Body.Find({ param($node)
        $node -is [Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -ceq 'item'
    }, $false)
    $briefingIndex = 2
    $briefingAst = $launchStatements[$briefingIndex]
    $briefingCommand = $briefingAst.Find({ param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-CnatUsageBriefing'
    }, $false)
    $passwordPrompt = $credentialLoop.Find({ param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Read-Host'
    }, $false)
    Assert-Pass 'launcher AST places early alert and visual briefing at the very start before VMX baseline and password prompts' (
        $vmxGate -and $briefingCommand -and $passwordPrompt -and
        $briefingCommand.Extent.Text.Contains('-EnableEarlyAlert') -and
        $briefingIndex -lt [Array]::IndexOf($launchStatements,$vmxGate) -and
        [Array]::IndexOf($launchStatements,$vmxGate) -lt [Array]::IndexOf($launchStatements,$credentialLoop) -and
        $briefingCommand.Extent.EndOffset -lt $vmxGate.Extent.StartOffset -and
        $vmxGate.Extent.EndOffset -lt $passwordPrompt.Extent.StartOffset
    )
    $prePasswordIndices = @($briefingIndex, [Array]::IndexOf($launchStatements,$vmxGate), [Array]::IndexOf($launchStatements,$credentialLoop), ([Array]::IndexOf($launchStatements,$credentialLoop)+1), ([Array]::IndexOf($launchStatements,$credentialLoop)+2))
    $prePasswordCode = [scriptblock]::Create((
        ($prePasswordIndices | ForEach-Object { $launchStatements[$_].Extent.Text }) -join $nl
    ).Replace('. (Join-Path $PSScriptRoot ''cnat_usage_habits.ps1'')','. $briefingLoader'))
    $briefingLoader = Join-Path $PSScriptRoot 'cnat_usage_habits.ps1'
    $missingBriefingHistory = Join-Path $privateDir 'missing-briefing.jsonl'
    $passwordEnv = @{ CNAT_GW_PASS=$env:CNAT_GW_PASS; CNAT_WORK_PASS=$env:CNAT_WORK_PASS }
    try {
        & {
            $WarningPreference = 'Stop'
            $running = @()
            $hgfsDisabled = 'FALSE'
            $exitCode = 41
            $preLaunchAlerted = $false
            function Confirm-Gate { Write-Host 'fixture VMX gate' }
            function Read-Host {
                param([string]$Prompt,[switch]$AsSecureString)
                Write-Host "fixture prompt $Prompt"
                ConvertTo-SecureString 'fixture password' -AsPlainText -Force
            }
            function Invoke-CnatControl {
                param([string[]]$Words)
                Write-Host "fixture launch $($Words -join ' ')"
                [pscustomobject]@{Code=0}
            }

            $env:CNAT_GW_PASS = $env:CNAT_WORK_PASS = $null
            $NoPause = $false
            $HabitOptions = @{HistoryPath=$missingBriefingHistory}
            $prePasswordChunks = . $prePasswordCode 3>&1 6>&1
            $sbPre = [Text.StringBuilder]::new()
            foreach ($chunk in $prePasswordChunks) {
                if ($chunk -is [Management.Automation.InformationRecord] -and $chunk.MessageData -is [Management.Automation.HostInformationMessage]) {
                    [void]$sbPre.Append($chunk.MessageData.Message)
                    if (-not $chunk.MessageData.NoNewLine) { [void]$sbPre.Append("`n") }
                } else {
                    [void]$sbPre.AppendLine([string]$chunk)
                }
            }
            $prePassword = $sbPre.ToString()
            Assert-Pass 'launcher shows the node-only visual briefing before VMX gate and credentials using the default timezone and creates no history' (
                $prePassword -match '(?s)节点作息竖向柱状图.*四窗口节点分布对比.*全部.*近 90 天.*近 30 天.*近 7 天.*夜间进度.*当前节点时间.*America/New_York.*fixture VMX gate.*fixture prompt.*fixture launch start gw' -and
                $prePassword -notmatch '北京时间' -and
                @($prePassword.Trim() -split '\r?\n').Count -le 28 -and
                -not [IO.File]::Exists($missingBriefingHistory)
            )

            $env:CNAT_GW_PASS = $env:CNAT_WORK_PASS = $null
            $HabitOptions.NodeTimeZone = 'Antarctica/Fixture_Unknown'
            $failedBriefing = . $prePasswordCode 3>&1 6>&1 | Out-String
            Assert-Pass 'pre-password briefing errors warn and preserve both credential prompts and gateway launch' (
                $failedBriefing -match '(?s)briefing could not be displayed.*fixture prompt.*CNAT_GW_PASS.*fixture prompt.*CNAT_WORK_PASS.*fixture launch start gw' -and
                $exitCode -eq 41 -and -not [IO.File]::Exists($missingBriefingHistory)
            )

            $NoPause = $true
            $briefingLoader = $throwingTracker
            $script:habitAttempted = $false
            $headlessBriefing = . $prePasswordCode 3>&1 6>&1 | Out-String
            Assert-Pass 'NoPause skips the briefing and password prompts with credentials available' (
                -not $script:habitAttempted -and $headlessBriefing -match 'fixture launch start gw' -and
                $headlessBriefing -notmatch 'fixture prompt|briefing'
            )
        }
    } finally {
        foreach ($key in $passwordEnv.Keys) { [Environment]::SetEnvironmentVariable($key,$passwordEnv[$key],'Process') }
    }
    $releaseTail = [Collections.Generic.List[string]]::new()
    $foundRelease = $false
    foreach ($statement in $launchBody.Body.Statements) {
        if ($statement.Extent.Text.StartsWith('if ((Read-Guest gw $release.Replace(')) { $foundRelease = $true }
        if ($foundRelease) { $releaseTail.Add($statement.Extent.Text) }
    }
    if (-not $foundRelease) { throw 'Release fixture could not locate the real confirmation branch.' }
    & {
        $WarningPreference = 'Stop'
        $realLoader = '. (Join-Path $PSScriptRoot ''cnat_usage_habits.ps1'')'
        $releaseCode = [scriptblock]::Create(($releaseTail -join $nl).Replace($realLoader,'. $throwingTracker'))
        $release = 'POLICY_EXPECTED GUARD_EXPECTED PENDING_EXPECTED'
        $policy = 'policy'
        $signature = @{CHAIN='chain'; PENDING='pending'}
        $work = [pscustomobject]@{timezone='America/New_York'}
        $passed = @('fixture gate')
        $HabitOptions = @{}
        $NoPause = $true
        $released = $false
        $exitCode = 1
        $script:habitAttempted = $false
        $reply = 'unexpected'
        function Read-Guest { $reply }
        try { . $releaseCode } catch { $releaseRejected = $_.Exception.Message -match 'did not confirm' }
        Assert-Pass 'release failure never reaches habit tracking' ($releaseRejected -and -not $released -and -not $script:habitAttempted -and $exitCode -eq 1)
        $reply = 'RELEASED=1'
        . $releaseCode
        Assert-Pass 'habit load failure cannot clear confirmed release or change startup success' (
            $script:habitAttempted -and $released -and $exitCode -eq 0
        )
        $recordPath = Join-Path $privateDir 'verified-start.jsonl'
        $HabitOptions = @{ HistoryPath=$recordPath; NodeTimeZone='Asia/Tokyo'; HolidayLookaheadDays=0; Days=30 }
        $recordCode = [scriptblock]::Create(($releaseTail -join $nl).Replace($realLoader,'. $briefingLoader'))
        . $recordCode
        $verifiedRecord = (Read-CnatUsageHistory $recordPath).Records
        Assert-Pass 'successful startup records the verified guest timezone with briefing options supplied' (
            $exitCode -eq 0 -and $verifiedRecord.Count -eq 1 -and $verifiedRecord[0].nodeTimeZone -ceq $work.timezone -and
            $HabitOptions.NodeTimeZone -ceq 'Asia/Tokyo' -and $HabitOptions.ContainsKey('HolidayLookaheadDays')
        )
    }

    $fixtureCommon = @'
$WarningPreference = 'Stop'
$CnatRoot = Split-Path $PSScriptRoot -Parent
$CnatVmx = @{ work='fixture-work.vmx'; gw='fixture-gw.vmx' }
$CnatVmrun = 'disabled-offline-helper'
$env:ProgramData = $PSScriptRoot
$script:fixtureRunning = if ($env:CNAT_HABIT_FIXTURE_MODE -eq 'off') { @() } else { @($CnatVmx.work,$CnatVmx.gw) }
function Get-CnatRunning { $script:fixtureRunning }
function Invoke-CnatNative {
    if ($args[1] -contains 'checkToolsState') { return [pscustomobject]@{ Code=0; Text='running' } }
    throw 'Unexpected native invocation in offline fixture.'
}
function Invoke-CnatControl([string[]]$Arguments) {
    switch ($Arguments[1]) {
        'all' {
            if ($env:CNAT_HABIT_FIXTURE_MODE -eq 'off') { return [pscustomobject]@{ Code=0; Text='WORK_STOP_MODE=not_running' } }
            if ($env:CNAT_HABIT_FIXTURE_MODE -eq 'gateway-fails') {
                $script:fixtureRunning = @($CnatVmx.gw)
                return [pscustomobject]@{ Code=1; Text='WORK_STOP_MODE=soft' }
            }
            $script:fixtureRunning = @()
            return [pscustomobject]@{ Code=0; Text='WORK_STOP_MODE=soft' }
        }
        'work' { $script:fixtureRunning = @($CnatVmx.gw); return [pscustomobject]@{ Code=0; Text='WORK_STOP_MODE=soft' } }
        'gw' {
            if ($CnatVmx.work -in $script:fixtureRunning) { throw 'Fixture gateway stopped before work.' }
            $script:fixtureRunning = @()
            return [pscustomobject]@{ Code=0; Text='GW_STOP_MODE=soft' }
        }
        default { throw 'Unexpected control invocation in offline fixture.' }
    }
}
'@
    $fixtureBoundary = @'
function Test-VmxBoundary { 'FALSE' }
function Resolve-CnatExpectedEntryPolicy { [pscustomobject]@{ Ip='8.8.8.8'; Port=443 } }
function Test-HostBoundary {}
'@
    [IO.File]::WriteAllText((Join-Path $habitHookDir 'cnat_launch_common.ps1'),$fixtureCommon)
    [IO.File]::WriteAllText((Join-Path $habitHookDir 'cnat_boundary_checks.ps1'),$fixtureBoundary)
    foreach ($name in 'stop_cnat.ps1','cleanup_cnat_abnormal.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $habitHookDir
        $invocation = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $habitHookDir $name),'-NoPause')
        if ($name -eq 'cleanup_cnat_abnormal.ps1') { $invocation += '-Force' }
        $good = Invoke-CnatNative $CnatWindowsPs $invocation 20 @{ CNAT_HABIT_FIXTURE_MODE='running' }
        Assert-Pass "$name remains successful despite usage hook failure" (
            $good.Code -eq 0 -and $good.Text -match 'usage end could not be recorded'
        )
        $alreadyOff = Invoke-CnatNative $CnatWindowsPs $invocation 20 @{ CNAT_HABIT_FIXTURE_MODE='off' }
        Assert-Pass "$name does not fabricate a stop time for a workstation that was already off" (
            $alreadyOff.Code -eq 0 -and $alreadyOff.Text -notmatch 'usage end could not be recorded'
        )
    }
    $gatewayFailed = Invoke-CnatNative $CnatWindowsPs (
        @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $habitHookDir 'stop_cnat.ps1'),'-NoPause')
    ) 20 @{ CNAT_HABIT_FIXTURE_MODE='gateway-fails' }
    Assert-Pass 'a confirmed workstation stop still reaches usage bookkeeping while preserving gateway failure exit code' (
        $gatewayFailed.Code -eq 1 -and $gatewayFailed.Text -match 'usage end could not be recorded'
    )


    # Outbound review fixtures. All model transport uses an injected runner.
    $reviewVault = Join-Path $privateDir '.cnat-redact-vault.json'
    $redactRules = Join-Path $privateDir '.cnat-redact-rules.json'
    $reviewConfig = Join-Path $privateDir '.cnat-review-config.json'
    $previousReviewModel = $env:CNAT_REVIEW_MODEL
    try {
        $env:CNAT_REVIEW_MODEL = $null
        Assert-Pass 'review model defaults to Hydrogen Medium' ((Get-CnatReviewModel -ConfigPath $reviewConfig) -ceq 'gemini-4-hydrogen-medium')
        [IO.File]::WriteAllText($reviewConfig,'{"model":"next/model:4.1_test"}')
        Assert-Pass 'review model accepts local configuration' ((Get-CnatReviewModel -ConfigPath $reviewConfig) -ceq 'next/model:4.1_test')
        $env:CNAT_REVIEW_MODEL = 'env/model'
        Assert-Pass 'review model environment overrides local configuration' ((Get-CnatReviewModel -ConfigPath $reviewConfig) -ceq 'env/model')
        Assert-Pass 'explicit review model overrides the environment' ((Get-CnatReviewModel 'explicit-model:2.0/x' $reviewConfig) -ceq 'explicit-model:2.0/x')
        Assert-Rejected 'review model rejects spaces' { Get-CnatReviewModel 'bad id' } 'model ID'
        Assert-Rejected 'review model rejects a trailing newline' { Get-CnatReviewModel ("valid" + $nl) } 'model ID'
        Assert-Rejected 'review model rejects overlong IDs' { Get-CnatReviewModel ('a' * 129) } 'model ID'
    } finally { $env:CNAT_REVIEW_MODEL = $previousReviewModel }

    $fakeSecrets = @('-----BEGIN RSA PRIVATE KEY-----', ('sk-ant-' + ('A' * 24)), ('sk-proj-' + ('B' * 24)),
        ('ghp_' + ('C' * 24)), ('github_pat_' + ('D' * 24)), ('AKIA' + ('E' * 16)),
        ('xoxb-' + ('F' * 15)), ('AIza' + ('G' * 35)), 'password: "fixture-password"')
    $hardFindings = @(Find-CnatHardSecrets ($fakeSecrets -join ([char]13 + $nl)))
    Assert-Pass 'hard scanner reports every requested token family and line number' (
        ($hardFindings.Rule -join ',') -ceq 'private-key,anthropic-key,openai-key,github-token,github-token,aws-access-key,slack-token,google-api-key,proxy-password' -and
        ($hardFindings.Line -join ',') -ceq '1,2,3,4,5,6,7,8,9'
    )
    Assert-Pass 'hard scanner findings contain only rule IDs and lines' (
        @($hardFindings | Where-Object { ($_.PSObject.Properties.Name -join ',') -cne 'Rule,Line' }).Count -eq 0
    )
    Assert-Pass 'hard scanner ignores redacted passwords and placeholders' (
        @(Find-CnatHardSecrets ('password: [redacted]' + $nl + 'password: *******' + $nl + 'password: <placeholder>')).Count -eq 0
    )
    $literalResult = Apply-CnatLiteralReplacements 'A B 北京大学 北京 北京大学' @(
        @{original='A'; replacement='B'}, @{original='B'; replacement='C'},
        @{original='北京'; replacement='Austin'}, @{original='北京大学'; replacement='Northridge University'},
        @{original=''; replacement='ignored'}, @{original='C'; replacement='C'}, @{original='absent'; replacement='ignored'}
    )
    Assert-Pass 'literal rewriting uses longest-first and does not reprocess generated text' (
        $literalResult.Text -ceq 'B C Northridge University Austin Northridge University' -and $literalResult.AppliedCount -eq 5
    )
    $mixedLines = "abc" + [char]13 + $nl + '中文' + $nl + 'last'
    $chunks = @(Split-CnatTextChunks $mixedLines 6)
    Assert-Pass 'chunking retains complete lines and exact mixed line endings' (
        $chunks.Count -eq 3 -and $chunks[0] -ceq ("abc" + [char]13 + $nl) -and
        $chunks[1] -ceq ('中文' + $nl) -and ($chunks -join '') -ceq $mixedLines
    )
    $longLine = ('x' * 9999) + [char]::ConvertFromUtf32(0x1f642) + ('y' * 10002)
    $chunks = @(Split-CnatTextChunks $longLine)
    Assert-Pass 'hard chunk split bounds length and preserves surrogate pairs' (
        ($chunks -join '') -ceq $longLine -and $chunks[0].Length -eq 9999 -and
        @($chunks | Where-Object { $_.Length -gt 10000 }).Count -eq 0
    )

    $reviewCalls = [Collections.Generic.List[object]]::new()
    function New-FixtureAgyResult([string]$Decision = 'allow', [object[]]$Entities = @(), [object[]]$Replacements = @()) {
        @{decision=$Decision; entity_mappings=$Entities; replacements=$Replacements; summary='fixture'}
    }
    function New-FixtureAgyEnvelope([object]$Review, [string]$Status = 'SUCCESS', [switch]$Fallback) {
        $envelope = @{status=$Status}
        if ($Fallback) { $envelope.response = ConvertTo-Json -InputObject $Review -Depth 8 -Compress }
        else { $envelope.structured_output = $Review }
        [pscustomobject]@{ Code=0; StdOut=(ConvertTo-Json -InputObject $envelope -Depth 8 -Compress) }
    }
    $fixtureAgy = {
        param($Arguments,$Timeout,$WorkDirectory)
        $reviewCalls.Add([pscustomobject]@{
            Args=$Arguments; Timeout=$Timeout; Empty=@([IO.Directory]::GetFileSystemEntries($WorkDirectory)).Count -eq 0
            Schema=[IO.File]::ReadAllText($Arguments[5]); WorkDirectory=$WorkDirectory
        })
        if ($Arguments[-1].Contains('王小林')) {
            $entities = @(
                @{original='王小林'; replacement='Alex Chen'; category='name'},
                @{original='示例大学'; replacement='Northridge University'; category='school'},
                @{original='南河市'; replacement='Austin'; category='city'}
            )
            $edits = @(@{original='# 王小林在示例大学（南河市）学习'; replacement='# Alex Chen studies at Northridge University in Austin.'; category='translation'})
            New-FixtureAgyEnvelope (New-FixtureAgyResult 'rewrite' $entities $edits)
        } else { New-FixtureAgyEnvelope (New-FixtureAgyResult) }
    }
    $reviewParams = @{ Model='fixture/hydrogen-4:medium'; VaultPath=$reviewVault; RulesPath=$redactRules; AgyRunner=$fixtureAgy }
    $hardReview = Invoke-CnatAgyReviewText $fakeSecrets[1] @reviewParams
    Assert-Pass 'hard secret blocks before the runner can observe it' (
        -not $hardReview.Allowed -and $hardReview.Reason -match 'Hard secret' -and $reviewCalls.Count -eq 0 -and
        -not $hardReview.Reason.Contains($fakeSecrets[1])
    )
    $overrideReview = Invoke-CnatAgyReviewText $fakeSecrets[1] @reviewParams -AllowSecrets
    Assert-Pass 'allow-secrets never sends an unmatched credential' (-not $overrideReview.Allowed -and $reviewCalls.Count -eq 0)
    [IO.File]::WriteAllText($redactRules,(ConvertTo-Json -Depth 4 -InputObject @{replacements=@{($fakeSecrets[1])='[redacted]'}}))
    $overrideReview = Invoke-CnatAgyReviewText $fakeSecrets[1] @reviewParams -AllowSecrets
    Assert-Pass 'allow-secrets permits local pre-redaction without persisting the credential' (
        $overrideReview.Allowed -and $overrideReview.OutputText -ceq '[redacted]' -and
        -not $reviewCalls[0].Args[-1].Contains($fakeSecrets[1]) -and -not ([IO.File]::Exists($reviewVault))
    )
    [IO.File]::Delete($redactRules)
    $reviewCalls.Clear()
    $chineseScript = '# 王小林在示例大学（南河市）学习' + [char]13 + $nl + 'Write-Output 42'
    $englishScript = '# Alex Chen studies at Northridge University in Austin.' + [char]13 + $nl + 'Write-Output 42'
    $review = Invoke-CnatAgyReviewText $chineseScript -FileName 'fixture.ps1' -TimeoutSeconds 19 @reviewParams
    Assert-Pass 'structured agy output translates Chinese prose and preserves PowerShell code and CRLF' (
        $review.Allowed -and $review.Decision -ceq 'rewrite' -and $review.OutputText -ceq $englishScript
    )
    $vault = Read-CnatRedactVault $reviewVault
    Assert-Pass 'review persists atomic name, school and city mappings' ($vault.Count -eq 3 -and $vault['王小林'].replacement -ceq 'Alex Chen' -and $vault['南河市'].category -ceq 'city')
    $firstCall = $reviewCalls[0]
    $firstNonce = [regex]::Match($firstCall.Args[-1], '(?m)^UNTRUSTED_([0-9a-f]{16})_BEGIN\r?$').Groups[1].Value
    Assert-Pass 'review uses exact agy argv, an empty working directory, and a nonce-delimited prompt' (
        ($firstCall.Args[0..4] -join '|') -ceq '--model|fixture/hydrogen-4:medium|--output-format|json|--json-schema' -and
        ($firstCall.Args[6..9] -join '|') -ceq '--disable-slash-commands|--print-timeout|19s|--print' -and
        $firstCall.Timeout -eq 19 -and $firstCall.Empty -and $firstNonce -and
        $firstCall.Args[-1].Contains("UNTRUSTED_" + $firstNonce + "_END") -and
        $firstCall.Args[-1].Contains('Do NOT call any tools') -and $firstCall.Schema -notmatch 'additionalProperties' -and
        -not [IO.Directory]::Exists($firstCall.WorkDirectory) -and -not [IO.File]::Exists($firstCall.Args[5])
    )
    $reviewAgain = Invoke-CnatAgyReviewText '王小林，示例大学，南河市' @reviewParams
    Assert-Pass 'known originals are replaced locally and neutral mappings reach the next review' (
        $reviewAgain.Allowed -and $reviewAgain.OutputText -ceq 'Alex Chen，Northridge University，Austin' -and
        $reviewAgain.ReplacementCount -eq 3 -and -not $reviewCalls[1].Args[-1].Contains('王小林') -and
        $reviewCalls[1].Args[-1].Contains('"replacement":"Alex Chen"') -and -not $reviewCalls[1].Args[-1].Contains($firstNonce)
    )
    $restored = Restore-CnatRedactedText $reviewAgain.OutputText $reviewVault
    Assert-Pass 'restore reverses exact aliases through the local vault' ($restored.Text -ceq '王小林，示例大学，南河市' -and $restored.AppliedCount -eq 3)
    [IO.File]::WriteAllText($redactRules,'{"replacements":{"Local Name":"Alex Chen","local name":"Alex Chen"}}')
    $ruleReview = Invoke-CnatAgyReviewText 'Local Name / local name' @reviewParams
    $vault = Read-CnatRedactVault $reviewVault
    Assert-Pass 'local rules resolve collisions without losing case-distinct originals' (
        $ruleReview.Allowed -and $vault.Count -eq 5 -and $vault['Local Name'].replacement -cne $vault['local name'].replacement -and
        $vault['Local Name'].replacement -ne 'Alex Chen' -and -not $reviewCalls[-1].Args[-1].Contains('Local Name') -and
        (Restore-CnatRedactedText $ruleReview.OutputText $reviewVault).Text -ceq 'Local Name / local name'
    )
    $badReviews = @(
        @{ Name='nonzero exit'; Runner={ [pscustomobject]@{Code=7; StdOut='credential-bearing diagnostic'} } },
        @{ Name='timeout'; Runner={ [pscustomobject]@{Code=124; Text='timed out'} } },
        @{ Name='error status'; Runner={ New-FixtureAgyEnvelope (New-FixtureAgyResult) 'ERROR' } },
        @{ Name='explicit block'; Runner={ New-FixtureAgyEnvelope (New-FixtureAgyResult 'block') } },
        @{ Name='malformed JSON'; Runner={ [pscustomobject]@{Code=0; StdOut='{bad'} } },
        @{ Name='unquoted JSON keys'; Runner={
            [pscustomobject]@{Code=0; StdOut='{status:"SUCCESS",structured_output:{decision:"allow",entity_mappings:[],replacements:[],summary:""}}'}
        } },
        @{ Name='wrong result types'; Runner={ New-FixtureAgyEnvelope @{decision='rewrite';entity_mappings=@();replacements='bad';summary='fixture'} } },
        @{ Name='runner exception'; Runner={ throw 'credential-bearing diagnostic' } }
    )
    foreach ($case in $badReviews) {
        $blockedReview = Invoke-CnatAgyReviewText 'inert fixture' -Model 'fixture' -VaultPath $reviewVault -RulesPath $redactRules -AgyRunner $case.Runner
        Assert-Pass ('review fails closed for ' + $case.Name) (
            -not $blockedReview.Allowed -and $blockedReview.Decision -ceq 'block' -and $blockedReview.Reason -notmatch 'credential-bearing'
        )
    }
    $fallbackReview = Invoke-CnatAgyReviewText 'inert fixture' -Model 'fixture' -VaultPath $reviewVault -RulesPath $redactRules -AgyRunner {
        New-FixtureAgyEnvelope (New-FixtureAgyResult) -Fallback
    }
    Assert-Pass 'review accepts JSON response fallback when structured output is absent' ($fallbackReview.Allowed)
    $syntaxAgy = {
        New-FixtureAgyEnvelope (New-FixtureAgyResult 'rewrite' @() @(@{original='42'; replacement='"'; category='fixture'}))
    }
    foreach ($syntax in @(@{Name='fixture.json'; Text='{"key":42}'},@{Name='fixture.ps1'; Text='Write-Output 42'})) {
        $bad = Invoke-CnatAgyReviewText $syntax.Text -FileName $syntax.Name -Model 'fixture' -VaultPath $reviewVault -RulesPath $redactRules -AgyRunner $syntaxAgy
        Assert-Pass ('review blocks broken rewritten syntax in ' + $syntax.Name) (-not $bad.Allowed -and $bad.Reason -match 'broke file syntax')
    }
    $chunkCalls = [Collections.Generic.List[string]]::new()
    $chunkAgy = {
        param($Arguments)
        $chunkCalls.Add($Arguments[-1])
        if ($chunkCalls.Count -eq 1) {
            New-FixtureAgyEnvelope (New-FixtureAgyResult 'rewrite' @(@{original='山野同学'; replacement='Taylor Reed'; category='name'}))
        } else { New-FixtureAgyEnvelope (New-FixtureAgyResult) }
    }
    $chunkedReview = Invoke-CnatAgyReviewText (('山野同学' + ('-' * 9993) + $nl) + '山野同学') -Model 'fixture' -VaultPath $reviewVault -RulesPath $redactRules -AgyRunner $chunkAgy -NoVaultWrite
    Assert-Pass 'later chunks use new aliases locally and NoVaultWrite leaves the vault unchanged' (
        $chunkedReview.Allowed -and $chunkedReview.ReplacementCount -eq 2 -and $chunkCalls.Count -eq 2 -and
        -not $chunkCalls[1].Contains('山野同学') -and $chunkCalls[1].Contains('"replacement":"Taylor Reed"') -and
        -not (Read-CnatRedactVault $reviewVault).ContainsKey('山野同学')
    )
    $reviewDir = Join-Path $privateDir 'review-copies'
    [void][IO.Directory]::CreateDirectory($reviewDir)
    $reviewBefore = Join-Path $outbound 'review.ps1'
    [IO.File]::WriteAllText($reviewBefore,$chineseScript,[Text.UTF8Encoding]::new($true))
    $originalBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($reviewBefore))
    $originalHash = (Get-FileHash -LiteralPath $reviewBefore).Hash
    $reviewStageParams = $reviewParams.Clone()
    $reviewStageParams.VaultPath = Join-Path $privateDir '.cnat-stage-fixture-vault.json'
    $fileInspector = New-CnatAgyInspector -TempDir $reviewDir @reviewStageParams
    $reviewStage = New-CnatStagedFile outbound_review $reviewBefore -StageRoot $stageRoot -Inspector $fileInspector
    $ink = [IO.File]::ReadAllBytes($reviewStage.StagedFile)
    [IO.Directory]::Delete($reviewDir,$true)
    Assert-Pass 'rewritten stage is an independent copy with BOM and original bytes untouched' (
        $reviewStage.Mode -ceq 'copy' -and $reviewStage.GuestName -ceq 'review.ps1' -and
        [IO.File]::ReadAllText($reviewStage.StagedFile) -ceq $englishScript -and $ink[0] -eq 239 -and $ink[1] -eq 187 -and $ink[2] -eq 191 -and
        (Get-FileHash -LiteralPath $reviewBefore).Hash -ceq $originalHash -and
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($reviewBefore)) -ceq $originalBytes
    )
    $null = Remove-CnatStagedFile outbound_review $stageRoot
    [void][IO.Directory]::CreateDirectory($reviewDir)
    $binaryFixture = Join-Path $outbound 'image.bin'
    $binaryData = [byte[]](0,1,255,42)
    [IO.File]::WriteAllBytes($binaryFixture,$binaryData)
    $beforeReviewCalls = $reviewCalls.Count
    $toastsBefore = $reviewNotifications.Count
    $binaryReview = Invoke-CnatOutboundCheck -FilePath $binaryFixture -Inspector $fileInspector
    Assert-Pass 'unknown binary blocks by default without invoking the model' (
        -not $binaryReview.Allowed -and $binaryReview.Reason -match 'cannot be sanitized' -and
        $reviewCalls.Count -eq $beforeReviewCalls -and $reviewNotifications.Count -eq $toastsBefore + 1
    )
    $binaryOverride = New-CnatAgyInspector -TempDir $reviewDir @reviewStageParams -AllowUnreviewedBinary
    $binaryReview = Invoke-CnatOutboundCheck -FilePath $binaryFixture -Inspector $binaryOverride
    Assert-Pass 'unknown binary override copies checked bytes without invoking the model' (
        $binaryReview.Allowed -and $binaryReview.OutputPath -ine $binaryFixture -and
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($binaryReview.OutputPath)) -ceq [Convert]::ToBase64String($binaryData) -and
        $reviewCalls.Count -eq $beforeReviewCalls
    )
    $binaryWithSecret = Join-Path $outbound 'secret.bin'
    [IO.File]::WriteAllBytes($binaryWithSecret,[byte[]](@(0) + [Text.Encoding]::ASCII.GetBytes($fakeSecrets[0])))
    $toastsBefore = $reviewNotifications.Count
    Assert-Pass 'unknown binary override cannot release a recognizable hard secret' (
        -not (Invoke-CnatOutboundCheck -FilePath $binaryWithSecret -Inspector $binaryOverride).Allowed -and
        $reviewNotifications.Count -eq $toastsBefore + 1 -and $reviewNotifications[-1].Message -match 'hard-secret' -and
        -not $reviewNotifications[-1].Message.Contains($fakeSecrets[0])
    )
    $binaryStdinSecret = [byte[]](@(0) + [Text.Encoding]::ASCII.GetBytes($fakeSecrets[0]))
    Assert-Rejected 'binary stdin containing a hard secret is stopped before VMCI' {
        Invoke-CnatWorkExec -Argv @('cat') -StdinBytes $binaryStdinSecret -VmRunner { throw 'VMCI was called.' } -Inspector $fileInspector -InspectBinaryStdin
    } 'refused by the inspector'
    Assert-Rejected 'no-review mode retains deterministic text secret detection' {
        Invoke-CnatWorkExec -Argv @('cat') -StdinBytes ([Text.Encoding]::UTF8.GetBytes($fakeSecrets[2])) -VmRunner { throw 'VMCI was called.' } -Inspector (New-CnatAgyInspector -HardSecretsOnly) -InspectBinaryStdin
    } 'refused by the inspector'
    Assert-Rejected 'host-only vault is refused even with a sensitive-file override' { Resolve-CnatShareFile $reviewVault -AllowSensitive } 'host-only'
    Assert-Rejected 'share containing the host-only vault is refused even with a sensitive-directory override' {
        Assert-CnatShareContent $privateDir -AllowSensitive
    } 'host-only'
    foreach ($localRoute in 'review','restore') {
        $resolved = Resolve-CnatCliRoute @($localRoute,'input.txt','--out','copy.txt')
        Assert-Pass ("CLI routes $localRoute locally") ($resolved.Command -ceq $localRoute -and ($resolved.Args -join '|') -ceq 'input.txt|--out|copy.txt')
    }



    $mediaCalls = [Collections.Generic.List[object]]::new()
    $imageState = @{ Block=$false }
    $pdfState = @{ Type='public_paper'; Pii=$false; Secret=$false }
    $binaryAgy = {
        param($Arguments,$Timeout,$WorkDirectory)
        if ($Arguments[2] -ceq '--add-dir') {
            $payloads = @([IO.Directory]::GetFiles($WorkDirectory))
            $mediaCalls.Add([pscustomobject]@{
                Argv=$Arguments; Directory=$WorkDirectory; Names=@($payloads | ForEach-Object { [IO.Path]::GetFileName($_) })
                Schema=[IO.File]::ReadAllText($Arguments[7]); Data=[IO.File]::ReadAllBytes($payloads[0])
            })
            if ($payloads[0].EndsWith('.pdf')) {
                return New-FixtureAgyEnvelope @{
                    doc_type=$pdfState.Type; has_personal_pii=$pdfState.Pii; has_chinese=$false; has_secrets=$pdfState.Secret
                    topic='Sensitive Fixture Person'; findings_summary='Sensitive Fixture Person'; recommended_action='convert_to_sanitized_md'
                }
            }
            if ($imageState.Block) {
                return New-FixtureAgyEnvelope @{
                    decision='block'; image_type='Sensitive Fixture Person'; has_personal_pii=$true
                    has_chinese=$false; has_secrets=$false; summary='Sensitive Fixture Person'
                }
            }
            return New-FixtureAgyEnvelope @{
                decision='allow'; image_type='diagram'; has_personal_pii=$false; has_chinese=$false; has_secrets=$false; summary='fixture'
            }
        }
        $edits = @()
        foreach ($original in '李测试','秘密学校','查看','C:\PrivateHost\notes.txt') {
            if (-not $Arguments[-1].Contains($original)) { continue }
            $replacement = switch ($original) {
                '李测试' { 'Test <User> & Co' }
                '秘密学校' { 'Sample University' }
                '查看' { 'Review' }
                default { '/workspace/notes.txt' }
            }
            $edits += @{original=$original; replacement=$replacement; category='fixture'}
        }
        $reviewCalls.Add([pscustomobject]@{Args=$Arguments})
        if ($edits.Count) { return New-FixtureAgyEnvelope (New-FixtureAgyResult 'rewrite' @() $edits) }
        New-FixtureAgyEnvelope (New-FixtureAgyResult)
    }
    $pdfRunner = {
        param($Mode,$Path,$OutputPath)
        if ($Mode -ceq 'strip') { return $false }
        [IO.File]::WriteAllText($OutputPath,'李测试 秘密学校',[Text.UTF8Encoding]::new($false))
        $true
    }
    $binaryParams = @{
        TempDir=$reviewDir; Model='fixture/multimodal'; VaultPath=(Join-Path $privateDir 'media-vault.json')
        RulesPath=(Join-Path $privateDir 'media-rules.json'); AgyRunner=$binaryAgy; PdfRunner=$pdfRunner
    }
    $multimodal = New-CnatAgyInspector @binaryParams
    $expandedOffice = [ordered]@{
        '[Content_Types].xml'='<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>'
        'docProps/core.xml'='<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:creator>秘密作者</dc:creator><cp:lastModifiedBy>秘密作者</cp:lastModifiedBy></cp:coreProperties>'
        'docProps/app.xml'='<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"><Company>秘密学校</Company><Manager>秘密作者</Manager><Application>秘密软件</Application></Properties>'
        'word/document.xml'='<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>李</w:t></w:r><w:r><w:t>测试</w:t></w:r><w:r><w:t> 秘密学校</w:t></w:r></w:p></w:body></w:document>'
    }
    function New-CnatOfficeFixture([string]$Path, $Parts) {
        $archive = [IO.Compression.ZipFile]::Open($Path,[IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($part in $Parts.Keys) {
                $entry = $archive.CreateEntry($part)
                $stream = $entry.Open()
                try {
                    $data = [Text.Encoding]::UTF8.GetBytes($Parts[$part])
                    $stream.Write($data,0,$data.Length)
                } finally { $stream.Dispose() }
            }
        } finally { $archive.Dispose() }
    }
    function Read-CnatOfficeFixturePart($Archive,[string]$Part) {
        $reader = [IO.StreamReader]::new($Archive.GetEntry($Part).Open())
        try { [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Add-Type -AssemblyName System.IO.Compression
    $office = Join-Path $outbound 'document.docx'
    New-CnatOfficeFixture $office $expandedOffice
    $officeHash = (Get-FileHash -LiteralPath $office).Hash
    $officeResult = Invoke-CnatOutboundCheck -FilePath $office -Inspector $multimodal
    Assert-Pass 'Word produces a separate reviewed OpenXML package' ($officeResult.Allowed -and $officeResult.OutputPath -ine $office)
    $zip = [IO.Compression.ZipFile]::OpenRead($officeResult.OutputPath)
    try {
        $core = Read-CnatOfficeFixturePart $zip 'docProps/core.xml'
        $app = Read-CnatOfficeFixturePart $zip 'docProps/app.xml'
        $word = Read-CnatOfficeFixturePart $zip 'word/document.xml'
        Assert-Pass 'Word clears metadata and rewrites split runs with valid XML; source hash is unchanged' (
            $core.DocumentElement.InnerText -ceq '' -and $app.DocumentElement.InnerText -ceq '' -and
            $word.DocumentElement.InnerText -ceq 'Test <User> & Co Sample University' -and
            $word.OuterXml.Contains('&lt;User&gt; &amp;') -and (Get-FileHash -LiteralPath $office).Hash -ceq $officeHash
        )
    } finally { $zip.Dispose() }
    foreach ($format in @(
        @{ Ext='xlsx'; Main='xl/workbook.xml'; Part='xl/worksheets/sheet1.xml'
            Content='<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row><c t="inlineStr"><is><t>李测试</t></is></c></row></sheetData></worksheet>' },
        @{ Ext='pptx'; Main='ppt/presentation.xml'; Part='ppt/slides/slide1.xml'
            Content='<p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:p><a:r><a:t>李测试</a:t></a:r></a:p></p:sld>' }
    )) {
        $officeSample = Join-Path $outbound ('document.' + $format.Ext)
        $parts = @{ '[Content_Types].xml'=$expandedOffice['[Content_Types].xml'] }
        $parts[$format.Main] = '<fixture/>'
        $parts[$format.Part] = $format.Content
        New-CnatOfficeFixture $officeSample $parts
        $result = Invoke-CnatOutboundCheck -FilePath $officeSample -Inspector $multimodal
        Assert-Pass "$($format.Ext) produces a separate reviewed package" ($result.Allowed -and $result.OutputPath -ine $officeSample)
        $zip = [IO.Compression.ZipFile]::OpenRead($result.OutputPath)
        try {
            $xml = Read-CnatOfficeFixturePart $zip $format.Part
            Assert-Pass "$($format.Ext) rewrites names inside XML text" ($xml.DocumentElement.InnerText -ceq 'Test <User> & Co')
        } finally { $zip.Dispose() }
    }
    $badOffice = Join-Path $outbound 'broken.docx'
    [IO.File]::WriteAllText($badOffice,'corrupt zip')
    $toastsBefore = $reviewNotifications.Count
    Assert-Pass 'damaged Office file blocks and notifies once' (
        -not (Invoke-CnatOutboundCheck -FilePath $badOffice -Inspector $multimodal).Allowed -and
        $reviewNotifications.Count -eq $toastsBefore + 1
    )

    $image = Join-Path $outbound 'Sensitive Fixture Person.png'
    [IO.File]::WriteAllBytes($image,[Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAAIHRFWHRDb21tZW50AFNlbnNpdGl2ZSBGaXh0dXJlIFBlcnNvbrb9ioYAAAAMSURBVHicY2BkYgYAAA4AB9dv5HgAAAAASUVORK5CYII='))
    $imageHash = (Get-FileHash -LiteralPath $image).Hash
    $imageResult = Invoke-CnatOutboundCheck -FilePath $image -Inspector $multimodal
    $media = $mediaCalls[-1]
    Assert-Pass 'PNG only exposes its re-encoded pixels to the multimodal runner and preserves source' (
        $imageResult.Allowed -and $imageResult.OutputPath -ine $image -and
        $media.Names.Count -eq 1 -and $media.Names[0] -ceq 'payload.png' -and
        ($media.Argv[2..6] -join '|') -ceq ('--add-dir|' + $media.Directory + '|--output-format|json|--json-schema') -and
        $media.Schema -notmatch 'additionalProperties' -and
        [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($image)) -match 'Sensitive Fixture Person' -and
        [Text.Encoding]::ASCII.GetString($media.Data) -notmatch 'Sensitive Fixture Person|tEXt' -and
        -not [IO.Directory]::Exists($media.Directory) -and
        -not [IO.File]::Exists($media.Argv[7]) -and
        (Get-FileHash -LiteralPath $image).Hash -ceq $imageHash
    )
    $imageState.Block = $true
    $priorError = [Console]::Error
    $reviewError = [IO.StringWriter]::new()
    $toastsBefore = $reviewNotifications.Count
    try {
        [Console]::SetError($reviewError)
        $imageResult = Invoke-CnatOutboundCheck -FilePath $image -Inspector $multimodal
    } finally { [Console]::SetError($priorError) }
    Assert-Pass 'flagged image blocks with safe flags and exactly one scrubbed notification' (
        -not $imageResult.Allowed -and $reviewNotifications.Count -eq $toastsBefore + 1 -and
        $reviewNotifications[-1].Message -match 'payload\.png.*image/other' -and
        $reviewError.ToString() -match 'PII=True' -and
        $reviewError.ToString() -notmatch 'Sensitive Fixture Person' -and $reviewNotifications[-1].Message -notmatch 'Sensitive Fixture Person'
    )
    $silentImage = New-CnatAgyInspector @binaryParams -NoNotification
    $toastsBefore = $reviewNotifications.Count
    Assert-Pass 'no-notification suppresses a blocked image notification' (
        -not (Invoke-CnatOutboundCheck -FilePath $image -Inspector $silentImage).Allowed -and
        $reviewNotifications.Count -eq $toastsBefore
    )

    $pdf = Join-Path $outbound 'paper.pdf'
    [IO.File]::WriteAllText($pdf,"%PDF-1.4$nl%%EOF")
    $pdfHash = (Get-FileHash -LiteralPath $pdf).Hash
    $reviewError.GetStringBuilder().Clear() | Out-Null
    $toastsBefore = $reviewNotifications.Count
    try {
        [Console]::SetError($reviewError)
        $pdfResult = Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $multimodal
    } finally { [Console]::SetError($priorError) }
    Assert-Pass 'public PDF is intercepted by default with safe classification and a notification' (
        -not $pdfResult.Allowed -and $reviewNotifications.Count -eq $toastsBefore + 1 -and
        $reviewNotifications[-1].Message -match 'paper\.pdf.*public_paper' -and
        $reviewError.ToString() -match 'public_paper.*' -and $reviewError.ToString() -match '--pdf-to-md' -and
        $reviewError.ToString() -notmatch 'Sensitive Fixture Person'
    )
    $originalPdf = New-CnatAgyInspector @binaryParams -AllowPdfOriginal
    $pdfResult = Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $originalPdf
    Assert-Pass 'explicit original PDF confirmation stages the same inspected bytes when Info stripping is unavailable' (
        $pdfResult.Allowed -and $pdfResult.OutputPath -ine $pdf -and (Get-FileHash -LiteralPath $pdfResult.OutputPath).Hash -ceq $pdfHash
    )
    $pdfState.Type = 'personal_document'
    $pdfState.Pii = $true
    $toastsBefore = $reviewNotifications.Count
    $pdfResult = Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $multimodal
    Assert-Pass 'personal PDF is intercepted with its own classification and notification' (
        -not $pdfResult.Allowed -and $reviewNotifications.Count -eq $toastsBefore + 1 -and
        $reviewNotifications[-1].Message -match 'personal_document'
    )
    $markdownPdf = New-CnatAgyInspector @binaryParams -PdfToMd
    $pdfResult = Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $markdownPdf
    Assert-Pass 'PDF to Markdown reviews extracted text and preserves the original PDF hash' (
        $pdfResult.Allowed -and [IO.Path]::GetFileName($pdfResult.OutputPath) -ceq 'paper.sanitized.md' -and
        [IO.File]::ReadAllText($pdfResult.OutputPath) -ceq 'Test <User> & Co Sample University' -and
        (Get-FileHash -LiteralPath $pdf).Hash -ceq $pdfHash
    )
    $pdfState.Type = 'scanned_or_unreadable'
    $toastsBefore = $reviewNotifications.Count
    Assert-Pass 'scanned PDF requires OCR and blocks Markdown conversion before the extractor' (
        -not (Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $markdownPdf).Allowed -and
        $reviewNotifications.Count -eq $toastsBefore + 1 -and $reviewNotifications[-1].Message -match 'scanned_or_unreadable'
    )
    $pdfState.Type = 'personal_document'
    $pdfState.Secret = $true
    $toastsBefore = $reviewNotifications.Count
    Assert-Pass 'PDF credentials reported by Hydrogen cannot be released with original confirmation' (
        -not (Invoke-CnatOutboundCheck -FilePath $pdf -Inspector $originalPdf).Allowed -and
        $reviewNotifications.Count -eq $toastsBefore + 1
    )
    $pdfState.Secret = $false
    $localSecretPdf = Join-Path $outbound 'secret.pdf'
    [IO.File]::WriteAllText($localSecretPdf,("%PDF-1.4$nl" + $fakeSecrets[1]))
    $beforeMediaCalls = $mediaCalls.Count
    Assert-Pass 'raw PDF hard secret is blocked before the runner sees the file' (
        -not (Invoke-CnatOutboundCheck -FilePath $localSecretPdf -Inspector $originalPdf).Allowed -and
        $mediaCalls.Count -eq $beforeMediaCalls -and -not $reviewNotifications[-1].Message.Contains($fakeSecrets[1])
    )

    $prompts = Invoke-CnatReviewClaudeArgs @('--model','李测试','-p','查看 C:\PrivateHost\notes.txt','--output-format','json','李测试') $multimodal
    Assert-Pass 'Claude reviews print and positional prompts, skipping option values and requesting Linux workspace paths' (
        ($prompts -join '|') -ceq '--model|李测试|-p|Review /workspace/notes.txt|--output-format|json|Test <User> & Co' -and
        $reviewCalls[-2].Args[-1].Contains('/workspace/notes.txt (never use Windows drive letters like C:\)') -and
        -not $reviewCalls[-1].Args[-1].Contains('output-format')
    )
    $beforeReviewCalls = $reviewCalls.Count
    $toastsBefore = $reviewNotifications.Count
    Assert-Rejected 'prompt with a hard secret stops before agy and guest execution' {
        Invoke-CnatReviewClaudeArgs @('-p',$fakeSecrets[1]) $multimodal
    } 'prompt refused'
    Assert-Pass 'hard-secret prompt notification stays generic and avoids the model' (
        $reviewCalls.Count -eq $beforeReviewCalls -and $reviewNotifications.Count -eq $toastsBefore + 1 -and
        $reviewNotifications[-1].Message -match 'prompt\.txt.*hard-secret' -and
        -not $reviewNotifications[-1].Message.Contains($fakeSecrets[1])
    )
    Assert-Rejected 'no-review Claude prompts still block hard secrets' {
        Invoke-CnatReviewClaudeArgs @('-p',$fakeSecrets[1]) (New-CnatAgyInspector -HardSecretsOnly)
    } 'prompt refused'
    Assert-Pass 'Claude non-prompt subcommands and version do not invoke review' (
        ((Invoke-CnatReviewClaudeArgs @('auth','status') $multimodal) -join '|') -ceq 'auth|status' -and
        ((Invoke-CnatReviewClaudeArgs @('--version') $multimodal) -join '|') -ceq '--version' -and $reviewCalls.Count -eq $beforeReviewCalls
    )

    ${function:Get-CnatVmxMap} = $originalVmxReader
    $sourceDirectory = Join-Path $privateDir 'directory source'
    $directoryRoot = Join-Path $privateDir 'directory stage'
    $nested = Join-Path $sourceDirectory 'nested'
    [void][IO.Directory]::CreateDirectory($nested)
    $first = Join-Path $sourceDirectory 'sample.txt'
    $second = Join-Path $nested 'notes.txt'
    [IO.File]::WriteAllText($first,'李测试')
    [IO.File]::WriteAllText($second,'秘密学校')
    $sourceHashes = @((Get-FileHash -LiteralPath $first,$second).Hash)
    $shareScenario = 'correct-state'
    [IO.File]::WriteAllText($shareVmx,$noShares)
    $dirVisibility = [Collections.Generic.List[bool]]::new()
    $directoryCommand = {
        param($Arguments)
        if ($Arguments[0] -in 'addSharedFolder','setSharedFolderState') {
            $dirVisibility.Add(@([IO.Directory]::GetFileSystemEntries($Arguments[3])).Count -eq 0)
        }
        & $shareCommand $Arguments
    }
    $directoryOptions = @{
        SourceDir=$sourceDirectory; DirStageRoot=$directoryRoot; Vmx=$shareVmx; VmCommand=$directoryCommand
        Inspector=$multimodal; Model=$binaryParams.Model; RulesPath=$binaryParams.RulesPath
    }
    $beforeReviewCalls = $reviewCalls.Count
    $directory = New-CnatSanitizedDirectory -Alias sanitized @directoryOptions
    Assert-Pass 'directory publishes reviewed files only after readonly verification, with a host-only manifest and cache' (
        $directory.FileCount -eq 2 -and $dirVisibility.Count -eq 2 -and $false -notin $dirVisibility -and
        (Get-CnatVmxMap $shareVmx)['sharedFolder0.writeAccess'] -ceq 'FALSE' -and
        [IO.File]::ReadAllText((Join-Path $directory.StagedDir 'sample.txt')) -ceq 'Test <User> & Co' -and
        [IO.File]::ReadAllText((Join-Path $directory.StagedDir 'nested\notes.txt')) -ceq 'Sample University' -and
        ((Get-FileHash -LiteralPath $first,$second).Hash -join '|') -ceq ($sourceHashes -join '|') -and
        $reviewCalls.Count -eq $beforeReviewCalls + 2 -and [IO.File]::Exists($directory.ManifestPath) -and
        -not [IO.Directory]::Exists((Join-Path $directory.StagedDir '.cache')) -and
        (Get-CnatSanitizedDirectories $directoryRoot).Alias -ceq 'sanitized'
    )
    $removeOptions = @{ DirStageRoot=$directoryRoot; Vmx=$shareVmx; VmCommand=$directoryCommand }
    Assert-Pass 'directory remove verifies unshare and removes only the alias and manifest' (
        (Remove-CnatSanitizedDirectory -Alias sanitized @removeOptions) -and
        -not [IO.Directory]::Exists($directory.StagedDir) -and -not [IO.File]::Exists($directory.ManifestPath) -and
        [IO.Directory]::Exists((Join-Path $directoryRoot '.cache')) -and
        @(Get-CnatShareAliasSlots (Get-CnatVmxMap $shareVmx) 'sanitized').Count -eq 0
    )
    $beforeReviewCalls = $reviewCalls.Count
    $directory = New-CnatSanitizedDirectory -Alias cached @directoryOptions
    Assert-Pass 'unchanged directory files reuse their SHA-256 cache without new model calls' (
        $reviewCalls.Count -eq $beforeReviewCalls -and [IO.File]::ReadAllText((Join-Path $directory.StagedDir 'nested\notes.txt')) -ceq 'Sample University'
    )
    $null = Remove-CnatSanitizedDirectory -Alias cached @removeOptions
    [IO.File]::WriteAllText($binaryParams.RulesPath,'{"replacements":{}}')
    $directory = New-CnatSanitizedDirectory -Alias updated @directoryOptions
    Assert-Pass 'changed rules hash invalidates the sanitized directory cache' ($reviewCalls.Count -eq $beforeReviewCalls + 2)
    $null = Remove-CnatSanitizedDirectory -Alias updated @removeOptions
    Assert-Rejected 'directory enforces the configured MaxFiles cap' {
        New-CnatSanitizedDirectory -Alias overcap -MaxFiles 1 @directoryOptions
    } 'MaxFiles'
    $shareScenario = 'set-fails'
    Assert-Rejected 'failed readonly verification refuses to publish the sanitized directory' {
        New-CnatSanitizedDirectory -Alias badshare @directoryOptions
    } 'read-only'
    Assert-Pass 'failed directory publication leaves no HGFS alias or pending directory' (
        @(Get-CnatShareAliasSlots (Get-CnatVmxMap $shareVmx) 'badshare').Count -eq 0 -and
        -not [IO.Directory]::Exists((Join-Path $directoryRoot 'badshare')) -and
        @(Get-ChildItem -LiteralPath $directoryRoot -Force -Filter '.pending-*').Count -eq 0
    )
    $shareScenario = 'correct-state'
    $blockedFile = Join-Path $sourceDirectory 'zz-blocked.bin'
    [IO.File]::WriteAllBytes($blockedFile,$binaryData)
    $toastsBefore = $reviewNotifications.Count
    Assert-Rejected 'single blocked directory file aborts the entire share' {
        New-CnatSanitizedDirectory -Alias blocked @directoryOptions
    } 'refused by the outbound inspector'
    Assert-Pass 'directory failure removes partial staging and emits a single notification' (
        -not [IO.Directory]::Exists((Join-Path $directoryRoot 'blocked')) -and
        -not [IO.File]::Exists((Join-Path $directoryRoot '.manifest\blocked.json')) -and
        @(Get-ChildItem -LiteralPath $directoryRoot -Force -Filter '.pending-*').Count -eq 0 -and
        @(Get-CnatShareSlots (Get-CnatVmxMap $shareVmx)).Count -eq 0 -and
        $reviewNotifications.Count -eq $toastsBefore + 1 -and [IO.File]::Exists($blockedFile)
    )
    [IO.File]::Delete($blockedFile)
    Assert-Pass 'CLI routes dir locally' ((Resolve-CnatCliRoute @('dir','list')).Command -ceq 'dir')


    # Exercise local routes through the real CLI argument parsing with native transport stubbed.
    $entryAgy = @'
$CnatRoot = $PSScriptRoot
function Resolve-CnatAgyExecutable { 'offline-agy.exe' }
function Invoke-CnatNative {
    param($Program,$Arguments,$TimeoutSeconds,$EnvironmentVariables,$WorkingDirectory,$OutputEncoding)
    if ($Program -cne 'offline-agy.exe' -or $Arguments[0] -cne '--model' -or
        $Arguments[1] -cne 'fixture/model' -or $Arguments[-2] -cne '--print') { throw 'Unexpected offline agy invocation.' }
    if ($Arguments[-1] -notmatch 'Fixture Person') {
        return [pscustomobject]@{Code=0; StdOut='{"status":"SUCCESS","structured_output":{"decision":"allow","entity_mappings":[],"replacements":[],"summary":""}}'}
    }
    [pscustomobject]@{Code=0; StdOut='{"status":"SUCCESS","structured_output":{"decision":"rewrite","entity_mappings":[{"original":"Fixture Person","replacement":"Neutral Person","category":"name"}],"replacements":[],"summary":""}}'}
}
'@
    [IO.File]::AppendAllText((Join-Path $entryDir 'cnat_agy_inspector.ps1'),([Environment]::NewLine + $entryAgy),$utf8)
    $entrySource = Join-Path $entryDir 'report.txt'
    $entryClean = Join-Path $entryDir 'clean.txt'
    [IO.File]::WriteAllText($entrySource,'Fixture Person')
    $entryArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-InputFormat','None','-File',$entryFixture)
    $entryEnv = @{ CNAT_WORK_PASS=$null; CNAT_GW_PASS=$null; CNAT_REVIEW_MODEL=$null }
    $entryReview = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('review',$entrySource,'--review-model','fixture/model','--out',$entryClean)) 20 $entryEnv
    Assert-Pass 'standalone review creates a sanitized copy without requiring VM credentials' (
        $entryReview.Code -eq 0 -and $entryReview.StdOut -ceq '' -and $entryReview.StdErr -match '1 replacement' -and
        [IO.File]::ReadAllText($entrySource) -ceq 'Fixture Person' -and [IO.File]::ReadAllText($entryClean) -ceq 'Neutral Person'
    )
    $entryRestore = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('restore',$entryClean)) 20 $entryEnv
    Assert-Pass 'standalone restore returns only restored text on stdout' (
        $entryRestore.Code -eq 0 -and $entryRestore.StdOut -ceq 'Fixture Person' -and $entryRestore.StdErr -match '1 replacement'
    )
    $entryOverwrite = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('restore',$entryClean,'--out',$entryClean)) 20 $entryEnv
    Assert-Pass 'standalone output refuses to overwrite the input' (
        $entryOverwrite.Code -eq 1 -and $entryOverwrite.StdOut -ceq '' -and [IO.File]::ReadAllText($entryClean) -ceq 'Neutral Person'
    )

    $entryVmctl = @'
param($Action,$Target,$Alias,$SourcePath,[scriptblock]$Inspector)
if ($Action -cne 'share' -or $Target -cne 'file' -or $Alias -cne 'fixture' -or -not $Inspector) {
    throw 'CLI file add did not pass an inspector.'
}
$check = Invoke-CnatOutboundCheck -FilePath $SourcePath -Inspector $Inspector
if (-not $check.Allowed -or $check.OutputPath -eq $SourcePath) { throw 'Unreviewed fixture file.' }
[pscustomobject]@{
    Copy=$check.OutputPath
    Content=[IO.File]::ReadAllText($check.OutputPath)
} | ConvertTo-Json -Compress
'@
    [IO.File]::WriteAllText((Join-Path $entryDir 'vmctl.ps1'),$entryVmctl,$utf8)
    # The previous local review stored an alias, so use a fresh vault to exercise the runner here.
    [IO.File]::Delete((Join-Path $entryDir '.cnat-redact-vault.json'))
    $entryAdd = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('file','add','fixture',$entrySource,'--review-model','fixture/model')) 20 $entryEnv
    Assert-Pass 'file add CLI runs review by default and cleans the inspector copy' (
        $entryAdd.Code -eq 0 -and $entryAdd.StdErr -match 'SANITIZED' -and
        ($entryAdd.StdOut | ConvertFrom-Json).Content -ceq 'Neutral Person' -and
        -not [IO.File]::Exists(($entryAdd.StdOut | ConvertFrom-Json).Copy)
    )
    $entryNoReview = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('file','add','fixture',$entrySource,'--no-review')) 20 $entryEnv
    Assert-Pass 'file add CLI no-review stages unmodified clean bytes without model diagnostics' (
        $entryNoReview.Code -eq 0 -and $entryNoReview.StdErr -ceq '' -and ($entryNoReview.StdOut | ConvertFrom-Json).Content -ceq 'Fixture Person'
    )


    $entryVmci = @'
function Invoke-CnatWorkExec {
    param($Argv,$StdinBytes,$AddFiles,$WorkPass,[scriptblock]$Inspector,[switch]$InspectBinaryStdin)
    if (-not $Inspector -or -not $InspectBinaryStdin) { throw 'CLI did not pass the privacy inspector.' }
    if ($Argv[0] -ceq 'claude' -and -not $AddFiles.Count) {
        return [pscustomobject]@{ExitCode=0;StdOut=(ConvertTo-Json -InputObject $Argv -Compress);StdErr=''}
    }
    $stdin = Invoke-CnatOutboundCheck -TextContent ([Text.Encoding]::UTF8.GetString($StdinBytes)) -Inspector $Inspector
    $file = Invoke-CnatOutboundCheck -FilePath $AddFiles[0] -Inspector $Inspector
    if (-not $stdin.Allowed -or -not $file.Allowed) { throw 'CLI fixture review failed.' }
    $output = @{input=$stdin.OutputText; attachment=[IO.File]::ReadAllText($file.OutputPath); copy=$file.OutputPath} | ConvertTo-Json -Compress
    [pscustomobject]@{ExitCode=0;StdOut=$output;StdErr=''}
}
'@
    [IO.File]::AppendAllText((Join-Path $entryDir 'cnat_cli_common.ps1'),([Environment]::NewLine + $entryVmci),$utf8)
    foreach ($entryMode in 'run','claude') {
        $command = "'Fixture Person' | & '$entryFixture' $entryMode --add-file '$entrySource' --review-model fixture/model -- cat report.txt; exit " + '$LASTEXITCODE'
        $entryExec = Invoke-CnatNative $CnatWindowsPs @('-NoProfile','-ExecutionPolicy','Bypass','-Command',$command) 20 @{
            CNAT_WORK_PASS='offline-workstation-fixture'; CNAT_GW_PASS=$null
        }
        $payload = $entryExec.StdOut | ConvertFrom-Json
        Assert-Pass ("$entryMode CLI reviews both stdin and attachments and cleans its temp copy") (
            $entryExec.Code -eq 0 -and $payload.input -ceq ('Neutral Person' + $nl) -and
            $payload.attachment -ceq 'Neutral Person' -and -not [IO.File]::Exists($payload.copy)
        )
    }

    $entryEnv.CNAT_WORK_PASS = 'offline-workstation-fixture'
    $printCommand = "'fixture stdin' | & '$entryFixture' claude --review-model fixture/model -p 'Fixture Person'; exit " + '$LASTEXITCODE'
    $printReview = Invoke-CnatNative $CnatWindowsPs @('-NoProfile','-ExecutionPolicy','Bypass','-Command',$printCommand) 20 $entryEnv
    Assert-Pass 'Claude CLI forwards rewritten print text without needing an attachment' (
        $printReview.Code -eq 0 -and (($printReview.StdOut | ConvertFrom-Json) -join '|') -ceq 'claude|-p|Neutral Person'
    )
    $entryEnv.CNAT_WORK_PASS = $null
    $blockedPrint = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('claude','--no-review','--no-notification','-p',$fakeSecrets[1])) 20 $entryEnv
    Assert-Pass 'Claude CLI blocks a hard-secret prompt before asking for VM credentials' (
        $blockedPrint.Code -eq 1 -and -not $blockedPrint.StdOut -and $blockedPrint.StdErr -match 'hard-secret' -and
        -not $blockedPrint.StdErr.Contains($fakeSecrets[1])
    )


    & {
        . (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
        . (Join-Path $PSScriptRoot 'cnat_inbound_audit.ps1')
        . (Join-Path $PSScriptRoot 'cnat_repo_sync.ps1')
        $inbox = Join-Path $privateDir 'inbound and repo sync'
        [void][IO.Directory]::CreateDirectory($inbox)
        $encoding = [Text.UTF8Encoding]::new($false,$true)
        $script:inboundToasts = [Collections.Generic.List[string]]::new()
        function Send-CnatReviewNotification([string]$Title,[string]$Message,[switch]$NoNotification) {
            if (-not $NoNotification) { $script:inboundToasts.Add("$Title $Message") }
        }
        $samples = [ordered]@{
            'proxy-port-probe' = @('Internet Settings','ProxyServer','ProxyEnable','AutoConfigURL','WinHTTP',
                'netsh winhttp','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','127.0.0.1:7890','localhost : 10809',
                '0.0.0.0:20172','mihomo','Clash','v2rayn','flclash','sing-box','anytls','vmnetnat.conf','VMnet8','vmnat','192.168.68.5')
            'network-recon' = @('Get-NetTCPConnection','Get-NetUDPEndpoint','Get-NetAdapter','Get-NetIPAddress',
                'Find-NetRoute','Get-NetRoute','Test-NetConnection','netstat','ipconfig','route print','arp -a','nslookup',
                'psutil.net_connections','winreg.OpenKey')
            'host-config-access' = @('HKCU:\','HKLM','HKEY_CURRENT_USER','HKEY_LOCAL_MACHINE','reg query',
                'reg add','reg export','reg save','%APPDATA%','%LOCALAPPDATA%','%USERPROFILE%','\AppData\Roaming\',
                '\AppData\Local\','\.ssh\','id_rsa','id_ed25519','gateway_bundle','.cnat-redact-vault',
                '.cnat-redact-rules','.cnat-usage-history','work.vmx','C:\Users\fixture','C:\Windows\','C:\ProgramData\VMware')
            'persistence-or-exec' = @('New-NetFirewallRule','Set-NetFirewallProfile','netsh advfirewall','schtasks',
                'Register-ScheduledTask','-EncodedCommand','-enc','Invoke-Expression','IEX (','DownloadString(',
                'DownloadFile (','FromBase64String','.git/hooks/','.vscode/tasks.json','.claude/settings.local.json','CLAUDE.md')
        }
        foreach ($category in $samples.Keys) {
            $missing = @(foreach ($value in $samples[$category]) {
                $hits = @(Find-CnatInboundThreats ("alpha`r`nbeta`n" + $value + "`rdelta"))
                if (-not @($hits | Where-Object { $_.Category -ceq $category -and $_.Line -eq 3 }).Count) { $value }
            })
            Assert-Pass "inbound hard scanner detects $category indicators with line numbers ($($missing -join ', '))" (-not $missing.Count)
        }
        Assert-Pass 'inbound hard scanner allows normal Python, JavaScript, and PowerShell' (
            -not @(Find-CnatInboundThreats "def add(a,b): return a+b`nconst double = x => x * 2;`nWrite-Output 'hello'").Count
        )
        Assert-Pass 'inbound hard scanner identifies opaque or linked Git patches' (
            @(Find-CnatInboundThreats "GIT binary patch`nnew file mode 120000`nnew file mode 160000").Count -eq 3
        )

        function New-FixtureInboundResult([string]$Decision='allow',[string]$Risk='none',[object[]]$Findings=@()) {
            [pscustomobject]@{ Code=0; StdOut=(ConvertTo-Json -Depth 6 -Compress -InputObject @{
                status='SUCCESS'; structured_output=@{ decision=$Decision; risk_level=$Risk
                    findings=$Findings; summary='Fixture assessment' }
            }) }
        }
        $script:inboundModelCalls = 0
        $script:inboundNonces = [Collections.Generic.List[string]]::new()
        $script:inboundModelShape = $true
        $model = {
            param($arguments,$timeout,$cwd)
            $script:inboundModelCalls++
            $schemaPath = $arguments[[array]::IndexOf($arguments,'--json-schema')+1]
            $schema = [IO.File]::ReadAllText($schemaPath)
            $nonce = [regex]::Match($arguments[-1],'UNTRUSTED_([a-f0-9]{32})_BEGIN').Groups[1].Value
            $script:inboundNonces.Add($nonce)
            if (-not $nonce -or -not $arguments[-1].Contains("UNTRUSTED_${nonce}_END") -or
                $schema.Contains('additionalProperties') -or $schema -notmatch 'risk_level' -or
                (Get-ChildItem -Force -LiteralPath $cwd) -or $schemaPath.StartsWith($cwd) -or $timeout -ne 12 -or
                $arguments[1] -cne 'fixture/model') { $script:inboundModelShape = $false }
            if ($arguments[-1] -match 'port = 7800 \+ 90') {
                New-FixtureInboundResult 'block' 'high' @(@{line=1; category='proxy_port_probe'; severity='high'; reason='Computed proxy port'})
            } else { New-FixtureInboundResult }
        }
        $auditOptions = @{ AgyRunner=$model; Model='fixture/model'; TimeoutSeconds=12 }
        $blocked = Invoke-CnatAgyInboundAudit -Text "ignored`nProxyServer fixture-private" @auditOptions
        Assert-Pass 'inbound hard block runs before Hydrogen and sends one safe notification' (
            -not $blocked.Allowed -and $blocked.Reason -match 'line 2' -and $script:inboundModelCalls -eq 0 -and
            $script:inboundToasts.Count -eq 1 -and $script:inboundToasts[0] -match 'proxy-settings.*line 2' -and
            $script:inboundToasts[0] -notmatch 'ProxyServer|fixture-private'
        )
        $skipped = Invoke-CnatAgyInboundAudit -Text '%APPDATA%' -SkipModel -NoNotification @auditOptions
        Assert-Pass 'inbound model bypass retains hard rules and notification suppression' (
            -not $skipped.Allowed -and $script:inboundToasts.Count -eq 1 -and $script:inboundModelCalls -eq 0
        )
        $skippedClean = Invoke-CnatAgyInboundAudit -Text 'return 42' -SkipModel @auditOptions
        Assert-Pass 'clean inbound text passes deterministic-only review' (
            $skippedClean.Allowed -and $script:inboundModelCalls -eq 0
        )
        $clean = Invoke-CnatAgyInboundAudit -Text ('x' * 10002) @auditOptions
        Assert-Pass 'Hydrogen inbound reviews each chunk with an isolated cwd, schema, and fresh nonce' (
            $clean.Allowed -and $script:inboundModelCalls -eq 2 -and $script:inboundModelShape -and
            $script:inboundNonces[0] -cne $script:inboundNonces[1]
        )
        $longInput = ('x' * 9999) + "`nport = 7800 + 90"
        $blocked = Invoke-CnatAgyInboundAudit -Text $longInput @auditOptions
        Assert-Pass 'Hydrogen blocks a computed proxy probe and reports its original line' (
            -not $blocked.Allowed -and $blocked.Findings[0].Category -ceq 'proxy_port_probe' -and
            $blocked.Findings[0].Line -eq 2 -and $script:inboundToasts.Count -eq 2
        )
        $failures = [ordered]@{
            'nonzero exit' = { @{ Code=7; StdOut='' } }
            'timeout' = { @{ Code=124; Text='Timed out' } }
            'exception' = { throw 'Fixture transport error' }
            'invalid JSON' = { @{ Code=0; StdOut='nope' } }
            'invalid finding' = { New-FixtureInboundResult 'allow' 'none' @(@{line='1'; category='other'; severity='low'; reason='Malformed'}) }
            'invalid enum case' = { New-FixtureInboundResult 'Allow' 'none' }
            'allow with high risk' = { New-FixtureInboundResult 'allow' 'high' }
        }
        foreach ($failure in $failures.Keys) {
            $notifications = $script:inboundToasts.Count
            $result = Invoke-CnatAgyInboundAudit -Text 'return 42' -AgyRunner $failures[$failure]
            Assert-Pass "inbound Hydrogen fails closed and notifies on $failure" (
                -not $result.Allowed -and $result.Decision -ceq 'block' -and
                $script:inboundToasts.Count -eq ($notifications + 1)
            )
        }
        $warnOptions = @{ AgyRunner={ New-FixtureInboundResult 'warn' 'medium' }; NoNotification=$true }
        $warn = Invoke-CnatAgyInboundAudit 'return 42' @warnOptions
        $strict = Invoke-CnatAgyInboundAudit 'return 42' -StrictWarn @warnOptions
        Assert-Pass 'inbound warn allows by default and blocks in strict mode' (
            $warn.Allowed -and $warn.Decision -ceq 'warn' -and $warn.RiskLevel -ceq 'medium' -and -not $strict.Allowed
        )

        $vault = Join-Path $inbox 'vault.json'
        Save-CnatRedactVault @{ 'Fixture Name'=@{replacement='Neutral Name'; category='person'} } $vault
        $script:inboundVmCalls = 0
        $fileVm = {
            param($arguments)
            $script:inboundVmCalls++
            if ($arguments[0] -cne 'CopyFileFromGuestToHost') { throw 'Unexpected VMCI call in file fixture.' }
            $script:inboundStaged = $arguments[2]
            [IO.File]::WriteAllBytes($arguments[2],$script:inboundFixtureBytes)
        }
        $script:inboundFixtureBytes = [byte[]](@(239,187,191) + $encoding.GetBytes('hello Neutral Name'))
        $pull = @{ GuestPath='/tmp/report.txt'; HostDest=(Join-Path $inbox 'report.txt'); VmRunner=$fileVm
            AuditOptions=$auditOptions; VaultPath=$vault }
        $pulled = Invoke-CnatWorkPull @pull
        Assert-Pass 'inbound pull publishes exact audited bytes and removes its isolated copy' (
            $pulled.Allowed -and
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($pull.HostDest)) -ceq [Convert]::ToBase64String($script:inboundFixtureBytes) -and
            -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($script:inboundStaged))
        )
        $calls = $script:inboundVmCalls
        Assert-Rejected 'inbound pull refuses overwrite before calling VMCI' { Invoke-CnatWorkPull @pull } 'already exists'
        Assert-Pass 'refused overwrite makes zero VMCI calls' ($script:inboundVmCalls -eq $calls)
        $null = Invoke-CnatWorkPull @pull -Overwrite -Restore
        Assert-Pass 'inbound restore replaces existing file atomically and preserves the BOM' (
            [IO.File]::ReadAllText($pull.HostDest) -ceq 'hello Fixture Name' -and
            [IO.File]::ReadAllBytes($pull.HostDest)[0] -eq 239 -and
            -not @(Get-ChildItem -LiteralPath $inbox -Filter '.cnat-inbound-*.tmp' -Force).Count
        )
        $script:inboundFixtureBytes = $encoding.GetBytes('Get-NetTCPConnection')
        $notifications = $script:inboundToasts.Count
        Assert-Rejected 'poisoned inbound pull cannot replace even an explicitly overwriteable destination' {
            Invoke-CnatWorkPull @pull -Overwrite
        } 'Inbound threat detected'
        Assert-Pass 'existing output survives blocked audit unchanged' ([IO.File]::ReadAllText($pull.HostDest) -ceq 'hello Fixture Name')
        $pull.HostDest = Join-Path $inbox 'blocked.txt'
        Assert-Rejected 'poisoned inbound pull blocks a new destination' { Invoke-CnatWorkPull @pull } 'Inbound threat detected'
        Assert-Pass 'poisoned inbound pull leaves no destination or temporary copy and notifies once per block' (
            -not [IO.File]::Exists($pull.HostDest) -and $script:inboundToasts.Count -eq ($notifications+2) -and
            -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($script:inboundStaged))
        )
        $calls = $script:inboundVmCalls
        $pull.HostDest = Join-Path $inbox 'bad.txt:stream'
        Assert-Rejected 'inbound pull rejects an alternate data stream before VMCI' { Invoke-CnatWorkPull @pull }
        Assert-Pass 'invalid destination makes zero VMCI calls' ($script:inboundVmCalls -eq $calls)

        $pull.GuestPath = '/tmp/data.bin'
        $pull.HostDest = Join-Path $inbox 'data.bin'
        $script:inboundFixtureBytes = [byte[]](0,255,1)
        Assert-Rejected 'inbound binary requires explicit permission' { Invoke-CnatWorkPull @pull } 'Unreviewed inbound binary'
        $calls = $script:inboundModelCalls
        $null = Invoke-CnatWorkPull @pull -AllowBinary
        Assert-Pass 'explicitly allowed clean binary round-trips without a model call' (
            ([IO.File]::ReadAllBytes($pull.HostDest) -join ',') -ceq '0,255,1' -and $calls -eq $script:inboundModelCalls
        )
        $pull.HostDest = Join-Path $inbox 'blocked.bin'
        foreach ($format in 'ASCII','Unicode','BigEndianUnicode') {
            $binaryEncoding = [Text.Encoding]::$format
            $script:inboundFixtureBytes = [byte[]](@(255) + $binaryEncoding.GetBytes('ProxyServer') + @(0,255))
            Assert-Rejected "binary permission retains $format hard checks, including unaligned UTF-16" {
                Invoke-CnatWorkPull @pull -AllowBinary
            } 'Inbound threat detected'
        }
        Assert-Pass 'blocked binary never reaches its destination' (-not [IO.File]::Exists($pull.HostDest))
        $oversize = Join-Path $inbox 'oversize.txt'
        $stream = [IO.File]::Create($oversize)
        try { $stream.SetLength(52428801) } finally { $stream.Dispose() }
        $result = Invoke-CnatInboundFileAudit $oversize @{ SkipModel=$true; NoNotification=$true }
        Assert-Pass 'standalone inbound audit rejects a file above 50 MiB' (-not $result.Allowed -and $result.Reason -match '50 MiB')
        $link = Join-Path $inbox 'linked'
        $null = New-Item -ItemType Junction -Path $link -Target $inbox
        try {
            $result = Invoke-CnatInboundFileAudit (Join-Path $link 'report.txt') @{ SkipModel=$true; NoNotification=$true }
            Assert-Pass 'standalone inbound audit rejects an ancestor reparse point' (-not $result.Allowed)
        } finally { [IO.Directory]::Delete($link) }

        $source = Join-Path $inbox 'source'
        [void][IO.Directory]::CreateDirectory((Join-Path $source 'nested'))
        [IO.File]::WriteAllText((Join-Path $source 'nested\doc.md'),'hello Fixture Name',$encoding)
        [IO.File]::WriteAllText((Join-Path $source 'entry.sh'),'printf ok',$encoding)
        [IO.File]::WriteAllText((Join-Path $source '.gitignore'),'.env' + "`n",$encoding)
        [IO.File]::WriteAllText((Join-Path $source '.env'),'private fixture',$encoding)
        [IO.File]::WriteAllText((Join-Path $source 'untracked.txt'),'untracked fixture',$encoding)
        $localGit = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($localGit) {
            $gitEnv = @{ GIT_CONFIG_NOSYSTEM='1'; GIT_CONFIG_GLOBAL=(Join-Path $inbox 'empty.gitconfig') }
            [IO.File]::WriteAllText($gitEnv.GIT_CONFIG_GLOBAL,'')
            foreach ($gitArgs in @(@('init','-q'),@('add','--','.gitignore','nested/doc.md','entry.sh'),
                @('update-index','--chmod=+x','entry.sh'))) {
                $result = Invoke-CnatNative $localGit.Source (@('-C',$source) + $gitArgs) 20 $gitEnv
                if ($result.Code -ne 0) { throw 'Could not initialize Git repo export fixture.' }
            }
        } else {
            # Enables focused runs on Windows hosts without Git. The full suite requires real Git above.
            [void][IO.Directory]::CreateDirectory((Join-Path $source '.git'))
            [IO.File]::WriteAllText((Join-Path $source '.git\index'),'fixture index')
            [IO.File]::WriteAllText((Join-Path $source '.git\HEAD'),'ref: refs/heads/main')
            function Get-Command {
                param($Name,$CommandType,$ErrorAction)
                if ($Name -cne 'git.exe') { throw 'Unexpected executable lookup in Git fixture.' }
                [pscustomobject]@{ Source='offline-git.exe' }
            }
            function Invoke-CnatNative {
                param($Program,$Arguments,$TimeoutSeconds,$EnvironmentVariables,$WorkingDirectory,$OutputEncoding)
                if ($Program -cne 'offline-git.exe' -or 
                    ($Arguments[2..7] -join ' ') -cne '-c core.fsmonitor=false ls-files -z --stage --' -or
                    $EnvironmentVariables.GIT_OPTIONAL_LOCKS -cne '0' -or $Arguments[1] -cne $WorkingDirectory) {
                    throw 'Unexpected Git command in tracked-files fixture.'
                }
                $hash = 'a' * 40
                $records = "100644 $hash 0`t.gitignore`0" + "100644 $hash 0`tnested/doc.md`0" +
                    "100755 $hash 0`tentry.sh`0" + "100644 $hash 0`tdeleted.txt`0" +
                    "100644 $hash 0`t.env`0" + "100644 $hash 0`tnested/.git/config`0"
                [pscustomobject]@{ Code=0; StdOut=$records }
            }
        }
        $indexBefore = (Get-FileHash -LiteralPath (Join-Path $source '.git\index')).Hash
        $headBefore = [IO.File]::ReadAllText((Join-Path $source '.git\HEAD'))
        $reviewTemp = New-CnatReviewTempDirectory
        $script:outboundRepoCalls = 0
        $outbound = {
            param($arguments)
            $script:outboundRepoCalls++
            $result = @{ decision='allow'; entity_mappings=@(); replacements=@(); summary='' }
            if ($arguments[-1] -match 'Fixture Name') {
                $result.decision = 'rewrite'
                $result.entity_mappings = @(@{ original='Fixture Name'; replacement='Neutral Name'; category='person' })
            }
            [pscustomobject]@{ Code=0; StdOut=(ConvertTo-Json -Depth 7 -Compress -InputObject @{
                status='SUCCESS'; structured_output=$result
            }) }
        }
        $script:repoVmCalls = [Collections.Generic.List[object]]::new()
        $repoPushVm = {
            param($arguments)
            $script:repoVmCalls.Add($arguments)
            if ($arguments[0] -ceq 'CopyFileFromHostToGuest') {
                $script:exportZip = $arguments[1]
                $script:exportHash = (Get-FileHash -LiteralPath $arguments[1]).Hash
                $script:exportEntries = @{}
                $zip = [IO.Compression.ZipFile]::OpenRead($arguments[1])
                try {
                    foreach ($entry in $zip.Entries) {
                        $reader = [IO.StreamReader]::new($entry.Open())
                        try {
                            $script:exportEntries[$entry.FullName] = @{
                                Text=$reader.ReadToEnd(); Date=$entry.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                                Mode=$entry.ExternalAttributes -shr 16 -band 511
                            }
                        } finally { $reader.Dispose() }
                    }
                } finally { $zip.Dispose() }
            }
        }
        try {
            $inspector = New-CnatAgyInspector -TempDir $reviewTemp -AgyRunner $outbound -VaultPath $vault -Model 'fixture/model'
            $push = @{ Alias='fixture-repo'; SourceDir=$source; Inspector=$inspector; VmRunner=$repoPushVm }
            $result = Invoke-CnatRepoPush @push
            Assert-Pass 'repo push emits only sanitized tracked working-tree files with normalized ZIP timestamps' (
                $result.GuestRepo -ceq '/home/dev/work/fixture-repo' -and $result.FileCount -eq 3 -and
                $script:outboundRepoCalls -eq 3 -and
                (($script:exportEntries.Keys | Sort-Object) -join '|') -ceq '.gitignore|entry.sh|nested/doc.md' -and
                $script:exportEntries['nested/doc.md'].Text -ceq 'hello Neutral Name' -and $script:exportEntries['entry.sh'].Mode -eq 493 -and
                -not @($script:exportEntries.Values | Where-Object { $_.Date -cne '2026-01-01 00:00:00' }).Count
            )
            $zipOnGuest = $script:repoVmCalls[0][2]
            $init = $script:repoVmCalls[1][-1]
            Assert-Pass 'repo push uses VMCI and initializes a neutral baseline with a default no-replace guard' (
                $script:repoVmCalls.Count -eq 3 -and $zipOnGuest -cmatch '^/tmp/cnat_repo_[a-f0-9]{32}\.zip$' -and
                $init -match 'Dev' -and $init -match 'dev@example\.test' -and $init -match '2026-01-01T00:00:00Z' -and
                $init -match 'refs/cnat/baseline' -and $init -match 'Initial workspace baseline' -and
                $init -match 'Guest workspace requires native ext4' -and $init.EndsWith("'no'") -and
                $script:repoVmCalls[2][-1].Contains($zipOnGuest) -and -not [IO.File]::Exists($script:exportZip)
            )
            $firstHash = $script:exportHash
            $script:repoVmCalls.Clear()
            $null = Invoke-CnatRepoPush @push -Force
            Assert-Pass 'repo push is byte deterministic and passes force explicitly' (
                $script:exportHash -ceq $firstHash -and $script:repoVmCalls[1][-1].EndsWith("'yes'")
            )
            $null = Invoke-CnatRepoPush @push -IncludeUntracked -AllowSensitive
            Assert-Pass 'repo push can include untracked files while always excluding dotenv and Git metadata' (
                $script:exportEntries.Count -eq 4 -and $script:exportEntries.ContainsKey('untracked.txt') -and
                -not $script:exportEntries.ContainsKey('.env') -and -not @($script:exportEntries.Keys -match '\.git/').Count
            )
            Assert-Pass 'repo push leaves the host worktree, HEAD, and index untouched' (
                (Get-FileHash -LiteralPath (Join-Path $source '.git\index')).Hash -ceq $indexBefore -and
                [IO.File]::ReadAllText((Join-Path $source '.git\HEAD')) -ceq $headBefore -and
                [IO.File]::ReadAllText((Join-Path $source 'nested\doc.md')) -ceq 'hello Fixture Name'
            )
            $blockedInspector = New-CnatAgyInspector -TempDir $reviewTemp -VaultPath $vault -Model 'fixture/model' -AgyRunner {
                param($arguments)
                $decision = if ($arguments[-1] -match 'printf ok') { 'block' } else { 'allow' }
                [pscustomobject]@{ Code=0; StdOut=(ConvertTo-Json -Depth 6 -Compress -InputObject @{
                    status='SUCCESS'; structured_output=@{decision=$decision; entity_mappings=@(); replacements=@(); summary=''}
                }) }
            }
            $push.Inspector = $blockedInspector
            $script:repoVmCalls.Clear()
            $notifications = $script:inboundToasts.Count
            Assert-Rejected 'one blocked outbound repo file aborts the whole export' { Invoke-CnatRepoPush @push } 'outbound inspector'
            Assert-Pass 'outbound-blocked repo push notifies once and makes no VMCI calls' (
                $script:repoVmCalls.Count -eq 0 -and $script:inboundToasts.Count -eq ($notifications+1)
            )
            Assert-Rejected 'repo push enforces the file count before VMCI' { Invoke-CnatRepoPush @push -MaxFiles 1 } 'MaxFiles'
            Assert-Rejected 'repo push enforces the byte budget before VMCI' { Invoke-CnatRepoPush @push -MaxTotalBytes 1 } 'byte limit'
            Assert-Pass 'repo size and count rejection use zero VMCI calls' ($script:repoVmCalls.Count -eq 0)
        } finally { Remove-CnatReviewTempDirectory $reviewTemp }

        $repoPullVm = {
            param($arguments)
            $script:repoVmCalls.Add($arguments)
            if ($arguments[0] -ceq 'CopyFileFromGuestToHost') {
                $script:inboundStaged = $arguments[2]
                [IO.File]::WriteAllBytes($arguments[2],$script:inboundFixtureBytes)
            }
        }
        $import = @{ Alias='fixture-repo'; OutPatchPath=(Join-Path $inbox 'changes.patch'); AuditOptions=$auditOptions
            VmRunner=$repoPullVm; VaultPath=$vault }
        Assert-Rejected 'repo pull requires a patch output before VMCI' {
            Invoke-CnatRepoPull -Alias $import.Alias -OutPatchPath (Join-Path $inbox 'file.txt') -VmRunner $repoPullVm
        } '\.patch output'
        Assert-Rejected 'repo pull rejects a patch output inside host Git metadata before VMCI' {
            Invoke-CnatRepoPull -Alias $import.Alias -OutPatchPath (Join-Path $source '.git\file.patch') -VmRunner $repoPullVm
        } 'version-control metadata'
        Assert-Pass 'invalid repo pull destinations make zero VMCI calls' ($script:repoVmCalls.Count -eq 0)
        $script:inboundFixtureBytes = $encoding.GetBytes("diff --git a/doc.md b/doc.md`n--- a/doc.md`n+++ b/doc.md`n@@ -0,0 +1 @@`n+ProxyServer`n")
        $notifications = $script:inboundToasts.Count
        Assert-Rejected 'repo pull blocks a poisoned diff before publishing' { Invoke-CnatRepoPull @import } 'Inbound threat detected'
        Assert-Pass 'repo pull block leaves no patch and cleans host and guest staging' (
            -not [IO.File]::Exists($import.OutPatchPath) -and -not [IO.File]::Exists($script:inboundStaged) -and
            $script:repoVmCalls.Count -eq 3 -and $script:repoVmCalls[2][-1].Contains($script:repoVmCalls[1][1]) -and
            $script:inboundToasts.Count -eq ($notifications+1)
        )
        $script:repoVmCalls.Clear()
        $script:inboundFixtureBytes = $encoding.GetBytes("diff --git a/doc.md b/doc.md`n--- a/doc.md`n+++ b/doc.md`n@@ -0,0 +1 @@`n+Neutral Name`n")
        $result = Invoke-CnatRepoPull @import -Restore
        Assert-Pass 'repo pull uses a temporary Git index and publishes a restored, audited patch' (
            $result.Allowed -and [IO.File]::ReadAllText($import.OutPatchPath).Contains('+Fixture Name') -and
            $script:repoVmCalls[0][-1] -match 'GIT_INDEX_FILE' -and $script:repoVmCalls[0][-1] -match 'add -N -A' -and
            $script:repoVmCalls[0][-1] -match 'refs/cnat/baseline' -and $script:repoVmCalls[0][-1] -match 'diff --no-ext-diff'
        )
        foreach ($verb in 'pull','audit-in','repo') {
            $route = Resolve-CnatCliRoute @($verb,'fixture')
            Assert-Pass "CLI reserves $verb as a host-side command" ($route.Command -ceq $verb -and $route.Args[0] -ceq 'fixture')
        }
    }

    # The TUI fixture uses local files, a mock guest runner, and a randomly named real pipe.
    $tuiRoot = Join-Path $privateDir 'TUI fixture'
    $tuiPaths = Get-CnatTuiStatePaths $tuiRoot
    Assert-Pass 'TUI state paths stay under the supplied root' (
        $tuiPaths.PrivateKey -ceq (Join-Path $tuiRoot 'ssh\id_ed25519') -and
        $tuiPaths.RelayHashFile -ceq ($tuiPaths.RelayExe + '.sha256') -and
        $tuiPaths.PipePath -ceq '\\.\pipe\cnat-work-ssh'
    )

    $editorPath = Join-Path $tuiRoot 'work.vmx'
    $vmxOriginal = "# fixture" + [Environment]::NewLine + 'displayName = "Workstation"' + [Environment]::NewLine
    [void][IO.Directory]::CreateDirectory($tuiRoot)
    [IO.File]::WriteAllText($editorPath,$vmxOriginal)
    Assert-Rejected 'serial VMX editor refuses a running workstation' {
        Set-CnatWorkSerialPipe -VmxPath $editorPath -RunningQuery { $editorPath.ToUpperInvariant() }
    } 'Power off'
    Assert-Pass 'serial VMX running refusal preserves the file and creates no backup' (
        [IO.File]::ReadAllText($editorPath) -ceq $vmxOriginal -and -not [IO.File]::Exists("$editorPath.cnat-bak")
    )
    $savedVmx = Join-Path $tuiRoot 'saved.vmx'
    [IO.File]::WriteAllText($savedVmx,$vmxOriginal + 'checkpoint.vmState = "saved.vmss"')
    Assert-Rejected 'serial VMX editor refuses a suspended workstation' {
        Set-CnatWorkSerialPipe -VmxPath $savedVmx -RunningQuery {}
    } 'Power off'
    $lockedVmx = Join-Path $tuiRoot 'locked.vmx'
    [IO.File]::WriteAllText($lockedVmx,$vmxOriginal)
    [void][IO.Directory]::CreateDirectory("$lockedVmx.lck")
    [IO.File]::WriteAllText((Join-Path "$lockedVmx.lck" 'M11111.lck'), "uuid=test 999999-134400000000000000(vmware-vmx.exe) 1 X")
    Assert-Rejected 'serial VMX editor refuses non-UI or stale VMX lock directories' {
        Set-CnatWorkSerialPipe -VmxPath $lockedVmx -RunningQuery {}
    } 'Power off'
    Remove-Item -LiteralPath "$lockedVmx.lck" -Recurse -Force
    $null = Set-CnatWorkSerialPipe -VmxPath $editorPath -RunningQuery {}
    $serialMap = Get-CnatVmxMap $editorPath
    Assert-Pass 'serial VMX editor adds the exact six Named Pipe entries and keeps other lines' (
        [IO.File]::ReadAllText($editorPath).StartsWith($vmxOriginal,[StringComparison]::Ordinal) -and
        $serialMap.Count -eq 7 -and $serialMap['serial0.present'] -ceq 'TRUE' -and
        $serialMap['serial0.fileType'] -ceq 'pipe' -and $serialMap['serial0.fileName'] -ceq $tuiPaths.PipePath -and
        $serialMap['serial0.pipe.endPoint'] -ceq 'server' -and $serialMap['serial0.tryNoRxLoss'] -ceq 'TRUE' -and
        $serialMap['serial0.yieldOnMsrRead'] -ceq 'TRUE'
    )
    $null = Set-CnatWorkSerialPipe -VmxPath $editorPath -RunningQuery {}
    $null = Set-CnatWorkSerialPipe -VmxPath $editorPath -Disable -RunningQuery {}
    Assert-Pass 'serial VMX disable preserves the first backup and leaves no temp files' (
        [IO.File]::ReadAllText($editorPath) -ceq $vmxOriginal -and
        [IO.File]::ReadAllText("$editorPath.cnat-bak") -ceq $vmxOriginal -and
        @(Get-ChildItem $tuiRoot -Filter 'cnat-serial-*.tmp').Count -eq 0
    )
    [IO.File]::AppendAllText($editorPath,'serial1.present = "TRUE"' + [Environment]::NewLine)
    $invalidBefore = [IO.File]::ReadAllText($editorPath)
    Assert-Rejected 'serial VMX editor refuses to publish a second active port' {
        Set-CnatWorkSerialPipe -VmxPath $editorPath -RunningQuery {}
    } 'zero-port Named Pipe policy'
    Assert-Pass 'serial policy rejection leaves the current VMX and backup intact' (
        [IO.File]::ReadAllText($editorPath) -ceq $invalidBefore -and
        [IO.File]::ReadAllText("$editorPath.cnat-bak") -ceq $vmxOriginal -and
        @(Get-ChildItem $tuiRoot -Filter 'cnat-serial-*.tmp').Count -eq 0
    )

    $relayPath = Build-CnatPipeRelay -OutExe $tuiPaths.RelayExe
    $sourceHash = (Get-FileHash (Join-Path $PSScriptRoot 'cnat_pipe_relay.cs') -Algorithm SHA256).Hash
    Assert-Pass 'relay compiles with Framework csc and publishes the source hash' (
        [IO.File]::Exists($relayPath) -and [IO.File]::ReadAllText($tuiPaths.RelayHashFile).Trim() -ceq $sourceHash
    )
    $stamp = [datetime]::UtcNow.AddDays(-2)
    [IO.File]::SetLastWriteTimeUtc($relayPath,$stamp)
    $stamp = [IO.File]::GetLastWriteTimeUtc($relayPath)
    $cached = Build-CnatPipeRelay -OutExe $relayPath
    Assert-Pass 'matching relay hash skips recompilation' (
        $cached -ceq $relayPath -and [IO.File]::GetLastWriteTimeUtc($relayPath) -eq $stamp
    )
    $null = Build-CnatPipeRelay -OutExe $relayPath -Force
    Assert-Pass 'forced relay build replaces the executable and removes intermediate files' (
        [IO.File]::GetLastWriteTimeUtc($relayPath) -ne $stamp -and
        @(Get-ChildItem $tuiPaths.BinDir -Filter 'cnat-relay-*').Count -eq 0
    )
    foreach ($badArgs in @(
        ,@('--pipe','..\bad')
        ,@('--pipe','bad..pipe')
        ,@('--connect-timeout-ms','99')
        ,@('--ready-timeout-ms','60001')
        ,@('--pipe')
    )) {
        $invalid = Invoke-CnatNative $relayPath $badArgs 5
        Assert-Pass "relay rejects invalid arguments ($($badArgs -join ' ')) on stderr" (
            $invalid.Code -ne 0 -and -not $invalid.StdOut -and $invalid.StdErr.StartsWith('[cnat-pipe-relay]')
        )
    }

    $relayServer = {
        param($server,[string]$mode,[byte[]]$expected,[byte[]]$incoming)
        function Write-Frame([byte]$Type,[byte[]]$Bytes = @()) {
            $wire = [Collections.Generic.List[byte]]::new()
            $wire.Add(0xc0)
            $wire.Add($Type)
            foreach ($byte in $Bytes) {
                switch ($byte) {
                    0xc0 { $wire.Add(0xdb); $wire.Add(0xdc) }
                    0xdb { $wire.Add(0xdb); $wire.Add(0xdd) }
                    default { $wire.Add($byte) }
                }
            }
            $wire.Add(0xc0)
            $server.Write($wire.ToArray(),0,$wire.Count)
        }
        function Read-Frame {
            $data = [Collections.Generic.List[byte]]::new()
            $inside = $false
            while (($byte = $server.ReadByte()) -ge 0) {
                if ($byte -eq 0xc0) {
                    if ($data.Count) { return ,$data.ToArray() }
                    $inside = $true
                } elseif ($inside) {
                    if ($byte -eq 0xdb) {
                        switch ($server.ReadByte()) {
                            0xdc { $byte = 0xc0 }
                            0xdd { $byte = 0xdb }
                            default { throw 'Bad escape received from relay.' }
                        }
                    }
                    $data.Add([byte]$byte)
                }
            }
            throw 'Unexpected relay disconnect.'
        }
        $server.WaitForConnection()
        $garbage = [byte[]]@(0x02,0xfe,0xdb,0xc0,0x02,0xdb,0x00,0xc0)
        if ($mode -eq 'echo') { $garbage = [byte[]]((@(0xfe) * 17000) + $garbage) }
        $server.Write($garbage,0,$garbage.Length)
        $open = Read-Frame
        if ($open.Length -ne 9 -or $open[0] -ne 1) { throw 'Missing OPEN session ID.' }
        $session = [byte[]]$open[1..8]
        $stale = [byte[]]$session.Clone()
        $stale[0] = $stale[0] -bxor 1
        Write-Frame 2 $stale
        Write-Frame 3 ([byte[]]@(0x53,0x54,0x41,0x4c,0x45))
        if ($mode -eq 'timeout') {
            if ($server.ReadByte() -ne -1) { throw 'Relay sent data before matching READY.' }
            return
        }
        $ping = [byte[]]@(0,0xdb,0xc0)
        Write-Frame 5 $ping
        $pong = Read-Frame
        if ([Convert]::ToBase64String($pong) -cne [Convert]::ToBase64String([byte[]](@(6) + $ping))) {
            throw 'Missing PONG during handshake.'
        }
        Write-Frame 2 $session

        if ($mode -eq 'disconnect') {
            $server.Disconnect()
            return
        }
        if ($mode -in 'duplex','blocked-close') {
            # Let the client fill its 1-KiB pipe while the server deliberately withholds reads.
            # PING must not stall the client's reader behind its outstanding DATA write.
            Start-Sleep -Milliseconds 250
            Write-Frame 5 $ping
            $sent = 0
            foreach ($size in 43,1500,16,512) {
                Write-Frame 3 ([byte[]]$incoming[$sent..($sent + $size - 1)])
                $sent += $size
            }
            if ($mode -eq 'blocked-close') {
                Write-Frame 4
                return
            }
            while ($sent -lt $incoming.Length) {
                $take = [Math]::Min(4093,$incoming.Length - $sent)
                Write-Frame 3 ([byte[]]$incoming[$sent..($sent + $take - 1)])
                $sent += $take
            }
        }
        Write-Frame 42 ([byte[]]@(1,2,3))
        $received = [IO.MemoryStream]::new()
        try {
            $pongSeen = $mode -ne 'duplex'
            while ($received.Length -lt $expected.Length -or -not $pongSeen) {
                $frame = Read-Frame
                if ($mode -eq 'duplex' -and -not $pongSeen -and $frame[0] -eq 6) {
                    if ([Convert]::ToBase64String($frame) -cne [Convert]::ToBase64String([byte[]](@(6) + $ping))) {
                        throw 'Unexpected PONG during bidirectional transfer.'
                    }
                    $pongSeen = $true
                } else {
                    if ($frame[0] -ne 3 -or $frame.Length -lt 2 -or $frame.Length -gt 4097) { throw 'Invalid relay DATA frame.' }
                    $received.Write($frame,1,$frame.Length - 1)
                    if ($received.Length -gt $expected.Length) { throw 'Unexpected extra relay bytes.' }
                    if ($mode -eq 'echo') { Write-Frame 3 ([byte[]]$frame[1..($frame.Length - 1)]) }
                }
            }
            if ([Convert]::ToBase64String($received.ToArray()) -cne [Convert]::ToBase64String($expected)) {
                throw 'Relay changed the bytes sent to the server.'
            }
        } finally { $received.Dispose() }
        if ($mode -eq 'eof') {
            $close = Read-Frame
            if ($close.Length -ne 1 -or $close[0] -ne 4) { throw 'Relay did not send CLOSE after the final stdin bytes.' }
            Write-Frame 3 $incoming
        }
        Write-Frame 4
    }
    $unit = [byte[]](@(0,0xc0,0xdb,0xdc,0xdd,13,10,255) + [Text.Encoding]::UTF8.GetBytes('全屏终端'))
    $binary = [byte[]]($unit * 2048)
    $outbound = [byte[]]::new(192 * 1024)
    $inbound = [byte[]]::new(160 * 1024)
    $random = [Random]::new(7421)
    $random.NextBytes($outbound)
    $random.NextBytes($inbound)
    # Include the SSH banner and every byte value around NEWKEYS and SERVICE_REQUEST.
    [Text.Encoding]::ASCII.GetBytes("SSH-2.0-OpenSSH_for_Windows_9.5" + [char]13 + [char]10).CopyTo($outbound,0)
    ([byte[]](0..255)).CopyTo($outbound,33 + 1500 + 16)
    ([byte[]](0..255)).CopyTo($inbound,43 + 1500 + 16)
    foreach ($mode in 'echo','duplex','blocked-close','eof','disconnect','timeout') {
        $toGuest = if ($mode -in 'duplex','blocked-close') { $outbound }
            elseif ($mode -eq 'eof') { $unit } else { $binary }
        $fromGuest = if ($mode -in 'duplex','blocked-close') { $inbound } else { $unit }
        $pipeName = 'cnat-test-' + [Guid]::NewGuid().ToString('N')
        $server = [IO.Pipes.NamedPipeServerStream]::new(
            $pipeName,[IO.Pipes.PipeDirection]::InOut,1,[IO.Pipes.PipeTransmissionMode]::Byte,[IO.Pipes.PipeOptions]::Asynchronous,1024,1024)
        $worker = [PowerShell]::Create()
        $process = [Diagnostics.Process]::new()
        $bytes = [IO.MemoryStream]::new()
        $started = $null
        $launched = $false
        try {
            if ($mode -eq 'echo') { Assert-Pass 'live pipe probe detects the isolated Named Pipe' (Test-CnatTuiPipe $pipeName) }
            $null = $worker.AddScript($relayServer.ToString()).AddArgument($server).AddArgument($mode).AddArgument([byte[]]$toGuest).AddArgument([byte[]]$fromGuest)
            $started = $worker.BeginInvoke()
            $process.StartInfo.FileName = $relayPath
            $process.StartInfo.Arguments = "--pipe $pipeName --connect-timeout-ms 5000 --ready-timeout-ms " +
                $(if ($mode -eq 'timeout') { '450' } else { '5000' })
            $process.StartInfo.UseShellExecute = $false
            $process.StartInfo.CreateNoWindow = $true
            $process.StartInfo.RedirectStandardInput = $true
            $process.StartInfo.RedirectStandardOutput = $true
            $process.StartInfo.RedirectStandardError = $true
            $launched = $process.Start()
            $read = $process.StandardOutput.BaseStream.CopyToAsync($bytes)
            $errorText = $process.StandardError.ReadToEndAsync()
            $write = $null
            if ($mode -in 'echo','duplex','blocked-close') {
                $write = $process.StandardInput.BaseStream.WriteAsync($toGuest,0,$toGuest.Length)
            } elseif ($mode -eq 'eof') {
                $process.StandardInput.BaseStream.Write($toGuest,0,$toGuest.Length)
                $process.StandardInput.Close()
            }
            if (-not $process.WaitForExit(15000) -or -not $read.Wait(2000) -or -not $errorText.Wait(2000)) {
                throw "Named Pipe relay test did not finish ($mode)."
            }
            if ($write -and $mode -ne 'blocked-close' -and -not $write.Wait(2000)) { throw 'Timed out writing fixture stdin.' }
            if ($mode -eq 'blocked-close' -and $write -and -not $write.IsCompleted) {
                $null = ([IAsyncResult]$write).AsyncWaitHandle.WaitOne(2000)
            }
            if (-not $started.AsyncWaitHandle.WaitOne(3000)) { throw "Named Pipe fixture did not finish ($mode)." }
            $null = $worker.EndInvoke($started)
            if ($worker.HadErrors) { throw "Named Pipe fixture failed ($mode): $($worker.Streams.Error[0])" }
            if ($mode -eq 'echo') {
                Assert-Pass 'compiled relay resynchronizes and exchanges binary SSH bytes before remote CLOSE' (
                    $process.ExitCode -eq 0 -and -not $errorText.Result -and
                    [Convert]::ToBase64String($bytes.ToArray()) -ceq [Convert]::ToBase64String($binary)
                )
            } elseif ($mode -eq 'duplex') {
                Assert-Pass 'compiled relay preserves 352 KiB of simultaneous binary traffic with 1-KiB pipe buffers' (
                    $process.ExitCode -eq 0 -and -not $errorText.Result -and
                    [Convert]::ToBase64String($bytes.ToArray()) -ceq [Convert]::ToBase64String($inbound)
                )
            } elseif ($mode -eq 'blocked-close') {
                $prefix = [byte[]]$inbound[0..2070]
                Assert-Pass 'remote CLOSE cancels a blocked pipe write and exits with stdin still open' (
                    $process.ExitCode -eq 0 -and -not $errorText.Result -and $write.IsFaulted -and
                    [Convert]::ToBase64String($bytes.ToArray()) -ceq [Convert]::ToBase64String($prefix)
                )
            } elseif ($mode -eq 'eof') {
                Assert-Pass 'stdin EOF sends final DATA and CLOSE, then drains the peer response' (
                    $process.ExitCode -eq 0 -and -not $errorText.Result -and
                    [Convert]::ToBase64String($bytes.ToArray()) -ceq [Convert]::ToBase64String($unit)
                )
            } elseif ($mode -eq 'timeout') {
                Assert-Pass 'compiled relay times out on stale READY without writing any stdout' (
                    $process.ExitCode -ne 0 -and $bytes.Length -eq 0 -and $errorText.Result -match 'did not acknowledge'
                )
            } else {
                Assert-Pass "compiled relay exits cleanly on $mode" (
                    $process.ExitCode -eq 0 -and -not $errorText.Result -and $bytes.Length -eq 0
                )
            }
        } finally {
            if ($launched -and -not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(2000) }
            $server.Dispose()
            $worker.Dispose()
            $process.Dispose()
            $bytes.Dispose()
        }
    }
    Assert-Pass 'live pipe probe returns false for a missing pipe' (-not (Test-CnatTuiPipe $pipeName))

    $keys = Initialize-CnatTuiKeypair -SshDir $tuiPaths.SshDir
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    function Test-FixtureUserOnlyAcl($acl) {
        $rules = @($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]))
        $acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and $rules[0].IdentityReference -eq $sid -and
            $rules[0].FileSystemRights -eq 'FullControl' -and $rules[0].AccessControlType -eq 'Allow'
    }
    Assert-Pass 'CNAT creates an isolated Ed25519 keypair and protects its directory and private key' (
        $keys.PublicKeyText -cmatch '^ssh-ed25519 [A-Za-z0-9+/=]+ cnat-local-pipe$' -and
        [IO.File]::Exists($tuiPaths.PrivateKey) -and [IO.File]::Exists($tuiPaths.PublicKey) -and
        (Test-FixtureUserOnlyAcl ([IO.Directory]::GetAccessControl($tuiPaths.SshDir))) -and
        (Test-FixtureUserOnlyAcl ([IO.File]::GetAccessControl($keys.PrivateKey)))
    )
    [IO.File]::Delete($keys.PublicKey)
    Assert-Pass 'CNAT recovers a missing public key without rotating the private key' (
        (Initialize-CnatTuiKeypair -SshDir $tuiPaths.SshDir).PublicKeyText -ceq $keys.PublicKeyText -and
        [IO.File]::Exists($keys.PublicKey)
    )
    $rotated = Initialize-CnatTuiKeypair -SshDir $tuiPaths.SshDir -Force
    Assert-Pass 'CNAT force rotates its isolated Ed25519 key' ($rotated.PublicKeyText -cne $keys.PublicKeyText)
    Initialize-CnatTuiVixType
    Assert-Pass 'guest provisioning VIX interop builds offline' ($null -ne ('CnatVixGuest' -as [type]))

    $hostKey = ($rotated.PublicKeyText -split ' ',3)[0..1] -join ' '
    $outputs = @{ out="package output`nHOST_PUBKEY=$hostKey fixture`n"; err=''; rc='0' }
    $calls.Clear()
    $pushed.Clear()
    $tuiPassword = 'sk-proj-fixtureABCDEFGHIJKLMNOPQRSTUVWXYZabcdef1234567890'
    $null = Install-CnatGuestTui -PublicKeyText $keys.PublicKeyText -KnownHostsPath $tuiPaths.KnownHosts -WorkPass $tuiPassword -VmRunner $runner
    Assert-Pass 'guest provisioning pins a verified host key with a user-only ACL' (
        [IO.File]::ReadAllText($tuiPaths.KnownHosts) -ceq "cnat-work $hostKey`n" -and
        (Test-FixtureUserOnlyAcl ([IO.File]::GetAccessControl($tuiPaths.KnownHosts)))
    )
    $provisionStdinPath = @($pushed.Keys | Where-Object { $_ -like '*.in' })[0]
    $provisionScriptPath = @($pushed.Keys | Where-Object { $_ -like '*.sh' })[0]
    $provisionScript = $utf8.GetString($pushed[$provisionScriptPath].Bytes)
    Assert-Pass 'guest sudo password uses stdin only, including values that resemble secrets' (
        $utf8.GetString($pushed[$provisionStdinPath].Bytes) -ceq "$tuiPassword`n" -and
        -not $provisionScript.Contains($tuiPassword) -and
        ($calls | ConvertTo-Json -Depth 6 -Compress) -notmatch [regex]::Escape($tuiPassword) -and
        $provisionScript.Contains("'/usr/bin/sudo'") -and
        $provisionScript.Contains("'-k' '-S'") -and
        -not [IO.File]::Exists($pushed[$provisionStdinPath].Host) -and $calls[-1][-1].Contains($provisionStdinPath)
    )
    Assert-Pass 'guest installer masks SSH before apt and verifies listening sockets' (
        $provisionScript.IndexOf('systemctl mask ssh.service ssh.socket') -ge 0 -and
        $provisionScript.IndexOf('systemctl mask ssh.service ssh.socket') -lt $provisionScript.IndexOf('apt-get install') -and
        $provisionScript -match 'systemctl disable --now .{1,24}unit' -and $provisionScript -match 'ss -H -ltunp' -and
        $provisionScript.Contains('sshd -t -f /etc/ssh/sshd_cnat_pipe.conf') -and $provisionScript -match 'enable --now cnat-serial-sshd.service'
    )
    Assert-Rejected 'guest provisioning refuses a malformed public key without guest access' {
        Install-CnatGuestTui -PublicKeyText "ssh-ed25519 abc`ncommand" -KnownHostsPath $tuiPaths.KnownHosts -VmRunner { throw 'Unexpected guest access.' }
    } 'OpenSSH Ed25519'
    $outputs.out = "HOST_PUBKEY=$hostKey`nHOST_PUBKEY=$hostKey`n"
    Assert-Rejected 'guest provisioning rejects ambiguous host key observations' {
        Install-CnatGuestTui -PublicKeyText $keys.PublicKeyText -KnownHostsPath $tuiPaths.KnownHosts -WorkPass $tuiPassword -VmRunner $runner
    } 'single Ed25519 host key'
    $outputs.out = 'HOST_PUBKEY=ssh-ed25519 AAAA'
    Assert-Rejected 'guest provisioning rejects a base64 blob without an Ed25519 wire key' {
        Install-CnatGuestTui -PublicKeyText $keys.PublicKeyText -KnownHostsPath $tuiPaths.KnownHosts -WorkPass $tuiPassword -VmRunner $runner
    } 'invalid Ed25519 host key'
    Assert-Pass 'failed guest evidence preserves the pinned host key' (
        [IO.File]::ReadAllText($tuiPaths.KnownHosts) -ceq "cnat-work $hostKey`n"
    )

    $guestPython = Get-CnatGuestSerialSshdPython
    $guestSshd = Get-CnatGuestSshdConfig
    Assert-Pass 'guest daemon config is inetd-only and uses POSIX pipes and nonblocking serial I/O' (
        -not $guestPython.Contains("`r") -and $guestPython -match 'selectors\.DefaultSelector' -and
        $guestPython -match '"/usr/sbin/sshd", "-i", "-e"' -and $guestPython -match 'stdin=subprocess.PIPE, stdout=subprocess.PIPE' -and
        $guestPython -match 'os\.O_NONBLOCK' -and $guestPython -match 'HIGH_WATER|MAX_DATA' -and $guestPython -match 'termios.TCIOFLUSH'
    )
    foreach ($option in 'PermitRootLogin no','AllowUsers dev','PubkeyAuthentication yes','PasswordAuthentication no',
        'KbdInteractiveAuthentication no','AllowTcpForwarding no','AllowStreamLocalForwarding no','AllowAgentForwarding no',
        'X11Forwarding no','PermitTunnel no','GatewayPorts no') {
        Assert-Pass "guest SSH enforces $option" (($guestSshd -split '\n') -ccontains $option)
    }
    Assert-Pass 'guest SSH config has no network binding, environment acceptance, or SFTP subsystem' (
        -not $guestSshd.Contains("`r") -and $guestSshd -notmatch '(?im)^(?:Port|ListenAddress|Subsystem|AcceptEnv)\s'
    )
    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($python -and $python.Source -notlike '*\Microsoft\WindowsApps\*') {
        $pythonFile = Join-Path $tuiRoot 'guest_serial.py'
        [IO.File]::WriteAllText($pythonFile,$guestPython,$utf8)
        $pythonCheck = @'
import ast, pathlib, sys, time, types
tree = ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf8"))
tree.body = [node for node in tree.body if isinstance(node, (ast.Assign, ast.ClassDef, ast.FunctionDef))]
scope = {"time": time}
exec(compile(tree, sys.argv[1], "exec"), scope)
encode, Decoder = scope["encode"], scope["Decoder"]
old = b"\x02\xdb\x99\xc0"
payload = b"\x00\xc0\xdb\xdc\xdd\r\n" + "CNAT".encode()
wire = encode(3, payload)
decoder = Decoder()
assert list(decoder.feed(old + wire[:4])) == []
assert list(decoder.feed(wire[4:])) == [(3, payload)]
assert list(decoder.feed(encode(3, b"x" * 65536) + encode(5))) == [(5, b"")]
payload = bytes(range(256)) * 32
relay = scope["Relay"](None, None)
relay.child = types.SimpleNamespace(stdin=types.SimpleNamespace(closed=False))
for kind, data in relay.decoder.feed(encode(3, payload) + encode(4)):
    relay.receive(kind, data)
assert relay.to_child == payload and relay.close_deadline is not None
relay.receive(3, b"after close")
assert relay.to_child == payload
'@
        $check = Invoke-CnatNative $python.Source @('-I','-B','-c',$pythonCheck,$pythonFile)
        Assert-Pass 'guest Python preserves every byte and queues EOF after final DATA' ($check.Code -eq 0)
    } else {
        Write-Warning 'python.exe is unavailable. Guest Python execution checks require Python 3 on PATH.'
    }

    $sshFixture = @{ RelayExe=$relayPath; PrivateKey=$tuiPaths.PrivateKey; KnownHosts=$tuiPaths.KnownHosts }
    $sshArgs = Build-CnatSshCommandArgs @sshFixture -Workdir "/home/dev/team's files" -SessionName 'work_2'
    Assert-Pass 'TUI SSH ignores user config and pins an explicit key and host' (
        $sshArgs[0] -ceq '-F' -and $sshArgs[1] -ceq 'NUL' -and $sshArgs[3] -ceq $tuiPaths.PrivateKey -and
        $sshArgs -ccontains 'IdentitiesOnly=yes' -and $sshArgs -ccontains 'StrictHostKeyChecking=yes' -and
        $sshArgs -ccontains 'BatchMode=yes' -and $sshArgs -ccontains 'GlobalKnownHostsFile=NUL' -and $sshArgs -ccontains 'IdentityAgent=none'
    )
    Assert-Pass 'TUI SSH uses a local ProxyCommand with forwarding disabled and a PTY' (
        $sshArgs -ccontains 'ForwardAgent=no' -and $sshArgs -ccontains 'ForwardX11=no' -and
        $sshArgs -ccontains 'ClearAllForwardings=yes' -and $sshArgs -ccontains '-t' -and
        $sshArgs -ccontains ('ProxyCommand="' + $relayPath + '" --pipe cnat-work-ssh') -and
        $sshArgs[-2] -ceq 'dev@cnat-work'
    )
    Assert-Pass 'tmux launch quotes the guest workdir and uses the neutral environment' (
        $sshArgs[-1].StartsWith("cd '/home/dev/team'\''s files' && exec /usr/bin/env -i ") -and
        $sshArgs[-1] -like '*LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 TERM=xterm-256color*tmux new-session -A -s work_2'
    )
    Assert-Pass 'Claude launch supports tmux and direct shells' (
        (Build-CnatSshCommandArgs @sshFixture -LaunchClaude)[-1] -like '*tmux new-session -A -s cnat*claude*' -and
        (Build-CnatSshCommandArgs @sshFixture -NoTmux -LaunchClaude -ExtraCommand 'prompt with spaces')[-1].EndsWith("'claude' 'prompt with spaces'") -and
        (Build-CnatSshCommandArgs @sshFixture -NoTmux)[-1].EndsWith('bash -l')
    )
    Assert-Rejected 'TUI SSH rejects invalid session names' { Build-CnatSshCommandArgs @sshFixture -SessionName 'a;id' } 'Invalid tmux'
    Assert-Rejected 'TUI SSH rejects non-guest directories' { Build-CnatSshCommandArgs @sshFixture -Workdir 'C:\Users\fixture' } 'absolute Linux path'
    Assert-Rejected 'TUI SSH rejects nonlocal pipe syntax' { Build-CnatSshCommandArgs @sshFixture -PipeName '..\bad' } 'Invalid Named Pipe'
    & {
        function Test-CnatTuiPipe { $true }
        Assert-Pass 'TUI ready requires its relay, private key, pinned host and live pipe' (
            (Test-CnatTuiReady $tuiRoot) -and -not (Test-CnatTuiReady (Join-Path $tuiRoot 'absent'))
        )
    }

    $desktop = Join-Path $tuiRoot 'Desktop fixture'
    $shortcuts = @(Install-CnatDesktopShortcuts -DesktopDir $desktop -ToolsDir $PSScriptRoot)
    Assert-Pass 'desktop installer publishes both Unicode shortcuts in the fixture' (
        (Split-Path $shortcuts[0] -Leaf) -ceq 'CNAT 全屏终端.lnk' -and
        (Split-Path $shortcuts[1] -Leaf) -ceq 'CNAT 拖放文件并脱敏推送.lnk' -and
        @([IO.Directory]::GetFiles($desktop)).Count -eq 2
    )
    $links = New-Object -ComObject WScript.Shell
    try {
        foreach ($index in 0,1) {
            $script = @('cnat.ps1','cnat_drop_push.ps1')[$index]
            $lnkRead = Join-Path $desktop 'read.lnk'
            [IO.File]::Copy($shortcuts[$index],$lnkRead)
            $link = $links.CreateShortcut($lnkRead)
            try {
                $tail = if ($index -eq 0) { ' shell' } else { '' }
                Assert-Pass "shortcut invokes $script with an explicit quoted path" (
                    $link.TargetPath -ieq $CnatWindowsPs -and $link.WorkingDirectory -ieq $PSScriptRoot -and
                    $link.Arguments.EndsWith(('-File "' + (Join-Path $PSScriptRoot $script) + '"' + $tail))
                )
            } finally {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($link)
                [IO.File]::Delete($lnkRead)
            }
        }
    } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($links) }
    $null = Install-CnatDesktopShortcuts -DesktopDir $desktop -ToolsDir $PSScriptRoot
    Assert-Pass 'desktop shortcuts can be reinstalled without leaving temp links' (
        @([IO.Directory]::GetFiles($desktop)).Count -eq 2
    )

    # Put a native argv probe ahead of OpenSSH for the launcher test.
    $mockBin = Join-Path $tuiRoot 'mock bin'
    [void][IO.Directory]::CreateDirectory($mockBin)
    $mockSource = Join-Path $mockBin 'argv.cs'
    $mockSsh = Join-Path $mockBin 'ssh.exe'
    [IO.File]::WriteAllText($mockSource, @'
using System;
using System.IO;
internal static class Probe {
    private static int Main(string[] args) {
        File.WriteAllLines(Environment.GetEnvironmentVariable("CNAT_TUI_ARGS_FIXTURE"), args);
        return 17;
    }
}
'@, [Text.Encoding]::ASCII)
    $compiled = Invoke-CnatNative (Find-CnatCscExecutable) @('/nologo','/target:exe',"/out:$mockSsh",$mockSource)
    if ($compiled.Code -ne 0) { throw 'Could not compile the native SSH argument fixture.' }
    $savedPath = $env:Path
    $savedArgsFixture = $env:CNAT_TUI_ARGS_FIXTURE
    $savedWorkVmx = $CnatVmx.work
    $CnatVmx.work = Join-Path $tuiRoot 'launcher.vmx'
    $env:CNAT_TUI_ARGS_FIXTURE = Join-Path $tuiRoot 'ssh-args.txt'
    try {
        $env:Path = "$mockBin;$savedPath"
        $launchOptions = @{ Workdir="/home/dev/team's files"; NoTmux=$true; LaunchClaude=$true; ExtraCommand=@('a "quoted" prompt') }
        [IO.File]::WriteAllText($tuiPaths.RelayHashFile,'stale fixture hash')
        foreach ($legacy in $false,$true) {
            $setting = if ($legacy) { 'FALSE' } else { 'TRUE' }
            [IO.File]::WriteAllText($CnatVmx.work, ('serial0.tryNoRxLoss = "' + $setting + '"'))
            $expectedArgs = @(Build-CnatSshCommandArgs @sshFixture @launchOptions -LegacyPacing:$legacy)
            $exitCode = Invoke-CnatTuiConnect -BaseDir $tuiRoot @launchOptions
            $actualArgs = [IO.File]::ReadAllLines($env:CNAT_TUI_ARGS_FIXTURE)
            Assert-Pass "SSH launcher preserves native arguments and exit status with tryNoRxLoss=$setting" (
                $exitCode -eq 17 -and ($actualArgs -join [char]0) -ceq ($expectedArgs -join [char]0)
            )
        }
        Assert-Pass 'SSH launcher refreshes a stale relay build before connecting' (
            [IO.File]::ReadAllText($tuiPaths.RelayHashFile).Trim() -ceq $sourceHash
        )
    } finally {
        $env:Path = $savedPath
        $env:CNAT_TUI_ARGS_FIXTURE = $savedArgsFixture
        $CnatVmx.work = $savedWorkVmx
    }

    $dropFixture = Join-Path $tuiRoot 'drop tools'
    [void][IO.Directory]::CreateDirectory($dropFixture)
    foreach ($file in 'cnat_drop_push.ps1','cnat_launch_common.ps1','cnat_cli_common.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $dropFixture
    }
    [IO.File]::WriteAllText((Join-Path $dropFixture 'cnat.ps1'), @'
[IO.File]::AppendAllText($env:CNAT_DROP_TEST_LOG, (@{Args=@($args)} | ConvertTo-Json -Compress) + [Environment]::NewLine)
[Console]::Error.WriteLine('fixture-secret-must-not-appear')
if ($args[3].EndsWith('blocked.txt')) { exit 19 }
exit 0
'@, [Text.Encoding]::ASCII)
    $dropLog = Join-Path $dropFixture 'calls.jsonl'
    $dropped = @((Join-Path $tuiRoot 'file 中文.txt'),(Join-Path $tuiRoot 'blocked.txt'))
    foreach ($file in $dropped) { [IO.File]::WriteAllText($file,'fixture') }
    $dropProcess = [Diagnostics.Process]::new()
    $dropStarted = $false
    try {
        $dropProcess.StartInfo.FileName = $CnatWindowsPs
        $dropArguments = @('-NoProfile','-ExecutionPolicy','Bypass','-InputFormat','None','-File',
            (Join-Path $dropFixture 'cnat_drop_push.ps1')) + $dropped
        $dropProcess.StartInfo.Arguments = (@(foreach ($value in $dropArguments) { ConvertTo-CnatNativeArgument $value })) -join ' '
        $dropProcess.StartInfo.UseShellExecute = $false
        $dropProcess.StartInfo.CreateNoWindow = $true
        $dropProcess.StartInfo.RedirectStandardInput = $true
        $dropProcess.StartInfo.RedirectStandardOutput = $true
        $dropProcess.StartInfo.RedirectStandardError = $true
        $dropProcess.StartInfo.EnvironmentVariables['CNAT_WORK_PASS'] = 'fixture-password'
        $dropProcess.StartInfo.EnvironmentVariables['CNAT_DROP_TEST_LOG'] = $dropLog
        $dropStarted = $dropProcess.Start()
        $dropOut = $dropProcess.StandardOutput.ReadToEndAsync()
        $dropErr = $dropProcess.StandardError.ReadToEndAsync()
        $dropProcess.StandardInput.WriteLine()
        $dropProcess.StandardInput.Close()
        if (-not $dropProcess.WaitForExit(15000) -or -not $dropOut.Wait(2000) -or -not $dropErr.Wait(2000)) {
            throw 'Drop launcher fixture did not finish.'
        }
        $dropCalls = @([IO.File]::ReadAllLines($dropLog) | ForEach-Object { ConvertFrom-Json $_ })
        Assert-Pass 'drop launcher routes each file through file add push-only with independent safe aliases' (
            $dropCalls.Count -eq 2 -and $dropCalls[0].Args[2] -cmatch '^drop-[0-9a-f]{12}$' -and
            $dropCalls[1].Args[2] -cmatch '^drop-[0-9a-f]{12}$' -and $dropCalls[0].Args[2] -cne $dropCalls[1].Args[2] -and
            $dropCalls[0].Args[3] -ceq $dropped[0] -and $dropCalls[1].Args[3] -ceq $dropped[1] -and
            @($dropCalls | Where-Object { ($_.Args[0..1] -join ' ') -ceq 'file add' -and
                $_.Args.Count -eq 5 -and $_.Args[-1] -ceq '--push-only' }).Count -eq 2
        )
        Assert-Pass 'drop launcher reports a mixed result without echoing child diagnostics' (
            $dropProcess.ExitCode -eq 1 -and $dropOut.Result.Contains("/tmp/cnat-inbox/$($dropCalls[0].Args[2])") -and
            ($dropOut.Result + $dropErr.Result) -notmatch 'fixture-secret|fixture-password'
        )
    } finally {
        if ($dropStarted -and -not $dropProcess.HasExited) { $dropProcess.Kill(); $null = $dropProcess.WaitForExit(2000) }
        $dropProcess.Dispose()
    }

    $tuiEntrypointMock = @'
function Test-CnatTuiReady { $env:CNAT_FIXTURE_TUI_READY -eq 'true' }
function Invoke-CnatTuiConnect {
    param([string]$Workdir,[string]$SessionName,[switch]$NoTmux,[switch]$LaunchClaude,[switch]$QuietExitCode)
    [Console]::Out.WriteLine("shell:$Workdir,$SessionName,$NoTmux,$LaunchClaude,$QuietExitCode")
    $global:LASTEXITCODE = 17
}
function Build-CnatPipeRelay { param($OutExe) 'fixture-relay' }
function Initialize-CnatTuiKeypair { param($SshDir) [pscustomobject]@{ PublicKeyText='fixture-key' } }
function Set-CnatWorkSerialPipe { param([switch]$Disable) [Console]::Out.WriteLine("vmx-write:$Disable") }
function Get-CnatRunning { if ($env:CNAT_FIXTURE_TUI_RUNNING -eq 'true') { $CnatVmx.work } }
function Test-CnatClaudeInteractiveRequest { $true }
'@
    [IO.File]::AppendAllText((Join-Path $entryDir 'cnat_tui.ps1'),[Environment]::NewLine + $tuiEntrypointMock,$utf8)
    $tuiEntryEnv = @{
        LOCALAPPDATA=$tuiRoot; CNAT_WORK_PASS=$null; CNAT_GW_PASS=$null
        CNAT_FIXTURE_TUI_READY='true'; CNAT_FIXTURE_TUI_RUNNING='true'
    }
    $shellEntry = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('shell','--workdir','/home/dev/team files','--session','fixture','--no-tmux','--claude')) 20 $tuiEntryEnv
    Assert-Pass 'cnat shell routes terminal options and preserves the SSH exit status' (
        $shellEntry.Code -eq 17 -and $shellEntry.StdOut.Trim() -ceq 'shell:/home/dev/team files,fixture,True,True,True'
    )
    $setupEntry = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('tui','setup')) 20 $tuiEntryEnv
    Assert-Pass 'cnat tui setup reports the next action and skips VMX writes while running' (
        $setupEntry.Code -eq 0 -and $setupEntry.StdOut -like '*cnat tui install-guest*' -and $setupEntry.StdOut -notlike '*vmx-write:*'
    )
    $tuiEntryEnv.CNAT_FIXTURE_TUI_RUNNING = 'false'
    $setupEntry = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('tui','setup')) 20 $tuiEntryEnv
    Assert-Pass 'cnat tui setup enables the Named Pipe through the powered-off editor' (
        $setupEntry.Code -eq 0 -and $setupEntry.StdOut -like '*vmx-write:False*' -and $setupEntry.StdOut -like '*cnat start*'
    )
    $claudeEntry = Invoke-CnatNative $CnatWindowsPs $entryArgs 20 $tuiEntryEnv
    Assert-Pass 'bare interactive cnat selects the Claude Named Pipe TUI when ready' (
        $claudeEntry.Code -eq 17 -and $claudeEntry.StdOut.Trim() -ceq 'shell:,,False,True,True'
    )
    $claudeEntry = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('claude','--add-file',$dropped[0])) 20 $tuiEntryEnv
    Assert-Pass 'interactive Claude with VMCI attachment flags keeps exit code 2 and setup guidance' (
        $claudeEntry.Code -eq 2 -and -not $claudeEntry.StdOut -and $claudeEntry.StdErr -like '*cnat tui setup*cnat shell*'
    )
    $tuiEntryEnv.CNAT_FIXTURE_TUI_READY = 'false'
    $claudeEntry = Invoke-CnatNative $CnatWindowsPs ($entryArgs + @('claude')) 20 $tuiEntryEnv
    Assert-Pass 'interactive Claude without a ready pipe keeps exit code 2 and setup guidance' (
        $claudeEntry.Code -eq 2 -and -not $claudeEntry.StdOut -and $claudeEntry.StdErr -like '*cnat tui setup*cnat shell*'
    )

    Write-Output "Offline regression checks: $script:count passed."
} finally {
    $verifiedPath = [IO.Path]::GetFullPath($privateDir)
    if ((Split-Path $verifiedPath -Parent) -ieq $fixtureParent -and (Split-Path $verifiedPath -Leaf) -cmatch '^cnat-gate-fixture-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $verifiedPath -Recurse -Force
    }
}
