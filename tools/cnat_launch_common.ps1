$CnatRoot = Split-Path $PSScriptRoot -Parent
$CnatVmrun = 'C:\Program Files\VMware\VMware Workstation\vmrun.exe'
$CnatVmctl = Join-Path $PSScriptRoot 'vmctl.ps1'
$CnatWindowsPs = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$CnatVmx = @{
    gw = Join-Path $CnatRoot 'vms\C-NAT-Gateway.vmx'
    work = Join-Path $CnatRoot 'vms\C-NAT-Workstation\C-NAT-Workstation.vmx'
}

function ConvertTo-CnatNativeArgument([string]$Argument) {
    $quoted = [regex]::Replace($Argument, '(\\*)"', '$1$1\"')
    '"' + [regex]::Replace($quoted, '(\\+)$', '$1$1') + '"'
}

function Invoke-CnatNative([string]$Program, [string[]]$Arguments, [int]$TimeoutSeconds = 30,
    [hashtable]$EnvironmentVariables, [string]$WorkingDirectory, [Text.Encoding]$OutputEncoding) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Program
    $info.Arguments = (@(foreach ($argument in $Arguments) { ConvertTo-CnatNativeArgument $argument })) -join ' '
    if ($WorkingDirectory) { $info.WorkingDirectory = $WorkingDirectory }
    if ($OutputEncoding) {
        $info.StandardOutputEncoding = $OutputEncoding
        $info.StandardErrorEncoding = $OutputEncoding
    }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($name in $EnvironmentVariables.Keys) {
        if ($null -eq $EnvironmentVariables[$name]) { $info.EnvironmentVariables.Remove($name) }
        else { $info.EnvironmentVariables[$name] = $EnvironmentVariables[$name] }
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw 'Could not start native command.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { if (-not $process.HasExited) { throw } }
            [void]$process.WaitForExit(2000)
            return [pscustomobject]@{Code=124;Text="Native command exceeded $TimeoutSeconds seconds."}
        }
        if (-not $stdout.Wait(2000) -or -not $stderr.Wait(2000)) {
            return [pscustomobject]@{Code=124;Text='Native output did not close before its deadline.'}
        }
        [pscustomobject]@{
            Code=$process.ExitCode; StdOut=$stdout.Result; StdErr=$stderr.Result
            Text=(($stdout.Result + [Environment]::NewLine + $stderr.Result).Trim())
        }
    } finally { $process.Dispose() }
}

function ConvertFrom-CnatVmList([string]$Text) {
    $lines = @($Text -split '\r?\n' | Where-Object { $_.Trim() })
    if (-not $lines.Count -or $lines[0] -notmatch '^Total running VMs:\s*(\d+)$') {
        throw 'VMware returned an unrecognized VM list.'
    }
    $count = [int]$Matches[1]
    if ($lines.Count -ne $count + 1) { throw 'VMware returned an incomplete VM list.' }
    $paths = @($lines | Select-Object -Skip 1 | ForEach-Object {
        if ($_ -notmatch '^([a-z]:\\|\\\\).+\.vmx$') { throw 'VMware returned an invalid VMX path.' }
        [IO.Path]::GetFullPath($_)
    })
    if (@($paths | Sort-Object -Unique).Count -ne $count) { throw 'VMware returned duplicate VMX paths.' }
    $paths
}

function Get-CnatRunning {
    $result = Invoke-CnatNative $CnatVmrun @('-T','ws','list')
    if ($result.Code -ne 0) { throw "vmrun list failed (exit=$($result.Code))." }
    ConvertFrom-CnatVmList $result.Text
}

function Invoke-CnatControl([string[]]$Arguments, [int]$TimeoutSeconds = 180) {
    Invoke-CnatNative $CnatWindowsPs (@('-NoProfile','-File',$CnatVmctl) + $Arguments) $TimeoutSeconds
}

