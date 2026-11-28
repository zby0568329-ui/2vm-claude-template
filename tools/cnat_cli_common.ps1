# Windows CLI routing and workstation VMCI transport. Dot-source after the launch and stage helpers.
$CnatCliTools = $PSScriptRoot
$CnatGuestEnvironment = 'HOME=/home/dev USER=dev LOGNAME=dev PATH=/home/dev/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 TERM=xterm-256color'

function Resolve-CnatCliRoute([string[]]$RawArgs) {
    if (-not $RawArgs.Count) { return @{ Command='claude'; Args=@() } }
    if ($RawArgs[0] -in 'help','-h','--help','status','start','stop','cleanup','habits','file','dir','review','restore','pull','audit-in','repo','run','claude','install-cli','shell','tui','shortcuts') {
        return @{ Command=$RawArgs[0].ToLowerInvariant(); Args=@($RawArgs | Select-Object -Skip 1) }
    }
    @{ Command='claude'; Args=$RawArgs }
}

function Format-CnatPosixArg([string]$Value) {
    if ($Value.Contains([string][char]0)) { throw 'Guest argument contains NUL.' }
    "'" + $Value.Replace("'", "'\''") + "'"
}

function Format-CnatPosixCommand([string[]]$Argv) {
    (@(foreach ($value in $Argv) { Format-CnatPosixArg $value }) -join ' ')
}

function Assert-CnatGuestWorkdir([string]$Workdir) {
    if (-not $Workdir.StartsWith('/') -or $Workdir.Length -gt 512) {
        throw 'Guest working directory must be an absolute Linux path of at most 512 characters.'
    }
    foreach ($character in $Workdir.ToCharArray()) {
        if ([char]::IsControl($character)) { throw 'Guest working directory contains a control character.' }
    }
}

