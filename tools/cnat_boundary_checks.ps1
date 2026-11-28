# Shared cold-start and on-demand boundary checks. Dot-sourcing only defines helpers.

function Read-Guest([string]$Vm, [string]$Command) {
    $r = Invoke-CnatGuest $Vm $Command
    if ($r.Code -ne 0) { throw "VMCI $Vm failed (exit=$($r.Code)): $($r.Text)" }
    $r.Text
}

function Assert-CnatWorkSerialPolicy([hashtable]$Map) {
    $enabled = @($Map.Keys | Where-Object { $_ -match '^serial\d+\.present$' -and $Map[$_] -eq 'TRUE' })
    if ($Map['serial0.fileType'] -ieq 'network' -or ($enabled.Count -gt 0 -and (
        $enabled.Count -ne 1 -or $enabled[0] -ine 'serial0.present' -or
        $Map['serial0.fileType'] -cne 'pipe' -or
        $Map['serial0.fileName'] -cne '\\.\pipe\cnat-work-ssh' -or
        $Map['serial0.pipe.endPoint'] -cne 'server'
    ))) {
        throw 'Workstation VMX serial port configuration violates the zero-port Named Pipe policy.'
    }
}

function Test-VmxBoundary {
    $maps = @{}
    foreach ($vm in 'gw','work') {
        $m = Get-CnatVmxMap $CnatVmx[$vm]
        $maps[$vm] = $m
        if ($m['checkpoint.vmState']) { throw "$vm has a saved VM state. A cold boot is required." }
        foreach ($key in 'dnd','copy','paste') {
            if ($m["isolation.tools.$key.disable"] -ne 'TRUE') { throw "$vm does not disable VMware $key." }
        }
        $present = @($m.Keys | Where-Object { $_ -match '^ethernet\d+\.present$' -and $m[$_] -eq 'TRUE' } | Sort-Object)
        $expected = if ($vm -eq 'gw') { 'ethernet0.present,ethernet1.present' } else { 'ethernet0.present' }
        if (($present -join ',') -ne $expected) { throw "Unexpected adapters in $vm VMX." }
        if ($m.ContainsKey('sharedFolder.maxNum') -and $m['sharedFolder.maxNum'] -cne '0') { throw "$vm has configured shares." }
        if (@($m.Keys | Where-Object { $_ -match '^sharedFolder\d+\.' }).Count) { throw "$vm has configured share entries." }
    }
    $g = $maps.gw
    $w = $maps.work
    if ($g['ethernet0.connectionType'] -ne 'nat' -or $g['ethernet1.connectionType'] -ne 'pvn' -or
        $w['ethernet0.connectionType'] -ne 'pvn' -or $w['ethernet0.virtualDev'] -ne 'vmxnet3' -or
        [string]::IsNullOrWhiteSpace($g['ethernet1.pvnID']) -or $w['ethernet0.pvnID'] -ne $g['ethernet1.pvnID'] -or
        $g['isolation.tools.hgfs.disable'] -ne 'TRUE' -or $w['ehci.present'] -ne 'FALSE' -or
        $w['usb.generic.autoconnect'] -ne 'FALSE' -or $w['isolation.tools.hgfs.disable'] -notin 'TRUE','FALSE') {
        throw 'VMX topology, LAN segment, or device isolation disagrees with the baseline.'
    }
    if (@($g.Keys | Where-Object { $_ -match '^serial\d+\.present$' -and $g[$_] -eq 'TRUE' }).Count) {
        throw 'Gateway VMX must not enable serial ports.'
    }
    Assert-CnatWorkSerialPolicy $w
    $w['isolation.tools.hgfs.disable']
}

