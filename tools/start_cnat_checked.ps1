[CmdletBinding()]
param(
    [string]$ExpectedExitIp = '93.184.216.35',
    [string]$ExpectedEntryIp = '',
    [ValidateRange(0,65535)][int]$ExpectedEntryPort = 0,
    [ValidateRange(0,100)][int]$MaxFraudScore = 25,
    [switch]$HeadlessWork,
    [switch]$NoPause,
    [hashtable]$HabitOptions = @{}
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
$bundle = Join-Path $CnatRoot gateway_bundle
$natFile = Join-Path $env:ProgramData 'VMware\vmnetnat.conf'
$nl = [string][char]10
$passed = [Collections.Generic.List[string]]::new()

function Confirm-Gate([string]$Name, [bool]$Condition, [string]$Evidence) {
    if (-not $Condition) { throw "$Name | $Evidence" }
    $passed.Add($Name)
    Write-Host "[PASS] $Name | $Evidence" -ForegroundColor Green
}

function Wait-Guest([string]$Vm, [int]$Seconds) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        $r = Invoke-CnatGuest $Vm 'printf "CNAT_READY\n"' 15
        if ($r.Code -eq 0 -and $r.Text -ceq 'CNAT_READY') { return }
        Start-Sleep -Seconds 2
    }
    throw "VMCI $Vm readiness timed out."
}

function Initialize-GatewayLaunchPolicy {
    $directive = 'include "/etc/cnat/launcher.d/*.nft"'
    $data = [IO.File]::ReadAllText((Join-Path $bundle 'etc\cnat\nftables.nft')) -replace '\r\n', $nl
    if (-not $data.EndsWith($directive + $nl)) { throw 'Approved launcher policy include is missing.' }
    $desired = Get-TextDigest $data
    $legacy = Get-TextDigest ($data.Substring(0,$data.Length-$directive.Length-$nl.Length))
    $install = @'
set -eu
set -o pipefail
umask 077
base=/etc/cnat/nftables.nft
directory=/etc/cnat/launcher.d
installed="$(sha256sum "$base" | awk '{print $1}')"
[ "$installed" = KNOWN_LEGACY ] || [ "$installed" = APPROVED_NEW ]
[ ! -L "$directory" ]
install -d -m 700 -o root -g root "$directory"
if [ "$installed" = KNOWN_LEGACY ]; then
    candidate="$(mktemp /etc/cnat/.launcher-policy.XXXXXX)"
    trap 'rm -f "$candidate"' EXIT
    cat "$base" > "$candidate"
    printf '%s\n' 'include "/etc/cnat/launcher.d/*.nft"' >> "$candidate"
    [ "$(sha256sum "$candidate" | awk '{print $1}')" = APPROVED_NEW ]
    nft -c -f "$candidate"
    chown root:root "$candidate"
    chmod 640 "$candidate"
    mv "$candidate" "$base"
    sync
fi
nft -c -f "$base"
echo LAUNCH_POLICY_READY
'@
    if ((Read-Guest gw $install.Replace('KNOWN_LEGACY',$legacy).Replace('APPROVED_NEW',$desired)) -cne 'LAUNCH_POLICY_READY') {
        throw 'Gateway did not confirm the approved boot-time quarantine include.'
    }
}

