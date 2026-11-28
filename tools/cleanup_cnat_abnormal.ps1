[CmdletBinding()]
param([switch]$Force, [switch]$NoPause, [hashtable]$HabitOptions = @{})

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
$bundle = Join-Path $CnatRoot 'gateway_bundle'
$natFile = Join-Path $env:ProgramData 'VMware\vmnetnat.conf'

function Get-CnatToolsState([string]$VmxPath) {
    $result = Invoke-CnatNative $CnatVmrun @('-T','ws','checkToolsState',$VmxPath) 10
    if ($result.Code -ne 0) { return "unknown (exit=$($result.Code))" }
    $state = $result.Text.Trim()
    if (-not $state) { return 'unknown' }
    $state
}

function Stop-CnatAbnormalStack([switch]$AllowGatewayPrompt, [switch]$NoPauseMode, [ref]$WorkStoppedAt) {
    $running = @(Get-CnatRunning)
    if ($CnatVmx.work -in $running) {
        $toolsState = Get-CnatToolsState $CnatVmx.work
        if ($toolsState -ceq 'running') {
            Write-Host '[INFO] 正在尝试优雅关闭工作机 (C-NAT-Workstation)...' -ForegroundColor Cyan
            $soft = Invoke-CnatControl @('stop','work') 60
            if ($soft.Text) { Write-Host $soft.Text }
        } else {
            Write-Host "[WARN] 工作机 VMware Tools 未就绪 ($toolsState)，跳过软关机并准备强制停机..." -ForegroundColor Yellow
        }
        if ($CnatVmx.work -in @(Get-CnatRunning)) {
            Write-Host '[WARN] 正在强制关闭工作机 (stop work -Hard)...' -ForegroundColor Yellow
            $hard = Invoke-CnatControl @('stop','work','-Hard') 60
            if ($hard.Text) { Write-Host $hard.Text }
            if ($hard.Code -ne 0) { throw "工作机强制停机失败 (exit=$($hard.Code))。" }
        }
        if ($CnatVmx.work -in @(Get-CnatRunning)) {
            throw '工作机仍在 VMware 运行列表中，为保障零逃逸隔离已中止关闭网关。'
        }
        if ($null -ne $WorkStoppedAt) { $WorkStoppedAt.Value = [DateTimeOffset]::UtcNow }
        Write-Host '[OK] 已确认工作机完全停机。' -ForegroundColor Green
    }

    $running = @(Get-CnatRunning)
    if ($CnatVmx.gw -in $running) {
        if ($AllowGatewayPrompt -and -not $env:CNAT_GW_PASS -and -not $NoPauseMode) {
            $secret = Read-Host '请输入网关密码以优雅关闭 Alpine（直接回车跳过，软停失败将自动强停）' -AsSecureString
            try {
                if ($secret.Length) { $env:CNAT_GW_PASS = [Net.NetworkCredential]::new('',$secret).Password }
            } finally { $secret.Dispose() }
        }
        Write-Host '[INFO] 正在关闭网关 (C-NAT-Gateway)...' -ForegroundColor Cyan
        $gwStop = Invoke-CnatControl @('stop','gw','-AllowHardFallback') 60
        if ($gwStop.Text) { Write-Host $gwStop.Text }
        if ($gwStop.Code -ne 0 -or $CnatVmx.gw -in @(Get-CnatRunning)) {
            Write-Host '[WARN] 网关软停未完成，正在强制关闭网关 (stop gw -Hard)...' -ForegroundColor Yellow
            $gwHard = Invoke-CnatControl @('stop','gw','-Hard') 60
            if ($gwHard.Text) { Write-Host $gwHard.Text }
            if ($gwHard.Code -ne 0) { throw "网关强制停机失败 (exit=$($gwHard.Code))。" }
        }
        if ($CnatVmx.gw -in @(Get-CnatRunning)) {
            throw '网关仍在 VMware 运行列表中。'
        }
        Write-Host '[OK] 已确认网关完全停机。' -ForegroundColor Green
    }
}

function Test-CnatLockHolderAlive([int]$ProcessId, [long]$StartFileTime, [string]$ExeName) {
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $false }
    $expectedName = [IO.Path]::GetFileNameWithoutExtension($ExeName)
    if ($proc.ProcessName -ine $expectedName) { return $false }
    if ($StartFileTime -gt 0) {
        try {
            $actualFileTime = $proc.StartTime.ToFileTimeUtc()
            if ($actualFileTime -ne $StartFileTime) { return $false }
        } catch {
            # Process exists with matching PID and name, but StartTime is unreadable; fail closed.
            return $true
        }
    }
    return $true
}

