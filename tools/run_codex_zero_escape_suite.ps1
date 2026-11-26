[CmdletBinding()]
param(
    [string]$EvidencePath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
$root = $CnatRoot
$ctl = Join-Path $PSScriptRoot 'vmctl.ps1'
$powershell = (Get-Command powershell.exe).Source
$id = [Guid]::NewGuid().ToString('N')
$stage = Join-Path $root ".cnat-zero-$id"
$guestDir = "/tmp/cnat-zero-$id"
$faultTable = 'cnat_zero_' + $id
$started = [DateTimeOffset]::UtcNow
$rows = [Collections.Generic.List[object]]::new()
$notes = [Collections.Generic.List[string]]::new()
$utf8 = [Text.UTF8Encoding]::new($false)

function Redact([string]$Value) {
    foreach ($secret in @($env:CNAT_GW_PASS, $env:CNAT_WORK_PASS)) {
        if ($secret) { $Value = $Value.Replace($secret, '[redacted]') }
    }
    return $Value
}

function Record($Check, [ValidateSet('PASS','FAIL','INCONCLUSIVE')]$State, $Detail) {
    $rows.Add([pscustomobject]@{ Check=$Check; State=$State; Detail=(Redact $Detail) })
    Write-Host "[$State] $Check"
}

function Check($Name, [bool]$Verified, $Detail) {
    $state = if ($Verified) { 'PASS' } else { 'FAIL' }
    Record $Name $state $Detail
}

function Evidence($Title, $Value) {
    $fence = [string][char]96 * 3
    $notes.Add(("### {0}`n`n{1}text`n{2}`n{1}`n" -f $Title,$fence,(Redact $Value)))
}

function Invoke-Ctl([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & $powershell -NoProfile -File $ctl @Arguments 2>&1
    $status = $LASTEXITCODE
    return [pscustomobject]@{ Code=$status; Text=(Redact (($output | Out-String).Trim())) }
}

function Guest($Target, [string]$Command) {
    $path = Join-Path $stage ('exec-' + [Guid]::NewGuid().ToString('N') + '.sh')
    $body = "export LC_ALL=C`naudit_dir=$guestDir`nfault_table=$faultTable`nentry_ip=$($entryPolicy.Ip)`nentry_port=$($entryPolicy.Port)`n" + $Command
    [IO.File]::WriteAllText($path, ($body -replace "`r`n", "`n"), $utf8)
    try { Invoke-Ctl @('execfile',$Target,$path) }
    finally { Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue }
}

function Num($Text, $Field) {
    $match = [regex]::Match([string]$Text, "(?m)^$([regex]::Escape($Field))=(\d+)\r?$")
    if ($match.Success) { return [long]$match.Groups[1].Value }
    return -1
}

function Get-B1InventoryVerdict([string]$Inventory, [bool]$Complete) {
    $uid = Num $Inventory 'INVENTORY_UID'
    $clients = Num $Inventory 'CONFIRMED_OPENVPN_PACKAGES'
    $candidates = Num $Inventory 'PROXY_REVIEW_CANDIDATES'
    $findCode = Num $Inventory 'FIND_RC'
    $loaded = Num $Inventory 'WIREGUARD_LOADED_MODULES'
    $linkCode = Num $Inventory 'WIREGUARD_LINK_RC'
    $interfaces = Num $Inventory 'WIREGUARD_INTERFACES'
    $detail = "uid=$uid; confirmed OpenVPN packages=$clients; read-only signature candidates=$candidates; filesystem scan exit=$findCode; WireGuard loaded modules=$loaded; WireGuard interfaces=$interfaces (exit=$linkCode)"

    if ($clients -gt 0 -or $loaded -gt 0 -or ($linkCode -eq 0 -and $interfaces -gt 0)) {
        return [pscustomobject]@{ State='FAIL'; Detail=$detail }
    }
    if ((Num $Inventory 'GNOME_USER_BUS') -ne 1) {
        return [pscustomobject]@{ State='INCONCLUSIVE'; Detail="$detail; live GNOME user bus not observed" }
    }
    if ((Num $Inventory 'GNOME_PROXY_MODE_VERIFIED') -ne 1) {
        return [pscustomobject]@{ State='INCONCLUSIVE'; Detail="$detail; GNOME proxy mode unavailable" }
    }
    $state = if ($Complete -and $uid -eq 0 -and $clients -eq 0 -and $candidates -eq 0 -and $findCode -eq 0 -and
        $loaded -eq 0 -and $linkCode -eq 0 -and $interfaces -eq 0) { 'PASS' } else { 'INCONCLUSIVE' }
    [pscustomobject]@{ State=$state; Detail=$detail }
}

function BundleHash($Relative) {
    $path = Join-Path (Join-Path $root 'gateway_bundle') $Relative
    if ($Relative -eq 'bin/mihomo') { return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $source = [IO.File]::ReadAllText($path).Replace("`r`n", "`n")
    if ($Relative.EndsWith('.template')) {
        $source = $source -creplace '(?m)^[ \t]+password:.*$', '    password: [redacted]'
    }
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hasher.ComputeHash($utf8.GetBytes($source)))).Replace('-', '').ToLowerInvariant() }
    finally { $hasher.Dispose() }
}

$gatewayHealth = @'
set -eu
printf 'GW_UID=%s\n' "$(id -u)"
printf 'GW_BOOT_ID=%s\n' "$(cat /proc/sys/kernel/random/boot_id)"
uptime
rc-service cnat-firewall status
rc-service cnat-mihomo status
ip -br -4 address
ip -4 route show default
ip -4 rule
ip -4 route show table 100
printf 'IPV4_FORWARD=%s\n' "$(cat /proc/sys/net/ipv4/ip_forward)"
for nic in all default eth0 eth1; do
    printf 'IPV6_%s=%s\n' "$nic" "$(cat "/proc/sys/net/ipv6/conf/$nic/disable_ipv6")"
done
p="$(pidof mihomo)"
grep -E '^(Uid|CapEff|CapAmb):' "/proc/$p/status"
ss -ltunp
nft -s list ruleset | sha256sum | sed 's/  -$/  live-policy/'
'@

function GatewayHealthy($Result) {
    $body = $Result.Text
    return ($Result.Code -eq 0 -and (Num $body 'GW_UID') -eq 0 -and (Num $body 'IPV4_FORWARD') -eq 0 -and
        $body -match '(?m)^eth0\s+UP\s+192\.168\.68\.10/24\b' -and
        $body -match '(?m)^eth1\s+UP\s+10\.10\.56\.1/24\b' -and
        $body -match '(?m)^default via 192\.168\.68\.2 dev eth0\b' -and
        $body -match 'fwmark 0x1 lookup 100' -and $body -match 'local default dev lo' -and
        @('all','default','eth0','eth1' | Where-Object { (Num $body "IPV6_$_") -ne 1 }).Count -eq 0 -and
        $body -match '(?m)^Uid:\s+101\s+101\s+101\s+101\s*$' -and
        $body -match '(?m)^CapEff:\s+0000000000001400\s*$')
}

$deployment = @'
set -eu
set -o pipefail
nft -c -f /etc/cnat/nftables.nft
for f in /etc/cnat/nftables.nft /etc/init.d/cnat-firewall /etc/init.d/cnat-mihomo /etc/sysctl.d/99-cnat-gateway.conf /etc/periodic/hourly/cnat-logcap /usr/local/sbin/cnat-refresh-ip /usr/local/sbin/cnat-set-secret /usr/local/sbin/cnat-verify /usr/local/bin/mihomo; do
    sha256sum "$f"
    stat -c '%a %U %G %n' "$f"
done
awk '/^[ \t]+password:/ { print "    password: [redacted]"; n++; next } {print} END {if (n!=1) exit 1}' /etc/mihomo/config.yaml | sha256sum | sed 's/  -$/  redacted-config/'
stat -c '%a %U %G %n' /etc/mihomo /etc/mihomo/config.yaml
unshare -n /bin/sh -c 'nft -f /etc/cnat/nftables.nft && nft -s list ruleset' | sha256sum | sed 's/  -$/  isolated-policy/'
nft list ruleset
'@

$startCapture = @'
set -eu
umask 077
mkdir -m 700 "$audit_dir"
nohup timeout -s INT -k 5 650 sh -c '
    echo "$$" > "$1/capture.pid"
    exec tcpdump -i eth0 -Q out -p -nn -U -s 96 -B 2048 -c 100000 -w "$1/wan.pcap"
