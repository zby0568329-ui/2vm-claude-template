[CmdletBinding(DefaultParameterSetName='Show',SupportsShouldProcess,ConfirmImpact='High')]
param(
    [Parameter(ParameterSetName='Show')][ValidateRange(1,3650)][int]$Days = 7,
    [Parameter(ParameterSetName='Show')][ValidateRange(1,1000)][int]$Last = 15,
    [Parameter(ParameterSetName='Show')][int]$NightStartHour = 0,
    [Parameter(ParameterSetName='Show')][int]$NightEndHour = 6,
    [Parameter(ParameterSetName='Show')][ValidateRange(1,9999)][int]$Threshold = 3,
    [Parameter(ParameterSetName='Show')][string]$NodeTimeZone,
    [Parameter(ParameterSetName='Show')][ValidateRange(0,365)][int]$HolidayLookaheadDays = 7,
    [string]$HistoryPath,
    [Parameter(Mandatory,ParameterSetName='Notification')][switch]$TestNotification,
    [Parameter(Mandatory,ParameterSetName='Reset')][switch]$Reset,
    [Parameter(ParameterSetName='Reset')][switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
if ($TestNotification) {
    Send-CnatUsageNotification 'C-NAT notification test' 'Windows can display local usage advisories.'
    return
}
if (-not $HistoryPath) { $HistoryPath = $CnatUsageHistoryPath }
if ($Reset) {
    if (-not $Force) { throw 'Reset requires both -Reset and -Force.' }
    $path = Resolve-CnatUsageHistoryPath $HistoryPath
    if ($PSCmdlet.ShouldProcess($path,'Clear C-NAT usage history')) {
        Invoke-CnatUsageHistoryWrite $path {
            param($lockedPath)
            if ([IO.File]::Exists($lockedPath)) { Write-CnatUsageHistory $lockedPath @() }
        }
        Write-Host 'C-NAT usage history cleared.'
    }
    return
}

$briefingOptions = @{
    HistoryPath=$HistoryPath; NodeTimeZone=$NodeTimeZone; Days=$Days; Threshold=$Threshold
    NightStartHour=$NightStartHour; NightEndHour=$NightEndHour; HolidayLookaheadDays=$HolidayLookaheadDays
}
$history = Write-CnatUsageBriefing @briefingOptions -PassThru
if (-not $history.Records.Count) { return }

$closed = @($history.Records | Where-Object status -CEQ 'closed')
$average = if ($closed.Count) {
    [Math]::Round(($closed | Measure-Object durationMinutes -Average).Average,2).ToString() + ' min'
} else { 'n/a' }
Write-Host "Average closed duration $average"
Write-Host "最近会话（最多 $Last 条）"
$history.Records | Sort-Object startUtc -Descending | Select-Object -First $Last | ForEach-Object {
    $nodeEnd = if ($_.endNodeLocal) {
        (ConvertFrom-CnatUsageTimestamp $_.endNodeLocal).ToString('yyyy-MM-dd HH:mm zzz',[Globalization.CultureInfo]::InvariantCulture)
    } else { '-' }
    [pscustomobject]@{
        StartNodeLocal=$_.startNodeLocal.Substring(0,19).Replace('T',' ') + ' ' + $_.startNodeLocal.Substring(27)
        EndNodeLocal=$nodeEnd
        NodeTZ=$_.nodeTimeZone
        DurationMin=$_.durationMinutes
        LateNight=(Get-CnatUsageRecordNightReason $_ $NightStartHour $NightEndHour) -cne 'outside_window'
        Status=$_.status
    }
} | Format-Table -AutoSize -Wrap
