# C-NAT workstation CLI. Keep this script free of a parameter binder for passthrough arguments.
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
if ([Console]::OutputEncoding.CodePage -ne $utf8.CodePage) { [Console]::OutputEncoding = $utf8 }

. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_file_stage.ps1')
. (Join-Path $PSScriptRoot 'cnat_cli_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_agy_inspector.ps1')
. (Join-Path $PSScriptRoot 'cnat_dir_stage.ps1')
. (Join-Path $PSScriptRoot 'cnat_inbound_audit.ps1')
. (Join-Path $PSScriptRoot 'cnat_repo_sync.ps1')
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
. (Join-Path $PSScriptRoot 'cnat_tui.ps1')

function Read-CnatCliOptionValue([string[]]$Tokens, [int]$Index) {
    if ($Index + 1 -ge $Tokens.Count -or [string]::IsNullOrEmpty($Tokens[$Index + 1]) -or
        $Tokens[$Index + 1].StartsWith('--')) { throw "Missing value for $($Tokens[$Index])." }
    $Tokens[$Index + 1]
}


function Read-CnatCliReviewOption([hashtable]$Options, [string[]]$Tokens, [ref]$Index) {
    switch -CaseSensitive ($Tokens[$Index.Value]) {
        '--review-model' {
            $Options.Model = Read-CnatCliOptionValue $Tokens $Index.Value
            $Index.Value++
        }
        '--no-review' { $Options.HardSecretsOnly = $true }
        '--allow-secrets' { $Options.AllowSecrets = $true }
        '--allow-pdf-original' { $Options.AllowPdfOriginal = $true }
        '--pdf-to-md' { $Options.PdfToMd = $true }
        '--allow-unreviewed-binary' { $Options.AllowUnreviewedBinary = $true }
        '--no-notification' { $Options.NoNotification = $true }
        default { return $false }
    }
    $true
}

function Invoke-CnatCliDirectoryVmCommand([string[]]$Arguments) {
    $result = Invoke-CnatNative $CnatVmrun (@('-T','ws') + $Arguments) 120 @{
        CNAT_WORK_PASS=$null; CNAT_GW_PASS=$null
    }
    if ($result.Code -ne 0) { throw 'VMware directory share operation failed.' }
}