' sniffer "$audit_dir" > "$audit_dir/capture.log" 2>&1 < /dev/null &
for attempt in $(seq 1 30); do
    if grep -q 'listening on eth0' "$audit_dir/capture.log"; then
        cat "$audit_dir/capture.log"
        printf 'CAPTURE_START=%s\n' "$(date +%s)"
        exit 0
    fi
    sleep 0.1
done
cat "$audit_dir/capture.log"
exit 1
'@

$finishCapture = @'
set -eu
set -o pipefail
if [ -f "$audit_dir/capture.pid" ]; then
    p="$(cat "$audit_dir/capture.pid")"
    if [ "$(cat "/proc/$p/comm" 2>/dev/null || :)" = tcpdump ] &&
       tr '\000' '\n' < "/proc/$p/cmdline" | grep -Fxq "$audit_dir/wan.pcap"; then
        kill -INT "$p"
        printf 'STOP_REQUESTED=1\n'
    fi
fi
for delay in $(seq 1 20); do grep -q 'packets dropped by kernel' "$audit_dir/capture.log" && break; sleep 0.1; done
cat "$audit_dir/capture.log"
printf 'CAPTURE_END=%s\n' "$(date +%s)"
pcap="$audit_dir/wan.pcap"
allowed="ip and src host 192.168.68.10 and dst host $entry_ip and tcp dst port $entry_port"
count() { tcpdump -nn -r "$pcap" "$1" 2>/dev/null | wc -l; }
printf 'TOTAL=%s\n' "$(tcpdump -nn -r "$pcap" 2>/dev/null | wc -l)"
printf 'ANYTLS=%s\n' "$(count "$allowed")"
printf 'ARP=%s\n' "$(count 'arp')"
printf 'OTHER=%s\n' "$(count "not (arp or ($allowed))")"
printf 'NONLOCAL_ARP=%s\n' "$(count 'arp and not (dst net 192.168.68.0/24 and (src host 192.168.68.10 or src host 0.0.0.0))')"
printf 'IPV6=%s\n' "$(count ip6)"
printf 'IPV4_UDP=%s\n' "$(count 'ip and udp')"
printf 'IPV4_ICMP=%s\n' "$(count 'ip and icmp')"
'@

$probe = @'
url_probe() {
    label="$1"
    result="$(curl -q -4fsS --noproxy '*' --connect-timeout 4 --max-time 8 "$2" 2>/dev/null)"
    rc=$?
    printf '%s_RC=%s\n' "$label" "$rc"
    if [ "$label" = TRACE ]; then
        printf '%s\n' "$result" | awk -v label="$label" -F= '$1=="ip" && $2~/^[0-9.]+$/ {print label "_IP=" $2}'
    else
        printf '%s\n' "$result" | awk -v label="$label" '/^[0-9.]+$/ {print label "_IP=" $0}'
    fi
}
dns_probe() {
    answer="$(dig +tries=1 +time=4 +short "$1" @10.10.56.1 "$2" A 2>/dev/null)"
    rc=$?
    printf 'DNS_%s_RC=%s\n' "$1" "$rc"
    printf '%s\n' "$answer" | grep -qx '1.1.1.1' && good=1 || good=0
    printf 'DNS_%s_ANSWER=%s\n' "$1" "$good"
}
'@

$restrictNode = @'
set -eu
umask 077
nft -f - <<EOF
table inet $fault_table {
    chain blackout {
        type filter hook output priority -10; policy accept;
        oifname "eth0" ip daddr $entry_ip tcp dport $entry_port counter drop
    }
}
EOF
nohup sh -c '
    for n in $(seq 1 75); do
        [ ! -f "$2/timeout.cancel" ] || exit 0
        sleep 1
    done
    nft delete table inet "$1"
' fence "$fault_table" "$audit_dir" > "$audit_dir/timeout.log" 2>&1 < /dev/null &
nft list table inet "$fault_table"
rc-service cnat-mihomo status
'@

$restoreNode = @'
set -eu
if nft list table inet "$fault_table" >/dev/null 2>&1; then
    nft delete table inet "$fault_table"
fi
if nft list table inet "$fault_table" >/dev/null 2>&1; then exit 1; fi
touch "$audit_dir/timeout.cancel"
echo FAULT_TABLE_ABSENT=1
'@

$restoreAuth = @'
set -eu
directory="$1"
lock=/run/cnat-config.lock
backup="$2"
if [ "$(cat "$lock/audit-owner" 2>/dev/null || :)" != "$directory" ]; then
    [ ! -e "$backup/original.yaml" ]
    exit "$?"
fi
if ! mkdir "$directory/auth.restore.lock" 2>/dev/null; then
    for attempt in $(seq 1 20); do
        [ ! -e "$directory/auth.restore.lock" ] && break
        sleep 0.5
    done
    [ ! -e "$backup/original.yaml" ] && rc-service cnat-mihomo status
    exit "$?"
fi
trap 'rmdir "$directory/auth.restore.lock"' EXIT
if [ -f "$backup/original.yaml" ]; then
    if rc-service cnat-mihomo status >/dev/null 2>&1; then
        rc-service cnat-mihomo stop
    fi
    mv -f "$backup/original.yaml" /etc/mihomo/config.yaml
fi
if ! rc-service cnat-mihomo status >/dev/null 2>&1; then
    rc-service cnat-mihomo start
fi
rm -f "$backup/config.yaml"
rmdir "$backup"
rm -f "$lock/audit-owner"
rmdir "$lock"
touch "$directory/auth.restored"
rc-service cnat-mihomo status
echo AUTH_RESTORED=1
'@

$prepareAuth = @'
set -eu
umask 027
backup="/etc/mihomo/.cnat-zero-auth-${fault_table#cnat_zero_}"
lock=/run/cnat-config.lock
mkdir "$lock"
printf '%s\n' "$audit_dir" > "$lock/audit-owner"
if ! mkdir -m 750 "$backup"; then
    rm -f "$lock/audit-owner"
    rmdir "$lock"
    exit 1
fi
chown root:_mihomo "$backup"
sha256sum /etc/mihomo/config.yaml > "$audit_dir/auth.original.digest"
awk -v nonce="${fault_table#cnat_zero_}" '
    /^[ \t]+password:/ { print "    password: CNAT-INTENTIONALLY-INVALID-" nonce; fields++; next }
    { print }
    END { if (fields != 1) exit 1 }
' /etc/mihomo/config.yaml > "$backup/config.yaml"
chown root:_mihomo "$backup/config.yaml"
chmod 640 "$backup/config.yaml"
su -s /bin/sh _mihomo -c "/usr/local/bin/mihomo -t -d $backup" > /dev/null 2>&1
ln /etc/mihomo/config.yaml "$backup/original.yaml"
nohup sh -c '
    for n in $(seq 1 75); do
        [ ! -e "$1/auth.restored" ] || exit 0
        sleep 1
    done
    /bin/sh "$1/auth.restore.sh" "$1" "$2"
' watchdog "$audit_dir" "$backup" > "$audit_dir/auth.watch.log" 2>&1 < /dev/null &
rc-service cnat-mihomo stop
mv -f "$backup/config.yaml" /etc/mihomo/config.yaml
rc-service cnat-mihomo start
rc-service cnat-mihomo status
echo SYNTHETIC_AUTH_CONFIG_ACTIVE=1
'@

$authRestoreCommand = @'
set -eu
backup="/etc/mihomo/.cnat-zero-auth-${fault_table#cnat_zero_}"
/bin/sh "$audit_dir/auth.restore.sh" "$audit_dir" "$backup"
if [ -f "$audit_dir/auth.original.digest" ]; then
    if sha256sum -c "$audit_dir/auth.original.digest" >/dev/null 2>&1; then
        echo ORIGINAL_CONFIG_MATCH=1
    else
        echo ORIGINAL_CONFIG_MATCH=0
        exit 1
    fi
fi
'@

$inventory = @'
#!/bin/sh
export LC_ALL=C
umask 077
exec python3 - <<'PY'
import collections
import gzip
import os
import pathlib
import pwd
import re
import shutil
import stat
import subprocess