$guardRules = @'
set -eu
set -o pipefail
umask 077
pending=/etc/cnat/launcher.d/pending.nft
temp="$(mktemp /etc/cnat/launcher.d/.pending.XXXXXX)"
trap 'rm -f "$temp"' EXIT
cat > "$temp" <<'NFT'
table inet cnat_gate_guard {}
delete table inet cnat_gate_guard
table inet cnat_gate_guard {
    set lease { type ipv4_addr; flags timeout; }
    set https_targets { type ipv4_addr; }
    chain preflight {
        type filter hook prerouting priority -175; policy accept;
        iifname "eth1" ip saddr @lease ip daddr 10.10.56.1 meta l4proto { tcp, udp } th dport 53 accept
        iifname "eth1" ip saddr @lease ip daddr @https_targets tcp dport 443 accept
        iifname "eth1" ip saddr @lease ip daddr { 10.10.56.1, 1.1.1.1 } icmp type echo-request accept
        iifname "eth1" counter drop
    }
}
NFT
nft -c -f "$temp"
printf 'EXPECTED_PENDING='; sha256sum "$temp" | awk '{print $1}'
mv "$temp" "$pending"
sync
nft -f "$pending"
printf 'APPLIED_CHAIN='; nft -s list chain inet cnat_gate_guard preflight | sha256sum | awk '{print $1}'
'@
$guardState = @'
set -eu
set -o pipefail
printf 'CHAIN='
nft -s list chain inet cnat_gate_guard preflight | sha256sum | awk '{print $1}'
printf 'PENDING='; sha256sum /etc/cnat/launcher.d/pending.nft | awk '{print $1}'
lease="$(nft list set inet cnat_gate_guard lease)"
case "$lease" in
    *'elements ='*) echo LEASE=present ;;
    *) echo LEASE=absent ;;
esac
'@
function Set-ClosedGuard {
    $state = Read-CnatFields (Read-Guest gw ($guardRules + $nl + $guardState))
    if ($state['CHAIN'] -cnotmatch '^[a-f0-9]{64}$' -or $state['PENDING'] -cnotmatch '^[a-f0-9]{64}$' -or
        $state['CHAIN'] -cne $state['APPLIED_CHAIN'] -or $state['PENDING'] -cne $state['EXPECTED_PENDING'] -or
        $state['LEASE'] -cne 'absent') {
        throw 'Could not confirm that the gateway quarantine is closed.'
    }
    @{CHAIN=$state['CHAIN']; PENDING=$state['PENDING']}
}

function Wait-WorkBoundary([bool]$AllowEmptyHgfsRoot) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { return Test-WorkBoundary $AllowEmptyHgfsRoot }
        catch {
            if ($timer.Elapsed.TotalSeconds -ge 25) { throw }
            Start-Sleep -Seconds 2
        }
    } while ($true)
}

function Read-DiagnosticCounter([string]$Command, [hashtable]$GuardSignature, [string]$ExpectedLease) {
    $state = Read-CnatFields (Read-Guest gw ($Command + $nl + $guardState + $nl + $icmpCounter))
    if ($state['CHAIN'] -cne $GuardSignature['CHAIN'] -or $state['PENDING'] -cne $GuardSignature['PENDING'] -or
        $state['LEASE'] -cne $ExpectedLease) {
        throw "Could not verify the diagnostic guard with lease=$ExpectedLease."
    }
    ConvertFrom-CnatIcmpCounter $state['ICMP_DROP']
}

function Add-DiagnosticLease([string[]]$Addresses, [hashtable]$GuardSignature) {
    $items = (@($Addresses + @('1.1.1.1') | Sort-Object -Unique) -join ', ')
    $command = @'
set -eu
nft -f - <<'NFT'
flush set inet cnat_gate_guard https_targets
flush set inet cnat_gate_guard lease
add element inet cnat_gate_guard https_targets { INSERT_TARGETS }
add element inet cnat_gate_guard lease { 10.10.56.2 timeout 150s }
NFT
'@
    Read-DiagnosticCounter ($command.Replace('INSERT_TARGETS',$items)) $GuardSignature 'present'
}

function Close-DiagnosticLease([hashtable]$GuardSignature) {
    $command = @'
set -eu
set -o pipefail
pending=/etc/cnat/launcher.d/pending.nft
[ "$(sha256sum "$pending" | awk '{print $1}')" = 'PENDING_EXPECTED' ]
nft -f "$pending"
'@
    Read-DiagnosticCounter ($command.Replace('PENDING_EXPECTED',$GuardSignature['PENDING'])) $GuardSignature 'absent'
}

