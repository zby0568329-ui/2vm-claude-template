<#
.SYNOPSIS
    Minimal, auditable VMware Workstation automation wrapper for Antigravity & Codex.
    Uses VMware's official vmrun.exe over VMCI (open-vm-tools) — ZERO extra network ports,
    ZERO vmrest daemon, ZERO hardcoded credentials.

.NOTES
    Set temporary test credentials via environment variables (never commit to git):
      $env:CNAT_GW_PASS   = "<alpine_root_password>"
      $env:CNAT_WORK_PASS = "<ubuntu_dev_password>"

    Examples:
      .\vmctl.ps1 status
      .\vmctl.ps1 snap all Stage1-Accepted-Clean
      .\start_cnat_checked.ps1
      .\vmctl.ps1 exec work "ip -br a; curl -sS -m 10 https://1.1.1.1/cdn-cgi/trace"
      .\vmctl.ps1 exec gw "cnat-verify | head -n 40"
      .\vmctl.ps1 suspend all
      .\vmctl.ps1 resume all -AllowUncheckedStart  # maintenance only
      .\vmctl.ps1 screen work .\work_screen.png
      .\stop_cnat.ps1
#>
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('status','start','stop','suspend','resume','snap','revert','snaps','exec','execfile','push','pull','screen','share')]
    [string]$Action,

    [Parameter(Position = 1)]
    [ValidateSet('gw','work','all','enable','disable','list','add','remove','')]
    [string]$Target = 'all',

    [Parameter(Position = 2)]
    [string]$Arg1 = '',

    [Parameter(Position = 3)]
    [string]$Arg2 = '',

    [switch]$Hard,
    [switch]$AllowHardFallback,
    [switch]$Gui,
    [switch]$ReadOnly,
    [switch]$Writable,
    [switch]$AllowSensitive,
    [switch]$AllowUncheckedStart,
    [ValidateRange(5,600)][int]$OperationTimeoutSeconds = 120,
    [string]$User = '',
    [string]$Pass = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')

Assert-CnatRawStartAllowed $Action $Target -AllowUncheckedStart:$AllowUncheckedStart

$Vmrun = $CnatVmrun
if (-not (Test-Path $Vmrun)) {
    throw "vmrun.exe not found at $Vmrun"
}

$Vms = @{
    gw   = @{
        Vmx     = $CnatVmx.gw
        User    = 'root'
        EnvPass = 'CNAT_GW_PASS'
    }
    work = @{
        Vmx     = $CnatVmx.work
        User    = 'dev'
        EnvPass = 'CNAT_WORK_PASS'
    }
}

function Invoke-Vmrun {
    param([string[]]$VmArgs)
    $timeout = if ($VmArgs -contains 'CopyFileFromGuestToHost' -or $VmArgs -contains 'CopyFileFromHostToGuest') {
        [Math]::Min($OperationTimeoutSeconds,30)
    } else { $OperationTimeoutSeconds }
    $native = Invoke-CnatNative $Vmrun (@('-T','ws') + $VmArgs) $timeout
    if ($native.Code -ne 0) {
        $safe = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $VmArgs.Length; $i++) {
            if ($VmArgs[$i] -eq '-gp' -and ($i + 1) -lt $VmArgs.Length) {
                $safe.Add('-gp')
                $safe.Add('***')
                $i++
            } else {
                $safe.Add($VmArgs[$i])
            }
        }
        throw "vmrun failed (exit=$($native.Code)): $($safe -join ' ')"
    }
    if ($native.Text) { Write-Output $native.Text }
}

function Get-GuestCreds {
    param([string]$Key)
    $u = if ($User) { $User } else { $Vms[$Key].User }
    $p = if ($Pass) { $Pass } else { [Environment]::GetEnvironmentVariable($Vms[$Key].EnvPass) }
    if (-not $p) {
        throw "Missing guest password for '$Key'. Set `$env:$($Vms[$Key].EnvPass) or pass -Pass."
    }
    return @{ User = $u; Pass = $p }
}

function Resolve-Order {
    param([string]$T, [switch]$Reverse)
    if ($T -eq 'all') {
        if ($Reverse) { return @('work', 'gw') }
        return @('gw', 'work')
    }
    if (-not $Vms.ContainsKey($T)) { throw "Specify target: gw | work | all" }
    return @($T)
}