function Test-HostBoundary {
    $route = @(Find-NetRoute -RemoteIPAddress $ExpectedEntryIp -ErrorAction Stop |
        Where-Object { $_.PSObject.Properties['NextHop'] })
    if ($route.Count -ne 1 -or $route[0].InterfaceAlias -ne 'WLAN' -or -not $route[0].NextHop -or $route[0].NextHop -eq '0.0.0.0') {
        throw 'Expected exactly one WAN route via WLAN and a next hop.'
    }
    $physical = @(Get-NetAdapter -Physical -IncludeHidden -ErrorAction Stop | Where-Object Status -eq 'Up')
    if ($route[0].InterfaceIndex -notin $physical.ifIndex) { throw 'WAN route is not on an active physical adapter.' }
    $vmnet = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.Name -match 'VMnet8' -and $_.Status -eq 'Up' })
    $natAddresses = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object IPAddress -like '192.168.68.*')
    if ($vmnet.Count -or $natAddresses.Count -or (Get-CnatInboundMappingCount $natFile) -ne 0) {
        throw 'VMnet8 host exposure or VMware NAT inbound mappings were found.'
    }
    $segment = (Get-CnatVmxMap $CnatVmx.gw)['ethernet1.pvnID']
    foreach ($path in @(Get-CnatRunning)) {
        if ($path -in $CnatVmx.Values) { continue }
        $peer = Get-CnatVmxMap $path
        if (@($peer.Keys | Where-Object {
            $_ -match '^ethernet\d+\.pvnID$' -and $peer[$_] -eq $segment -and
            $peer[($_ -replace '\.pvnID$','.present')] -eq 'TRUE'
        }).Count) { throw 'An additional running VMware guest is attached to the protected LAN segment.' }
    }
}

function Test-NatSample {
    $ids = @((Get-Process -Name vmnat -ErrorAction Stop).Id)
    $active = @(Get-NetTCPConnection -State Established -ErrorAction Stop |
        Where-Object { $_.OwningProcess -in $ids })
    if (-not $active.Count -or @($active | Where-Object {
        $_.RemoteAddress -cne $ExpectedEntryIp -or $_.RemotePort -ne $ExpectedEntryPort
    }).Count) {
        throw 'VMware NAT established TCP sample is empty or differs from the approved entry.'
    }
}

function Get-TextDigest([string]$Data) {
    $digest = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($Data)))).Replace('-','').ToLowerInvariant() }
    finally { $digest.Dispose() }
}

function Get-TextHash([string]$Path, [switch]$Config) {
    $data = [IO.File]::ReadAllText($Path) -replace '\r\n', $nl
    if ($Config) { $data = $data -creplace '(?m)^[ \t]+password:.*$', '    password: [redacted]' }
    Get-TextDigest $data
}

$gatewayObservation = @'
set -eu
set -o pipefail
echo "EPOCH=$(date -u +%s)"
printf 'NFT_FILE='; sha256sum /etc/cnat/nftables.nft | awk '{print $1}'
printf 'MIHOMO_BINARY='; sha256sum /usr/local/bin/mihomo | awk '{print $1}'
printf 'MIHOMO_SERVICE='; sha256sum /etc/init.d/cnat-mihomo | awk '{print $1}'
printf 'FIREWALL_SERVICE='; sha256sum /etc/init.d/cnat-firewall | awk '{print $1}'
printf 'MIHOMO_CONFIG='
awk '/^[ \t]+password:/ {print "    password: [redacted]"; n++; next} {print} END {if(n!=1) exit 1}' /etc/mihomo/config.yaml |
    sha256sum | awk '{print $1}'