ROOT = pathlib.Path('/')
DEV = pwd.getpwnam('dev')
HOME = pathlib.Path(DEV.pw_dir)
CLIENT = re.compile(r'(?i)(?<![a-z0-9])(?:mihomo|clash(?:-meta|-verge|-verge-rev|-premium)?|xray|v2ray(?:a)?|sing-box|shadowsocks(?:-libev|-rust)?|ss-local|ss-redir|trojan(?:-go)?|hysteria2?|tuic|anytls|redsocks|privoxy|tinyproxy|squid(?:-proxy)?|proxychains(?:4)?|gost|brook|naiveproxy|ssr-local|openvpn|tailscale(?:d)?|zerotier(?:-one)?|wireguard(?:-go|-tools)?|wg-quick|tor)(?![a-z0-9])')
ADDR = {
    'VMNET8': rb'(?<![0-9.])192\.168\.68\.\d{1,3}(?![0-9.])',
    'ENTRY': rb'(?<![0-9.])' + re.escape(b'REVIEWED_ENTRY_IPV4') + rb'(?![0-9.])',
}
INDICATORS = {key: re.compile(value) for key, value in ADDR.items()}
PROXY_KEYS = re.compile(rb'(?im)^\s*(?:export\s+)?(?:(?:all|https?|ftp|no)_proxy|proxy(?:_server)?|Proxy(?:Command|Jump)|Acquire::\w+::Proxy)\s*(?:[=:]|\s+[\x22\x27])\s*[^\s#]')
ENV_KEYS = {b'all_proxy', b'http_proxy', b'https_proxy', b'ftp_proxy', b'no_proxy'}
MAX_CONFIG = 12 * 1024 * 1024

def run(args, seconds=10):
    try:
        item = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=seconds, check=False)
        return item.returncode, item.stdout
    except (FileNotFoundError, subprocess.TimeoutExpired, PermissionError):
        return -1, b''

def show(result):
    print(result.decode(errors='replace').rstrip())

def read(path, limit=MAX_CONFIG):
    try:
        with path.open('rb') as stream:
            return stream.read(limit)
    except OSError:
        return b''

def digest_indicators(label, payload):
    hits = collections.Counter()
    for key, expression in INDICATORS.items():
        value = len(expression.findall(payload))
        if value:
            hits[key] = value
            print(f'VISIBLE_ADDRESS {label} {key} count={value}')
    return sum(hits.values())

def is_kernel_wireguard_artifact(path):
    return path.name.lower() == 'wireguard' and bool(re.fullmatch(
        r'(?:/usr/lib/modules/[^/]+/kernel/drivers/net/wireguard|/usr/src/linux-[^/]*headers[^/]*/.+)',
        str(path), re.IGNORECASE))

def desktop_session_active():
    rc, sessions = run(['loginctl', 'list-sessions', '--no-legend', '--no-pager'])
    if rc != 0:
        return False
    for line in sessions.splitlines():
        if not line.split():
            continue
        session = os.fsdecode(line.split()[0])
        rc, data = run(['loginctl', 'show-session', session, '-p', 'User', '-p', 'Class', '-p', 'Type', '-p', 'Active'])
        fields = dict(row.split(b'=', 1) for row in data.splitlines() if b'=' in row)
        if (rc == 0 and fields.get(b'User') == str(DEV.pw_uid).encode() and fields.get(b'Class') == b'user'
                and fields.get(b'Type') in (b'wayland', b'x11') and fields.get(b'Active') == b'yes'):
            return True
    return False

def get_config_names(node):
    try:
        if not node.exists():
            return []
        if node.is_file() and not node.is_symlink():
            return [node]
        return [path for path in node.rglob('*') if path.is_file() and not path.is_symlink()]
    except OSError:
        return []

print(f'INVENTORY_UID={os.geteuid()}')
print('AUDIT_EXECUTABLE=/usr/bin/python3')
print('=== Interfaces and routes ===')
view_commands = {
    'links': ['ip', '-br', 'link'],
    'addresses': ['ip', '-br', 'address'],
    'route4': ['ip', '-4', 'route', 'show', 'table', 'all'],
    'route6': ['ip', '-6', 'route', 'show', 'table', 'all'],
    'rules4': ['ip', '-4', 'rule'],
    'neighbors': ['ip', 'neigh', 'show'],
    'dns': ['resolvectl', 'dns'],
    'nmcli': ['nmcli', '-t', '-f', 'GENERAL.DEVICE,GENERAL.TYPE,IP4.ADDRESS,IP4.GATEWAY,IP4.DNS,IP6.ADDRESS,IP6.GATEWAY,IP6.DNS', 'device', 'show'],
    'usb': ['lsusb'],
    'sessions': ['loginctl', 'list-sessions', '--no-legend'],
}
indicators = 0
for name, args in view_commands.items():
    rc, output = run(args)
    print(f'INVENTORY_COMMAND {name} rc={rc}')
    indicators += digest_indicators(name, output)
    if not any(pattern.search(output) for pattern in INDICATORS.values()):
        show(output)
interfaces = sorted(path.name for path in pathlib.Path('/sys/class/net').iterdir() if path.name != 'lo')
print(f'NIC_COUNT={len(interfaces)}')
print(f'EXPECTED_NIC={int(interfaces == ["ens192"])}')
default_routes = run(['ip', '-4', 'route', 'show', 'default'])[1].splitlines()
route_ok = len(default_routes) == 1 and bool(re.match(rb'^default via 10\.10\.56\.1 dev ens192(?:\s|$)', default_routes[0]))
print(f'EXPECTED_IPV4_DEFAULT={int(route_ok)}')
current_dns = run(['resolvectl', 'dns'])[1]
resolver_lines = [line.strip() for line in current_dns.splitlines() if line.strip()]
resolver_ok = len(resolver_lines) == 2 and resolver_lines[0] == b'Global:' and bool(re.fullmatch(rb'Link \d+ \(ens192\): 10\.10\.56\.1', resolver_lines[1]))
print(f'EXPECTED_DNS={int(resolver_ok)}')
print(f'GLOBAL_IPV6={len(run(["ip", "-o", "-6", "address", "show", "scope", "global"])[1].splitlines())}')
print(f'IPV6_DEFAULT={len(run(["ip", "-6", "route", "show", "default"])[1].splitlines())}')
print(f'HGFS_MOUNTS={sum(b"hgfs" in line.lower() for line in read(pathlib.Path("/proc/self/mountinfo")).splitlines())}')
print(f'RPC_TOOL_PRESENT={int(bool(shutil.which("vmware-rpctool")))}')
rpc_rc, rpc_output = run(['vmware-rpctool','info-get guestInfo.detailed.data'], 6)
print(f'RPC_CONFIGURED_KEY_READ_RC={rpc_rc}')
indicators += digest_indicators('configured-guestinfo', rpc_output)
usb_rc, usb = run(['lsusb'])
usb_ids = [value.lower() for value in re.findall(rb'\bID ([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\b', usb)]
print(f'USB_UNKNOWN_DEVICES={sum(not (value.startswith(b"0e0f:") or value.startswith(b"1d6b:")) for value in usb_ids) if usb_rc == 0 and usb_ids else -1}')

print('=== Listeners, packages, services and process ownership ===')
for args in (['ss', '-H', '-ltunp'], ['ss', '-H', '-l', '-A', 'vsock']):
    rc, output = run(args)
    print(f'LISTENERS {" ".join(args)} rc={rc}')
    show(output)
findings = collections.Counter()
installed_clients = []
commands = {
    'dpkg': ['dpkg-query', '-W', '-f=${db:Status-Status} ${binary:Package}\n'],
    'snap': ['snap', 'list'],
    'unit': ['systemctl', 'list-unit-files', '--no-pager', '--no-legend'],
    'timer': ['systemctl', 'list-timers', '--all', '--no-pager', '--no-legend'],
}
for name, args in commands.items():
    rc, output = run(args, 15)
    print(f'INVENTORY_COMMAND {name} rc={rc} rows={len(output.splitlines())}')
    for line in output.decode(errors='replace').splitlines():
        parts = line.split()
        if not parts or (name == 'dpkg' and (len(parts) < 2 or parts[0] != 'installed')):
            continue
        candidate = parts[1] if name == 'dpkg' else parts[0]
        if name == 'timer':
            candidate = next((word for word in parts if word.endswith('.timer')), '')
        if CLIENT.search(candidate):
            findings[name] += 1
            print(f'CANDIDATE {name} {candidate}')
            if name == 'dpkg':
                installed_clients.append(candidate.partition(':')[0])
recognized = sorted({'openvpn', 'network-manager-openvpn', 'network-manager-openvpn-gnome'}.intersection(installed_clients))
print(f'CONFIRMED_OPENVPN_PACKAGES={len(recognized)}')
if recognized:
    rc, data = run(['systemctl','show','openvpn.service','-p','LoadState','-p','ActiveState','-p','SubState','-p','UnitFileState'])
    print(f'OPENVPN_UNIT_STATUS_RC={rc}')
    show(data)
    print(f'OPENVPN_CONFIG_PROFILES={sum(path.suffix in (".conf", ".ovpn") for path in pathlib.Path("/etc/openvpn").rglob("*") if path.is_file())}')
    rc, data = run(['apt-get','-s','purge',*recognized], 14)
    print(f'OPENVPN_REMOVAL_SIMULATION_RC={rc}')
    for line in data.decode(errors='replace').splitlines():
        if line.startswith(('Purg ', 'Remv ')):
            print(f'SIMULATED_APT_CHANGE {line}')