function Read-CnatCliStdin([object[]]$PipelineInput, [bool]$Redirected) {
    $limit = 52428800
    $stream = [IO.MemoryStream]::new()
    try {
        if ($PipelineInput.Count) {
            foreach ($item in $PipelineInput) {
                $bytes = if ($item -is [byte[]]) { $item } else { $utf8.GetBytes([string]$item + [char]10) }
                $bytes = [byte[]]$bytes
                if ($stream.Length + $bytes.Length -gt $limit) { throw 'Outbound stdin exceeds 50 MiB.' }
                $stream.Write($bytes, 0, $bytes.Length)
            }
        } elseif ($Redirected) {
            $standardIn = [Console]::OpenStandardInput()
            $buffer = [byte[]]::new(65536)
            while (($count = $standardIn.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if ($stream.Length + $count -gt $limit) { throw 'Outbound stdin exceeds 50 MiB.' }
                $stream.Write($buffer, 0, $count)
            }
        }
        return ,($stream.ToArray())
    } finally { $stream.Dispose() }
}

function Read-CnatCliTimeout([string]$Value) {
    $seconds = 0
    if (-not [int]::TryParse($Value, [ref]$seconds) -or $seconds -lt 1 -or $seconds -gt 86400) {
        throw '--timeout must be an integer in 1..86400.'
    }
    $seconds
}

function Invoke-CnatLocalTextCommand([string]$Command, [string[]]$Tokens) {
    if (-not $Tokens.Count -or $Tokens[0].StartsWith('--')) {
        throw 'Specify a UTF-8 input file. See cnat help.'
    }
    $outPath = ''
    $reviewOptions = @{}
    for ($i = 1; $i -lt $Tokens.Count; $i++) {
        $option = $Tokens[$i]
        if ($option -ceq '--out') { $outPath = Read-CnatCliOptionValue $Tokens $i; $i++; continue }
        if ($Command -cne 'review') { throw 'Unknown restore option. See cnat help.' }
        if (Read-CnatCliReviewOption $reviewOptions $Tokens ([ref]$i)) { continue }
        if ($option -cne '--timeout') { throw 'Unknown review option. See cnat help.' }
        $reviewOptions.TimeoutSeconds = Read-CnatCliTimeout (Read-CnatCliOptionValue $Tokens $i)
        $i++
    }

    if ($outPath) {
        try {
            $destination = Get-CnatReviewStateFile $outPath
            if ($destination.Exists -or -not $destination.Directory.Exists -or $destination.Name.Contains(':')) {
                throw 'Invalid output path.'
            }
        } catch { throw 'Specify a new output file in an existing, unlinked directory.' }
    }
    if ($Command -ceq 'review') {
        $temp = New-CnatReviewTempDirectory
        try {
            $inspector = New-CnatAgyInspector -TempDir $temp @reviewOptions
            $result = Invoke-CnatOutboundCheck -FilePath $Tokens[0] -Inspector $inspector
            if (-not $result.Allowed) { throw $result.Reason }
            $bytes = Read-CnatReviewBytes $result.OutputPath
            if ($outPath) {
                try { Write-CnatReviewBytes $destination.FullName $bytes }
                catch { throw 'Could not create the requested output file.' }
            } else {
                $decoded = Read-CnatReviewFileBytes $bytes
                if ($decoded.Binary -or (Test-CnatKnownBinaryExtension ([IO.Path]::GetExtension($result.OutputPath)))) {
                    throw 'Specify --out with a new path for the reviewed binary file.'
                }
                [Console]::Out.Write($decoded.Text)
            }
        } finally {
            try { Remove-CnatReviewTempDirectory $temp }
            catch { [Console]::Error.WriteLine('[cnat-review] Could not clean the temporary staging directory.') }
        }
        return
    }
    try {
        $file = Get-CnatReviewStateFile $Tokens[0]
        $bytes = Read-CnatReviewBytes $file.FullName
        $inputFile = Read-CnatReviewFileBytes $bytes -TextOnly
    } catch { throw 'Input must be a UTF-8 file of at most 50 MiB.' }
    try { $result = Restore-CnatRedactedText $inputFile.Text }
    catch { throw 'Could not restore text from the local CNAT redaction vault.' }
    [Console]::Error.WriteLine("[cnat-restore] $($result.AppliedCount) replacement(s).")
    if ($outPath) {
        try {
            $encoding = [Text.UTF8Encoding]::new($inputFile.Bom,$true)
            Write-CnatReviewBytes $destination.FullName ([byte[]]($encoding.GetPreamble() + $encoding.GetBytes($result.Text)))
        } catch { throw 'Could not create the requested output file.' }
    } else { [Console]::Out.Write($result.Text) }
}

function Read-CnatCliInboundOptions([string[]]$Tokens, [int]$Start, [string]$Command) {
    $options = @{ AuditOptions=@{} }
    for ($i = $Start; $i -lt $Tokens.Count; $i++) {
        switch -CaseSensitive ($Tokens[$i]) {
            '--review-model' { $options.AuditOptions.Model = Read-CnatCliOptionValue $Tokens $i; $i++ }
            '--no-review' { $options.AuditOptions.SkipModel = $true }
            '--no-notification' { $options.AuditOptions.NoNotification = $true }
            '--timeout' {
                $options.AuditOptions.TimeoutSeconds = Read-CnatCliTimeout (Read-CnatCliOptionValue $Tokens $i)
                $i++
            }
            '--allow-binary' {
                if ($Command -ceq 'repo pull') { throw 'Repo pull requires a reviewable text patch.' }
                $options.AllowBinary = $true
            }
            '--restore' {
                if ($Command -ceq 'audit-in') { throw 'Unknown audit-in option. See cnat help.' }
                $options.Restore = $true
            }
            '--overwrite' {
                if ($Command -ceq 'audit-in') { throw 'Unknown audit-in option. See cnat help.' }
                $options.Overwrite = $true
            }
            default { throw "Unknown $Command option. See cnat help." }
        }
    }
    $options
}

$workPass = ''
$reviewTempDir = ''
try {
    $route = Resolve-CnatCliRoute $args
    $tokens = $route.Args
    $vmctl = Join-Path $PSScriptRoot 'vmctl.ps1'
    switch ($route.Command) {
        { $_ -in 'help','-h','--help' } {
            Write-Output @'
C-NAT Windows CLI
  cnat help | status | start | stop | cleanup | habits
  cnat file add <Alias> <HostFilePath> [--guest-name <Name>] [--push-only]
                [--copy-only] [--normalize-timestamp] [--allow-sensitive]
                [review options]
  cnat file list | file remove <Alias>
  cnat dir add <Alias> <HostDir> [--allow-sensitive] [--max-files <N>] [review options]
  cnat dir list | dir remove <Alias>
  cnat review <HostFilePath> [--out <NewPath>] [--timeout <Sec>] [review options]
  cnat restore <InputFilePath> [--out <NewPath>]
  cnat audit-in <HostFilePath> [inbound review options] [--allow-binary]
  cnat pull <GuestAbsPath> <HostDestPath> [--restore] [--overwrite]
            [inbound review options] [--allow-binary]
  cnat repo push <Alias> <HostDir> [--force] [--include-untracked]
                 [--allow-sensitive] [--max-files <N>] [review options]
  cnat repo pull <Alias> <OutPatchPath> [--restore] [--overwrite] [inbound review options]
  cnat install-cli [--bin-dir <Dir>] [--add-to-path]
  cnat shell [--workdir <GuestDir>] [--session <Name>] [--no-tmux] [--claude]
  cnat tui setup | build-relay | enable-vmx | disable-vmx | install-guest | status
  cnat shortcuts install [--desktop-dir <Dir>]

  Named Pipe setup uses no TCP/UDP listener. Run 'cnat tui setup' with the
  workstation off, start it via 'cnat start', then run 'cnat tui install-guest'.
  cnat run [options] [--] <Cmd> [Args...]
  cnat [claude] [options] [ClaudeArgs...]
  options: --here | --workdir <GuestDir>, --add-file <HostFile> (repeatable),
           --timeout <Sec>, --normalize-timestamp, --allow-sensitive,
           review options
  inbound review options: --review-model <Model>, --no-review, --timeout <Sec>, --no-notification
  review options: --review-model <Model>, --no-review, --allow-secrets, --no-notification,
                  --allow-pdf-original | --pdf-to-md, --allow-unreviewed-binary
'@
        }
        'status' {
            if ($tokens.Count) { throw 'Usage: cnat status' }
            $running = @(Get-CnatRunning)
            foreach ($key in 'gw','work') {
                '{0}: running={1}' -f $key, ($CnatVmx[$key] -in $running)
            }
            $map = Get-CnatVmxMap $CnatVmx.work
            "HGFS disabled=$($map['isolation.tools.hgfs.disable'])"
            foreach ($slot in (Get-CnatShareSlots $map)) {
                'HGFS {0}: enabled={1} writable={2}' -f $map["$slot.guestName"],$map["$slot.enabled"],$map["$slot.writeAccess"]
            }
            Get-CnatStagedFiles
        }
        { $_ -in 'start','stop','cleanup','habits' } {
            $scriptName = @{ start='start_cnat_checked.ps1'; stop='stop_cnat.ps1'
                cleanup='cleanup_cnat_abnormal.ps1'; habits='show_cnat_habits.ps1' }[$route.Command]
            & $CnatWindowsPs -NoProfile -File (Join-Path $PSScriptRoot $scriptName) @tokens
            exit $LASTEXITCODE
        }
        { $_ -in 'review','restore' } {
            Invoke-CnatLocalTextCommand $route.Command $tokens
        }
        'audit-in' {
            if (-not $tokens.Count -or $tokens[0].StartsWith('--')) {
                throw 'Usage: cnat audit-in <HostFilePath> [inbound review options] [--allow-binary]'
            }
            $options = Read-CnatCliInboundOptions $tokens 1 'audit-in'
            $audit = Invoke-CnatInboundFileAudit -FilePath $tokens[0] @options
            if (-not $audit.Allowed) { throw $audit.Reason }
            $audit | Select-Object Allowed,Decision,RiskLevel,Findings
        }
        'pull' {
            if ($tokens.Count -lt 2 -or $tokens[1].StartsWith('--')) {
                throw 'Usage: cnat pull <GuestAbsPath> <HostDestPath> [options]'
            }
            $options = Read-CnatCliInboundOptions $tokens 2 'pull'
            Invoke-CnatWorkPull -GuestPath $tokens[0] -HostDest $tokens[1] @options
        }
        'repo' {
            if ($tokens.Count -lt 3 -or $tokens[1].StartsWith('--') -or $tokens[2].StartsWith('--')) {
                throw 'Usage: cnat repo <push|pull> <Alias> <HostPath> [options]'
            }
            switch -CaseSensitive ($tokens[0]) {
                'push' {
                    $options = @{}
                    $reviewOptions = @{}
                    for ($i = 3; $i -lt $tokens.Count; $i++) {
                        if (Read-CnatCliReviewOption $reviewOptions $tokens ([ref]$i)) { continue }
                        switch -CaseSensitive ($tokens[$i]) {
                            '--force' { $options.Force = $true }
                            '--include-untracked' { $options.IncludeUntracked = $true }
                            '--allow-sensitive' { $options.AllowSensitive = $true }
                            '--max-files' {
                                $limit = 0
                                if (-not [int]::TryParse((Read-CnatCliOptionValue $tokens $i),[ref]$limit) -or $limit -lt 1 -or $limit -gt 20000) {
                                    throw '--max-files must be an integer in 1..20000.'
                                }
                                $options.MaxFiles = $limit
                                $i++
                            }
                            default { throw 'Unknown repo push option. See cnat help.' }
                        }
                    }
                    $reviewTempDir = New-CnatReviewTempDirectory
                    $options.Inspector = New-CnatAgyInspector -TempDir $reviewTempDir @reviewOptions
                    Invoke-CnatRepoPush -Alias $tokens[1] -SourceDir $tokens[2] @options
                }
                'pull' {
                    $options = Read-CnatCliInboundOptions $tokens 3 'repo pull'
                    Invoke-CnatRepoPull -Alias $tokens[1] -OutPatchPath $tokens[2] @options
                }
                default { throw 'Usage: cnat repo <push|pull> <Alias> <HostPath> [options]' }
            }
        }
        'file' {
            switch ($tokens[0]) {
                'list' {
                    if ($tokens.Count -ne 1) { throw 'Usage: cnat file list' }
                    & $vmctl share files
                }
                'remove' {
                    if ($tokens.Count -ne 2) { throw 'Usage: cnat file remove <Alias>' }
                    & $vmctl share remove $tokens[1]
                }
                'add' {
                    if ($tokens.Count -lt 3) { throw 'Usage: cnat file add <Alias> <HostFilePath> [options]' }
                    $options = @{}
                    $reviewOptions = @{}
                    $switches = @{ '--push-only'='PushOnly'; '--copy-only'='CopyOnly'
                        '--normalize-timestamp'='NormalizeTimestamp'; '--allow-sensitive'='AllowSensitive' }
                    for ($i = 3; $i -lt $tokens.Count; $i++) {
                        $option = $tokens[$i]
                        if ($option -ceq '--guest-name') {
                            $options.GuestName = Read-CnatCliOptionValue $tokens $i
                            $i++
                        } elseif (Read-CnatCliReviewOption $reviewOptions $tokens ([ref]$i)) { continue }
                        elseif ($switches.ContainsKey($option)) { $options[$switches[$option]] = $true }
                        else { throw 'Unknown file add option. See cnat help.' }
                    }
                    if ($options.PushOnly) {
                        $workPass = Get-CnatWorkPassword
                        $options.Pass = $workPass
                    }
                    $reviewTempDir = New-CnatReviewTempDirectory
                    $options.Inspector = New-CnatAgyInspector -TempDir $reviewTempDir @reviewOptions
                    & $vmctl share file $tokens[1] $tokens[2] @options
                }
                default { throw 'Usage: cnat file <add|list|remove>' }
            }
        }
        'dir' {
            $vmCommand = (Get-Command Invoke-CnatCliDirectoryVmCommand -CommandType Function).ScriptBlock
            switch ($tokens[0]) {
                'list' {
                    if ($tokens.Count -ne 1) { throw 'Usage: cnat dir list' }
                    Get-CnatSanitizedDirectories | Select-Object Alias,FileCount,GuestPath,Exists
                }
                'remove' {
                    if ($tokens.Count -ne 2) { throw 'Usage: cnat dir remove <Alias>' }
                    if (Remove-CnatSanitizedDirectory -Alias $tokens[1] -VmCommand $vmCommand) {
                        Write-Output 'Sanitized directory share removed.'
                    }
                }
                'add' {
                    if ($tokens.Count -lt 3) { throw 'Usage: cnat dir add <Alias> <HostDir> [options]' }
                    $options = @{ VmCommand=$vmCommand }
                    $reviewOptions = @{}
                    for ($i = 3; $i -lt $tokens.Count; $i++) {
                        if (Read-CnatCliReviewOption $reviewOptions $tokens ([ref]$i)) { continue }
                        switch -CaseSensitive ($tokens[$i]) {
                            '--allow-sensitive' { $options.AllowSensitive = $true }
                            '--max-files' {
                                $limit = 0
                                if (-not [int]::TryParse((Read-CnatCliOptionValue $tokens $i),[ref]$limit) -or $limit -lt 1 -or $limit -gt 20000) {
                                    throw '--max-files must be an integer in 1..20000.'
                                }
                                $options.MaxFiles = $limit
                                $i++
                            }
                            default { throw 'Unknown dir add option. See cnat help.' }
                        }
                    }
                    $reviewTempDir = New-CnatReviewTempDirectory
                    $options.Inspector = New-CnatAgyInspector -TempDir $reviewTempDir @reviewOptions
                    New-CnatSanitizedDirectory -Alias $tokens[1] -SourceDir $tokens[2] @options |
                        Select-Object Alias,FileCount,GuestPath,Exists
                }
                default { throw 'Usage: cnat dir <add|list|remove>' }
            }
        }
        'install-cli' {
            $options = @{}
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                switch ($tokens[$i]) {
                    '--bin-dir' { $options.BinDir = Read-CnatCliOptionValue $tokens $i; $i++ }
                    '--add-to-path' { $options.AddToUserPath = $true }
                    default { throw 'Usage: cnat install-cli [--bin-dir <Dir>] [--add-to-path]' }
                }
            }
            Install-CnatUserCli @options
        }
        'shell' {
            $options = @{}
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                switch -CaseSensitive ($tokens[$i]) {
                    '--workdir' { $options.Workdir = Read-CnatCliOptionValue $tokens $i; $i++ }
                    '--session' { $options.SessionName = Read-CnatCliOptionValue $tokens $i; $i++ }
                    '--no-tmux' { $options.NoTmux = $true }
                    '--claude' { $options.LaunchClaude = $true }
                    default { throw 'Usage: cnat shell [--workdir <GuestDir>] [--session <Name>] [--no-tmux] [--claude]' }
                }
            }
            Invoke-CnatTuiConnect @options -QuietExitCode
            exit $LASTEXITCODE
        }
        'tui' {
            if ($tokens.Count -ne 1) { throw 'Usage: cnat tui setup | build-relay | enable-vmx | disable-vmx | install-guest | status' }
            $paths = Get-CnatTuiStatePaths
            switch -CaseSensitive ($tokens[0]) {
                'setup' {
                    $null = Build-CnatPipeRelay -OutExe $paths.RelayExe
                    $null = Initialize-CnatTuiKeypair -SshDir $paths.SshDir
                    if ($CnatVmx.work -in @(Get-CnatRunning)) {
                        Write-Output 'Relay and keypair are ready. If serial0 is already enabled, run cnat tui install-guest. Otherwise power off the workstation and run cnat tui enable-vmx.'
                    } else {
                        $null = Set-CnatWorkSerialPipe
                        Write-Output 'Relay, keypair, and VMX serial0 are ready. Run cnat start, then cnat tui install-guest.'
                    }
                }
                'build-relay' { Build-CnatPipeRelay -OutExe $paths.RelayExe }
                'enable-vmx' { Set-CnatWorkSerialPipe }
                'disable-vmx' { Set-CnatWorkSerialPipe -Disable }
                'install-guest' {
                    $vmx = Get-CnatVmxMap $CnatVmx.work
                    Assert-CnatWorkSerialPolicy $vmx
                    if ($vmx['serial0.present'] -ine 'TRUE' -or $CnatVmx.work -notin @(Get-CnatRunning)) {
                        throw 'Enable VMX serial0 while the workstation is off, then run cnat start before installing the guest relay.'
                    }
                    $key = Initialize-CnatTuiKeypair -SshDir $paths.SshDir
                    $workPass = Get-CnatWorkPassword
                    $null = Install-CnatGuestTui -PublicKeyText $key.PublicKeyText -KnownHostsPath $paths.KnownHosts -WorkPass $workPass
                    Write-Output 'Guest serial SSH is ready. Run cnat shell.'
                }
                'status' {
                    "Relay binary=$([IO.File]::Exists($paths.RelayExe))"
                    "Keypair=$([IO.File]::Exists($paths.PrivateKey) -and [IO.File]::Exists($paths.PublicKey))"
                    "Known hosts=$([IO.File]::Exists($paths.KnownHosts))"
                    "Live Named Pipe=$(Test-CnatTuiPipe)"
                    $vmx = Get-CnatVmxMap $CnatVmx.work
                    "VMX serial0: present=$($vmx['serial0.present']) type=$($vmx['serial0.fileType']) path=$($vmx['serial0.fileName']) endpoint=$($vmx['serial0.pipe.endPoint'])"
                    Assert-CnatWorkSerialPolicy $vmx
                }
                default { throw 'Usage: cnat tui setup | build-relay | enable-vmx | disable-vmx | install-guest | status' }
            }
        }
        'shortcuts' {
            $options = @{}
            if ($tokens.Count -eq 3 -and $tokens[1] -ceq '--desktop-dir') {
                $options.DesktopDir = Read-CnatCliOptionValue $tokens 1
            } elseif ($tokens.Count -ne 1) { throw 'Usage: cnat shortcuts install [--desktop-dir <Dir>]' }
            if ($tokens[0] -cne 'install') { throw 'Usage: cnat shortcuts install [--desktop-dir <Dir>]' }
            Install-CnatDesktopShortcuts @options
        }
        { $_ -in 'run','claude' } {
            $options = @{}
            $reviewOptions = @{}
            $files = [Collections.Generic.List[string]]::new()
            $forward = [Collections.Generic.List[string]]::new()
            $here = $false
            $passthrough = $false
            $isClaude = $route.Command -eq 'claude'
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                $token = $tokens[$i]
                if ($passthrough) { $forward.Add($token); continue }
                if (Read-CnatCliReviewOption $reviewOptions $tokens ([ref]$i)) { continue }
                switch -CaseSensitive ($token) {
                    '--' {
                        $passthrough = $true
                        if ($isClaude) { $forward.Add($token) }
                    }
                    '--here' { $here = $true }
                    '--workdir' { $options.Workdir = Read-CnatCliOptionValue $tokens $i; $i++ }
                    '--add-file' { $files.Add((Read-CnatCliOptionValue $tokens $i)); $i++ }
                    '--timeout' { $options.TimeoutSeconds = Read-CnatCliTimeout (Read-CnatCliOptionValue $tokens $i); $i++ }
                    '--normalize-timestamp' { $options.NormalizeTimestamp = $true }
                    '--allow-sensitive' { $options.AllowSensitive = $true }
                    default {
                        $forward.Add($token)
                        if (-not $isClaude) { $passthrough = $true }
                    }
                }
            }
            if ($here -and $options.ContainsKey('Workdir')) { throw 'Use at most one of --here and --workdir.' }
            if ($options.ContainsKey('Workdir')) { Assert-CnatGuestWorkdir $options.Workdir }
            if (-not $isClaude -and (-not $forward.Count -or -not $forward[0])) { throw 'Usage: cnat run [options] [--] <Cmd> [Args...]' }
            $pipelineInput = @($input)
            $redirected = [Console]::IsInputRedirected
            $hasInput = $redirected -or $pipelineInput.Count -gt 0 -or $MyInvocation.ExpectingInput
            if ($isClaude -and (Test-CnatClaudeInteractiveRequest $forward.ToArray() $hasInput)) {
                if (-not $here -and -not $files.Count -and (Test-CnatTuiReady)) {
                    $tuiOptions = @{}
                    if ($options.ContainsKey('Workdir')) { $tuiOptions.Workdir = $options.Workdir }
                    if ($forward.Count) {
                        $inspector = New-CnatAgyInspector @reviewOptions
                        $tuiOptions.ExtraCommand = Invoke-CnatReviewClaudeArgs $forward.ToArray() $inspector
                    }
                    Invoke-CnatTuiConnect @tuiOptions -LaunchClaude -QuietExitCode
                    exit $LASTEXITCODE
                }
                [Console]::Error.WriteLine('For full-screen Claude, run cnat tui setup, then cnat tui install-guest after startup, and open cnat shell --claude.')
                if ($here -or $files.Count) {
                    [Console]::Error.WriteLine('Use --workdir for the terminal and cnat file add --push-only to stage attachments.')
                }
                exit 2
            }
            if ($here) {
                $herePath = Resolve-CnatHereGuestPath (Get-Location).Path (Get-CnatVmxMap $CnatVmx.work)
                if (-not $herePath.Matched) { throw '--here requires an active HGFS share covering the current directory.' }
                $options.Workdir = $herePath.GuestPath
            }
            if ($files.Count) { $reviewTempDir = New-CnatReviewTempDirectory }
            $inspector = New-CnatAgyInspector -TempDir $reviewTempDir @reviewOptions
            $argv = $forward.ToArray()
            if ($isClaude) {
                $argv = @('claude') + (Invoke-CnatReviewClaudeArgs $argv $inspector)
            } elseif ($argv[0] -cmatch '(?:^|/)claude\z') {
                $argv = @($argv[0]) + (Invoke-CnatReviewClaudeArgs @($argv | Select-Object -Skip 1) $inspector)
            }
            $workPass = Get-CnatWorkPassword
            $options.WorkPass = $workPass
            if ($hasInput) {
                try { $options.StdinBytes = Read-CnatCliStdin $pipelineInput $redirected }
                catch { Send-CnatOutboundValidationBlock $inspector '' 'stdin.txt'; throw }
            }
            $options.Inspector = $inspector
            $options.InspectBinaryStdin = $true
            $options.AddFiles = $files.ToArray()
            $options.Argv = $argv
            $result = Invoke-CnatWorkExec @options
            [Console]::Out.Write($result.StdOut)
            [Console]::Error.Write($result.StdErr)
            exit $result.ExitCode
        }
    }
    exit 0
} catch {
    $message = $_.Exception.Message
    foreach ($secret in @($workPass,$env:CNAT_WORK_PASS,$env:CNAT_GW_PASS)) {
        if ($secret) { $message = $message.Replace($secret,'***') }
    }
    [Console]::Error.WriteLine("[cnat] $message")
    exit 1
} finally {
    try { Remove-CnatReviewTempDirectory $reviewTempDir }
    catch { [Console]::Error.WriteLine('[cnat-review] Could not clean the temporary staging directory.') }
}