function Invoke-CnatGuest([string]$Vm, [string]$Command, [int]$TimeoutSeconds = 60) {
    $path = Join-Path $env:TEMP ('cnat_preflight_' + [Guid]::NewGuid().ToString('N') + '.sh')
    try {
        [IO.File]::WriteAllText($path, ($Command -replace '\r\n', [string][char]10), [Text.UTF8Encoding]::new($false))
        Invoke-CnatControl @('execfile',$Vm,$path,'-OperationTimeoutSeconds',[string]$TimeoutSeconds) ($TimeoutSeconds + 100)
    } finally {
        Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
    }
}

function Get-CnatVmxMap([string]$Path) {
    $map = @{}
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if (-not $line.Trim() -or $line.TrimStart().StartsWith('#')) { continue }
        if ($line -notmatch '^\s*([^#\s=]+)\s*=\s*"([^"]*)"\s*$') {
            throw 'Cannot verify an unrecognized VMX entry.'
        }
        if ($map.ContainsKey($Matches[1])) { throw "Duplicate VMX key: $($Matches[1])" }
        $map[$Matches[1]] = $Matches[2]
    }
    $map
}

function Read-CnatFields([string]$Text) {
    $fields = @{}
    foreach ($line in $Text -split '\r?\n') {
        if ($line -cmatch '^([A-Z][A-Z0-9_]*)=(.*)$') {
            if ($fields.ContainsKey($Matches[1])) { throw "Duplicate observation: $($Matches[1])" }
            $fields[$Matches[1]] = $Matches[2]
        }
    }
    $fields
}

function Get-CnatInboundMappingCount([string]$Path) {
    $sections = @{}
    $section = ''
    foreach ($raw in [IO.File]::ReadAllLines($Path)) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        if ($line -match '^\[([^]]+)\]\s*(?:[;#].*)?$') {
            $section = $Matches[1].Trim()
            if ($section -in 'incomingtcp','incomingudp') {
                if ($sections.ContainsKey($section)) { throw "Duplicate NAT section: $section" }
                $sections[$section] = 0
            }
        } elseif ($sections.ContainsKey($section)) {
            if ($line -notmatch '^\d+\s*=\s*\S') { throw "Unrecognized mapping in NAT section $section." }
            $sections[$section]++
        }
    }
    if ($sections.Count -ne 2) { throw 'NAT configuration is missing a required inbound section.' }
    [int]($sections['incomingtcp'] + $sections['incomingudp'])
}

