# Offline regression checks. Guest commands are mocked, including probes run by the optional shell.
param([string]$OfflineShell)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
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
        $null = Invoke-FixtureGit $gitRepo @('commit','--quiet','-m','Reviewed baseline')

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
        $null = Invoke-FixtureGit $gitRepo @('push','--quiet','origin','main')
        $originalHead = Invoke-FixtureGit $gitRepo @('rev-parse','HEAD')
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
        $null = Invoke-FixtureGit $gitPeer @('commit','--quiet','-m','Outside baseline')
        $null = Invoke-FixtureGit $gitPeer @('push','--quiet','origin','main')
        Assert-Rejected 'remote mode requires commit alignment even if scoped paths match' {
            Test-CnatGitBaseline $gitRepo -VerifyRemoteOrigin
        } 'no scoped paths differ'
        [IO.File]::WriteAllText((Join-Path $gitPeer 'gateway_bundle\policy.nft'),'new remote policy')
        $null = Invoke-FixtureGit $gitPeer @('add','--','gateway_bundle/policy.nft')
        $null = Invoke-FixtureGit $gitPeer @('commit','--quiet','-m','Remote policy change')
        $null = Invoke-FixtureGit $gitPeer @('push','--quiet','origin','main')
        $originHead = Invoke-FixtureGit $gitPeer @('rev-parse','HEAD')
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
    foreach ($ip in '10.1.2.3','001.1.1.1','198.51.100.53','203.0.113.1') {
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
    Assert-Pass 'controlled launcher supplies the maintenance flag' (
        $launcherText.Contains("@('start','work','-AllowUncheckedStart')")
    )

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
    function Get-CnatVmxMap($path) {
        if ($path -eq $CnatVmx.gw) { $gwVmxFixture } else { $workVmxFixture }
    }
    Assert-Rejected 'both missing LAN IDs do not establish a matching segment' { Test-VmxBoundary }
    $gwVmxFixture['ethernet1.pvnID']='fixture-lan'
    $workVmxFixture['ethernet0.pvnID']='fixture-lan'
    Assert-Pass 'valid single-LAN VMX fixture' ((Test-VmxBoundary) -eq 'FALSE')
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

    Write-Output "Offline regression checks: $script:count passed."
} finally {
    $verifiedPath = [IO.Path]::GetFullPath($privateDir)
    if ((Split-Path $verifiedPath -Parent) -ieq $fixtureParent -and (Split-Path $verifiedPath -Leaf) -cmatch '^cnat-gate-fixture-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $verifiedPath -Recurse -Force
    }
}