function Get-CnatTargetLockPaths([string[]]$VmxPaths) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $result = [Collections.Generic.List[string]]::new()
    foreach ($vmx in $VmxPaths) {
        if (-not $vmx) { continue }
        $vmxLock = "$vmx.lck"
        if ((Test-Path -LiteralPath $vmxLock) -and $seen.Add($vmxLock)) {
            $result.Add($vmxLock)
        }
        $dir = Split-Path -Path $vmx -Parent
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $base = [IO.Path]::GetFileNameWithoutExtension($vmx)
            if ($base) {
                foreach ($entry in @(Get-ChildItem -LiteralPath $dir -Force -Filter "$base*.vmdk.lck" -ErrorAction SilentlyContinue)) {
                    if ($seen.Add($entry.FullName)) { $result.Add($entry.FullName) }
                }
            }
        }
    }
    $result.ToArray()
}

function Get-CnatVmwareLockState([string]$LockPath) {
    if ([string]::IsNullOrWhiteSpace($LockPath) -or -not (Test-Path -LiteralPath $LockPath)) {
        return [pscustomobject]@{ Path=$LockPath; Status='absent'; LiveHolders=@(); StaleHolders=@(); Detail='' }
    }
    $item = Get-Item -LiteralPath $LockPath -Force -ErrorAction Stop
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@(); StaleHolders=@(); Detail='锁路径不是常规目录或为符号链接/联接点' }
    }
    $children = @(Get-ChildItem -LiteralPath $LockPath -Force -ErrorAction Stop)
    if ($children.Count -eq 0) {
        if (@(Get-Process -Name 'vmware-vmx' -ErrorAction SilentlyContinue).Count -gt 0) {
            return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@(); StaleHolders=@(); Detail='空锁目录且仍有活动 vmware-vmx 进程' }
        }
        return [pscustomobject]@{ Path=$LockPath; Status='stale'; LiveHolders=@(); StaleHolders=@(); Detail='空锁目录' }
    }
    $isVmxLockDir = $LockPath.EndsWith('.vmx.lck',[StringComparison]::OrdinalIgnoreCase)
    $live = [Collections.Generic.List[object]]::new()
    $stale = [Collections.Generic.List[object]]::new()
    foreach ($child in $children) {
        if ($child.PSIsContainer -or ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $child.Name.EndsWith('.lck',[StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@($live); StaleHolders=@($stale); Detail="包含非标准锁项：$($child.Name)" }
        }
        $content = ''
        try {
            $content = [IO.File]::ReadAllText($child.FullName)
        } catch {
            return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@($live); StaleHolders=@($stale); Detail="锁文件无法读取（可能被占用）：$($child.Name)" }
        }
        $m = [regex]::Match($content, '(?:^|\s)(?<pid>\d+)-(?<start>\d+)\((?<exe>[^()]+)\)(?:\s|$)')
        if (-not $m.Success) {
            return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@($live); StaleHolders=@($stale); Detail="无法解析锁文件格式：$($child.Name)" }
        }
        $holderPid = 0
        $holderStart = 0L
        if (-not [int]::TryParse($m.Groups['pid'].Value,[ref]$holderPid) -or -not [long]::TryParse($m.Groups['start'].Value,[ref]$holderStart)) {
            return [pscustomobject]@{ Path=$LockPath; Status='unknown'; LiveHolders=@($live); StaleHolders=@($stale); Detail="锁文件进程信息无效：$($child.Name)" }
        }
        $holderExe = $m.Groups['exe'].Value.Trim()
        $holder = [pscustomobject]@{
            FileName = $child.Name
            Pid      = $holderPid
            Start    = $holderStart
            Exe      = $holderExe
            IsUiOnly = ($isVmxLockDir -and $child.Name -cmatch '^M\d+\.lck$' -and $holderExe -ieq 'vmware.exe')
        }
        if (Test-CnatLockHolderAlive $holderPid $holderStart $holderExe) {
            $live.Add($holder)
        } else {
            $stale.Add($holder)
        }
    }
    if ($live.Count -gt 0) {
        $allUiOnly = ($stale.Count -eq 0) -and (@($live | Where-Object { -not $_.IsUiOnly }).Count -eq 0)
        $desc = ($live | ForEach-Object { "$($_.Exe), PID=$($_.Pid)" }) -join '; '
        if ($allUiOnly) {
            return [pscustomobject]@{ Path=$LockPath; Status='ui_only'; LiveHolders=@($live); StaleHolders=@(); Detail=$desc }
        }
        return [pscustomobject]@{ Path=$LockPath; Status='live_blocking'; LiveHolders=@($live); StaleHolders=@($stale); Detail=$desc }
    }
    $staleDesc = ($stale | ForEach-Object { "$($_.Exe), PID=$($_.Pid)" }) -join '; '
    return [pscustomobject]@{ Path=$LockPath; Status='stale'; LiveHolders=@(); StaleHolders=@($stale); Detail=$staleDesc }
}