printf 'CONFIG_PERMISSION='; stat -c '%a:%U:%G' /etc/mihomo/config.yaml
printf 'TABLES='; nft list tables | sort | paste -sd ';' -
printf 'LIVE='; nft -s list table inet cnat | sha256sum | awk '{print $1}'
printf 'ISOLATED='
unshare -n sh -ec 'nft -f /etc/cnat/nftables.nft; nft -s list table inet cnat' | sha256sum | awk '{print $1}'
printf 'ENTRY='
nft list set inet cnat allowed_anytls_v4 | awk -F '[{}]' '/elements =/ {sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); print $2}'
printf 'SYSCTLS='
for key in net/ipv4/ip_forward net/ipv6/conf/all/forwarding net/ipv6/conf/default/forwarding \
    net/ipv6/conf/all/disable_ipv6 net/ipv6/conf/default/disable_ipv6 net/ipv6/conf/eth0/disable_ipv6 net/ipv6/conf/eth1/disable_ipv6 \
    net/ipv4/conf/eth0/rp_filter net/ipv4/conf/eth1/rp_filter net/ipv4/conf/all/rp_filter net/ipv4/conf/lo/rp_filter; do
    cat "/proc/sys/$key"
done | paste -sd ':' -
printf 'ADDRESSES='
ip -br -4 addr | awk '$1!="lo" {$1=$1;print}' | sort | paste -sd ';' -
printf 'LINKS='; ip -o link show | awk -F': ' '$2!="lo"{print $2}' | sort | paste -sd ';' -
printf 'DEFAULT_V4='; ip -4 route show table all | awk '$1=="default" {$1=$1;print}' | paste -sd ';' -
printf 'RULES_V4='; ip -4 rule show | sed -E 's/[[:space:]]+/ /g;s/^[[:space:]]+//' | paste -sd ';' -
printf 'TABLE_100='; ip -4 route show table 100 | sed -E 's/[[:space:]]+$//' | paste -sd ';' -
rc-service cnat-firewall status >&2
rc-service cnat-mihomo status >&2
pids="$(pidof mihomo)"
set -- $pids
[ "$#" -eq 1 ]
pid="$1"
[ "$(readlink "/proc/$pid/exe")" = /usr/local/bin/mihomo ]
[ "$(tr '\000' ' ' < "/proc/$pid/cmdline")" = '/usr/local/bin/mihomo -d /etc/mihomo ' ]
awk '/^Uid:/ {print "MIHOMO_UID=" $2 ":" $3 ":" $4 ":" $5} /^CapEff:/ {print "MIHOMO_CAP=" $2} /^CapAmb:/ {print "MIHOMO_AMB=" $2}' "/proc/$pid/status"
sockets="$(ss -H -ltunp)"
printf '%s\n' "$sockets" | awk -v owner="pid=$pid," '
    { n++; if(index($0,owner)==0) next }
    $1=="tcp" && $5=="10.10.56.1:7893" {t++}
    $1=="tcp" && $5=="10.10.56.1:53" {d++}
    $1=="udp" && $5=="10.10.56.1:53" {u++}
    END { printf "LISTENERS=%d:%d:%d:%d\n",n,t,d,u }'
'@