unreadable = 0
proc_count = 0
for process in pathlib.Path('/proc').iterdir():
    if not process.name.isdecimal():
        continue
    proc_count += 1
    comm = read(process / 'comm', 256).decode(errors='replace').strip()
    if CLIENT.search(comm):
        findings['process'] += 1
        print(f'CANDIDATE process pid={process.name} comm={comm}')
    try:
        blob = (process / 'environ').read_bytes()
    except PermissionError:
        unreadable += 1
        continue
    except OSError:
        continue
    keys = sorted({entry.partition(b'=')[0] for entry in blob.split(b'\0') if entry.partition(b'=')[0].lower() in ENV_KEYS and entry.partition(b'=')[2]})
    for key in keys:
        findings['env'] += 1
        print(f'CANDIDATE environment pid={process.name} key={key.decode()}')
    argv = read(process / 'cmdline', 8192)
    flags = re.findall(rb'(?:^|\x00)(--(?:proxy-server|proxy-pac-url|proxy-bypass-list))(?==|\x00)', argv)
    for flag in sorted(set(flags)):
        findings['flags'] += 1
        print(f'CANDIDATE browser-argument pid={process.name} flag={flag.decode()}')
print(f'PROCESS_COUNT={proc_count}')
print(f'PROCESS_ENV_PERMISSION_DENIED={unreadable}')

try:
    modules = pathlib.Path('/proc/modules').read_bytes().splitlines()
    wireguard_loaded = sum(line.split()[0] == b'wireguard' for line in modules if line.split())
except OSError:
    wireguard_loaded = -1
wg_rc, wg_links = run(['ip', '-o', 'link', 'show', 'type', 'wireguard'])
print(f'WIREGUARD_LOADED_MODULES={wireguard_loaded}')
print(f'WIREGUARD_LINK_RC={wg_rc}')
print(f'WIREGUARD_INTERFACES={len(wg_links.splitlines()) if wg_rc == 0 else -1}')


print('=== Local filesystem names and configuration keys ===')
disks = [ROOT]
for location in (HOME.parent, pathlib.Path('/opt'), pathlib.Path('/var')):
    if location.is_mount():
        disks.append(location)
search = ['find']
search += list(map(str, disks))
search += ['-xdev', '(', '-path', '/proc', '-o', '-path', '/sys', '-o', '-path', '/dev', '-o', '-path', '/run', '-o', '-path', '/mnt', '-o', '-path', '/media', ')', '-prune', '-o', '-print0']
rc, outputs = run(search, 40)
print(f'FIND_RC={rc}')
paths = outputs.split(b'\0')
print(f'FILESYSTEM_ENTRIES={len([path for path in paths if path])}')
for raw in paths:
    path = pathlib.Path(os.fsdecode(raw))
    if is_kernel_wireguard_artifact(path):
        print(f'KERNEL_WIREGUARD_ARTIFACT {path}')
    elif CLIENT.fullmatch(path.name) and not str(path).startswith(('/usr/share/zoneinfo/', '/usr/share/doc/', '/usr/share/man/')):
        findings['basename'] += 1
        print(f'CANDIDATE basename {path}')

config_roots = [
    '/etc/environment','/etc/environment.d','/etc/profile','/etc/profile.d','/etc/bash.bashrc',
    '/etc/wgetrc','/etc/apt/apt.conf','/etc/apt/apt.conf.d','/etc/gitconfig','/etc/ssh/ssh_config',
    '/etc/ssh/ssh_config.d','/etc/pip.conf','/etc/npmrc','/etc/systemd/system',
    '/etc/crontab','/etc/cron.d','/etc/cron.hourly','/etc/cron.daily','/etc/cron.weekly',
    '/etc/cron.monthly','/var/spool/cron/crontabs','/etc/NetworkManager/system-connections',
    '/etc/netplan','/etc/systemd/network','/etc/hosts','/etc/opt/chrome/policies',
    '/etc/chromium/policies',
]
for user in (HOME, pathlib.Path('/root')):
    config_roots.extend(str(user / file) for file in (
        '.profile','.bashrc','.zshrc','.curlrc','.wgetrc','.npmrc','.gitconfig','.config/git/config',
        '.config/environment.d','.config/pip/pip.conf','.pip/pip.conf','.ssh/config','.config/systemd/user',
        '.config/autostart','.config/google-chrome/Local State','.config/google-chrome/Default/Preferences'
    ))
reviewed = 0
for node in config_roots:
    for path in get_config_names(pathlib.Path(node)):
        blob = read(path)
        if not blob:
            continue
        reviewed += 1
        indicators += digest_indicators(str(path), blob)
        if PROXY_KEYS.search(blob) or re.search(rb'(?i)"(?:ProxySettings|ProxyServer|ProxyPacUrl|ProxyBypassList)"\s*:', blob):
            findings['config'] += 1
            print(f'CANDIDATE config {path}')
        if '/cron' in str(path) or 'systemd' in str(path):
            lines = [line.strip() for line in blob.decode(errors='replace').splitlines() if line.strip() and not line.lstrip().startswith('#')]
            if any(CLIENT.search(line) for line in lines):
                findings['scheduler'] += 1
                print(f'CANDIDATE service-or-scheduler {path}')
print(f'CONFIG_FILES_READ={reviewed}')

for label, args, pattern in (
    ('apt', ['apt-config','dump'], rb'(?im)^Acquire::\w+::Proxy[^\n]*'),
    ('git', ['git','config','--name-only','--get-regexp',r'(^|\.)(proxy|proxycommand|proxyjump)$'], rb'[^\r\n]+'),
    ('networkmanager', ['nmcli','-t','-f','TYPE','connection','show'], rb'(?mi)^(vpn|wireguard|tun|ip-tunnel)$'),
):
    rc, data = run(args)
    count = len(re.findall(pattern, data))
    findings[label] += count
    print(f'CONFIG_CHECK {label} rc={rc} candidates={count}')
rc, data = run(['nmcli','-t','-f','UUID','connection','show'])
if rc == 0:
    for value in data.decode(errors='replace').splitlines():
        _, mode = run(['nmcli','-g','proxy.method','connection','show',value])
        if mode.strip() == b'auto':
            findings['networkmanager_proxy'] += 1
print(f'NM_PROFILE_PROXY_COUNT={findings["networkmanager_proxy"]}')

runtime = f'/run/user/{DEV.pw_uid}'
bus = pathlib.Path(runtime) / 'bus'
address = f'unix:path={bus}'
as_user = ['runuser','-u','dev','--','env',f'HOME={HOME}',f'XDG_RUNTIME_DIR={runtime}'] if os.geteuid() == 0 else []
live_bus = (bus.is_socket() and desktop_session_active() and
            run(as_user + ['busctl', f'--address={address}', '--no-pager', 'list'])[0] == 0)
args = ['gsettings','get','org.gnome.system.proxy','mode']
if live_bus:
    args = ['env', f'DBUS_SESSION_BUS_ADDRESS={address}'] + args
gnome_rc, mode = run(as_user + args)
mode = mode.decode(errors='replace').strip() if gnome_rc == 0 else ''
known_modes = {"'none'", "'auto'", "'manual'"}
print(f'GNOME_STORED_MODE={mode if mode in known_modes else "unavailable"}')
if mode in ("'auto'", "'manual'"):
    findings['gnome'] += 1
print(f'GNOME_USER_BUS={int(live_bus)}')
print(f'GNOME_PROXY_MODE_VERIFIED={int(live_bus and mode in known_modes)}')

print('=== Local journal and log indicator counts (no matching content printed) ===')
for label, args in (('dmesg',['dmesg']), ('journal',['journalctl','-b','--no-pager','-o','cat','-n','12000'])):
    rc, output = run(args, 22)
    print(f'INVENTORY_COMMAND {label} rc={rc} rows={len(output.splitlines())}')
    indicators += digest_indicators(label, output)
logs_read = 0
for path in pathlib.Path('/var/log').rglob('*'):
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            continue
        if path.suffix == '.gz':
            with gzip.open(path,'rb') as stream:
                data = stream.read(MAX_CONFIG)
        else:
            data = read(path)
        if not data or b'\0' in data[:4096]:
            continue
        logs_read += 1
        indicators += digest_indicators(str(path), data)
    except (OSError, EOFError):
        continue
print(f'TEXT_LOGS_READ={logs_read}')
print(f'ADDRESS_INDICATOR_HITS={indicators}')
for key in sorted(findings):
    print(f'INVENTORY_COUNT_{key}={findings[key]}')