function Resolve-CnatVmwareLocks {
    param(
        [string[]]$VmxPaths,
        [switch]$AllowCleanStale,
        [int]$WaitSeconds = 5
    )
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($WaitSeconds)
    $states = @()
    do {
        $paths = @(Get-CnatTargetLockPaths $VmxPaths)
        $states = @(foreach ($p in $paths) { Get-CnatVmwareLockState $p })
        $hasLiveBlocking = @($states | Where-Object { $_.Status -ceq 'live_blocking' }).Count -gt 0
        if (-not $hasLiveBlocking -or [DateTimeOffset]::UtcNow -ge $deadline) { break }
        Start-Sleep -Seconds 1
    } while ($true)

    $blockers = [Collections.Generic.List[string]]::new()
    $infos = [Collections.Generic.List[string]]::new()
    $cleaned = [Collections.Generic.List[string]]::new()
    foreach ($s in $states) {
        switch ($s.Status) {
            'absent' {}
            'ui_only' {
                $infos.Add("VMware 控制台界面 ($($s.Detail)) 仍持有标签锁，无活动 vmware-vmx 进程，不影响下次冷启动：$($s.Path)")
            }
            'stale' {
                if ($AllowCleanStale) {
                    try {
                        $recheck = Get-CnatVmwareLockState $s.Path
                        if ($recheck.Status -ceq 'stale') {
                            Remove-Item -LiteralPath $s.Path -Recurse -Force -ErrorAction Stop
                            $cleaned.Add("已自动清理已失效的残留 VMware 锁目录 ($($s.Detail))：$($s.Path)")
                        } elseif ($recheck.Status -ceq 'ui_only') {
                            $infos.Add("VMware 控制台界面 ($($recheck.Detail)) 仍持有标签锁，无活动 vmware-vmx 进程，不影响下次冷启动：$($recheck.Path)")
                        } elseif ($recheck.Status -cne 'absent') {
                            $blockers.Add("VMware 锁目录状态在清理前发生变化 ($($recheck.Status): $($recheck.Detail))：$($recheck.Path)")
                        }
                    } catch {
                        $blockers.Add("无法自动清理已失效的 VMware 锁目录 ($($_.Exception.Message))：$($s.Path)")
                    }
                } else {
                    $blockers.Add("发现已失效的残留 VMware 锁目录 ($($s.Detail))，请确认并清理（或使用 -Force）：$($s.Path)")
                }
            }
            'live_blocking' {
                $blockers.Add("VMware 锁目录仍被活动进程占用 ($($s.Detail))：$($s.Path)")
            }
            default {
                $blockers.Add("检测到无法确认安全性的 VMware 锁目录 ($($s.Detail))：$($s.Path)")
            }
        }
    }
    [pscustomobject]@{
        States   = $states
        Infos    = @($infos)
        Cleaned  = @($cleaned)
        Blockers = @($blockers)
    }
}