function Test-GatewayBoundary([switch]$Released) {
    $observation = $gatewayObservation
    $extraAssets = [ordered]@{
        SYSCTL_FILE='etc/sysctl.d/99-cnat-gateway.conf'
        LOGCAP_FILE='etc/periodic/hourly/cnat-logcap'
        REFRESH_FILE='usr/local/sbin/cnat-refresh-ip'
        SET_SECRET_FILE='usr/local/sbin/cnat-set-secret'
        VERIFY_FILE='usr/local/sbin/cnat-verify'
    }
    if ($Released) {
        $observation += $nl + '[ ! -e /etc/cnat/launcher.d/pending.nft ]' + $nl +
            '[ ! -L /etc/cnat/launcher.d/pending.nft ]'
        foreach ($asset in $extraAssets.GetEnumerator()) {
            $observation += $nl + ('printf ''{0}=''; sha256sum ''/{1}'' | awk ''{{print $1}}''' -f $asset.Key,$asset.Value)
        }
    }
    $before = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $gw = Read-CnatFields (Read-Guest gw $observation)
    $after = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $epoch = 0L
    if (-not [long]::TryParse($gw['EPOCH'],[ref]$epoch) -or $epoch -lt $before - 5 -or $epoch -gt $after + 5) {
        throw 'Gateway clock is outside the bounded VMCI observation interval.'
    }
    $exact = @{
        NFT_FILE = Get-TextHash (Join-Path $bundle 'etc\cnat\nftables.nft')
        MIHOMO_BINARY = (Get-FileHash -LiteralPath (Join-Path $bundle 'bin\mihomo')).Hash.ToLowerInvariant()
        MIHOMO_SERVICE = Get-TextHash (Join-Path $bundle 'etc\init.d\cnat-mihomo')
        FIREWALL_SERVICE = Get-TextHash (Join-Path $bundle 'etc\init.d\cnat-firewall')
        MIHOMO_CONFIG = Get-TextHash (Join-Path $bundle 'etc\mihomo\config.yaml.template') -Config
        CONFIG_PERMISSION='640:root:_mihomo'; ENTRY=$ExpectedEntryIp
        TABLES='table inet cnat;table inet cnat_gate_guard'
        SYSCTLS='0:0:0:1:1:1:1:1:2:0:0'; LINKS='eth0;eth1'
        ADDRESSES='eth0 UP 192.168.68.10/24;eth1 UP 10.10.56.1/24'
        DEFAULT_V4='default via 192.168.68.2 dev eth0'
        RULES_V4='0: from all lookup local;100: from all fwmark 0x1 lookup 100;32766: from all lookup main;32767: from all lookup default'
        MIHOMO_UID='101:101:101:101'; MIHOMO_CAP='0000000000001400'; MIHOMO_AMB='0000000000001400'; LISTENERS='3:1:1:1'
    }
    if ($Released) {
        $exact['TABLES'] = 'table inet cnat'
        foreach ($asset in $extraAssets.GetEnumerator()) {
            $exact[$asset.Key] = Get-TextHash (Join-Path $bundle $asset.Value)
        }
    }
    $wrong = @($exact.Keys | Where-Object { $gw[$_] -cne $exact[$_] } | Sort-Object)
    if ($wrong.Count) {
        $fields = $wrong -join ', '
        if ('DEFAULT_V4' -in $wrong) { $fields += " (observed default: $($gw['DEFAULT_V4']))" }
        throw "Gateway baseline differs or was not read: $fields."
    }
    if ($gw['TABLE_100'] -cnotmatch '^local default dev lo(?: scope host)?$' -or
        $gw['LIVE'] -cnotmatch '^[a-f0-9]{64}$' -or $gw['LIVE'] -cne $gw['ISOLATED']) {
        throw 'Gateway policy routing or independently compiled policy differs.'
    }
    $gw['LIVE']
}

$workObservation = @'
set -eu
python3 - <<'PY'
import json, os, subprocess, time
def run(*args):
    return subprocess.check_output(args, text=True, timeout=8)
def ip(*args):
    return json.loads(run('ip', '-j', *args))
published = subprocess.run(['vmware-hgfsclient'], text=True, capture_output=True, timeout=8)
if published.returncode != 0 or published.stderr:
    raise RuntimeError('HGFS publication inventory failed')
shares = published.stdout.strip().splitlines()
mounted = subprocess.run(
    ['findmnt', '-rn', '-t', 'fuse.vmhgfs-fuse,vmhgfs', '-o', 'TARGET,SOURCE,FSTYPE,FSROOT'],
    text=True, capture_output=True, timeout=8,
)
mounts = mounted.stdout.splitlines()
if mounted.returncode != (0 if mounts else 1) or mounted.stderr:
    raise RuntimeError('HGFS mount inventory failed')
empty_hgfs_root = False
if not shares and [line.split() for line in mounts] == [['/mnt/hgfs', 'vmhgfs-fuse', 'fuse.vmhgfs-fuse', '/']]:
    with os.scandir('/mnt/hgfs') as entries:
        empty_hgfs_root = next(entries, None) is None