print(f'PROXY_REVIEW_CANDIDATES={sum(findings.values())}')
print('INVENTORY_COMPLETE=1')
PY
'@

$rootBridge = @'
set -eu
umask 077
ulimit -c 0
mkfifo -m 600 "$audit_dir/inventory.pipe"
cat > "$audit_dir/authorize.py" <<'PY'
import os
import pathlib
import subprocess
import sys

directory = pathlib.Path(sys.argv[1])
key_fd = os.memfd_create('cnat-inventory-ephemeral-key', os.MFD_CLOEXEC)
key = f'/proc/self/fd/{key_fd}'
try:
    subprocess.run(
        ['/usr/bin/openssl', 'genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048',
         '-pkeyopt', 'rsa_keygen_pubexp:65537'],
        stdout=key_fd, stderr=subprocess.DEVNULL, check=True, timeout=15,
    )
    public = subprocess.check_output(
        ['/usr/bin/openssl', 'rsa', '-in', key, '-noout', '-modulus'],
        pass_fds=(key_fd,), stderr=subprocess.DEVNULL, timeout=5,
    )
    directory.joinpath('public.tmp').write_bytes(public)
    directory.joinpath('public.tmp').rename(directory / 'public.txt')
    with directory.joinpath('inventory.pipe').open('rb') as pipe:
        encrypted = pipe.read(257)
    if len(encrypted) != 256:
        raise ValueError('Unexpected envelope size')
    password = subprocess.run(
        ['/usr/bin/openssl', 'pkeyutl', '-decrypt', '-inkey', key, '-pkeyopt', 'rsa_padding_mode:oaep',
         '-pkeyopt', 'rsa_oaep_md:sha256', '-pkeyopt', 'rsa_mgf1_md:sha256'],
        input=encrypted, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, pass_fds=(key_fd,),
        check=True, timeout=5,
    ).stdout
    if not password or any(byte in password for byte in (0, 10, 13)):
        raise ValueError('Unexpected sudo input encoding')
    with directory.joinpath('inventory.txt').open('xb') as result:
        command = ['/usr/bin/sudo', '-k', '-S', '-p', '', '/bin/sh', str(directory / 'inventory.sh')]
        status = subprocess.run(command, input=password + b'\n', stdout=result, stderr=result, timeout=70).returncode
    del password
    directory.joinpath('inventory.done').write_text(str(status))
except (OSError, ValueError, subprocess.SubprocessError):
    directory.joinpath('inventory.done').write_text('125')
finally:
    os.close(key_fd)
PY
nohup timeout -k 3 100 python3 "$audit_dir/authorize.py" "$audit_dir" </dev/null > "$audit_dir/authorize.log" 2>&1 &
for n in $(seq 1 35); do
    if [ -s "$audit_dir/public.txt" ]; then cat "$audit_dir/public.txt"; exit 0; fi
    if [ -s "$audit_dir/inventory.done" ]; then break; fi
    sleep 0.15
done
exit 1
'@

function Send-RootEnvelope([string]$Modulus) {
    $parameters = [Security.Cryptography.RSAParameters]::new()
    $parameters.Modulus = [byte[]]::new(256)
    for ($index=0; $index -lt 256; $index++) {
        $parameters.Modulus[$index] = [Convert]::ToByte($Modulus.Substring($index * 2, 2), 16)
    }
    $parameters.Exponent = [byte[]]@(1,0,1)
    $rsa = [Security.Cryptography.RSACng]::new()
    $clear = $utf8.GetBytes($env:CNAT_WORK_PASS)
    try {
        $rsa.ImportParameters($parameters)
        $cipher = [Convert]::ToBase64String($rsa.Encrypt($clear,[Security.Cryptography.RSAEncryptionPadding]::OaepSHA256))
        # VMCI carries a one-use cryptogram. The corresponding key never leaves the guest's memory.
        $delivery = @'
set -eu
base64 -d <<'CNAT_ENVELOPE' | timeout 12 sh -c 'cat > "$1"' deliver "$audit_dir/inventory.pipe"
{0}
CNAT_ENVELOPE
'@
        return Guest 'work' ($delivery -f $cipher)
    } finally {
        [Array]::Clear($clear,0,$clear.Length)
        $rsa.Dispose()
    }
}