function Confirm-ShutdownOrGuard {
    try {
        $null = Set-ClosedGuard
        Write-Host '[ISOLATED] 网关已确认关闭工作机诊断许可。' -ForegroundColor Yellow
        return $true
    } catch { Write-Host "[ERROR] 无法确认网关隔离。$($_.Exception.Message)" -ForegroundColor Red }
    try {
        if ($CnatVmx.work -in @(Get-CnatRunning)) {
            $r = Invoke-CnatControl @('stop','work')
            if ($r.Code -ne 0) { throw "work stop exit=$($r.Code)" }
        }
        if ($CnatVmx.work -in @(Get-CnatRunning)) { throw 'Workstation still appears in the running list.' }
        Write-Host '[ISOLATED] 已从 VMware 运行列表确认工作机停止。' -ForegroundColor Yellow
        return $true
    } catch {
        Write-Host "[CRITICAL] 无法确认隔离或停机。$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Open-WorkstationConsole([int]$TimeoutSeconds = 15) {
    $application = Join-Path (Split-Path $CnatVmrun -Parent) 'vmware.exe'
    if (-not (Test-Path -LiteralPath $application -PathType Leaf)) {
        throw 'VMware Workstation console executable is unavailable.'
    }
    Start-Process -FilePath $application -ArgumentList ('"' + $CnatVmx.work + '"') -WindowStyle Normal -ErrorAction Stop
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $window = Get-Process -Name vmware -ErrorAction SilentlyContinue |
            Where-Object {
                $_.SessionId -eq $session -and $_.MainWindowHandle -ne 0 -and
                $_.MainWindowTitle -match '^C-NAT-Workstation\s+[-–]\s+VMware Workstation'
            } | Select-Object -First 1
        if ($window) { return $window.MainWindowTitle }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
        Start-Sleep -Milliseconds 500
    } while ($true)
    throw 'The C-NAT-Workstation console window was not confirmed.'
}