function Resolve-CnatHereGuestPath([string]$HostDir, [hashtable]$VmxMap) {
    $directory = Resolve-CnatShareDirectory $HostDir
    $match = [pscustomobject]@{ Matched=$false; GuestPath=''; Alias=''; HostRoot='' }
    if ($VmxMap['isolation.tools.hgfs.disable'] -eq 'TRUE') { return $match }
    foreach ($slot in (Get-CnatShareSlots $VmxMap)) {
        $hostPath = $VmxMap["$slot.hostPath"]
        if ($VmxMap["$slot.enabled"] -cne 'TRUE' -or $hostPath -notmatch '^(?:[A-Za-z]:\\|\\\\)') { continue }
        $root = [IO.Path]::GetFullPath($hostPath).TrimEnd('\')
        if ($root.Length -le $match.HostRoot.Length -or ($directory -ine $root -and
            -not $directory.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) { continue }
        $root = Resolve-CnatShareDirectory $hostPath
        $alias = $VmxMap["$slot.guestName"]
        Assert-CnatShareAlias $alias
        $relative = $directory.Substring($root.Length).Replace('\','/')
        $guest = "/mnt/hgfs/$alias$relative"
        Assert-CnatGuestWorkdir $guest
        $match = [pscustomobject]@{ Matched=$true; GuestPath=$guest; Alias=$alias; HostRoot=$root }
    }
    $match
}

function Test-CnatClaudeInteractiveRequest([string[]]$ClaudeArgs, [bool]$StdinRedirected) {
    if ($StdinRedirected) { return $false }
    foreach ($value in $ClaudeArgs) {
        if ($value -cin '-p','--print','--version','-v','--help','-h' -or $value -cmatch '\A(?:-p|--print)=') { return $false }
    }
    $first = $ClaudeArgs | Where-Object { $_ -and -not $_.StartsWith('-') } | Select-Object -First 1
    $first -cnotin 'auth','mcp','config','doctor','plugin','update','--version','--help'
}


function Invoke-CnatReviewClaudeArgs([string[]]$ClaudeArgs, [scriptblock]$Inspector) {
    if (-not $Inspector -or -not $ClaudeArgs.Count) { return ,$ClaudeArgs }
    $valueFlags = @('--model','--fallback-model','--output-format','--input-format','--append-system-prompt',
        '--system-prompt','--system-prompt-file','--append-system-prompt-file','-r','--resume','--max-turns',
        '--allowedTools','--allowed-tools','--disallowedTools','--disallowed-tools','--tools',
        '--permission-mode','--permission-prompt-tool','--mcp-config','--add-dir','--agent','--agents',
        '--settings','--setting-sources','--session-id','--json-schema','--max-budget-usd','--effort',
        '--plugin-dir','--debug-file','--name','-n')
    $positionals = [Collections.Generic.List[int]]::new()
    $prompts = [Collections.Generic.List[int]]::new()
    $afterDelimiter = $false
    $printMode = $false
    for ($i = 0; $i -lt $ClaudeArgs.Count; $i++) {
        $token = $ClaudeArgs[$i]
        if (-not $afterDelimiter) {
            if ($token -ceq '--') { $afterDelimiter = $true; continue }
            if ($token -cin '-p','--print') {
                $printMode = $true
                if ($i + 1 -lt $ClaudeArgs.Count -and -not $ClaudeArgs[$i+1].StartsWith('-') -and $ClaudeArgs[$i+1]) {
                    $prompts.Add(++$i)
                }
                continue
            }
            if ($token -cmatch '(?s)\A(?:--print|-p)=(.*)\z') {
                $printMode = $true
                if ($Matches[1]) { $prompts.Add($i) }
                continue
            }
            if ($token -cin $valueFlags) {
                if ($i + 1 -lt $ClaudeArgs.Count -and -not $ClaudeArgs[$i+1].StartsWith('-')) { $i++ }
                continue
            }
            if ($token.StartsWith('-')) { continue }
        }
        if ($token) { $positionals.Add($i) }
    }
    if (-not $printMode -and $positionals.Count -and
        $ClaudeArgs[$positionals[0]] -cin 'auth','mcp','config','doctor','plugin','update') { return ,$ClaudeArgs }
    $rewritten = [string[]]$ClaudeArgs.Clone()
    foreach ($index in (@($prompts.ToArray()) + @($positionals.ToArray()) | Sort-Object)) {
        $text = $ClaudeArgs[$index]
        $prefix = ''
        if ($index -in $prompts -and $text -cmatch '(?s)\A(--print=|-p=)(.*)\z') {
            $prefix = $Matches[1]
            $text = $Matches[2]
        }
        $check = Invoke-CnatOutboundCheck -TextContent $text -Inspector $Inspector -PayloadLabel 'prompt.txt'
        if (-not $check.Allowed) { throw 'Claude prompt refused by the outbound inspector.' }
        $rewritten[$index] = $prefix + $check.OutputText
    }
    return ,$rewritten
}

function Build-CnatGuestExecScript([string[]]$Argv, [string]$Workdir, [string]$GuestIn, [string]$GuestOut, [string]$GuestErr, [string]$GuestRc) {
    if (-not $Argv.Count -or -not $Argv[0] -or $Argv[0] -match '^-|=') { throw 'Specify a guest executable.' }
    if (-not $Workdir) { $Workdir = '/home/dev' }
    $paths = @($Workdir,$GuestOut,$GuestErr,$GuestRc)
    if ($GuestIn) { $paths += $GuestIn }
    foreach ($guestPath in $paths) { Assert-CnatGuestWorkdir $guestPath }
    $dir = Format-CnatPosixArg $Workdir
    $inFile = if ($GuestIn) { Format-CnatPosixArg $GuestIn } else { '/dev/null' }
    $outFile = Format-CnatPosixArg $GuestOut
    $errFile = Format-CnatPosixArg $GuestErr
    $rcFile = Format-CnatPosixArg $GuestRc
    $command = (Format-CnatPosixCommand $Argv).Replace([string][char]13, ('''' + '"$cnat_cr"' + ''''))
    @(
        '#!/bin/sh'
        'umask 077'
        'cnat_cr=$(printf ''\r'')'
        "(cd $dir && /usr/bin/env -i $CnatGuestEnvironment $command) 1> $outFile 2> $errFile < $inFile"
        ('printf ''%s\n'' "$?" > ' + $rcFile)
        ''
    ) -join [char]10
}

function Get-CnatWorkPassword {
    if ($env:CNAT_WORK_PASS) { return $env:CNAT_WORK_PASS }
    if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
        throw 'Set $env:CNAT_WORK_PASS before calling CNAT without an interactive console.'
    }
    [Console]::Error.WriteLine('[cnat] Enter the Ubuntu workstation password.')
    $secret = Read-Host -AsSecureString
    if (-not $secret -or -not $secret.Length) { throw 'Missing workstation password. Set $env:CNAT_WORK_PASS.' }
    try {
        $buffer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
        try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($buffer) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($buffer) }
    } finally { $secret.Dispose() }
}

function Invoke-CnatWorkVmci([string[]]$Arguments, [int]$TimeoutSeconds, [string]$WorkPass, [scriptblock]$VmRunner) {
    if ($VmRunner) {
        $null = & $VmRunner $Arguments $TimeoutSeconds
        return
    }
    if (-not $WorkPass) { throw 'Set $env:CNAT_WORK_PASS for workstation VMCI operations.' }
    $nativeArgs = @('-T','ws','-gu','dev','-gp',$WorkPass,$Arguments[0],$CnatVmx.work)
    $nativeArgs += @($Arguments | Select-Object -Skip 1)
    $result = Invoke-CnatNative $CnatVmrun $nativeArgs $TimeoutSeconds @{
        CNAT_WORK_PASS=$null; CNAT_GW_PASS=$null
    }
    if ($result.Code -ne 0 -or $result.Text -match '(?im)^(?:Guest program exited with non-zero exit code|Error):') {
        throw "Workstation VMCI $($Arguments[0]) failed (exit=$($result.Code))."
    }
}

function Invoke-CnatWorkShell([string]$Script, [int]$TimeoutSeconds, [string]$WorkPass, [scriptblock]$VmRunner) {
    $arguments = @('runProgramInGuest','/usr/bin/env','-i') + ($CnatGuestEnvironment -split ' ') + @('/bin/sh','-c',$Script)
    Invoke-CnatWorkVmci $arguments $TimeoutSeconds $WorkPass $VmRunner
}

function New-CnatGuestInbox([string]$Id, [string]$WorkPass, [scriptblock]$VmRunner) {
    Assert-CnatShareAlias $Id
    $path = "/tmp/cnat-inbox/$Id"
    $script = 'umask 077; p=/tmp/cnat-inbox; ' +
        'mkdir -m 700 -- "$p" 2>/dev/null || :; ' +
        '[ ! -L "$p" ] && [ -d "$p" ] && [ "$(stat -c "%u:%a" -- "$p")" = "$(id -u):700" ] && ' +
        ('mkdir -m 700 -- ' + (Format-CnatPosixArg $path))
    Invoke-CnatWorkShell $script 15 $WorkPass $VmRunner
    $path
}

function Invoke-CnatFilePush([object]$Staged, [string]$WorkPass, [scriptblock]$VmRunner) {
    $inbox = New-CnatGuestInbox $Staged.Alias $WorkPass $VmRunner
    $destination = "$inbox/$($Staged.GuestName)"
    try {
        Invoke-CnatWorkVmci @('CopyFileFromHostToGuest',$Staged.StagedFile,$destination) 30 $WorkPass $VmRunner
    } catch {
        try { Invoke-CnatWorkShell ('rm -rf -- ' + (Format-CnatPosixArg $inbox)) 10 $WorkPass $VmRunner }
        catch { [Console]::Error.WriteLine('[cnat] Could not remove the incomplete guest inbox.') }
        throw
    }
    $destination
}

function Invoke-CnatWorkExec {
    param([string[]]$Argv, [string]$Workdir = '/home/dev', [byte[]]$StdinBytes = $null,
        [string[]]$AddFiles = @(), [switch]$NormalizeTimestamp, [switch]$AllowSensitive,
        [scriptblock]$Inspector, [int]$TimeoutSeconds = 300, [scriptblock]$VmRunner = $null,
        [string]$WorkPass = '', [switch]$InspectBinaryStdin, [switch]$SensitiveStdin)

    if ($TimeoutSeconds -lt 1 -or $TimeoutSeconds -gt 86400) { throw 'Guest timeout must be in 1..86400 seconds.' }
    if (-not $Argv.Count -or -not $Argv[0]) { throw 'Specify a guest executable.' }
    Assert-CnatGuestWorkdir $Workdir
    foreach ($value in (@($Argv) + $Workdir)) {
        if ($value -match '(?:^|[^a-z0-9_])[a-z]:[\\/]|\\\\[^\\\s]+\\') {
            Send-CnatOutboundValidationBlock $Inspector '' 'prompt.txt'
            throw 'Use neutral guest paths in guest arguments and working directories. Use --add-file or --here.'
        }
        if ($value.Contains([string][char]0)) {
            Send-CnatOutboundValidationBlock $Inspector '' 'prompt.txt'
            throw 'Guest argument contains NUL.'
        }
    }
    $explicitDir = $PSBoundParameters.ContainsKey('Workdir')
    $hasStdin = $null -ne $StdinBytes
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $maxBytes = 52428800
    if ($SensitiveStdin -and (-not $hasStdin -or -not $VmRunner -or $Inspector -or $AddFiles.Count)) {
        throw 'Sensitive stdin is restricted to internal guest provisioning.'
    }
    if ($hasStdin -and -not $SensitiveStdin) {
        if ($StdinBytes.LongLength -gt $maxBytes) { throw "Outbound stdin exceeds the $maxBytes byte limit." }
        $stdinText = $null
        try { $stdinText = $utf8.GetString($StdinBytes) } catch [Text.DecoderFallbackException] {}
        if ($InspectBinaryStdin -and $Inspector -and ($null -eq $stdinText -or $stdinText.Contains([char]0))) {
            $inspection = & $Inspector ([pscustomobject]@{ Kind='binary'; Bytes=$StdinBytes })
            if ($inspection.Allowed -ne $true) { throw 'Outbound stdin refused by the inspector.' }
        } elseif ($null -ne $stdinText) {
            $hasBom = $InspectBinaryStdin -and $stdinText.Length -gt 0 -and $stdinText[0] -eq [char]0xfeff
            if ($hasBom) { $stdinText = $stdinText.Substring(1) }
            $check = Invoke-CnatOutboundCheck -TextContent $stdinText -Inspector $Inspector -MaxBytes $maxBytes
            if (-not $check.Allowed) { throw 'Outbound stdin refused by the inspector.' }
            if ($check.OutputText -cne $stdinText) {
                if ($hasBom) { $check.OutputText = [string][char]0xfeff + $check.OutputText }
                if ($utf8.GetByteCount($check.OutputText) -gt $maxBytes) { throw "Outbound stdin exceeds the $maxBytes byte limit." }
                $StdinBytes = $utf8.GetBytes($check.OutputText)
            }
        }
    }
    if (-not $WorkPass -and -not $VmRunner) { $WorkPass = $env:CNAT_WORK_PASS }

    $id = [Guid]::NewGuid().ToString('N')
    $hostDir = Get-CnatStageRoot (Join-Path ([IO.Path]::GetTempPath()) "cnat_cli_$id")
    if ($SensitiveStdin) { Set-CnatTuiUserOnlyAcl $hostDir -Directory }
    else { $null = New-Item -ItemType Directory -Path $hostDir -ErrorAction Stop }
    $stageRoot = Join-Path $hostDir 'stage'
    $guestPrefix = "/tmp/cnat_cli_$id"
    $suffixes = @('sh','out','err','rc')
    if ($hasStdin) { $suffixes += 'in' }
    $guestFiles = @($suffixes | ForEach-Object { "$guestPrefix.$_" })
    $hostFiles = @{}
    foreach ($suffix in $suffixes) { $hostFiles[$suffix] = Join-Path $hostDir "exec.$suffix" }
    $guestStarted = $false
    $inbox = ''
    $staged = [Collections.Generic.List[object]]::new()
    $attached = [Collections.Generic.List[string]]::new()
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($file in $AddFiles) {
            $options = @{ Alias=('file' + $staged.Count); SourcePath=$file; StageRoot=$stageRoot; CopyOnly=$true
                NormalizeTimestamp=$NormalizeTimestamp; AllowSensitive=$AllowSensitive; Inspector=$Inspector }
            $attachment = New-CnatStagedFile @options
            $staged.Add($attachment)
            if (-not $names.Add($attachment.GuestName)) { throw 'Attachments must have distinct guest filenames.' }
        }
        if ($staged.Count) {
            $inbox = New-CnatGuestInbox $id $WorkPass $VmRunner
            foreach ($attachment in $staged) {
                $destination = "$inbox/$($attachment.GuestName)"
                Invoke-CnatWorkVmci @('CopyFileFromHostToGuest',$attachment.StagedFile,$destination) 30 $WorkPass $VmRunner
                $attached.Add($destination)
            }
            if (-not $explicitDir) { $Workdir = $inbox }
            if ($InspectBinaryStdin) { [Console]::Error.WriteLine("[cnat] attached $($attached.Count) file(s).") }
            else { [Console]::Error.WriteLine('[cnat] attached: ' + ($attached -join ', ')) }
        }

        $guestIn = ''
        if ($hasStdin) {
            $guestIn = "$guestPrefix.in"
            [IO.File]::WriteAllBytes($hostFiles.in, $StdinBytes)
        }
        $timedArgv = @('/usr/bin/timeout','--kill-after=5s','--',("$($TimeoutSeconds)s")) + $Argv
        $wrapper = Build-CnatGuestExecScript $timedArgv $Workdir $guestIn "$guestPrefix.out" "$guestPrefix.err" "$guestPrefix.rc"
        [IO.File]::WriteAllText($hostFiles.sh, $wrapper, $utf8)
        $quotedFiles = Format-CnatPosixCommand $guestFiles
        $guestStarted = $true
        Invoke-CnatWorkShell ('umask 077; set -C; for f in ' + $quotedFiles +
            '; do : > "$f" || exit 1; done') 15 $WorkPass $VmRunner
        if ($hasStdin) {
            Invoke-CnatWorkVmci @('CopyFileFromHostToGuest',$hostFiles.in,$guestIn) 30 $WorkPass $VmRunner
        }
        Invoke-CnatWorkVmci @('CopyFileFromHostToGuest',$hostFiles.sh,"$guestPrefix.sh") 30 $WorkPass $VmRunner
        $start = if ($hasStdin) { "chmod 600 -- $guestIn && " } else { '' }
        $start += "chmod 600 -- $guestPrefix.sh && exec /bin/sh $guestPrefix.sh"
        Invoke-CnatWorkShell $start ($TimeoutSeconds + 15) $WorkPass $VmRunner
        foreach ($suffix in 'out','err','rc') {
            Invoke-CnatWorkVmci @('CopyFileFromGuestToHost',"$guestPrefix.$suffix",$hostFiles[$suffix]) 30 $WorkPass $VmRunner
        }
        $rc = [IO.File]::ReadAllText($hostFiles.rc).Trim()
        if ($rc -notmatch '^[0-9]{1,3}$' -or [int]$rc -gt 255) { throw 'Missing or invalid workstation exit status.' }
        [pscustomobject]@{
            ExitCode=[int]$rc
            StdOut=[Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($hostFiles.out))
            StdErr=[Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($hostFiles.err))
            AttachedGuestPaths=$attached.ToArray()
        }
    } finally {
        try {
            $cleanup = @()
            if ($guestStarted) { $cleanup += 'rm -f -- ' + (Format-CnatPosixCommand $guestFiles) }
            if ($inbox) { $cleanup += 'rm -rf -- ' + (Format-CnatPosixArg $inbox) }
            if ($cleanup.Count) {
                try { Invoke-CnatWorkShell (('rc=0; ' + ($cleanup -join ' || rc=1; ') + ' || rc=1; exit $rc')) 10 $WorkPass $VmRunner }
                catch { [Console]::Error.WriteLine('[cnat] Guest temporary cleanup could not be verified.') }
            }
        } finally {
            foreach ($file in $hostFiles.Values) { [IO.File]::Delete($file) }
            foreach ($attachment in $staged) { $null = Remove-CnatStagedFile $attachment.Alias $stageRoot }
            if ([IO.Directory]::Exists($stageRoot) -and -not [IO.Directory]::EnumerateFileSystemEntries($stageRoot).GetEnumerator().MoveNext()) {
                [IO.Directory]::Delete($stageRoot, $false)
            }
            [IO.Directory]::Delete($hostDir, $false)
        }
    }
}

function Install-CnatUserCli([string]$BinDir = '', [switch]$AddToUserPath) {
    if (-not $BinDir) { $BinDir = Join-Path $env:LOCALAPPDATA 'CNAT\bin' }
    $directory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BinDir)
    $entry = Join-Path $CnatCliTools 'cnat.ps1'
    $shim = Join-Path $directory 'cnat.cmd'
    Assert-CnatUnlinkedPath ([IO.FileInfo]::new($shim))
    [void][IO.Directory]::CreateDirectory($directory)
    # PowerShell 5.1 otherwise consumes native stdin as text before the script starts.
    $line = '"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -InputFormat None -File "' +
        $entry.Replace('%','%%') + '" %*'
    $body = @('@echo off','setlocal DisableDelayedExpansion','chcp 65001 >nul 2>&1',$line,'exit /b %errorlevel%','') -join [Environment]::NewLine
    [IO.File]::WriteAllText($shim, $body, [Text.UTF8Encoding]::new($false))
    Write-Output "Installed $shim"
    if ($AddToUserPath) {
        $userPath = [string][Environment]::GetEnvironmentVariable('Path','User')
        if ($directory.TrimEnd('\') -notin @($userPath -split ';' | ForEach-Object { $_.TrimEnd('\') })) {
            [Environment]::SetEnvironmentVariable('Path', (($userPath.TrimEnd(';'),$directory | Where-Object { $_ }) -join ';'), 'User')
        }
    } else {
        Write-Output 'Run cnat.cmd from this directory, or use install-cli --add-to-path to add it to your user PATH.'
    }
}
