[CmdletBinding(DefaultParameterSetName='Inventory')]
param(
    [Parameter(ParameterSetName='Inventory')][switch]$StagePage,
    [Parameter(Mandatory,ParameterSetName='Observation')][string]$ObservationPath
)
$ErrorActionPreference = 'Stop'

function Get-CnatBrowserVerdict($Observation) {
    if ($Observation.schema -isnot [int] -or $Observation.schema -ne 1) { throw 'Unrecognized browser observation schema.' }
    $fail = [Collections.Generic.List[string]]::new()
    $warn = [Collections.Generic.List[string]]::new()

    if ($Observation.timeZone -cne 'America/New_York') { $fail.Add('Timezone') }
    if ($Observation.language -cne 'en-US' -or $Observation.languages -isnot [array] -or
        $Observation.languages.Count -eq 0 -or $Observation.languages[0] -cne 'en-US') { $fail.Add('Language') }
    $chrome = [regex]::Match([string]$Observation.userAgent, '\bChrome/([0-9]+)\.')
    if (-not $chrome.Success -or $Observation.platform -cne 'Linux x86_64' -or
        $Observation.userAgent -cnotmatch '\bLinux\b' -or $Observation.userAgent -match '\b(Android|Mobile)\b') {
        $fail.Add('LinuxDesktopUserAgent')
    }

    $hints = $Observation.clientHints
    if ($null -eq $hints) { $warn.Add('ClientHintsUnavailable') }
    else {
        $chromeBrands = @($hints.brands | Where-Object { $_.brand -cin 'Google Chrome','Chromium' })
        if ($hints.platform -cne 'Linux' -or $hints.mobile -isnot [bool] -or $hints.mobile -or
            -not $chrome.Success -or -not $chromeBrands.Count -or
            @($chromeBrands | Where-Object { $_.version -cne $chrome.Groups[1].Value }).Count) {
            $fail.Add('ClientHintsMismatch')
        }
    }

    if ($Observation.webgl.readback -isnot [bool] -or -not $Observation.webgl.readback) { $fail.Add('WebGlReadback') }
    if ($Observation.canvas2d -isnot [bool] -or -not $Observation.canvas2d) { $fail.Add('CanvasReadback') }
    $renderer = [string]$Observation.webgl.renderer
    $gpu = if ($renderer -match 'SwiftShader|llvmpipe|softpipe|lavapipe|software rasteriz|Microsoft Basic Render') {
        $fail.Add('SoftwareRenderer')
        'Software'
    } elseif ($renderer -match '\bSVGA3D\b|\bVMware\b') { 'VMware' }
    else {
        $warn.Add('VmwareRendererUnconfirmed')
        'OtherOrUnavailable'
    }

    if ($null -ne $Observation.ice) {
        if ($Observation.ice.status -cne 'complete') { $warn.Add('LocalIceIncomplete') }
        foreach ($type in 'host','srflx','prflx','relay','other') {
            $count = $Observation.ice.$type
            if ($count -isnot [int] -or $count -lt 0) { throw 'Malformed local ICE observation.' }
        }
        if ($Observation.ice.srflx -gt 0 -or $Observation.ice.prflx -gt 0 -or
            $Observation.ice.relay -gt 0 -or $Observation.ice.other -gt 0) { $warn.Add('UnexpectedLocalIceType') }
    }

    $status = if ($fail.Count) { 'FAIL' } elseif ($warn.Count) { 'WARN' } else { 'PASS' }
    [pscustomobject]@{ Status=$status; Renderer=$gpu; Failures=$fail.ToArray(); Warnings=$warn.ToArray() }
}

if ($PSCmdlet.ParameterSetName -eq 'Observation') {
    $file = Get-Item -LiteralPath $ObservationPath
    if ($file -isnot [IO.FileInfo] -or $file.Length -gt 65536) { throw 'Use a browser observation JSON file of at most 64 KiB.' }
    try { $observation = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json }
    catch { throw 'Browser observation is not valid JSON.' }
    $result = Get-CnatBrowserVerdict $observation
    $result
    if ($result.Status -eq 'FAIL') { exit 1 }
    return
}

. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
if (-not $env:CNAT_WORK_PASS) { throw 'Required process credential unavailable: CNAT_WORK_PASS.' }
$browserInventory = @'
set -eu
python3 - <<'PY'
import json
import pathlib
import re
import shutil
import stat
import subprocess

def command(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=5, check=False)
    return result.stdout.strip() if result.returncode == 0 else ''

alias = shutil.which('google-chrome')
chrome = pathlib.Path('/usr/bin/google-chrome-stable')
owned = command('dpkg-query', '-S', str(chrome)) == 'google-chrome-stable: /usr/bin/google-chrome-stable'
installed = command('dpkg-query', '-W', '-f=${Status}', 'google-chrome-stable') == 'install ok installed'
expected = pathlib.Path('/opt/google/chrome/google-chrome')
deb = bool(alias and installed and owned and chrome.resolve() == expected and pathlib.Path(alias).resolve() == expected)
summary = {
    'StableDeb': deb,
    'SnapChromium': pathlib.Path('/snap/bin/chromium').is_symlink() or pathlib.Path('/snap/bin/chromium').exists(),
    'Policies': 0, 'Profiles': 0, 'Unreadable': 0, 'ProxySettings': 0, 'DohSettings': 0,
}
modes = set()

