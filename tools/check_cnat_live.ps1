[CmdletBinding(DefaultParameterSetName='Live')]
param(
    [Parameter(Mandatory,ParameterSetName='Live')][string]$ExpectedExitIp,
    [Parameter(ParameterSetName='Live')][ValidateRange(0,100)][int]$MaxFraudScore = 25,
    [Parameter(Mandatory,ParameterSetName='GitOnly')][switch]$GitOnly,
    [switch]$VerifyGitBaseline,
    [switch]$VerifyRemoteOrigin
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
if ($PSCmdlet.ParameterSetName -eq 'GitOnly' -or $VerifyGitBaseline -or $VerifyRemoteOrigin) {
    . (Join-Path $PSScriptRoot 'cnat_git_baseline.ps1')
    Test-CnatGitBaseline -RepoRoot $CnatRoot -VerifyRemoteOrigin:$VerifyRemoteOrigin
    if ($PSCmdlet.ParameterSetName -eq 'GitOnly') { return }
}
. (Join-Path $PSScriptRoot 'cnat_boundary_checks.ps1')
$bundle = Join-Path $CnatRoot 'gateway_bundle'
$natFile = Join-Path $env:ProgramData 'VMware\vmnetnat.conf'
$nl = [string][char]10

function Read-CnatReleasedCounter([string]$PolicyHash) {
    $command = @'
set -eu
set -o pipefail
[ "$(nft list tables)" = 'table inet cnat' ]
[ ! -e /etc/cnat/launcher.d/pending.nft ]
[ ! -L /etc/cnat/launcher.d/pending.nft ]
printf 'POLICY='; nft -s list table inet cnat | sha256sum | awk '{print $1}'
'@
    $state = Read-CnatFields (Read-Guest gw ($command + $nl + $icmpCounter))
    if ($PolicyHash -cnotmatch '^[a-f0-9]{64}$' -or $state['POLICY'] -cne $PolicyHash) {
        throw 'Released gateway policy changed during the check.'
    }
    ConvertFrom-CnatIcmpCounter $state['ICMP_DROP']
}

function Invoke-CnatLiveCheck {
    $running = @(Get-CnatRunning)
    if ($CnatVmx.gw -notin $running -or $CnatVmx.work -notin $running) {
        throw 'The gateway and workstation must already be running.'
    }
    $hgfsDisabled = Test-VmxBoundary
    Test-HostBoundary
    $policy = Test-GatewayBoundary -Released
    $work = Test-WorkBoundary ($hgfsDisabled -ceq 'FALSE')

    $targets = Read-CnatFields (Read-Guest gw ($parallelProbes + $nl + $resolveTargets))
    foreach ($name in 'IFCONFIG','IPIFY','IPPURE') {
        if (-not (Test-PublicIp $targets[$name])) { throw "Invalid IPv4 for diagnostic endpoint $name." }
    }
    $id = [Guid]::NewGuid().ToString('N')
    $prefix = @("p2=$($targets['IFCONFIG'])", "p3=$($targets['IPIFY'])", "p4=$($targets['IPPURE'])",
        "test_name=1-1-1-1.live-$id.sslip.io", "test_tcp=1-1-1-1.live-tcp-$id.sslip.io") -join $nl
    $before = Read-CnatReleasedCounter $policy
    $probe = Read-CnatFields (Read-Guest work ($prefix + $nl + $parallelProbes + $nl + $probeCommands))
    Test-NatSample
    $after = Read-CnatReleasedCounter $policy

    foreach ($name in 'TRACE','IFCONFIG','IPIFY') {
        if ($probe[$name] -cne $ExpectedExitIp) { throw "Exit IPv4 mismatch for $name." }
    }
    if ($probe['COUNTRY'] -cne 'US') { throw 'Cloudflare trace country differs from the reviewed US profile.' }
    if ($probe['DNS_GATEWAY'] -cne 'udp+tcp' -or $probe['WAN_ICMP'] -cne 'not_answered' -or $after -le $before) {
        throw 'Gateway DNS or WAN ICMP drop evidence is incomplete.'
    }
    $reputation = $probe['IPPURE'] | ConvertFrom-Json
    $score = $reputation.fraudScore
    if ($reputation.ip -cne $ExpectedExitIp -or $reputation.countryCode -cne 'US' -or
        ($score -isnot [int] -and $score -isnot [long]) -or $score -lt 0 -or $score -gt $MaxFraudScore) {
        throw 'IPPure exit, country, or fraud score did not verify.'
    }
    if ($work.locale -isnot [bool] -or -not $work.locale -or $work.timezone -cne 'America/New_York' -or
        $reputation.timezone -cne $work.timezone) { throw 'Workstation locale or exit timezone differs from the reviewed profile.' }

    [pscustomobject]@{
        Status='PASS'; ExitIp=$ExpectedExitIp; Country='US'; GatewayDns='UDP+TCP'
        IcmpDropDelta=$after-$before; PublishedShares=$work.shares; HgfsMounts=$work.mounts
    }
}

# Coordinate with the launcher, share changes, rotation, and the zero-escape suite.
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
    $entry = Get-CnatReviewedEntryPolicy $bundle
    $ExpectedEntryIp = $entry.Ip
    $ExpectedEntryPort = $entry.Port
    if (-not (Test-PublicIp $ExpectedExitIp)) { throw 'ExpectedExitIp must be a canonical public IPv4.' }
    foreach ($name in 'CNAT_GW_PASS','CNAT_WORK_PASS') {
        if (-not [Environment]::GetEnvironmentVariable($name,'Process')) {
            throw "Required process credential unavailable: $name."
        }
    }
    Invoke-CnatLiveCheck
} finally {
    foreach ($mutex in $held) { $mutex.ReleaseMutex() }
    foreach ($mutex in $mutexes) { $mutex.Dispose() }
}
