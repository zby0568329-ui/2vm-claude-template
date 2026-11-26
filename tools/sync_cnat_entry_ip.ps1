[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$NewEntryIp,
    [switch]$UpdateLiveGateway
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')

function Replace-CnatEntryFile([string]$Source, [string]$Destination, [string]$Backup) {
    [IO.File]::Replace($Source,$Destination,$Backup)
}

function Invoke-CnatEntryIpSync {
    param(
        [string]$BundlePath, [string]$NewIp,
        [scriptblock]$Approve, [scriptblock]$RefreshGateway
    )
    if (-not (Test-PublicIp $NewIp)) { throw 'NewEntryIp must be a canonical public IPv4 accepted by cnat-refresh-ip.' }

    $stage = Join-Path (Split-Path $BundlePath -Parent) ('.cnat-entry-' + [Guid]::NewGuid().ToString('N'))
    $items = @(
        [pscustomobject]@{ Relative='etc\cnat\nftables.nft'; Offset='NftIpOffset' }
        [pscustomobject]@{ Relative='etc\mihomo\config.yaml.template'; Offset='MihomoIpOffset' }
    )
    $keepBackups = $false
    try {
        $policy = Get-CnatReviewedEntryPolicy $BundlePath
        foreach ($item in $items) {
            $item | Add-Member NoteProperty LivePath (Join-Path $BundlePath $item.Relative)
            $item | Add-Member NoteProperty Candidate (Join-Path $stage $item.Relative)
            $item | Add-Member NoteProperty Backup ($item.Candidate + '.backup')
            $item | Add-Member NoteProperty Hash (Get-FileHash -LiteralPath $item.LivePath -Algorithm SHA256).Hash
            $bytes = [IO.File]::ReadAllBytes($item.LivePath)
            $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
            $utf8 = [Text.UTF8Encoding]::new($hasBom,$true)
            $skip = if ($hasBom) { 3 } else { 0 }
            $value = $utf8.GetString($bytes,$skip,$bytes.Length-$skip)
            $index = $policy.($item.Offset)
            if ($value.Substring($index,$policy.Ip.Length) -cne $policy.Ip) { throw 'Reviewed policy changed during candidate preparation.' }
            $updated = $value.Remove($index,$policy.Ip.Length).Insert($index,$NewIp)
            [void][IO.Directory]::CreateDirectory((Split-Path $item.Candidate -Parent))
            [IO.File]::WriteAllText($item.Candidate,$updated,$utf8)
        }

        $candidate = Get-CnatReviewedEntryPolicy $stage
        if ($candidate.Ip -cne $NewIp -or $candidate.Port -ne $policy.Port) { throw 'Candidate entry policy did not verify.' }
        if (-not (& $Approve $policy $candidate)) { return }
        if ($RefreshGateway) {
            try { $null = & $RefreshGateway $NewIp }
            catch { throw "Gateway refresh was not confirmed. The local bundle was left unchanged. Check cnat-verify before retrying. $($_.Exception.Message)" }
        }

        try {
            foreach ($item in $items) {
                if ((Get-FileHash -LiteralPath $item.LivePath -Algorithm SHA256).Hash -cne $item.Hash) {
                    throw 'A local policy file changed during the rotation.'
                }
            }
            if ($policy.Ip -cne $NewIp) {
                foreach ($item in $items) { Replace-CnatEntryFile $item.Candidate $item.LivePath $item.Backup }
            }
            $committed = Get-CnatReviewedEntryPolicy $BundlePath
            if ($committed.Ip -cne $NewIp -or $committed.Port -ne $policy.Port) { throw 'Committed entry policy did not verify.' }
        } catch {
            $failure = $_.Exception.Message
            foreach ($item in $items) {
                if (-not [IO.File]::Exists($item.Backup)) { continue }
                try {
                    [IO.File]::Replace($item.Backup,$item.LivePath,[NullString]::Value)
                    if ((Get-FileHash -LiteralPath $item.LivePath -Algorithm SHA256).Hash -cne $item.Hash) {
                        throw 'Restored bytes did not verify.'
                    }
                } catch { $keepBackups = $true }
            }
            $gatewayNote = if ($RefreshGateway) { ' The gateway refresh already completed. Reconcile both sides before controlled relaunch.' }
            if ($keepBackups) { throw "Local commit and rollback failed. Inspect recovery files in $stage. $failure$gatewayNote" }
            throw "Local commit aborted. Any replaced local files were restored. $failure$gatewayNote"
        }
        Write-Output "ENTRY_POLICY_SYNCED $($committed.Ip):$($committed.Port)"
    } finally {
        if (-not $keepBackups -and [IO.Directory]::Exists($stage)) {
            foreach ($item in $items) {
                if (-not $item.Candidate) { continue }
                [IO.File]::Delete($item.Candidate)
                [IO.File]::Delete($item.Backup)
                $dir = Split-Path $item.Candidate -Parent
                if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir) }
            }
            [IO.Directory]::Delete((Join-Path $stage 'etc'))
            [IO.Directory]::Delete($stage)
        }
    }
}

$mutexes = @(
    [Threading.Mutex]::new($false,'Local\CNAT_DualVM_Lifecycle')
    [Threading.Mutex]::new($false,'Local\CNAT_DualVM_Zero_Audit')
)
$held = [Collections.Generic.List[Threading.Mutex]]::new()
try {
    foreach ($mutex in $mutexes) {
        if (-not $mutex.WaitOne(0)) { throw 'A guarded lifecycle operation or zero-escape audit is active.' }
        $held.Add($mutex)
    }
    $refresh = if ($UpdateLiveGateway) {
        {
            param($ip)
            $result = Invoke-CnatGuest gw "cnat-refresh-ip $ip" 120
            if ($result.Code -ne 0) { throw "cnat-refresh-ip exited with code $($result.Code)." }
        }
    }
    Invoke-CnatEntryIpSync -BundlePath (Join-Path $CnatRoot 'gateway_bundle') -NewIp $NewEntryIp -RefreshGateway $refresh -Approve {
        param($current,$candidate)
        $operation = if ($UpdateLiveGateway) { 'Refresh running gateway, then commit local candidates' } else { 'Commit local candidates only' }
        $PSCmdlet.ShouldProcess("$($current.Ip):$($current.Port) -> $($candidate.Ip):$($candidate.Port)",$operation)
    }
    Write-Output 'Verification commands from the repository root:'
    Write-Output '  powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\test_cnat_gate.ps1'
    Write-Output '  .\tools\vmctl.ps1 exec gw cnat-verify'
    Write-Output '  .\tools\stop_cnat.ps1'
    Write-Output '  .\tools\start_cnat_checked.ps1'
} finally {
    foreach ($mutex in $held) { $mutex.ReleaseMutex() }
    foreach ($mutex in $mutexes) { $mutex.Dispose() }
}