switch ($Action) {
    'status' {
        Write-Output "=== RUNNING VMS ==="
        Invoke-Vmrun @('list')
        foreach ($k in @('gw','work')) {
            Write-Output "=== SNAPSHOTS ($k) ==="
            Invoke-Vmrun @('listSnapshots',$Vms[$k].Vmx)
        }
    }

    'snaps' {
        foreach ($k in (Resolve-Order $Target)) {
            Write-Output "=== SNAPSHOTS ($k) ==="
            Invoke-Vmrun @('listSnapshots', $Vms[$k].Vmx)
        }
    }

    'start' {
        $mode = if ($Gui) { 'gui' } else { 'nogui' }
        $list = Resolve-Order $Target
        foreach ($k in $list) {
            Write-Output "Starting $k ($mode)..."
            Invoke-Vmrun @('start', $Vms[$k].Vmx, $mode)
            if ($Target -eq 'all' -and $k -eq 'gw') {
                Write-Output "Waiting 12s for C-NAT-Gateway firewall & mihomo boot..."
                Start-Sleep -Seconds 12
            }
        }
    }

    'stop' {
        $mode = if ($Hard) { 'hard' } else { 'soft' }
        foreach ($k in (Resolve-Order $Target -Reverse)) {
            $vmx = $Vms[$k].Vmx
            if ($vmx -notin @(Get-CnatRunning)) {
                Write-Output ("{0}_STOP_MODE=not_running" -f $k.ToUpper())
                continue
            }
            $requestedMode = $mode
            $gwPass = if ($k -eq 'gw' -and -not $Hard) {
                if ($Pass) { $Pass } else { [Environment]::GetEnvironmentVariable($Vms[$k].EnvPass) }
            }
            if ($gwPass) {
                $r = Invoke-CnatNative $Vmrun @('-T','ws','-gu','root','-gp',$gwPass,'runProgramInGuest',$vmx,
                    '/bin/sh','-c',"sync; nohup sh -c 'sleep 1; /sbin/poweroff' >/dev/null 2>&1 </dev/null &")
                if ($r.Code -ne 0) { throw "Gateway guest shutdown request failed (exit=$($r.Code))." }
                $requestedMode = 'graceful'
            } else {
                Invoke-Vmrun @('stop',$vmx,$mode)
            }
            $timer = [Diagnostics.Stopwatch]::StartNew()
            do {
                $stillRunning = $vmx -in @(Get-CnatRunning)
                if ($stillRunning) { Start-Sleep -Seconds 1 }
            } while ($stillRunning -and $timer.Elapsed.TotalSeconds -lt 30)
            if ($stillRunning -and $AllowHardFallback -and -not $Hard -and $k -eq 'gw') {
                Invoke-Vmrun @('stop',$vmx,'hard')
                $stillRunning = $vmx -in @(Get-CnatRunning)
                $requestedMode = 'hard_fallback'
            }
            if ($stillRunning) { throw "Stop not confirmed for $k after a $requestedMode request." }
            Write-Output ("{0}_STOP_MODE={1}" -f $k.ToUpper(), $requestedMode)
        }
    }

    'suspend' {
        $mode = if ($Hard) { 'hard' } else { 'soft' }
        foreach ($k in (Resolve-Order $Target -Reverse)) {
            Write-Output "Suspending $k ($mode)..."
            Invoke-Vmrun @('suspend', $Vms[$k].Vmx, $mode)
        }
    }

    'resume' {
        $mode = if ($Gui) { 'gui' } else { 'nogui' }
        foreach ($k in (Resolve-Order $Target)) {
            Write-Output "Resuming $k ($mode)..."
            Invoke-Vmrun @('start', $Vms[$k].Vmx, $mode)
            if ($Target -eq 'all' -and $k -eq 'gw') {
                Start-Sleep -Seconds 3
            }
        }
    }

    'snap' {
        if (-not $Arg1) { throw "Usage: vmctl.ps1 snap <gw|work|all> <SnapshotName>" }
        foreach ($k in (Resolve-Order $Target)) {
            Write-Output "Taking snapshot '$Arg1' on $k..."
            Invoke-Vmrun @('snapshot', $Vms[$k].Vmx, $Arg1)
        }
    }

    'revert' {
        if (-not $Arg1) { throw "Usage: vmctl.ps1 revert <gw|work|all> <SnapshotName>" }
        foreach ($k in (Resolve-Order $Target -Reverse)) {
            Write-Output "Reverting $k to snapshot '$Arg1'..."
            Invoke-Vmrun @('revertToSnapshot', $Vms[$k].Vmx, $Arg1)
        }
    }

    'push' {
        if ($Target -notin @('gw','work') -or -not $Arg1 -or -not $Arg2) {
            throw "Usage: vmctl.ps1 push <gw|work> <HostFile> <GuestPath>"
        }
        $c = Get-GuestCreds $Target
        Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromHostToGuest', $Vms[$Target].Vmx, $Arg1, $Arg2)
        Write-Output "PUSH_OK: $Arg1 -> ${Target}:$Arg2"
    }

    'pull' {
        if ($Target -notin @('gw','work') -or -not $Arg1 -or -not $Arg2) {
            throw "Usage: vmctl.ps1 pull <gw|work> <GuestPath> <HostFile>"
        }
        $c = Get-GuestCreds $Target
        Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromGuestToHost', $Vms[$Target].Vmx, $Arg1, $Arg2)
        Write-Output "PULL_OK: ${Target}:$Arg1 -> $Arg2"
    }

    'screen' {
        if ($Target -notin @('gw','work') -or -not $Arg1) {
            throw "Usage: vmctl.ps1 screen <gw|work> <HostPngPath>"
        }
        $c = Get-GuestCreds $Target
        Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'captureScreen', $Vms[$Target].Vmx, $Arg1)
        Write-Output "SCREEN_OK: $Arg1"
    }

    'share' {
        $workVmx = $Vms['work'].Vmx
        $shareMutex = [Threading.Mutex]::new($false,'Local\CNAT_DualVM_Lifecycle')
        $shareLocked = $false
        try {
            if ($Target -ne 'list') {
                $shareLocked = $shareMutex.WaitOne(0)
                if (-not $shareLocked) { throw 'Another guarded lifecycle or share operation is active.' }
            }
            switch ($Target) {
                'enable' {
                    Invoke-Vmrun @('enableSharedFolders', $workVmx)
                    Write-Output "SHARE_ENABLED: C-NAT-Workstation"
                }
                'disable' {
                    try { Invoke-Vmrun @('disableSharedFolders', $workVmx) }
                    finally { Write-CnatShareCleanupStatus (Get-CnatVmxMap $workVmx) }
                    Write-Output "SHARE_DISABLED: C-NAT-Workstation"
                }
                'list' {
                    $c = Get-GuestCreds 'work'
                    $tmpOut = Join-Path $env:TEMP ("vmshare_" + [Guid]::NewGuid().ToString('N').Substring(0,8) + ".out")
                    $guestOut = "/tmp/vmshare_list.out"
                    try {
                        & $Vmrun -T ws -gu $c.User -gp $c.Pass runProgramInGuest $workVmx /bin/sh -c "(vmware-hgfsclient 2>&1; echo '--- /mnt/hgfs ---'; ls -la /mnt/hgfs 2>&1) > $guestOut" *> $null
                        Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromGuestToHost', $workVmx, $guestOut, $tmpOut)
                        Write-Output ([System.IO.File]::ReadAllText($tmpOut).TrimEnd())
                    } finally {
                        & $Vmrun -T ws -gu $c.User -gp $c.Pass runProgramInGuest $workVmx /bin/rm -f $guestOut *> $null
                        Remove-Item -Force -ErrorAction SilentlyContinue $tmpOut
                    }
                }
                'add' {
                    Add-CnatVerifiedShare -Vmx $workVmx -Alias $Arg1 -Path $Arg2 -ReadOnly:$ReadOnly -Writable:$Writable -AllowSensitive:$AllowSensitive -VmCommand {
                        param([string[]]$Arguments)
                        Invoke-Vmrun -VmArgs $Arguments
                    }
                }
                'remove' {
                    if (-not $Arg1) {
                        throw "Usage: vmctl.ps1 share remove <EnglishAlias>"
                    }
                    Assert-CnatShareAlias $Arg1
                    try { Invoke-Vmrun @('removeSharedFolder', $workVmx, $Arg1) }
                    finally {
                        $map = Get-CnatVmxMap $workVmx
                        Write-CnatShareCleanupStatus $map
                    }
                    if (@(Get-CnatShareAliasSlots $map $Arg1).Count) { throw "Share '$Arg1' remains configured in the workstation VMX." }
                    Write-Output "SHARE_REMOVED: $Arg1"
                }
                default {
                    throw "Usage: vmctl.ps1 share <enable|disable|list|add|remove> [Alias] [HostFolderPath] [-ReadOnly|-Writable] [-AllowSensitive]"
                }
            }
        } finally {
            if ($shareLocked) { $shareMutex.ReleaseMutex() }
            $shareMutex.Dispose()
        }
    }

    { $_ -in @('exec','execfile') } {
        if ($Target -notin @('gw','work') -or -not $Arg1) {
            throw "Usage: vmctl.ps1 $Action <gw|work> <ShellCommand|LocalScriptPath>"
        }
        $c = Get-GuestCreds $Target
        $id = [Guid]::NewGuid().ToString('N').Substring(0, 10)
        $localSh  = Join-Path $env:TEMP "vmctl_$id.sh"
        $localOut = Join-Path $env:TEMP "vmctl_$id.out"
        $localRc  = Join-Path $env:TEMP "vmctl_$id.rc"
        $guestSh  = "/tmp/vmctl_$id.sh"
        $guestOut = "/tmp/vmctl_$id.out"
        $guestRc  = "/tmp/vmctl_$id.rc"

        $rawCmd = if ($Action -eq 'execfile') { [System.IO.File]::ReadAllText($Arg1, [System.Text.Encoding]::UTF8) } else { $Arg1 }
        $cmdLf = ($rawCmd -replace "`r`n", "`n" -replace "`r", "`n")
        $scriptBody = "#!/bin/sh`n(`n$cmdLf`n) > $guestOut 2>&1`necho `$? > $guestRc`n"
        [System.IO.File]::WriteAllText($localSh, $scriptBody, (New-Object System.Text.UTF8Encoding($false)))

        try {
            Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromHostToGuest', $Vms[$Target].Vmx, $localSh, $guestSh)
            $run = Invoke-CnatNative $Vmrun @('-T','ws','-gu',$c.User,'-gp',$c.Pass,'runProgramInGuest',
                $Vms[$Target].Vmx,'/bin/sh',$guestSh) $OperationTimeoutSeconds
            if ($run.Code -ne 0) {
                throw "VMCI runProgramInGuest failed (vmrun_exit=$($run.Code))."
            }
            Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromGuestToHost', $Vms[$Target].Vmx, $guestOut, $localOut)
            Invoke-Vmrun @('-gu', $c.User, '-gp', $c.Pass, 'CopyFileFromGuestToHost', $Vms[$Target].Vmx, $guestRc, $localRc)

            if (Test-Path $localOut) {
                $outText = [System.IO.File]::ReadAllText($localOut, [System.Text.Encoding]::UTF8)
                if ($outText) { Write-Output $outText.TrimEnd("`r", "`n") }
            }
            if (-not (Test-Path $localRc)) {
                throw "Guest exit-code file missing after execution ($guestRc)"
            }
            $rcStr = ([System.IO.File]::ReadAllText($localRc)).Trim()
            if ($rcStr -notmatch '^\d+$') {
                throw "Malformed guest exit code: '$rcStr'"
            }
            exit ([int]$rcStr)
        } finally {
            # Best-effort guest and host temp cleanup even on errors
            $null = Invoke-CnatNative $Vmrun @('-T','ws','-gu',$c.User,'-gp',$c.Pass,'runProgramInGuest',
                $Vms[$Target].Vmx,'/bin/rm','-f',$guestSh,$guestOut,$guestRc) 8
            Remove-Item -Force -ErrorAction SilentlyContinue $localSh, $localOut, $localRc
        }
    }
}