print(json.dumps({
    'nics':[x['ifname'] for x in ip('link') if x['ifname'] != 'lo'],
    'addresses':[x['local'] + '/' + str(x['prefixlen']) for dev in ip('-4','addr','show','dev','ens192') for x in dev['addr_info']],
    'default4':[':'.join(str(x.get(key,default)) for key,default in zip(('gateway','dev','table'),('','','main'))) for x in ip('-4','route','show','table','all') if x.get('dst')=='default'],
    'rules4':[':'.join(map(str,(x.get('priority',0),x.get('src'),x.get('table')))) for x in ip('-4','rule','show')],
    'default6':sum(x.get('dst')=='default' for x in ip('-6','route','show','table','all')),
    'global6':sum(x.get('scope')=='global' for dev in ip('-6','addr') for x in dev.get('addr_info',[])),
    'dns':run('resolvectl','dns').strip().splitlines(),
    'shares':len(shares),
    'mounts':len(mounts),
    'emptyHgfsRoot':empty_hgfs_root,
    'proxy':any(key.lower() in ('all_proxy','http_proxy','https_proxy','ftp_proxy','no_proxy') for key in os.environ),
    'epoch':int(time.time()),
    'timezone':run('timedatectl','show','-p','Timezone','--value').strip(),
    'locale':any(s.strip().endswith('LANG=en_US.UTF-8') for s in run('localectl','status').splitlines()),
}))
PY
'@
function Test-WorkBoundary([bool]$AllowEmptyHgfsRoot = $false) {
    $before = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $w = Read-Guest work $workObservation | ConvertFrom-Json
    $after = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($key in 'nics','addresses','default4','rules4','default6','global6','dns','shares','mounts','emptyHgfsRoot','proxy','epoch','timezone','locale') {
        if (-not $w.PSObject.Properties[$key] -or $null -eq $w.$key) { throw "Missing workstation observation: $key" }
    }
    if (($w.shares -isnot [int] -and $w.shares -isnot [long]) -or
        ($w.mounts -isnot [int] -and $w.mounts -isnot [long]) -or $w.emptyHgfsRoot -isnot [bool]) {
        throw 'Invalid HGFS observation.'
    }
    $checks = [ordered]@{
        NetworkInterface = (($w.nics -join ';') -ceq 'ens192')
        IPv4Address = (($w.addresses -join ';') -ceq '10.10.56.2/24')
        DefaultRoute = (($w.default4 -join ';') -ceq '10.10.56.1:ens192:main')
        PolicyRules = (($w.rules4 -join ';') -ceq '0:all:local;32766:all:main;32767:all:default')
        IPv6 = ($w.default6 -eq 0 -and $w.global6 -eq 0)
        DNS = (@($w.dns).Count -eq 2 -and $w.dns[0] -ceq 'Global:' -and $w.dns[1] -cmatch '^Link \d+ \(ens192\): 10\.10\.56\.1$')
        VmciProxyEnvironment = ($w.proxy -is [bool] -and -not $w.proxy)
        HGFS = ($w.shares -eq 0 -and (
            ($w.mounts -eq 0 -and -not $w.emptyHgfsRoot) -or
            ($AllowEmptyHgfsRoot -and $w.mounts -eq 1 -and $w.emptyHgfsRoot)))
        Clock = ($w.epoch -ge $before - 5 -and $w.epoch -le $after + 5)
    }
    $wrong = @($checks.Keys | Where-Object { -not $checks[$_] })
    if ($wrong.Count) { throw "Workstation baseline differs: $($wrong -join ', ')." }
    $w
}

# Both guests buffer each probe separately and publish results only after all children finish.
$parallelProbes = @'
set -eu
umask 077
tmp="$(mktemp -d)"
trap 'wait; rm -rf -- "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
jobs=''
start_probe() {
    name=$1
    shift
    "$@" > "$tmp/$name" 2>/dev/null &
    jobs="$jobs $name:$!"
}
wait_for_probes() {
    failed=0
    for job in $jobs; do
        if ! wait "${job##*:}"; then
            printf 'Diagnostic probe failed: %s\n' "${job%:*}" >&2
            failed=1
        fi
    done
    [ "$failed" -eq 0 ]
}
'@