function Test-PublicIp([string]$Address) {
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($Address,[ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -cne $Address) {
        return $false
    }
    $a,$b,$c,$d = $ip.GetAddressBytes()
    return ($a -gt 0 -and $a -notin 10,127 -and $a -lt 224 -and
        -not ($a -eq 100 -and $b -ge 64 -and $b -le 127) -and -not ($a -eq 169 -and $b -eq 254) -and
        -not ($a -eq 172 -and $b -ge 16 -and $b -le 31) -and -not ($a -eq 192 -and ($b -eq 168 -or ($b -eq 0 -and $c -in 0,2))) -and
        -not ($a -eq 198 -and $b -in 18,19) -and
        -not ($a -eq 198 -and $b -eq 51 -and $c -eq 100) -and -not ($a -eq 203 -and $b -eq 0 -and $c -eq 113) -and
        $Address -ne '203.0.113.53')
}

function Get-CnatEntryPolicyFromText([string]$Nft, [string]$Mihomo) {
    $nftStatements = $Nft -creplace '(?m)#[^\r\n]*',''
    $portDefinitions = [regex]::Matches($nftStatements, '\bdefine\s+ANYTLS_PORT\b')
    $port = [regex]::Match($Nft, '(?m)^[ \t]*define[ \t]+ANYTLS_PORT[ \t]*=[ \t]*(?<value>[1-9][0-9]{0,4})[ \t]*(?:#[^\r\n]*)?\r?$')
    $sets = [regex]::Matches($nftStatements, '\bset\s+allowed_anytls_v4\b')
    $entry = [regex]::Match($Nft, '(?m)^[ \t]*set[ \t]+allowed_anytls_v4[ \t]*\{[ \t]*\r?\n[ \t]*type[ \t]+ipv4_addr[ \t]*\r?\n[ \t]*elements[ \t]*=[ \t]*\{\s*(?<ip>[0-9.]+)\s*\}[ \t]*\r?\n[ \t]*\}')
    if ($portDefinitions.Count -ne 1 -or -not $port.Success -or $sets.Count -ne 1 -or -not $entry.Success) {
        throw 'nftables.nft must define one ANYTLS_PORT and one IPv4 element in allowed_anytls_v4.'
    }

    $topKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($line in ($Mihomo -split '\r?\n' | Where-Object { $_ -cmatch '^[^ \t#]' })) {
        if ($line -cnotmatch '^([a-z][a-z0-9-]*):(?:[ \t]|$)' -or -not $topKeys.Add($Matches[1])) {
            throw 'config.yaml.template requires unique, unquoted top-level mapping keys.'
        }
    }
    $proxies = [regex]::Match($Mihomo, '(?ms)^proxies:[ \t]*\r?\n(?<body>.*?)(?=^[^ \t\r\n#]|\z)')
    if (-not $proxies.Success) {
        throw 'config.yaml.template must define one block-style proxies section.'
    }
    $body = $proxies.Groups['body']
    $lines = @($body.Value -split '\r?\n' | Where-Object { $_ -notmatch '^\s*(?:#.*)?$' })
    if (-not $lines.Count -or $lines[0] -cnotmatch '^  - name:[ \t]+EXIT-ANYTLS[ \t]*$') {
        throw 'config.yaml.template must contain one EXIT-ANYTLS proxy.'
    }
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($line in ($lines | Select-Object -Skip 1)) {
        if ($line -cnotmatch '^ {4}([a-z][a-z0-9-]*):[ \t]+\S.*$' -or -not $keys.Add($Matches[1]) -or $Matches[1] -ceq 'name') {
            throw 'config.yaml.template must contain one EXIT-ANYTLS proxy with unique scalar fields.'
        }
    }
    $server = [regex]::Match($body.Value, '(?m)^ {4}server:[ \t]+(?<ip>[0-9.]+)[ \t]*\r?$')
    $proxyPort = [regex]::Match($body.Value, '(?m)^ {4}port:[ \t]+(?<value>[1-9][0-9]{0,4})[ \t]*\r?$')
    if (-not $server.Success -or -not $proxyPort.Success -or $body.Value -cnotmatch '(?m)^ {4}type:[ \t]+anytls[ \t]*\r?$') {
        throw 'EXIT-ANYTLS must specify one IPv4 server and one decimal port.'
    }

    $ip = $entry.Groups['ip'].Value
    $nftPort = [int]$port.Groups['value'].Value
    $mihomoPort = [int]$proxyPort.Groups['value'].Value
    if (-not (Test-PublicIp $ip) -or -not (Test-PublicIp $server.Groups['ip'].Value)) {
        throw 'Both reviewed entry addresses must be canonical public IPv4 addresses.'
    }
    if ($nftPort -gt 65535 -or $mihomoPort -gt 65535) { throw 'Reviewed entry port must be in 1..65535.' }
    if ($ip -cne $server.Groups['ip'].Value -or $nftPort -ne $mihomoPort) {
        throw 'nftables.nft and config.yaml.template disagree on the reviewed entry IPv4 or port.'
    }
    [pscustomobject]@{
        Ip = $ip
        Port = $nftPort
        NftIpOffset = $entry.Groups['ip'].Index
        MihomoIpOffset = $body.Index + $server.Groups['ip'].Index
    }
}

function Get-CnatReviewedEntryPolicy([string]$BundlePath) {
    $nft = Join-Path $BundlePath 'etc\cnat\nftables.nft'
    $mihomo = Join-Path $BundlePath 'etc\mihomo\config.yaml.template'
    if (-not [IO.File]::Exists($nft) -or -not [IO.File]::Exists($mihomo)) {
        throw 'Reviewed entry policy requires gateway_bundle nftables.nft and config.yaml.template.'
    }
    Get-CnatEntryPolicyFromText ([IO.File]::ReadAllText($nft)) ([IO.File]::ReadAllText($mihomo))
}

function Resolve-CnatExpectedEntryPolicy([string]$BundlePath, [string]$ExpectedIp, [int]$ExpectedPort) {
    $policy = Get-CnatReviewedEntryPolicy $BundlePath
    if (($ExpectedIp -ne '' -and $ExpectedIp -cne $policy.Ip) -or
        ($ExpectedPort -ne 0 -and $ExpectedPort -ne $policy.Port)) {
        throw "Expected entry must match the reviewed gateway_bundle policy ($($policy.Ip):$($policy.Port)). Rotate the gateway and gateway_bundle together using tools\sync_cnat_entry_ip.ps1."
    }
    $policy
}

function Assert-CnatRawStartAllowed([string]$Action, [string]$Target, [switch]$AllowUncheckedStart) {
    if ($Action -in 'start','resume' -and $Target -in 'work','all' -and -not $AllowUncheckedStart) {
        throw 'Use tools\start_cnat_checked.ps1 for a controlled cold boot. Raw start/resume of work or all requires -AllowUncheckedStart for maintenance.'
    }
}

function Resolve-CnatShareMode([switch]$ReadOnly, [switch]$Writable) {
    if ($ReadOnly -and $Writable) { throw 'Specify at most one of -ReadOnly and -Writable.' }
    if ($Writable) { return 'writable' }
    'readonly'
}

function Assert-CnatShareAlias([string]$Alias) {
    if ($Alias -cnotmatch '^[A-Za-z0-9_-]{1,32}$') {
        throw 'Share alias must use 1 to 32 ASCII letters, digits, underscores, or hyphens.'
    }
}

function Test-CnatBareGitLayout([IO.DirectoryInfo]$Directory) {
    [IO.File]::Exists((Join-Path $Directory.FullName 'HEAD')) -and
        [IO.Directory]::Exists((Join-Path $Directory.FullName 'objects')) -and
        [IO.Directory]::Exists((Join-Path $Directory.FullName 'refs'))
}

function Resolve-CnatShareDirectory([string]$Path) {
    if (-not $Path) { throw 'Specify a host directory for the share.' }
    $directory = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($directory -isnot [IO.DirectoryInfo]) { throw 'Share path must be a filesystem directory.' }
    $full = $directory.FullName.TrimEnd('\')
    $vmDir = Join-Path $CnatRoot 'vms'
    if ($full -ieq $directory.Root.FullName.TrimEnd('\') -or $full -match '^[A-Za-z]:\\Windows(\\|$)' -or
        $full -match '^[A-Za-z]:\\Users(\\[^\\]+)?$' -or $full -ieq $vmDir -or
        $full.StartsWith($vmDir + '\',[StringComparison]::OrdinalIgnoreCase) -or
        $vmDir.StartsWith($full + '\',[StringComparison]::OrdinalIgnoreCase)) {
        throw "Refused share of a drive root, system directory, profile root, or directory exposing the VM disks: $full"
    }
    for ($ancestor = $directory; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
        if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Share path traverses a symbolic link or junction. Stage a clean working copy in a regular directory.'
        }
        if ($ancestor.Name -in '.git','.hg','.sl','.jj' -or (Test-CnatBareGitLayout $ancestor)) {
            throw 'Refused share inside version-control metadata or a bare Git repository. Stage a clean working copy.'
        }
    }
    $full
}

function Test-CnatHostOnlyReviewName([string]$Name) {
    $Name -match '\A\.cnat-(?:redact-vault|redact-rules|review-config)(?:[.-]|\z)'
}

function Get-CnatShareSensitivePaths([string]$Directory) {
    $pending = [Collections.Generic.Stack[object]]::new()
    $pending.Push(@{Path=$Directory; Depth=0})
    $scanned = 0
    while ($pending.Count) {
        $current = $pending.Pop()
        foreach ($entry in ([IO.DirectoryInfo]::new($current.Path)).EnumerateFileSystemInfos()) {
            if (Test-CnatHostOnlyReviewName $entry.Name) { throw 'Refused share containing host-only CNAT redaction state.' }
            $relative = $entry.FullName.Substring($Directory.Length + 1)
            if ((++$scanned) -gt 20000 -or $current.Depth -ge 16 -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Share inspection cannot safely cover '$relative' (scan limit or linked path). Stage a clean working copy."
            }
            if ($entry.Name -in '.git','.hg','.sl','.jj','.husky','.githooks' -or
                ($entry -is [IO.DirectoryInfo] -and (Test-CnatBareGitLayout $entry)) -or
                $entry.Name -match '^(?:\.env(?:\..*)?|\.mcp\.json|CLAUDE\.md|\.ssh|id_rsa|id_ed25519)$|\.(pem|key)$' -or
                $entry.Name -in '.vscode','.idea','desktop.ini','Thumbs.db','.aws','.kube','.docker','.gnupg','.npmrc','.pypirc','.netrc' -or
                $entry.Extension -in '.pfx','.p12','.kdbx','.ovpn' -or
                $relative -match '(?:^|\\)\.claude\\settings(?:\.local)?\.json$') {
                $relative
            }
            if ($entry -is [IO.DirectoryInfo]) {
                $pending.Push(@{Path=$entry.FullName; Depth=$current.Depth + 1})
            }
        }
    }
}

function Assert-CnatShareContent([string]$Directory, [switch]$AllowSensitive, [switch]$Writable) {
    $sensitive = @(Get-CnatShareSensitivePaths $Directory | Sort-Object)
    if ($AllowSensitive) { return }
    if ($sensitive.Count) {
        throw ("Refused sensitive, auto-load or version-control paths: " + ($sensitive -join ', ') +
            '. Writable content can cause commands to run on the host. Stage a clean working copy, or use -AllowSensitive only after reviewing the risk.')
    }
    for ($parent = [IO.DirectoryInfo]::new($Directory); $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Name -in '.husky','.githooks') {
            throw 'Refused share inside a Git hook directory. Host tools can execute guest-modified hooks. Stage a clean working copy.'
        }
        if ($Writable) {
            foreach ($marker in '.git','.hg','.sl','.jj') {
                $metadata = Join-Path $parent.FullName $marker
                if ([IO.File]::Exists($metadata) -or [IO.Directory]::Exists($metadata)) {
                    throw "Refused writable share inside a version-controlled working tree ($marker). Host tools can execute guest-modified files. Share the subdirectory read-only or stage a clean working copy outside the tree."
                }
            }
        }
    }
}

function Get-CnatShareSlots([hashtable]$Map) {
    @($Map.Keys | ForEach-Object {
        if ($_ -match '^(sharedFolder[0-9]+)\.') { $Matches[1] }
    } | Sort-Object -Unique)
}

function Get-CnatShareAliasSlots([hashtable]$Map, [string]$Alias) {
    Get-CnatShareSlots $Map | Where-Object { $Map["$_.guestName"] -ieq $Alias }
}

function Assert-CnatShareState([hashtable]$Map, [string]$Alias, [string]$Directory, [string]$Mode) {
    $slots = @(Get-CnatShareAliasSlots $Map $Alias)
    $writeAccess = if ($Mode -eq 'readonly') { 'FALSE' } else { 'TRUE' }
    if ($slots.Count -ne 1) { throw 'VMX does not contain exactly one entry for the requested share alias.' }
    $slot = $slots[0]
    if ($Map["$slot.guestName"] -cne $Alias -or $Map["$slot.hostPath"] -ine $Directory -or
        $Map["$slot.enabled"] -cne 'TRUE' -or $Map["$slot.writeAccess"] -cne $writeAccess) {
        throw 'VMX share alias, host path, enabled state, or write access did not verify.'
    }
}

function Write-CnatShareCleanupStatus([hashtable]$Map) {
    $slots = @(Get-CnatShareSlots $Map)
    if ($slots.Count -or ($Map.ContainsKey('sharedFolder.maxNum') -and $Map['sharedFolder.maxNum'] -cne '0')) {
        $remaining = @($slots | ForEach-Object { if ($Map["$_.guestName"]) { $Map["$_.guestName"] } else { $_ } })
        Write-Warning "Residual VMX share configuration (maxNum=$($Map['sharedFolder.maxNum']), entries=$($remaining -join ', ')). start_cnat_checked.ps1 requires zero configured shares on the next cold boot."
    } else {
        Write-Output 'SHARE_CONFIG_EMPTY: workstation VMX has zero configured shares.'
    }
}

function Add-CnatVerifiedShare {
    param(
        [string]$Vmx, [string]$Alias, [string]$Path,
        [switch]$ReadOnly, [switch]$Writable, [switch]$AllowSensitive,
        [scriptblock]$VmCommand
    )
    $mode = Resolve-CnatShareMode -ReadOnly:$ReadOnly -Writable:$Writable
    Assert-CnatShareAlias $Alias
    $directory = Resolve-CnatShareDirectory $Path
    Assert-CnatShareContent $directory -AllowSensitive:$AllowSensitive -Writable:$Writable

    $before = Get-CnatVmxMap $Vmx
    $existing = @(Get-CnatShareAliasSlots $before $Alias)
    if ($existing.Count) {
        try { Assert-CnatShareState $before $Alias $directory $mode }
        catch { throw "Share alias '$Alias' already has a different or ambiguous VMX configuration. Remove it explicitly before reusing it." }
        $null = & $VmCommand @('enableSharedFolders',$Vmx)
        Assert-CnatShareState (Get-CnatVmxMap $Vmx) $Alias $directory $mode
        return "SHARE_VERIFIED: /mnt/hgfs/$Alias <-> $directory ($mode)"
    }

    $null = & $VmCommand @('enableSharedFolders',$Vmx)
    try {
        $null = & $VmCommand @('addSharedFolder',$Vmx,$Alias,$directory)
        $null = & $VmCommand @('setSharedFolderState',$Vmx,$Alias,$directory,$mode)
        Assert-CnatShareState (Get-CnatVmxMap $Vmx) $Alias $directory $mode
    } catch {
        $failure = $_.Exception.Message
        try {
            $removeFailure = $null
            try { $null = & $VmCommand @('removeSharedFolder',$Vmx,$Alias) }
            catch { $removeFailure = $_.Exception.Message }
            $after = Get-CnatVmxMap $Vmx
            if (@(Get-CnatShareAliasSlots $after $Alias).Count -or
                @(Get-CnatShareSlots $after).Count -ne @(Get-CnatShareSlots $before).Count) {
                throw 'VMX still contains the alias or its share entry count changed.'
            }
            if ($removeFailure) { throw "Alias is absent from the VMX, but removeSharedFolder failed: $removeFailure" }
        } catch {
            $rollbackFailure = $_.Exception.Message
            $isolation = try {
                $null = & $VmCommand @('disableSharedFolders',$Vmx)
                'Shared folders were disabled as containment. Inspect and remove residual entries before cold boot.'
            } catch { 'Disabling shared folders also failed. Inspect the workstation immediately.' }
            throw "Share add failed for '$Alias': $failure. Rollback failed: $rollbackFailure. $isolation"
        }
        throw "Share add failed for '$Alias': $failure. Rollback verified: alias absent from workstation VMX."
    }
    "SHARE_ADDED: /mnt/hgfs/$Alias <-> $directory ($mode)"
}