$mutex = [Threading.Mutex]::new($false,'Local\CNAT_Lifecycle')
$locked = $false
$exitCode = 1
$originalSecret = $env:CNAT_GW_PASS
$workStoppedAt = $null
$cleanupConfirmed = [bool]$Force
try {
    $locked = $mutex.WaitOne(0)
    if (-not $locked) { throw '另一个启停或共享操作正在进行，请先等待其结束或关闭对应窗口。' }

    $running = @(Get-CnatRunning)
    $workRunning = $CnatVmx.work -in $running
    $gwRunning = $CnatVmx.gw -in $running
    Write-Host '=== C-NAT 双机异常状态清理 ===' -ForegroundColor Cyan
    Write-Host ("工作机 (C-NAT-Workstation): {0}" -f $(if ($workRunning) { '运行中' } else { '已停机' }))
    Write-Host ("网关机 (C-NAT-Gateway)    : {0}" -f $(if ($gwRunning) { '运行中' } else { '已停机' }))

    if ($workRunning -or $gwRunning) {
        if (-not $Force) {
            if ($NoPause) { throw 'Non-interactive abnormal cleanup requires -Force when target VMs are running.' }
            Write-Host ''
            Write-Host '提示：清理将按「先工作机、后网关」顺序停机；若工作机 Tools 失联或软停失败，将自动强关（客机内未保存内容会丢失）。' -ForegroundColor Yellow
            $confirm = Read-Host '输入 y 并回车确认清理异常状态（直接回车或输入其它内容取消）'
            if ($confirm -cnotmatch '^[yY]$') {
                Write-Host '[CANCELLED] 已取消，未对虚拟机做任何修改。' -ForegroundColor Yellow
                $exitCode = 0
                return
            }
            $cleanupConfirmed = $true
        }
        Stop-CnatAbnormalStack -AllowGatewayPrompt -NoPauseMode:$NoPause -WorkStoppedAt ([ref]$workStoppedAt)
    } else {
        Write-Host '[OK] 双机当前均已停机，无需执行强停。' -ForegroundColor Green
    }

    $afterRunning = @(Get-CnatRunning)
    if ($CnatVmx.work -in $afterRunning) { $workStoppedAt = $null }
    if ($CnatVmx.work -in $afterRunning -or $CnatVmx.gw -in $afterRunning) {
        throw 'VMware 仍报告至少一台目标 VM 在运行。'
    }

    $blockers = [Collections.Generic.List[string]]::new()
    $targetVmxList = @($CnatVmx.work,$CnatVmx.gw)
    if (-not $cleanupConfirmed -and -not $NoPause) {
        $previewStale = @(@(foreach ($p in @(Get-CnatTargetLockPaths $targetVmxList)) { Get-CnatVmwareLockState $p }) | Where-Object { $_.Status -ceq 'stale' })
        if ($previewStale.Count) {
            Write-Host ''
            Write-Host "检测到 $($previewStale.Count) 个已失效的残留 VMware 锁目录（原进程已退出）：" -ForegroundColor Yellow
            foreach ($st in $previewStale) { Write-Host "  - $($st.Path) ($($st.Detail))" -ForegroundColor Yellow }
            $cleanPrompt = Read-Host '输入 y 并回车确认清理这些已失效的锁目录（直接回车跳过）'
            if ($cleanPrompt -cmatch '^[yY]$') { $cleanupConfirmed = $true }
        }
    }
    $lockReport = Resolve-CnatVmwareLocks -VmxPaths $targetVmxList -AllowCleanStale:$cleanupConfirmed
    foreach ($msg in $lockReport.Infos) { Write-Host "[INFO] $msg" -ForegroundColor DarkGray }
    foreach ($msg in $lockReport.Cleaned) { Write-Host "[OK] $msg" -ForegroundColor Green }
    foreach ($msg in $lockReport.Blockers) { $blockers.Add($msg) }

    try {
        $hgfsDisabled = Test-VmxBoundary
        Write-Host "[PASS] VMX 基线正常（无挂起保存状态、零残留共享目录，HGFS disabled=$hgfsDisabled）" -ForegroundColor Green
    } catch {
        $blockers.Add("VMX 基线未通过：$($_.Exception.Message)")
    }

    try {
        $entryPolicy = Resolve-CnatExpectedEntryPolicy $bundle '' 0
        $ExpectedEntryIp = $entryPolicy.Ip
        $ExpectedEntryPort = $entryPolicy.Port
        Test-HostBoundary
        Write-Host "[PASS] 宿主机基线正常（物理 WLAN、无 VMnet8 暴露与 NAT 入站映射）" -ForegroundColor Green
    } catch {
        $blockers.Add("宿主机基线未通过：$($_.Exception.Message)")
    }

    if ($blockers.Count) {
        Write-Host ''
        Write-Host '[WARN] 双机已停机，但以下状态仍会阻止下次冷启动：' -ForegroundColor Yellow
        foreach ($item in $blockers) {
            Write-Host "  - $item" -ForegroundColor Red
        }
        $exitCode = 1
    } else {
        Write-Host ''
        Write-Host '[PASS] 异常状态已清理完毕，现在可以直接双击「启动隔离双机(带体检)」。' -ForegroundColor Green
        $exitCode = 0
    }
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if ($null -ne $workStoppedAt) {
        try {
            . (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
            $null = Stop-CnatUsageSession -StopReason 'abnormal_cleanup' -AtUtc $workStoppedAt -NoNotification:$NoPause @HabitOptions
        } catch { Write-Warning 'C-NAT usage end could not be recorded.' -WarningAction Continue }
    }
    [Environment]::SetEnvironmentVariable('CNAT_GW_PASS',$originalSecret,'Process')
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
if (-not $NoPause) { [void](Read-Host '按回车关闭本窗口') }
exit $exitCode