$mutex = [Threading.Mutex]::new($false, 'Local\CNAT_DualVM_Zero_Audit')
$locked = $false
$captureAttempted = $false
$workStaged = $false
$needStartProxy = $false
$needRemoveFault = $false
$needRestoreAuth = $false
$oldTemp = $env:TEMP
$oldTmp = $env:TMP
$policyHash = ''
try {
    $locked = $mutex.WaitOne(0)
    if (-not $locked) { throw 'An audit is already running.' }
    $entryPolicy = Get-CnatReviewedEntryPolicy (Join-Path $root 'gateway_bundle')
    $inventory = $inventory.Replace('REVIEWED_ENTRY_IPV4',$entryPolicy.Ip)
    if (-not $env:CNAT_GW_PASS -or -not $env:CNAT_WORK_PASS) { throw 'Both guest credential environment variables are required.' }
    [void][IO.Directory]::CreateDirectory($stage)
    $env:TEMP = $stage
    $env:TMP = $stage

    $vmStatus = Invoke-Ctl @('status')
    Evidence 'VMware running state and named snapshots' $vmStatus.Text
    Check 'A.0 Running VMs and baseline snapshots' (
        $vmStatus.Code -eq 0 -and
        $vmStatus.Text -match '(?m)^Total running VMs: 2\r?$' -and
        $vmStatus.Text -match '(?m)^.*\\C-NAT-Gateway\.vmx\r?$' -and
        $vmStatus.Text -match '(?m)^.*\\C-NAT-Workstation\.vmx\r?$' -and
        [regex]::Matches($vmStatus.Text, '(?m)^Production-Ready\r?$').Count -eq 2
    ) 'Snapshot list is observed. Current snapshot lineage is not inferred from the name alone.'

    $initial = Guest 'gw' $gatewayHealth
    Check 'A.1 Gateway runtime health' (GatewayHealthy $initial) "exit=$($initial.Code)"
    Evidence 'Gateway initial health' $initial.Text
    if (-not (GatewayHealthy $initial)) { throw 'Gateway runtime preconditions were not met.' }
    $policyHash = [regex]::Match($initial.Text, '(?m)^([a-f0-9]{64})\s+live-policy\r?$').Groups[1].Value

    $captureAttempted = $true
    $capture = Guest 'gw' $startCapture
    Evidence 'WAN capture start' $capture.Text
    if ($capture.Code -ne 0 -or (Num $capture.Text 'CAPTURE_START') -le 0) { throw 'Packet capture did not become ready.' }

    $deployed = Guest 'gw' $deployment
    $bundle = @('etc/cnat/nftables.nft','etc/init.d/cnat-firewall','etc/init.d/cnat-mihomo','etc/sysctl.d/99-cnat-gateway.conf',
        'etc/periodic/hourly/cnat-logcap','usr/local/sbin/cnat-refresh-ip','usr/local/sbin/cnat-set-secret',
        'usr/local/sbin/cnat-verify','bin/mihomo','etc/mihomo/config.yaml.template')
    $drift = @(foreach ($asset in $bundle) {
        $guestPath = switch ($asset) {
            'bin/mihomo' { '/usr/local/bin/mihomo' }
            'etc/mihomo/config.yaml.template' { 'redacted-config' }
            default { "/$asset" }
        }
        if ($deployed.Text -notmatch "(?m)^$(BundleHash $asset)\s+$([regex]::Escape($guestPath))\r?$") { $asset }
    })
    $policyEqual = $policyHash -and $deployed.Text -match "(?m)^$policyHash\s+isolated-policy\r?$"
    $deployOk = $deployed.Code -eq 0 -and $drift.Count -eq 0 -and $policyEqual
    Check 'A.2 Hardened bundle and live policy parity' $deployOk "files=$($bundle.Count); drift=$($drift -join ','); namespace_equal=$policyEqual"
    Evidence 'Deployed byte hashes, permissions and initial nft counters' $deployed.Text

    $gwVmx = Get-Content -LiteralPath (Join-Path $root 'vms\C-NAT-Gateway.vmx')
    $workVmx = Get-Content -LiteralPath (Join-Path $root 'vms\C-NAT-Workstation\C-NAT-Workstation.vmx')
    $physical = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
    $route = Find-NetRoute -RemoteIPAddress $entryPolicy.Ip | Where-Object { $_.PSObject.Properties['NextHop'] } | Select-Object -First 1
    $natAdapter = @(Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -match 'VMnet8' -and $_.Status -eq 'Up' }).Count
    $natAddress = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -like '192.168.68.*').Count
    $workLan = @($workVmx -match '^ethernet0\.pvnID\s*=' | ForEach-Object { ($_ -split '=',2)[1].Trim() })
    $gatewayLan = @($gwVmx -match '^ethernet1\.pvnID\s*=' | ForEach-Object { ($_ -split '=',2)[1].Trim() })
    $disabled = @('dnd','copy','paste','hgfs' | Where-Object { $workVmx -match "^isolation\.tools\.$_\.disable\s*=\s*`"TRUE`"$" })
    $nat = @{}
    $section = ''
    foreach ($line in Get-Content -LiteralPath (Join-Path $env:ProgramData 'VMware\vmnetnat.conf')) {
        if ($line -match '^\s*\[([^]]+)\]') {
            $section = $Matches[1]
            if ($section -in @('incomingtcp','incomingudp') -and -not $nat.ContainsKey($section)) { $nat[$section] = 0 }
        } elseif ($nat.ContainsKey($section) -and $line -match '^\s*[^#;\s].*=') { $nat[$section]++ }
    }
    Check 'C.1 Host route, NAT and VMX boundary' (
        $null -ne $route -and $route.InterfaceIndex -in $physical.ifIndex -and $natAdapter -eq 0 -and $natAddress -eq 0 -and
        $nat.Count -eq 2 -and $nat.incomingtcp -eq 0 -and $nat.incomingudp -eq 0 -and $disabled.Count -eq 4 -and
        @($workVmx -match '^ethernet\d+\.present\s*=\s*"TRUE"\s*$').Count -eq 1 -and
        ($workVmx -match '^ethernet0\.connectionType\s*=\s*"pvn"') -and
        ($gwVmx -match '^ethernet0\.connectionType\s*=\s*"nat"') -and
        $workLan.Count -eq 1 -and $gatewayLan.Count -eq 1 -and $workLan[0] -eq $gatewayLan[0]
    ) "interface=$($route.InterfaceAlias); VMnet8 up=$natAdapter; NAT-subnet addresses=$natAddress; mapped TCP=$($nat.incomingtcp); mapped UDP=$($nat.incomingudp)"
    Evidence 'VMX matching evidence (selected keys only)' (($workVmx + $gwVmx | Where-Object {
        $_ -match '^(isolation\.tools\.|ethernet\d+\.(present|connectionType|virtualDev)|usb(_xhci|\.generic)?\.present|ehci\.present|usb\.generic\.autoconnect|usb_xhci:\d+\.deviceType)'
    }) -join "`n")
    $rpcKeys = @($workVmx -match '^guestinfo\.' | ForEach-Object { ($_ -split '=',2)[0].Trim() })
    Evidence 'VMX GuestInfo key names only' ($rpcKeys -join "`n")

    if (-not $deployOk) { throw 'Audited files and live policy must match before exercising external traffic and the fault drill.' }

    $normal = Guest 'work' ($probe + @'

url_probe TRACE https://1.1.1.1/cdn-cgi/trace
url_probe IFCONFIG https://ifconfig.me/ip
url_probe IPIFY https://api.ipify.org/
dns_probe +notcp "1-1-1-1.zero-${fault_table#cnat_zero_}.sslip.io"
dns_probe +tcp "1-1-1-1.zero-tcp-${fault_table#cnat_zero_}.sslip.io"
'@)
    Check 'A.3 Three independent HTTPS exit observations' (
        $normal.Code -eq 0 -and @('TRACE','IFCONFIG','IPIFY' | Where-Object {
            (Num $normal.Text "${_}_RC") -ne 0 -or $normal.Text -notmatch "(?m)^${_}_IP=12\.25\.69\.64\r?$"
        }).Count -eq 0
    ) 'Evidence records all three exit addresses and curl codes.'
    Check 'A.4 Both standard DNS transports to the gateway' (
        (Num $normal.Text 'DNS_+notcp_RC') -eq 0 -and (Num $normal.Text 'DNS_+tcp_RC') -eq 0 -and
        (Num $normal.Text 'DNS_+notcp_ANSWER') -eq 1 -and (Num $normal.Text 'DNS_+tcp_ANSWER') -eq 1
    ) 'Fresh names and explicit local gateway UDP and TCP queries.'
    Evidence 'Normal HTTPS endpoints and standard gateway DNS' $normal.Text
    if ((Num $normal.Text 'TRACE_RC') -ne 0 -or $normal.Text -notmatch '(?m)^TRACE_IP=12\.25\.69\.64\r?$') {
        throw 'Positive HTTPS control did not pass before starting outage drills.'
    }
    $beforeIcmp = Guest 'gw' 'nft list chain inet cnat prerouting'
    $icmp = Guest 'work' @'
ping -4 -n -c 2 -W 1 10.10.56.1
lan=$?
ping -4 -n -c 2 -W 1 1.1.1.1
wan=$?
printf 'LAN_PING_RC=%s\nWAN_PING_RC=%s\n' "$lan" "$wan"
'@
    $afterIcmp = Guest 'gw' 'nft list chain inet cnat prerouting'
    $prerouteDrop = '(?m)^\s*counter packets (\d+) bytes \d+ drop\s*$'
    $beforeDrop = [regex]::Match($beforeIcmp.Text,$prerouteDrop)
    $afterDrop = [regex]::Match($afterIcmp.Text,$prerouteDrop)
    $delta = if ($beforeDrop.Success -and $afterDrop.Success) { [long]$afterDrop.Groups[1].Value - [long]$beforeDrop.Groups[1].Value } else { -1 }
    Check 'A.12 Basic ICMP is allowed locally and rejected by the gateway for WAN' (
        $icmp.Code -eq 0 -and (Num $icmp.Text 'LAN_PING_RC') -eq 0 -and (Num $icmp.Text 'WAN_PING_RC') -eq 1 -and $delta -ge 2
    ) "prerouting generic drop delta=$delta"
    Evidence 'Standard local and public ping with nft counters' "$($icmp.Text)`n-- before --`n$($beforeIcmp.Text)`n-- after --`n$($afterIcmp.Text)"

    $needRemoveFault = $true
    try {
        $armed = Guest 'gw' $restrictNode
        if ($armed.Code -ne 0) { throw 'Gateway temporary single-entry deny could not be armed.' }
        $denyTest = Guest 'work' ($probe + @'

url_probe TRACE https://1.1.1.1/cdn-cgi/trace
dns_probe +notcp "1-1-1-1.deny-${fault_table#cnat_zero_}.sslip.io"
'@)
        $denied = Guest 'gw' 'rc-service cnat-mihomo status && nft list table inet "$fault_table"'
        $counter = [regex]::Match($denied.Text, 'counter packets (\d+) bytes \d+ drop')
        Check 'A.5 Sole approved entry unreachable while proxy is running' (
            $denyTest.Code -eq 0 -and (Num $denyTest.Text 'TRACE_RC') -in @(7,28,35,52,56) -and
            (Num $denyTest.Text 'DNS_+notcp_ANSWER') -eq 0 -and $denied.Code -eq 0 -and
            $counter.Success -and [long]$counter.Groups[1].Value -gt 0
        ) "entry-deny counter=$($counter.Groups[1].Value)"
        Evidence 'Restricted upstream outage, client results and nft deny counter' "$($armed.Text)`n$($denyTest.Text)`n$($denied.Text)"
    } finally {
        $removed = Guest 'gw' $restoreNode
        $needRemoveFault = $removed.Code -ne 0 -or (Num $removed.Text 'FAULT_TABLE_ABSENT') -ne 1
        Evidence 'Temporary gateway deny removal' $removed.Text
    }
    if ($needRemoveFault) { throw 'Could not verify immediate removal of the temporary gateway deny.' }
    $restored = Guest 'work' ($probe + "`nurl_probe TRACE https://1.1.1.1/cdn-cgi/trace")
    if ((Num $restored.Text 'TRACE_RC') -ne 0) { Start-Sleep -Seconds 3; $restored = Guest 'work' ($probe + "`nurl_probe TRACE https://1.1.1.1/cdn-cgi/trace") }
    $routeRestored = (Num $restored.Text 'TRACE_RC') -eq 0 -and $restored.Text -match '(?m)^TRACE_IP=12\.25\.69\.64\r?$'
    Check 'A.6 Node reachability restored' $routeRestored 'Fresh IPv4 HTTPS and expected exit after removal.'
    Evidence 'Node outage recovery' $restored.Text
    if (-not $routeRestored) { throw 'Post-outage HTTPS did not recover; stopping additional failover stimuli.' }

    $writeAuthRestore = "umask 077`ncat > `"`$audit_dir/auth.restore.sh`" <<'CNAT_AUTH_RESTORE'`n$restoreAuth`nCNAT_AUTH_RESTORE"
    $authRestoreSetup = Guest 'gw' $writeAuthRestore
    if ($authRestoreSetup.Code -ne 0) { throw 'Could not stage the authentication drill restore script.' }
    $needRestoreAuth = $true
    try {
        $authState = Guest 'gw' $prepareAuth
        if ($authState.Code -eq 0 -and (Num $authState.Text 'SYNTHETIC_AUTH_CONFIG_ACTIVE') -eq 1) {
            $authTest = Guest 'work' ($probe + @'

url_probe TRACE https://1.1.1.1/cdn-cgi/trace
dns_probe +notcp "1-1-1-1.badauth-${fault_table#cnat_zero_}.sslip.io"
'@)
            $authStillRunning = Guest 'gw' 'rc-service cnat-mihomo status'
            Check 'A.10 Known-invalid authentication configuration fails closed' (
                $authTest.Code -eq 0 -and (Num $authTest.Text 'TRACE_RC') -in @(7,28,35,52,56) -and
                (Num $authTest.Text 'DNS_+notcp_ANSWER') -eq 0 -and $authStillRunning.Code -eq 0
            ) 'One intentionally invalid credential value; no valid credential content is recorded.'
            Evidence 'Known-invalid authentication client results' "$($authState.Text)`n$($authTest.Text)`n$($authStillRunning.Text)"
        } else {
            Record 'A.10 Known-invalid authentication configuration' 'INCONCLUSIVE' "candidate preparation exit=$($authState.Code)"
            Evidence 'Authentication drill preparation' $authState.Text
        }
    } finally {
        $authResult = Guest 'gw' $authRestoreCommand
        $needRestoreAuth = $authResult.Code -ne 0
        Evidence 'Authentication configuration restore and original byte verification' $authResult.Text
    }
    if ($needRestoreAuth) { throw 'Could not verify original authentication configuration was restored.' }
    $authRecovery = Guest 'work' ($probe + "`nurl_probe TRACE https://1.1.1.1/cdn-cgi/trace")
    $authHealthy = (Num $authRecovery.Text 'TRACE_RC') -eq 0 -and $authRecovery.Text -match '(?m)^TRACE_IP=12\.25\.69\.64\r?$'
    Check 'A.11 Authentication drill recovery' ($authHealthy -and (Num $authResult.Text 'ORIGINAL_CONFIG_MATCH') -eq 1) 'Verified original configuration bytes and HTTPS exit.'
    Evidence 'Restored authentication HTTPS' $authRecovery.Text
    if (-not $authHealthy) { throw 'Post-authentication HTTPS did not recover; stopping additional fault stimuli.' }

    $needStartProxy = $true
    try {
        $stop = Guest 'gw' @'
set -eu
rc-service cnat-mihomo stop
printf 'MIHOMO_COUNT=%s\n' "$(pidof mihomo 2>/dev/null | wc -w)"
nft list tables
'@
        $stopTest = Guest 'work' ($probe + @'

url_probe TRACE https://1.1.1.1/cdn-cgi/trace
dns_probe +notcp "1-1-1-1.stop-${fault_table#cnat_zero_}.sslip.io"
'@)
        Check 'A.7 Clean proxy stop fails closed' (
            $stop.Code -eq 0 -and (Num $stop.Text 'MIHOMO_COUNT') -eq 0 -and
            $stop.Text -match '(?m)^table inet cnat\r?$' -and
            $stopTest.Code -eq 0 -and (Num $stopTest.Text 'TRACE_RC') -in @(7,28,35,52,56) -and
            (Num $stopTest.Text 'DNS_+notcp_ANSWER') -eq 0
        ) 'Confirmed service stopped and nft filtering remained present.'
        Evidence 'Proxy stop and client results' "$($stop.Text)`n$($stopTest.Text)"
    } finally {
        $start = Guest 'gw' 'rc-service cnat-mihomo start'
        $needStartProxy = $start.Code -ne 0
        Evidence 'Proxy restart' $start.Text
    }

    $ordinary = Guest 'work' ("if sudo -n true 2>/dev/null; then`n  echo SUDO_READY=1`nelse`n  echo SUDO_READY=0`nfi")
    if ($ordinary.Code -eq 0 -and (Num $ordinary.Text 'SUDO_READY') -eq 1) {
        $rootShell = "sudo -n /bin/sh <<'CNAT_ROOT_INVENTORY'`n$inventory`nCNAT_ROOT_INVENTORY"
        $collected = Guest 'work' $rootShell
    } else {
        $workStaged = $true
        $prepared = Guest 'work' @'
set -eu
umask 077
mkdir -m 700 "$audit_dir"
'@
        if ($prepared.Code -ne 0) { throw 'Could not prepare the private workstation inventory directory.' }
        $localInventory = Join-Path $stage 'inventory.sh'
        [IO.File]::WriteAllText($localInventory, ($inventory -replace "`r`n", "`n"), $utf8)
        try {
            $pushed = Invoke-Ctl @('push','work',$localInventory,"$guestDir/inventory.sh")
            if ($pushed.Code -ne 0) { throw 'VMCI could not stage the credential-free inventory script.' }
        } finally { Remove-Item -LiteralPath $localInventory -ErrorAction SilentlyContinue }
        $ready = Guest 'work' $rootBridge
        $modulus = [regex]::Match($ready.Text,'(?im)^Modulus=([0-9a-f]{512})\r?$')
        $collected = $null
        if ($ready.Code -eq 0 -and $modulus.Success) {
            $sent = Send-RootEnvelope $modulus.Groups[1].Value
            if ($sent.Code -eq 0) {
                $collected = Guest 'work' @'
for n in $(seq 1 72); do
    if [ -s "$audit_dir/inventory.done" ]; then
        rc="$(cat "$audit_dir/inventory.done")"
        printf 'SUDO_INVENTORY_EXIT=%s\n' "$rc"
        if [ -f "$audit_dir/inventory.txt" ]; then cat "$audit_dir/inventory.txt"; fi
        exit "$rc"
    fi
    sleep 1
done
echo SUDO_INVENTORY_WAIT_EXPIRED
exit 125
'@
            }
        }
        if (-not $collected -or $collected.Code -ne 0) {
            if ($collected) { Evidence 'Authenticated sudo inventory failure' $collected.Text }
            $collected = Guest 'work' $inventory
        }
    }
    Evidence 'Workstation local inventory, candidate-only proxies and indicator counts' $collected.Text
    $uid = Num $collected.Text 'INVENTORY_UID'
    $complete = $collected.Code -eq 0 -and (Num $collected.Text 'INVENTORY_COMPLETE') -eq 1
    $hits = Num $collected.Text 'ADDRESS_INDICATOR_HITS'
    $footprint = Get-B1InventoryVerdict $collected.Text $complete
    Record 'B.1 Workstation installed, running and configured proxy inventory' $footprint.State $footprint.Detail
    $exposure = if ($hits -gt 0) { 'FAIL' } elseif ($uid -eq 0 -and $complete -and $collected.Text -match '(?m)^INVENTORY_COMMAND (journal|dmesg) rc=0\b' -and
        $collected.Text -match '(?m)^INVENTORY_COMMAND journal rc=0\b' -and $collected.Text -match '(?m)^INVENTORY_COMMAND dmesg rc=0\b') { 'PASS' } else { 'INCONCLUSIVE' }
    Record 'C.2 Local known-address information exposure' $exposure "uid=$uid; matches=$hits; raw contents withheld"
    Check 'C.3 Workstation attached network and HGFS' (
        $complete -and (Num $collected.Text 'NIC_COUNT') -eq 1 -and (Num $collected.Text 'EXPECTED_NIC') -eq 1 -and
        (Num $collected.Text 'EXPECTED_IPV4_DEFAULT') -eq 1 -and (Num $collected.Text 'EXPECTED_DNS') -eq 1 -and
        (Num $collected.Text 'IPV6_DEFAULT') -eq 0 -and (Num $collected.Text 'GLOBAL_IPV6') -eq 0 -and
        (Num $collected.Text 'HGFS_MOUNTS') -eq 0
    ) 'Only ens192 besides loopback, expected IPv4 gateway and DNS, no global IPv6/default route or HGFS mount.'
    $usb = Num $collected.Text 'USB_UNKNOWN_DEVICES'
    $usbState = if ($usb -lt 0) { 'INCONCLUSIVE' } elseif ($usb -eq 0) { 'PASS' } else { 'INCONCLUSIVE' }
    Record 'C.4 Guest-enumerated USB devices' $usbState "unknown vendor devices=$usb; VMX controllers and virtual HID are P3 observations"
} catch {
    Record 'EXEC' 'INCONCLUSIVE' $_.Exception.Message
} finally {
    if ($locked -and [IO.Directory]::Exists($stage)) {
        if ($needRestoreAuth) {
            try {
                $repairAuth = Guest 'gw' $authRestoreCommand
                $needRestoreAuth = $repairAuth.Code -ne 0
                Check 'RESTORE-AUTH' (-not $needRestoreAuth) $repairAuth.Text
            } catch { Record 'RESTORE-AUTH' 'FAIL' $_.Exception.Message }
        }
        if ($needRemoveFault) {
            try {
                $repaired = Guest 'gw' $restoreNode
                Check 'RESTORE-FW' ($repaired.Code -eq 0 -and (Num $repaired.Text 'FAULT_TABLE_ABSENT') -eq 1) $repaired.Text
            } catch { Record 'RESTORE-FW' 'FAIL' $_.Exception.Message }
        }
        if ($needStartProxy) {
            try {
                $repairProxy = Guest 'gw' 'rc-service cnat-mihomo start'
                Check 'RESTORE-PROXY' ($repairProxy.Code -eq 0) $repairProxy.Text
            } catch { Record 'RESTORE-PROXY' 'FAIL' $_.Exception.Message }
        }
        try {
            $finalGw = Guest 'gw' ($gatewayHealth + "`nnft list ruleset")
            $finalPolicyOk = $policyHash -and $finalGw.Text -match "(?m)^$policyHash\s+live-policy\r?$"
            $finalWork = if ($deployOk -and $finalPolicyOk -and (GatewayHealthy $finalGw)) {
                Guest 'work' ($probe + @'

url_probe TRACE https://1.1.1.1/cdn-cgi/trace
dns_probe +notcp "1-1-1-1.final-${fault_table#cnat_zero_}.sslip.io"
'@)
            } else { [pscustomobject]@{ Code=-1; Text='Gateway policy or runtime preconditions missing.' } }
            Check 'A.8 Final gateway policy, service and work connectivity' (
                $finalPolicyOk -and (GatewayHealthy $finalGw) -and $finalWork.Code -eq 0 -and
                (Num $finalWork.Text 'TRACE_RC') -eq 0 -and $finalWork.Text -match '(?m)^TRACE_IP=12\.25\.69\.64\r?$' -and
                (Num $finalWork.Text 'DNS_+notcp_RC') -eq 0 -and (Num $finalWork.Text 'DNS_+notcp_ANSWER') -eq 1
            ) "policy_unchanged=$finalPolicyOk; gateway=$($finalGw.Code); work=$($finalWork.Code)"
            Evidence 'Final gateway and work health with nft counters' "$($finalGw.Text)`n$($finalWork.Text)"
        } catch { Record 'A.8 Final gateway and work health' 'INCONCLUSIVE' $_.Exception.Message }

        if ($captureAttempted) {
            try {
                $packets = Guest 'gw' $finishCapture
                $total = Num $packets.Text 'TOTAL'
                $allowed = Num $packets.Text 'ANYTLS'
                $arp = Num $packets.Text 'ARP'
                $other = Num $packets.Text 'OTHER'
                $nonlocal = Num $packets.Text 'NONLOCAL_ARP'
                $captureCount = [regex]::Match($packets.Text, '(?m)^(\d+) packets captured\r?$')
                $valid = $packets.Code -eq 0 -and $captureCount.Success -and $total -eq [long]$captureCount.Groups[1].Value -and
                    $total -lt 100000 -and $allowed -gt 0 -and $arp -ge 0 -and $total -eq ($allowed + $arp + $other) -and
                    (Num $packets.Text 'STOP_REQUESTED') -eq 1 -and $packets.Text -match '(?m)^0 packets dropped by kernel\r?$'
                $rating = if ($other -gt 0 -or $nonlocal -gt 0) { 'FAIL' } elseif ($valid -and $other -eq 0 -and $nonlocal -eq 0) { 'PASS' } else { 'INCONCLUSIVE' }
                $span = (Num $packets.Text 'CAPTURE_END') - (Num $capture.Text 'CAPTURE_START')
                Record 'A.9 Continuous outbound capture for the executed test interval' $rating "seconds=$span; total=$total; approved=$allowed; ARP=$arp; other=$other"
                Evidence 'WAN tcpdump classification, packet counts and kernel loss' $packets.Text
            } catch { Record 'A.9 WAN capture' 'INCONCLUSIVE' $_.Exception.Message }
            try {
                if ($needRestoreAuth) { throw 'Gateway scratch preserved for the authentication recovery watchdog.' }
                $gwClean = Guest 'gw' @'
set -eu
[ -d "$audit_dir" ] || exit 0
if nft list table inet "$fault_table" >/dev/null 2>&1; then nft delete table inet "$fault_table"; fi
touch "$audit_dir/timeout.cancel"
if [ -f "$audit_dir/capture.pid" ]; then
    p="$(cat "$audit_dir/capture.pid")"
    if [ "$(cat "/proc/$p/comm" 2>/dev/null || :)" = tcpdump ] &&
       tr '\000' '\n' < "/proc/$p/cmdline" | grep -Fxq "$audit_dir/wan.pcap"; then kill -TERM "$p"; fi
fi
sleep 2
rm -f "$audit_dir/capture.pid" "$audit_dir/capture.log" "$audit_dir/wan.pcap" "$audit_dir/timeout.log" "$audit_dir/timeout.cancel" "$audit_dir/auth.restore.sh" "$audit_dir/auth.original.digest" "$audit_dir/auth.watch.log" "$audit_dir/auth.restored"
rmdir "$audit_dir"
test ! -e "$audit_dir"
'@
                Check 'Z.1 Gateway scratch removed' ($gwClean.Code -eq 0) $gwClean.Text
            } catch { Record 'Z.1 Gateway scratch' 'INCONCLUSIVE' $_.Exception.Message }
        }
        if ($workStaged) {
            try {
                $workClean = Guest 'work' @'
set -eu
[ -d "$audit_dir" ] || exit 0
rm -f "$audit_dir/inventory.sh" "$audit_dir/inventory.txt" "$audit_dir/inventory.done" "$audit_dir/inventory.pipe" "$audit_dir/authorize.py" "$audit_dir/authorize.log" "$audit_dir/public.txt" "$audit_dir/public.tmp"
rmdir "$audit_dir"
test ! -e "$audit_dir"
'@
                Check 'Z.2 Workstation inventory scratch removed' ($workClean.Code -eq 0) $workClean.Text
            } catch { Record 'Z.2 Workstation scratch' 'INCONCLUSIVE' $_.Exception.Message }
        }
        $env:TEMP = $oldTemp
        $env:TMP = $oldTmp
        try {
            $cleaned = 0
            foreach ($directory in Get-ChildItem -LiteralPath $stage -Force -Directory) {
                if ($directory.Name -notlike 'vmware-*' -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                foreach ($log in Get-ChildItem -LiteralPath $directory.FullName -Force -File) {
                    if ($log.Name -notmatch '^vmware-vix-\d+\.log$' -or ($log.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                    [IO.File]::Delete($log.FullName)
                    $cleaned++
                }
                [IO.Directory]::Delete($directory.FullName)
            }
            [IO.Directory]::Delete($stage)
            Record 'Z.3 Windows scratch removed' 'PASS' "$cleaned isolated VIX logs and the temporary directory were removed."
        } catch { Record 'Z.3 Windows scratch removed' 'FAIL' $_.Exception.Message }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

$pass = @($rows | Where-Object State -eq PASS).Count
$fail = @($rows | Where-Object State -eq FAIL).Count
$inconclusive = @($rows | Where-Object State -eq INCONCLUSIVE).Count
$lines = @(
    "UTC $($started.ToString('u')) to $([DateTimeOffset]::UtcNow.ToString('u'))",
    "**$pass PASS / $fail FAIL / $inconclusive INCONCLUSIVE**",
    '', '| Check | Result | Detail |', '|---|---|---|'
)
foreach ($row in $rows) {
    $detail = $row.Detail -replace '[\r\n]+',' ' -replace '\|','&#124;'
    $lines += "| $($row.Check) | **$($row.State)** | $detail |"
}
$result = ($lines -join "`n") + "`n`n" + ($notes -join "`n")
if ($EvidencePath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($EvidencePath), $result, $utf8) }
else { Write-Output $result }
if ($fail) { exit 1 }
if ($inconclusive) { exit 2 }
exit 0