$resolveTargets = @'
resolve_target() {
    raw="$(nslookup -type=A "$2" 10.10.56.1)"
    value="$(printf '%s\n' "$raw" | awk '/^Name:/ {answer=1} answer && /^Address:[[:space:]]+[0-9.]+[[:space:]]*$/ {print $2;exit}')"
    [ -n "$value" ]
    printf '%s=%s\n' "$1" "$value"
}
start_probe ifconfig resolve_target IFCONFIG ifconfig.me
start_probe ipify resolve_target IPIFY api.ipify.org
start_probe ippure resolve_target IPPURE my.ippure.com
wait_for_probes
cat "$tmp/ifconfig" "$tmp/ipify" "$tmp/ippure"
'@
$probeCommands = @'
curl_probe() {
    curl -q -4fsS --noproxy '*' --connect-timeout 4 --max-time 10 "$@"
}
probe_trace() {
    trace="$(curl_probe https://1.1.1.1/cdn-cgi/trace)"
    ip="$(printf '%s\n' "$trace" | awk -F= '$1=="ip"{print $2}')"
    loc="$(printf '%s\n' "$trace" | awk -F= '$1=="loc"{print $2}')"
    [ -n "$ip" ]
    [ -n "$loc" ]
    printf 'TRACE=%s\nCOUNTRY=%s\n' "$ip" "$loc"
}
probe_exit() {
    key=$1
    shift
    value="$(curl_probe "$@")"
    [ -n "$value" ]
    printf '%s=%s\n' "$key" "$value"
}
probe_dns() {
    answer="$(dig +tries=1 +time=5 +short @10.10.56.1 "$@" A)"
    [ "$answer" = '1.1.1.1' ]
}
probe_wan_icmp() {
    ping_rc=0
    ping -4 -n -c 1 -W 2 1.1.1.1 >/dev/null || ping_rc=$?
    [ "$ping_rc" -eq 1 ]
}
probe_ippure() {
    json="$(curl_probe --resolve "my.ippure.com:443:$p4" https://my.ippure.com/v1/info)"
    value="$(printf '%s' "$json" | tr -d '\r\n')"
    [ -n "$value" ]
    printf 'IPPURE=%s\n' "$value"
}
start_probe trace probe_trace
start_probe ifconfig probe_exit IFCONFIG --resolve "ifconfig.me:443:$p2" https://ifconfig.me/ip
start_probe ipify probe_exit IPIFY --resolve "api.ipify.org:443:$p3" https://api.ipify.org
start_probe dns_udp probe_dns "$test_name"
start_probe dns_tcp probe_dns +tcp "$test_tcp"
start_probe lan_icmp ping -4 -n -c 1 -W 2 10.10.56.1
start_probe wan_icmp probe_wan_icmp
start_probe ippure probe_ippure
wait_for_probes
cat "$tmp/trace" "$tmp/ifconfig" "$tmp/ipify"
printf 'DNS_GATEWAY=udp+tcp\nWAN_ICMP=not_answered\n'
cat "$tmp/ippure"
'@

$icmpCounter = @'
counter="$(nft list chain inet cnat prerouting)"
printf '%s\n' "$counter" | awk '/^[[:space:]]*counter packets [0-9]+ bytes [0-9]+ drop$/ { n++; v=$3 } END { if(n!=1) exit 1; printf "ICMP_DROP=%s\n", v }'
'@

function ConvertFrom-CnatIcmpCounter([string]$Raw) {
    $value = 0L
    if ($Raw -cnotmatch '^[0-9]+$' -or -not [long]::TryParse($Raw,[ref]$value)) {
        throw 'Missing or invalid prerouting drop counter.'
    }
    $value
}