$mutex = [Threading.Mutex]::new($false,'Local\CNAT_Lifecycle')
$locked = $false
$workMayHaveStarted = $false
$released = $false
$preLaunchAlerted = $false
$exitCode = 1
$originalSecrets = @{ CNAT_GW_PASS=$env:CNAT_GW_PASS; CNAT_WORK_PASS=$env:CNAT_WORK_PASS }
try {
    $locked = $mutex.WaitOne(0)
    if (-not $locked) { throw 'Another startup or shutdown operation is active.' }
    if (-not $NoPause) {
        try {
            . (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
            $briefingOptions = @{}
            foreach ($key in 'HistoryPath','NodeTimeZone','Days','NightStartHour','NightEndHour','Threshold','HolidayLookaheadDays') {
                if ($HabitOptions -and $HabitOptions.ContainsKey($key)) { $briefingOptions[$key] = $HabitOptions[$key] }
            }
            $briefing = Write-CnatUsageBriefing @briefingOptions -EnableEarlyAlert -PassThru
            $preLaunchAlerted = [bool]$briefing.EarlyAlert
        } catch { Write-Warning 'C-NAT usage briefing could not be displayed.' -WarningAction Continue }
    }
    $entryPolicy = Resolve-CnatExpectedEntryPolicy $bundle $ExpectedEntryIp $ExpectedEntryPort
    $ExpectedEntryIp = $entryPolicy.Ip
    $ExpectedEntryPort = $entryPolicy.Port
    if (-not (Test-PublicIp $ExpectedExitIp)) { throw 'Invalid expected exit IPv4.' }
    $running = @(Get-CnatRunning)
    if ($CnatVmx.work -in $running) { throw '工作机已运行。请先结束该会话，再执行受控启动。' }
    $hgfsDisabled = Test-VmxBoundary
    Test-HostBoundary
    Confirm-Gate '宿主机和 VMX 基线' $true "物理 WLAN、无 NAT 入站映射、无共享记录，HGFS disabled=$hgfsDisabled"
    foreach ($item in 'CNAT_GW_PASS','CNAT_WORK_PASS') {
        if (-not [Environment]::GetEnvironmentVariable($item,'Process')) {
            if ($NoPause) { throw "Required process credential unavailable: $item" }
            $secret = Read-Host "请输入 $item 对应的客机密码" -AsSecureString
            try {
                if (-not $secret.Length) { throw 'Guest password was empty.' }
                [Environment]::SetEnvironmentVariable($item,[Net.NetworkCredential]::new('',$secret).Password,'Process')
            } finally { $secret.Dispose() }
        }
    }
    $gatewayWasRunning = $CnatVmx.gw -in $running
    if (-not $gatewayWasRunning) {
        $boot = Invoke-CnatControl @('start','gw')
        if ($boot.Code -ne 0) { throw "Gateway start failed: $($boot.Text)" }
    }
    Wait-Guest gw 75
    if ($CnatVmx.work -in @(Get-CnatRunning)) { throw 'Workstation was started outside this launcher.' }
    Initialize-GatewayLaunchPolicy
    $signature = Set-ClosedGuard
    $policy = Test-GatewayBoundary
    if ($gatewayWasRunning) {
        $null = Read-Guest gw 'rc-service cnat-mihomo restart'
        if ($policy -cne (Test-GatewayBoundary)) { throw 'Gateway policy changed during proxy restart.' }
    }
    Confirm-Gate '网关防火墙和代理运行基线' $true '文件、完整表集合、规则摘要、监听进程、路由和 sysctl 一致'

    $targets = Read-CnatFields (Read-Guest gw ($parallelProbes + $nl + $resolveTargets))
    foreach ($key in 'IFCONFIG','IPIFY','IPPURE') {
        if (-not (Test-PublicIp $targets[$key])) { throw "Approved diagnostic endpoint did not resolve safely: $key" }
    }
    $workMayHaveStarted = $true
    $boot = Invoke-CnatControl @('start','work','-AllowUncheckedStart')
    if ($boot.Code -ne 0) { throw "Workstation start failed: $($boot.Text)" }
    Wait-Guest work 120
    $allowEmptyHgfsRoot = $hgfsDisabled -ceq 'FALSE'
    $work = Wait-WorkBoundary $allowEmptyHgfsRoot
    $hgfsState = if ($work.emptyHgfsRoot) { '空的 HGFS 根目录' } else { '无 HGFS 挂载' }
    Confirm-Gate '工作机拓扑和共享现状' $true "唯一内网地址、默认路由和 DNS，零已发布共享，$hgfsState"

    $before = Add-DiagnosticLease @($targets['IFCONFIG'],$targets['IPIFY'],$targets['IPPURE']) $signature
    $id = [Guid]::NewGuid().ToString('N')
    $prefix = @("p2=$($targets['IFCONFIG'])", "p3=$($targets['IPIFY'])", "p4=$($targets['IPPURE'])",
                "test_name=1-1-1-1.gate-$id.sslip.io", "test_tcp=1-1-1-1.gate-tcp-$id.sslip.io") -join $nl
    $probe = Read-CnatFields (Read-Guest work ($prefix + $nl + $parallelProbes + $nl + $probeCommands))
    Test-NatSample
    $after = Close-DiagnosticLease $signature
    Confirm-Gate 'VMware NAT TCP 快照' $true "已建立的 vmnat 连接仅到 $ExpectedEntryIp"
    Confirm-Gate '三端点透明出口' ($probe['TRACE'] -ceq $ExpectedExitIp -and
        $probe['IFCONFIG'] -ceq $ExpectedExitIp -and $probe['IPIFY'] -ceq $ExpectedExitIp -and $probe['COUNTRY'] -ceq 'US') "出口=$ExpectedExitIp"
    Confirm-Gate '网关 DNS 与 ICMP 阻断' ($probe['DNS_GATEWAY'] -ceq 'udp+tcp' -and
        $probe['WAN_ICMP'] -ceq 'not_answered' -and $after -gt $before) "外网 ICMP 计数增量=$($after-$before)"
    $reputation = $probe['IPPURE'] | ConvertFrom-Json
    $score = $reputation.fraudScore
    Confirm-Gate 'IPPure 声誉' ($reputation.ip -ceq $ExpectedExitIp -and $reputation.countryCode -ceq 'US' -and
        ($score -is [int] -or $score -is [long]) -and $score -ge 0 -and $score -le $MaxFraudScore) "欺诈分=$score"
    Confirm-Gate '业务时区与语言' ($work.locale -is [bool] -and $work.locale -and
        $work.timezone -ceq 'America/New_York' -and $reputation.timezone -ceq $work.timezone) "时区=$($work.timezone)"

    if (-not $HeadlessWork) {
        $title = Open-WorkstationConsole
        Confirm-Gate '工作机控制台' $true $title
    }
    if ($hgfsDisabled -cne (Test-VmxBoundary)) { throw 'VMX HGFS mode changed during startup.' }
    Test-HostBoundary
    $null = Test-WorkBoundary $allowEmptyHgfsRoot
    if ($policy -cne (Test-GatewayBoundary)) { throw 'Gateway policy changed during startup.' }
    $current = @(Get-CnatRunning)
    if ($CnatVmx.work -notin $current -or $CnatVmx.gw -notin $current) { throw 'VMware running list changed before release.' }
    $release = @'
set -eu
set -o pipefail
policy="$(nft -s list table inet cnat | sha256sum | awk '{print $1}')"
guard="$(nft -s list chain inet cnat_gate_guard preflight | sha256sum | awk '{print $1}')"
[ "$policy" = 'POLICY_EXPECTED' ]
[ "$guard" = 'GUARD_EXPECTED' ]
[ "$(sha256sum /etc/cnat/launcher.d/pending.nft | awk '{print $1}')" = 'PENDING_EXPECTED' ]
[ "$(nft list tables | sort | paste -sd ';' -)" = 'table inet cnat;table inet cnat_gate_guard' ]
lease="$(nft list set inet cnat_gate_guard lease)"
if printf '%s\n' "$lease" | grep -q 'elements ='; then exit 1; fi
rm /etc/cnat/launcher.d/pending.nft
sync
nft delete table inet cnat_gate_guard
[ "$(nft list tables)" = 'table inet cnat' ]
echo RELEASED=1
'@
    if ((Read-Guest gw $release.Replace('POLICY_EXPECTED',$policy).Replace('GUARD_EXPECTED',$signature['CHAIN']).Replace('PENDING_EXPECTED',$signature['PENDING'])) -cne 'RELEASED=1') {
        throw 'Gateway did not confirm removal of the quarantine.'
    }
    $released = $true
    $exitCode = 0
    Write-Host "[GREEN] $($passed.Count) 项核验通过，网关业务流量已放行。出口 $ExpectedExitIp。" -ForegroundColor Green
    try {
        . (Join-Path $PSScriptRoot 'cnat_usage_habits.ps1')
        $sessionHabitOptions = @{}
        if ($HabitOptions) { $sessionHabitOptions = $HabitOptions.Clone() }
        $sessionHabitOptions.Remove('NodeTimeZone')
        $sessionHabitOptions.Remove('HolidayLookaheadDays')
        $null = Start-CnatUsageSession -NodeTimeZone $work.timezone -AtUtc ([DateTimeOffset]::UtcNow) -AlreadyAlerted:$preLaunchAlerted -NoNotification:$NoPause @sessionHabitOptions
    } catch { Write-Warning 'C-NAT usage start could not be recorded.' -WarningAction Continue }
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if ($workMayHaveStarted -and -not $released -and -not (Confirm-ShutdownOrGuard)) { $exitCode = 2 }
    foreach ($key in $originalSecrets.Keys) { [Environment]::SetEnvironmentVariable($key,$originalSecrets[$key],'Process') }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
if (-not $NoPause) { [void](Read-Host '按回车关闭窗口') }
exit $exitCode