def files_in(directory):
    try:
        if directory.is_symlink():
            summary['Unreadable'] += 1
            return []
        return sorted(directory.iterdir())
    except FileNotFoundError:
        return []
    except OSError:
        summary['Unreadable'] += 1
        return []

def inspect(path, policy):
    try:
        if path.is_symlink() or not stat.S_ISREG(path.stat().st_mode) or path.stat().st_size > 4 * 1024 * 1024:
            raise ValueError()
        with path.open('rb') as stream:
            content = stream.read(4 * 1024 * 1024 + 1)
        if len(content) > 4 * 1024 * 1024:
            raise ValueError()
        data = json.loads(content)
        if not isinstance(data, dict):
            raise ValueError()
    except (OSError, ValueError, RecursionError):
        summary['Unreadable'] += 1
        return
    if policy:
        summary['Policies'] += 1
        proxy = any(key in data for key in ('ProxyMode','ProxyServer','ProxyPacUrl','ProxyBypassList','ProxySettings'))
        doh = any(key in data for key in ('DnsOverHttpsMode','DnsOverHttpsTemplates'))
        mode = data.get('DnsOverHttpsMode')
    else:
        summary['Profiles'] += 1
        proxy = 'proxy' in data
        doh = 'dns_over_https' in data
        prefs = data.get('dns_over_https')
        mode = prefs.get('mode') if isinstance(prefs, dict) else None
    summary['ProxySettings'] += int(proxy)
    summary['DohSettings'] += int(doh)
    if mode is not None:
        modes.add(mode if mode in ('off','automatic','secure') else 'unknown')

policies = pathlib.Path('/etc/opt/chrome/policies')
policy_files = [p for tier in ('managed','recommended') for p in files_in(policies / tier) if p.suffix == '.json']
profiles = pathlib.Path.home() / '.config/google-chrome'
profile_dirs = [p for p in files_in(profiles) if p.name == 'Default' or re.fullmatch(r'Profile [0-9]+', p.name)]
summary['Unreadable'] += max(0, len(policy_files) - 32) + max(0, len(profile_dirs) - 32)
for path in policy_files[:32]:
    inspect(path, True)
for directory in profile_dirs[:32]:
    if directory.is_symlink():
        summary['Unreadable'] += 1
    else:
        inspect(directory / 'Preferences', False)
summary['DohModes'] = sorted(modes)
print(json.dumps(summary))
PY
'@
$read = Invoke-CnatGuest work $browserInventory
if ($read.Code -ne 0) { throw "Workstation Chrome inventory failed (exit=$($read.Code))." }
try { $inventory = $read.Text | ConvertFrom-Json }
catch { throw 'Workstation Chrome inventory returned invalid JSON.' }
$summary = [ordered]@{}
foreach ($key in 'StableDeb','SnapChromium') {
    if ($inventory.$key -isnot [bool]) { throw "Invalid Chrome inventory field $key." }
    $summary[$key] = $inventory.$key
}
foreach ($key in 'Policies','Profiles','Unreadable','ProxySettings','DohSettings') {
    if ($inventory.$key -isnot [int] -or $inventory.$key -lt 0) { throw "Invalid Chrome inventory field $key." }
    $summary[$key] = $inventory.$key
}
if ($inventory.DohModes -isnot [array] -or @($inventory.DohModes | Where-Object { $_ -cnotin 'off','automatic','secure','unknown' }).Count) {
    throw 'Invalid Chrome DoH modes.'
}
$summary['DohModes'] = $inventory.DohModes
[pscustomobject]$summary
if (-not $StagePage) { return }

$page = Join-Path $PSScriptRoot 'cnat_browser_audit.html'
if (-not (Test-Path -LiteralPath $page -PathType Leaf)) { throw 'Browser audit page is missing.' }
$stage = Invoke-CnatGuest work 'umask 077; mktemp -d /tmp/cnat-browser-XXXXXXXX'
if ($stage.Code -ne 0 -or $stage.Text -cnotmatch '^/tmp/cnat-browser-[a-zA-Z0-9]{8}$') { throw 'Could not stage the browser page.' }
$directory = $stage.Text
$remotePage = "$directory/index.html"
try {
    $copied = Invoke-CnatControl @('push','work',$page,$remotePage)
    if ($copied.Code -ne 0) { throw "Browser page transfer failed (exit=$($copied.Code))." }
} catch {
    $null = Invoke-CnatGuest work "rm -f -- '$remotePage'; rmdir -- '$directory'"
    throw
}
Write-Output "In the workstation terminal, run python3 -m http.server --bind 127.0.0.1 --directory $directory 8765"
Write-Output 'Open http://127.0.0.1:8765/ manually in the Chrome profile you want to observe.'
Write-Output "After downloading the JSON, stop the server with Ctrl+C and run rm -- '$remotePage' && rmdir -- '$directory'"
