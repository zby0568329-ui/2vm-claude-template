[CmdletBinding()]
param([switch]$NoPause, [switch]$AllowHardFallback, [hashtable]$HabitOptions = @{})

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
$mutex = [Threading.Mutex]::new($false,'Local\CNAT_Lifecycle')
$locked = $false
$exitCode = 1
$originalSecret = $env:CNAT_GW_PASS
$workStoppedAt = $null
try {
    $locked = $mutex.WaitOne(0)
    if (-not $locked) { throw 'Another startup or shutdown operation is active.' }
    $running = @(Get-CnatRunning)
    if ($CnatVmx.gw -in $running -and -not $env:CNAT_GW_PASS -and -not $NoPause) {
        $secret = Read-Host '请输入网关密码以请求 Alpine 优雅关机（留空使用 VMware 软关机）' -AsSecureString
        try {
            if ($secret.Length) { $env:CNAT_GW_PASS = [Net.NetworkCredential]::new('',$secret).Password }
        } finally { $secret.Dispose() }
    }
    $arguments = @('stop','all')
    if ($AllowHardFallback) { $arguments += '-AllowHardFallback' }
    $result = Invoke-CnatControl $arguments
    if ($CnatVmx.work -in $running -and $result.Text -cmatch '(?m)^WORK_STOP_MODE=(?:soft|hard)\r?$') {
        $workStoppedAt = [DateTimeOffset]::UtcNow
    }
    if ($result.Text) { Write-Host $result.Text }
    if ($result.Code -ne 0) { throw "停机或状态核验失败 (exit=$($result.Code))。" }
    $running = @(Get-CnatRunning)
    if ($CnatVmx.work -in $running) { $workStoppedAt = $null }
    if ($CnatVmx.work -in $running -or $CnatVmx.gw -in $running) { throw 'VMware 仍报告至少一台目标 VM 在运行。' }
    Write-Host '[OK] 已确认双机均不在 VMware 运行列表。实际停机方式见上方。' -ForegroundColor Green
    $exitCode = 0
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if ($null -ne $workStoppedAt) {
        try {
            . (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
            $null = Stop-CnatUsageSession -StopReason 'normal' -AtUtc $workStoppedAt -NoNotification:$NoPause @HabitOptions
        } catch { Write-Warning 'C-NAT usage end could not be recorded.' -WarningAction Continue }
    }
    [Environment]::SetEnvironmentVariable('CNAT_GW_PASS',$originalSecret,'Process')
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
if (-not $NoPause) { [void](Read-Host '按回车关闭本窗口') }
exit $exitCode
