[CmdletBinding()]
param([switch]$Force, [switch]$NoPause)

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

function Stop-CnatAbnormalStack([switch]$AllowGatewayPrompt, [switch]$NoPauseMode) {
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

$mutex = [Threading.Mutex]::new($false,'Local\CNAT_DualVM_Lifecycle')
$locked = $false
$exitCode = 1
$originalSecret = $env:CNAT_GW_PASS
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
        }
        Stop-CnatAbnormalStack -AllowGatewayPrompt -NoPauseMode:$NoPause
    } else {
        Write-Host '[OK] 双机当前均已停机，无需执行强停。' -ForegroundColor Green
    }

    $afterRunning = @(Get-CnatRunning)
    if ($CnatVmx.work -in $afterRunning -or $CnatVmx.gw -in $afterRunning) {
        throw 'VMware 仍报告至少一台目标 VM 在运行。'
    }

    $blockers = [Collections.Generic.List[string]]::new()
    $lockPaths = @("$($CnatVmx.work).lck","$($CnatVmx.gw).lck")
    if (@($lockPaths | Where-Object { Test-Path -LiteralPath $_ }).Count) {
        Start-Sleep -Seconds 1
    }
    foreach ($lockPath in $lockPaths) {
        if (Test-Path -LiteralPath $lockPath) {
            $blockers.Add("仍存在 VMware 锁目录（请确认无残留 vmware-vmx 进程占用）：$lockPath")
        }
    }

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
    [Environment]::SetEnvironmentVariable('CNAT_GW_PASS',$originalSecret,'Process')
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
if (-not $NoPause) { [void](Read-Host '按回车关闭本窗口') }
exit $exitCode
