# Windows Named Pipe transport. Dot-source after the launch, boundary, and CLI helpers.
$CnatTuiTools = $PSScriptRoot

function Get-CnatTuiStatePaths([string]$BaseDir = '') {
    if (-not $BaseDir) { $BaseDir = Join-Path $env:LOCALAPPDATA 'CNAT' }
    $bin = Join-Path $BaseDir 'bin'
    $ssh = Join-Path $BaseDir 'ssh'
    $relay = Join-Path $bin 'cnat-pipe-relay.exe'
    [pscustomobject]@{
        BinDir=$bin; RelayExe=$relay; RelayHashFile="$relay.sha256"; SshDir=$ssh
        PrivateKey=(Join-Path $ssh 'id_ed25519'); PublicKey=(Join-Path $ssh 'id_ed25519.pub')
        KnownHosts=(Join-Path $ssh 'known_hosts'); PipeName='cnat-work-ssh'; PipePath='\\.\pipe\cnat-work-ssh'
    }
}

function Find-CnatCscExecutable {
    foreach ($framework in 'Framework64','Framework') {
        $path = Join-Path $env:SystemRoot "Microsoft.NET\$framework\v4.0.30319\csc.exe"
        if ([IO.File]::Exists($path)) { return $path }
    }
    throw '.NET Framework csc.exe is required to build the Named Pipe relay.'
}

function Move-CnatTuiFile([string]$Source, [string]$Destination) {
    if ([IO.File]::Exists($Destination)) {
        [IO.File]::Replace($Source, $Destination, [NullString]::Value)
    } else {
        [IO.File]::Move($Source, $Destination)
    }
}

function Build-CnatPipeRelay([string]$SourcePath = '', [string]$OutExe = '', [switch]$Force) {
    if (-not $SourcePath) { $SourcePath = Join-Path $CnatTuiTools 'cnat_pipe_relay.cs' }
    if (-not $OutExe) { $OutExe = (Get-CnatTuiStatePaths).RelayExe }
    $SourcePath = [IO.Path]::GetFullPath($SourcePath)
    $OutExe = [IO.Path]::GetFullPath($OutExe)
    $hashFile = "$OutExe.sha256"
    $hash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256 -ErrorAction Stop).Hash
    if (-not $Force -and [IO.File]::Exists($OutExe) -and [IO.File]::Exists($hashFile) -and
        [IO.File]::ReadAllText($hashFile).Trim() -ceq $hash) { return $OutExe }

    $outDir = Split-Path $OutExe -Parent
    [void][IO.Directory]::CreateDirectory($outDir)
    $tmpExe = Join-Path $outDir ('cnat-relay-' + [Guid]::NewGuid().ToString('N') + '.exe')
    $tmpHash = "$tmpExe.sha256"
    try {
        $csc = Find-CnatCscExecutable
        $result = Invoke-CnatNative $csc @('/nologo','/optimize+','/target:exe',"/out:$tmpExe",$SourcePath)
        if ($result.Code -ne 0) { throw "Named Pipe relay compilation failed. $($result.Text)" }
        if ((Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash -cne $hash) {
            throw 'Relay source changed during compilation. Retry the build.'
        }
        [IO.File]::WriteAllText($tmpHash, $hash + [Environment]::NewLine, [Text.Encoding]::ASCII)
        Move-CnatTuiFile $tmpExe $OutExe
        Move-CnatTuiFile $tmpHash $hashFile
        $OutExe
    } finally {
        [IO.File]::Delete($tmpExe)
        [IO.File]::Delete($tmpHash)
    }
}

function Set-CnatTuiUserOnlyAcl([string]$Path, [switch]$Directory) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $inherit = [Security.AccessControl.InheritanceFlags]::None
    if ($Directory) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    } else {
        $acl = [Security.AccessControl.FileSecurity]::new()
    }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $sid, 'FullControl', $inherit, 'None', 'Allow'))
    if ($Directory) {
        if ([IO.Directory]::Exists($Path)) { [IO.Directory]::SetAccessControl($Path, $acl) }
        else { [void][IO.Directory]::CreateDirectory($Path, $acl) }
    } else {
        [IO.File]::SetAccessControl($Path, $acl)
    }
}

function Initialize-CnatTuiKeypair([string]$SshDir = '', [switch]$Force) {
    if (-not $SshDir) { $SshDir = (Get-CnatTuiStatePaths).SshDir }
    $SshDir = [IO.Path]::GetFullPath($SshDir)
    Set-CnatTuiUserOnlyAcl $SshDir -Directory
    $private = Join-Path $SshDir 'id_ed25519'
    $public = "$private.pub"
    $keygen = (Get-Command ssh-keygen.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    if ($Force -or -not [IO.File]::Exists($private)) {
        $temporary = Join-Path $SshDir ('.key-' + [Guid]::NewGuid().ToString('N'))
        try {
            $result = Invoke-CnatNative $keygen @('-t','ed25519','-N','','-C','cnat-local-pipe','-f',$temporary)
            if ($result.Code -ne 0) { throw 'Could not generate the CNAT Ed25519 keypair.' }
            Set-CnatTuiUserOnlyAcl $temporary
            Move-CnatTuiFile $temporary $private
            Move-CnatTuiFile "$temporary.pub" $public
        } finally {
            [IO.File]::Delete($temporary)
            [IO.File]::Delete("$temporary.pub")
        }
    }
    Set-CnatTuiUserOnlyAcl $private
    $result = Invoke-CnatNative $keygen @('-y','-P','','-f',$private)
    if ($result.Code -ne 0 -or $result.StdOut.Trim() -cnotmatch '\Assh-ed25519 [A-Za-z0-9+/=]+(?: [^\r\n]*)?\z') {
        throw 'Could not read the CNAT Ed25519 public key.'
    }
    $publicText = ($result.StdOut.Trim() -split ' ', 3)[0..1] -join ' '
    $publicText += ' cnat-local-pipe'
    if (-not [IO.File]::Exists($public) -or [IO.File]::ReadAllText($public).Trim() -cne $publicText) {
        [IO.File]::WriteAllText($public, $publicText + [Environment]::NewLine, [Text.Encoding]::ASCII)
    }
    [pscustomobject]@{ PrivateKey=$private; PublicKey=$public; PublicKeyText=$publicText }
}

function Test-CnatWorkVmxLocked([string]$VmxPath) {
    $lockDir = "$VmxPath.lck"
    if (-not [IO.Directory]::Exists($lockDir)) { return $false }
    try {
        $dirInfo = [IO.DirectoryInfo]::new($lockDir)
        if ($dirInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $true }
        $children = @($dirInfo.GetFileSystemInfos())
        if (-not $children.Count) { return $true }
        if (@(Get-Process -Name 'vmware-vmx' -ErrorAction SilentlyContinue).Count -gt 0) { return $true }
        $base = [IO.Path]::GetFileNameWithoutExtension($VmxPath)
        $parent = Split-Path -Path $VmxPath -Parent
        if ($parent -and $base -and @(Get-ChildItem -LiteralPath $parent -Force -Filter "$base*.vmdk.lck" -ErrorAction SilentlyContinue).Count -gt 0) {
            return $true
        }
        foreach ($child in $children) {
            if ($child -is [IO.DirectoryInfo] -or ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $true }
            if ($child.Name -cnotmatch '^M\d+\.lck$') { return $true }
            $content = [IO.File]::ReadAllText($child.FullName)
            $m = [regex]::Match($content, '(?:^|\s)(?<pid>\d+)-(?<start>\d+)\((?<exe>[^()]+)\)(?:\s|$)')
            if (-not $m.Success -or $m.Groups['exe'].Value.Trim() -ine 'vmware.exe') { return $true }
            $holderPid = 0; $holderStart = 0L
            if (-not [int]::TryParse($m.Groups['pid'].Value, [ref]$holderPid) -or
                -not [long]::TryParse($m.Groups['start'].Value, [ref]$holderStart)) { return $true }
            $proc = Get-Process -Id $holderPid -ErrorAction SilentlyContinue
            if ($null -eq $proc -or $proc.ProcessName -ine 'vmware') { return $true }
            if ($holderStart -gt 0) {
                if ($proc.StartTime.ToFileTimeUtc() -ne $holderStart) { return $true }
            }
        }
        return $false
    } catch {
        return $true
    }
}

function Set-CnatWorkSerialPipe([string]$VmxPath = '', [switch]$Disable, [scriptblock]$RunningQuery = $null) {
    if (-not $VmxPath) { $VmxPath = $CnatVmx.work }
    $VmxPath = [IO.Path]::GetFullPath($VmxPath)
    if (-not $RunningQuery) { $RunningQuery = { Get-CnatRunning } }
    if ($VmxPath -in @(& $RunningQuery) -or (Test-CnatWorkVmxLocked $VmxPath)) {
        throw 'Power off the workstation before changing its VMX serial port.'
    }
    $baseline = Get-CnatVmxMap $VmxPath
    if ($baseline['checkpoint.vmState']) { throw 'Power off the workstation fully before changing its VMX serial port.' }
    $reader = [IO.StreamReader]::new($VmxPath, [Text.UTF8Encoding]::new($false, $true), $true)
    try {
        $original = $reader.ReadToEnd()
        $encoding = $reader.CurrentEncoding
    } finally { $reader.Dispose() }
    $newline = if ($original.Contains("`r`n")) { "`r`n" } else { "`n" }
    $updated = $original -replace '(?im)^[ \t]*serial0\.[^=\s]+[ \t]*=[^\r\n]*(?:\r?\n|\z)', ''
    if (-not $Disable) {
        if ($updated -and -not $updated.EndsWith("`n")) { $updated += $newline }
        $updated += (@(
            'serial0.present = "TRUE"'
            'serial0.fileType = "pipe"'
            'serial0.fileName = "\\.\pipe\cnat-work-ssh"'
            'serial0.pipe.endPoint = "server"'
            'serial0.tryNoRxLoss = "TRUE"'
            'serial0.yieldOnMsrRead = "TRUE"'
        ) -join $newline) + $newline
    }
    $tmp = Join-Path (Split-Path $VmxPath -Parent) ('cnat-serial-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($tmp, $updated, $encoding)
        Assert-CnatWorkSerialPolicy (Get-CnatVmxMap $tmp)
        if ($updated -ceq $original) { return $VmxPath }
        if ($VmxPath -in @(& $RunningQuery) -or (Test-CnatWorkVmxLocked $VmxPath)) {
            throw 'Power off the workstation before changing its VMX serial port.'
        }
        if ([IO.File]::ReadAllText($VmxPath, $encoding) -cne $original) {
            throw 'Workstation VMX changed during the serial update. Retry with the VM powered off.'
        }
        $backup = "$VmxPath.cnat-bak"
        if ([IO.File]::Exists($backup)) { Move-CnatTuiFile $tmp $VmxPath }
        else { [IO.File]::Replace($tmp, $VmxPath, $backup) }
        $VmxPath
    } finally { [IO.File]::Delete($tmp) }
}

function Get-CnatGuestSerialSshdPython {
    $scriptText = @'
#!/usr/bin/env python3
import os
import selectors
import signal
import subprocess
import termios
import time

END, ESC, ESC_END, ESC_ESC = 0xC0, 0xDB, 0xDC, 0xDD
OPEN, READY, DATA, CLOSE, PING, PONG = range(1, 7)
MAX_DATA = 16384
HIGH_WATER = 256 * 1024
CLOSE_TIMEOUT = 3.0


class Decoder:
    def __init__(self):
        self.frame = bytearray()
        self.started = self.escaped = self.bad = False

    def feed(self, chunk):
        for byte in chunk:
            if byte == END:
                frame = bytes(self.frame) if self.started and not self.bad and not self.escaped else b""
                self.frame.clear()
                self.started = True
                self.escaped = self.bad = False
                if frame:
                    yield frame[0], frame[1:]
                continue
            if not self.started or self.bad:
                continue
            if self.escaped:
                self.escaped = False
                if byte == ESC_END:
                    byte = END
                elif byte == ESC_ESC:
                    byte = ESC
                else:
                    self.bad = True
                    continue
            elif byte == ESC:
                self.escaped = True
                continue
            if len(self.frame) == MAX_DATA + 1:
                self.bad = True
            else:
                self.frame.append(byte)


def encode(kind, payload=b""):
    data = bytes((kind,)) + payload
    return b"\xc0" + data.replace(b"\xdb", b"\xdb\xdd").replace(b"\xc0", b"\xdb\xdc") + b"\xc0"


def configure(fd):
    attrs = termios.tcgetattr(fd)
    attrs[0] = attrs[1] = attrs[3] = 0
    attrs[2] &= ~(termios.CSIZE | termios.PARENB | termios.CSTOPB | getattr(termios, "CRTSCTS", 0))
    attrs[2] |= termios.CS8 | termios.CLOCAL | termios.CREAD
    attrs[4] = attrs[5] = termios.B115200
    attrs[6][termios.VMIN], attrs[6][termios.VTIME] = 1, 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    termios.tcflush(fd, termios.TCIOFLUSH)


class Relay:
    def __init__(self, fd, selector):
        self.fd = fd
        self.selector = selector
        self.decoder = Decoder()
        self.child = None
        self.close_deadline = None
        self.to_tty = bytearray()
        self.to_child = bytearray()

    def watch(self, fd, events):
        registered = fd in self.selector.get_map()
        if registered and events:
            self.selector.modify(fd, events)
        elif events:
            self.selector.register(fd, events)
        elif registered:
            self.selector.unregister(fd)

    def finish(self):
        if self.child is None:
            return
        child, self.child = self.child, None
        self.close_deadline = None
        self.to_child.clear()
        for stream in (child.stdin, child.stdout):
            if not stream.closed:
                self.watch(stream.fileno(), 0)
                stream.close()
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=0.3)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()

    def receive(self, kind, data):
        if kind == OPEN and len(data) == 8:
            self.finish()
            self.to_tty.clear()
            self.child = subprocess.Popen(
                ["/usr/sbin/sshd", "-i", "-e", "-f", "/etc/ssh/sshd_cnat_pipe.conf"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=None,
                close_fds=True, start_new_session=True,
            )
            for stream in (self.child.stdin, self.child.stdout):
                os.set_blocking(stream.fileno(), False)
            self.to_tty.extend(encode(READY, data))
        elif kind == DATA and data and self.child is not None:
            if self.close_deadline is None and not self.child.stdin.closed:
                self.to_child.extend(data)
        elif kind == CLOSE and not data and self.child is not None:
            if self.close_deadline is None:
                self.close_deadline = time.monotonic() + CLOSE_TIMEOUT
        elif kind == PING and len(data) <= 16 and len(self.to_tty) < HIGH_WATER:
            self.to_tty.extend(encode(PONG, data))

    def run(self):
        read, write = selectors.EVENT_READ, selectors.EVENT_WRITE
        while True:
            if self.close_deadline is not None and time.monotonic() >= self.close_deadline:
                self.finish()
                self.to_tty.extend(encode(CLOSE))
            child = self.child
            tty_events = read if len(self.to_child) < HIGH_WATER else 0
            self.watch(self.fd, tty_events | (write if self.to_tty else 0))
            if child is not None:
                if not child.stdin.closed:
                    self.watch(child.stdin.fileno(), write if self.to_child else 0)
                    # CLOSE can arrive in the same serial read as the last DATA.
                    if self.close_deadline is not None and not self.to_child:
                        child.stdin.close()
                self.watch(child.stdout.fileno(), read if len(self.to_tty) < HIGH_WATER else 0)
            timeout = None if self.close_deadline is None else max(0, self.close_deadline - time.monotonic())
            for key, events in self.selector.select(timeout):
                fd = key.fd
                try:
                    if fd == self.fd:
                        if events & write:
                            try:
                                del self.to_tty[:os.write(fd, self.to_tty)]
                            except BlockingIOError:
                                pass  # The UART may still be readable.
                        if events & read:
                            chunk = os.read(fd, 8192)
                            if not chunk:
                                raise OSError("Serial device closed")
                            for kind, data in self.decoder.feed(chunk):
                                self.receive(kind, data)
                    elif child is not None and child is self.child:
                        if fd != child.stdout.fileno():
                            try:
                                del self.to_child[:os.write(fd, self.to_child)]
                            except BrokenPipeError:
                                self.to_child.clear()
                                self.watch(fd, 0)
                                child.stdin.close()
                        else:
                            data = os.read(fd, 8192)
                            if data:
                                self.to_tty.extend(encode(DATA, data))
                            else:
                                self.finish()
                                self.to_tty.extend(encode(CLOSE))
                except BlockingIOError:
                    continue


def main():
    fd = os.open("/dev/ttyS0", os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        configure(fd)
        with selectors.DefaultSelector() as selector:
            relay = Relay(fd, selector)
            try:
                relay.run()
            finally:
                relay.finish()
    finally:
        os.close(fd)


if __name__ == "__main__":
    main()
'@
    ($scriptText -replace '\r\n', "`n") + "`n"
}

function Get-CnatGuestSshdConfig {
    $config = @'
HostKey /etc/ssh/cnat_pipe_ed25519_key
UseDNS no
LoginGraceTime 30
MaxAuthTries 3
PermitRootLogin no
AllowUsers dev
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
UsePAM yes
AllowTcpForwarding no
AllowStreamLocalForwarding no
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no
PermitUserEnvironment no
PrintMotd no
ClientAliveInterval 15
ClientAliveCountMax 3
'@
    ($config -replace '\r\n', "`n") + "`n"
}

function Initialize-CnatTuiVixType {
    if ('CnatVixGuest' -as [type]) { return }
    if (-not [Environment]::Is64BitProcess) { throw 'Guest provisioning requires 64-bit Windows PowerShell.' }
    Add-Type -Path (Join-Path $CnatTuiTools 'cnat_vix_guest.cs') -ErrorAction Stop
}

function Install-CnatGuestTui([string]$PublicKeyText, [string]$KnownHostsPath, [string]$WorkPass = '', [scriptblock]$VmRunner = $null) {
    if ($PublicKeyText -cnotmatch '\Assh-ed25519 [A-Za-z0-9+/=]+(?: [A-Za-z0-9._@-]+)?\z') {
        throw 'An OpenSSH Ed25519 public key is required.'
    }
    if (-not $KnownHostsPath) { throw 'Specify a known_hosts destination.' }
    $KnownHostsPath = [IO.Path]::GetFullPath($KnownHostsPath)
    if (-not $WorkPass -and -not $VmRunner) { $WorkPass = Get-CnatWorkPassword }
    if (-not $WorkPass -or $WorkPass -match '[\r\n\x00]') { throw 'Provide a single-line workstation password.' }

    $provision = @'
set -eu
exec </dev/null
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Mask before apt so package configuration cannot start the default listener.
disable_network_ssh() {
    for unit in ssh.socket ssh.service; do
        if [ "$(systemctl show -p LoadState --value "$unit")" != not-found ]; then
            systemctl disable --now "$unit"
        fi
    done
    systemctl mask ssh.service ssh.socket
}
disable_network_ssh
if [ ! -x /usr/sbin/sshd ] || [ ! -x /usr/bin/tmux ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends openssh-server tmux
fi
disable_network_ssh
ss_listeners=$(ss -H -ltunp)
if printf '%s\n' "$ss_listeners" | grep -E ':22\b' >/dev/null; then
    echo 'TCP/UDP port 22 is listening.' >&2
    exit 1
fi

host_key=/etc/ssh/cnat_pipe_ed25519_key
if [ ! -s "$host_key" ]; then
    ssh-keygen -q -t ed25519 -N "" -f "$host_key"
fi
host_public=$(ssh-keygen -y -f "$host_key")
if [ ! -r "$host_key.pub" ] || [ "$host_public" != "$(cat "$host_key.pub")" ]; then
    printf '%s\n' "$host_public" > "$host_key.pub"
fi
install -d -o root -g root -m 0755 /run/sshd
tmp=$(mktemp -d)
trap 'rm -f -- "$tmp/sshd.conf" "$tmp/serial.py" "$tmp/serial.service"; rmdir -- "$tmp"' EXIT
cat > "$tmp/sshd.conf" <<'CNAT_CONFIG'
@SSHD_CONFIG@
CNAT_CONFIG
/usr/sbin/sshd -t -f "$tmp/sshd.conf"
install -o root -g root -m 0644 "$tmp/sshd.conf" /etc/ssh/sshd_cnat_pipe.conf
/usr/sbin/sshd -t -f /etc/ssh/sshd_cnat_pipe.conf
cat > "$tmp/serial.py" <<'CNAT_PYTHON'
@SERIAL_PYTHON@
CNAT_PYTHON
install -o root -g root -m 0755 "$tmp/serial.py" /usr/local/sbin/cnat-serial-sshd
cat > "$tmp/serial.service" <<'CNAT_SERVICE'
[Unit]
Description=CNAT serial SSH relay
After=dev-ttyS0.device
Conflicts=serial-getty@ttyS0.service

[Service]
Type=exec
RuntimeDirectory=sshd
RuntimeDirectoryMode=0755
ExecStart=/usr/bin/python3 /usr/local/sbin/cnat-serial-sshd
Restart=always
RestartSec=1

[Install]
WantedBy=multi-user.target
CNAT_SERVICE
install -o root -g root -m 0644 "$tmp/serial.service" /etc/systemd/system/cnat-serial-sshd.service

# Use dev's permissions for paths under its home directory.
runuser -u dev -- /bin/sh -s -- @PUBLIC_KEY@ <<'CNAT_AUTH'
set -eu
umask 077
sshdir=/home/dev/.ssh
auth=$sshdir/authorized_keys
[ ! -L "$sshdir" ] && [ ! -L "$auth" ]
mkdir -p -- "$sshdir"
chmod 700 -- "$sshdir"
touch -- "$auth"
chmod 600 -- "$auth"
if ! grep -Fxq -- "$1" "$auth"; then
    # An existing file may lack its final newline.
    if [ -s "$auth" ]; then printf '\n' >> "$auth"; fi
    printf '%s\n' "$1" >> "$auth"
fi
CNAT_AUTH

systemctl daemon-reload
systemctl enable --now cnat-serial-sshd.service
systemctl restart cnat-serial-sshd.service
systemctl is-active --quiet cnat-serial-sshd.service
ss_listeners=$(ss -H -ltunp)
if printf '%s\n' "$ss_listeners" | grep -E ':22\b' >/dev/null; then
    echo 'TCP/UDP port 22 is listening.' >&2
    exit 1
fi
printf 'HOST_PUBKEY=%s\n' "$(cat "$host_key.pub")"
'@
    $provision = ($provision -replace '\r\n', "`n").Replace('@SSHD_CONFIG@', (Get-CnatGuestSshdConfig).TrimEnd()).
        Replace('@SERIAL_PYTHON@', (Get-CnatGuestSerialSshdPython).TrimEnd()).
        Replace('@PUBLIC_KEY@', (Format-CnatPosixArg $PublicKeyText))
    $stdin = [Text.Encoding]::UTF8.GetBytes($WorkPass + "`n")
    $vix = $null
    try {
        if (-not $VmRunner) {
            Initialize-CnatTuiVixType
            $vix = [CnatVixGuest]::new($CnatVmx.work, $WorkPass)
            $VmRunner = {
                param([string[]]$Arguments, [int]$TimeoutSeconds)
                switch -CaseSensitive ($Arguments[0]) {
                    'runProgramInGuest' {
                        $argline = Format-CnatPosixCommand @($Arguments | Select-Object -Skip 2)
                        $vix.Run($Arguments[1], $argline, $TimeoutSeconds)
                    }
                    'CopyFileFromHostToGuest' { $vix.Copy($Arguments[1], $Arguments[2], $true, $TimeoutSeconds) }
                    'CopyFileFromGuestToHost' { $vix.Copy($Arguments[1], $Arguments[2], $false, $TimeoutSeconds) }
                    default { throw 'Unsupported guest provisioning operation.' }
                }
            }.GetNewClosure()
        }
        $result = Invoke-CnatWorkExec -Argv @('/usr/bin/sudo','-k','-S','-p','','--','/bin/sh','-c',$provision) `
            -StdinBytes $stdin -SensitiveStdin -TimeoutSeconds 600 -VmRunner $VmRunner
    } finally {
        [Array]::Clear($stdin, 0, $stdin.Length)
        if ($vix) { $vix.Dispose() }
    }
    if ($result.ExitCode -ne 0) { throw "Guest serial SSH provisioning failed (exit=$($result.ExitCode))." }
    $lines = @($result.StdOut -split '\r?\n' | Where-Object { $_.StartsWith('HOST_PUBKEY=', [StringComparison]::Ordinal) })
    if ($lines.Count -ne 1 -or $lines[0] -cnotmatch '\AHOST_PUBKEY=(ssh-ed25519 ([A-Za-z0-9+/=]+))(?: [^\r\n]*)?\z') {
        throw 'Guest did not return a single Ed25519 host key.'
    }
    $hostKey = $Matches[1]
    try { $blob = [Convert]::FromBase64String($Matches[2]) }
    catch { throw 'Guest returned an invalid Ed25519 host key.' }
    if ($blob.Length -ne 51 -or [BitConverter]::ToString($blob,0,4) -cne '00-00-00-0B' -or
        [Text.Encoding]::ASCII.GetString($blob,4,11) -cne 'ssh-ed25519' -or
        [BitConverter]::ToString($blob,15,4) -cne '00-00-00-20') {
        throw 'Guest returned an invalid Ed25519 host key.'
    }
    $parent = Split-Path $KnownHostsPath -Parent
    [void][IO.Directory]::CreateDirectory($parent)
    $tmp = Join-Path $parent ('.known-hosts-' + [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tmp, "cnat-work $hostKey" + "`n", [Text.Encoding]::ASCII)
        Set-CnatTuiUserOnlyAcl $tmp
        Move-CnatTuiFile $tmp $KnownHostsPath
        Set-CnatTuiUserOnlyAcl $KnownHostsPath
        $KnownHostsPath
    } finally { [IO.File]::Delete($tmp) }
}

function Build-CnatSshCommandArgs {
    param([string]$RelayExe, [string]$PrivateKey, [string]$KnownHosts,
        [string]$PipeName = 'cnat-work-ssh', [string]$Workdir = '', [string]$SessionName = 'cnat',
        [switch]$NoTmux, [switch]$LaunchClaude, [string[]]$ExtraCommand = @(), [switch]$LegacyPacing)

    if ($SessionName -cnotmatch '\A[A-Za-z0-9_-]{1,32}\z') { throw 'Invalid tmux session name.' }
    if ($PipeName -cnotmatch '\A[A-Za-z0-9._-]{1,64}\z' -or $PipeName.Contains('..')) { throw 'Invalid Named Pipe name.' }
    if ($Workdir) { Assert-CnatGuestWorkdir $Workdir }
    foreach ($file in $RelayExe,$PrivateKey,$KnownHosts) {
        if (-not $file -or $file -match '["\x00-\x1f]') { throw 'Invalid SSH state file path.' }
    }
    # OpenSSH expands percent tokens before running ProxyCommand.
    $proxyExe = $RelayExe.Replace('%', '%%')
    $proxyCommand = 'ProxyCommand="' + $proxyExe + '" --pipe ' + $PipeName
    if ($LegacyPacing) { $proxyCommand += ' --legacy-pacing' }
    $hostFile = $KnownHosts.Replace('\','/').Replace('%','%%')
    # A space before the quoted value makes PowerShell 5.1 preserve it as one native argument.
    $knownHostsOption = if ($hostFile -match '\s') { 'UserKnownHostsFile= "' + $hostFile + '"' }
        else { "UserKnownHostsFile=$hostFile" }
    $remote = if ($Workdir) { 'cd ' + (Format-CnatPosixArg $Workdir) + ' && ' } else { '' }
    $remote += "exec /usr/bin/env -i $CnatGuestEnvironment "
    $child = if ($LaunchClaude) { Format-CnatPosixCommand (@('claude') + $ExtraCommand) }
        elseif ($ExtraCommand.Count) { Format-CnatPosixCommand $ExtraCommand }
        else { 'bash -l' }
    if ($NoTmux) {
        $remote += $child
    } else {
        # Pass the child as one shell command so tmux preserves its argument boundaries.
        $remote += "tmux new-session -A -s $SessionName"
        if ($LaunchClaude -or $ExtraCommand.Count) { $remote += ' -- ' + (Format-CnatPosixArg $child) }
    }
    @('-F','NUL','-i',$PrivateKey,
        '-o','IdentitiesOnly=yes','-o','IdentityAgent=none','-o','BatchMode=yes',
        '-o','StrictHostKeyChecking=yes','-o','HostKeyAlias=cnat-work','-o','GlobalKnownHostsFile=NUL',
        '-o',$knownHostsOption,'-o','UpdateHostKeys=no',
        '-o','ForwardAgent=no','-o','ForwardX11=no','-o','ClearAllForwardings=yes',
        '-o','ServerAliveInterval=15','-o','ServerAliveCountMax=3',
        '-o',$proxyCommand,
        '-t','dev@cnat-work',$remote)
}

function Test-CnatTuiPipe([string]$PipeName = 'cnat-work-ssh') {
    try {
        foreach ($pipe in [IO.Directory]::GetFiles('\\.\pipe\')) {
            if ($pipe -ieq ('\\.\pipe\' + $PipeName)) { return $true }
        }
    } catch {}
    $false
}

function Test-CnatTuiReady([string]$BaseDir = '') {
    $paths = Get-CnatTuiStatePaths $BaseDir
    [IO.File]::Exists($paths.RelayExe) -and [IO.File]::Exists($paths.PrivateKey) -and
        [IO.File]::Exists($paths.KnownHosts) -and (Test-CnatTuiPipe)
}

function Invoke-CnatTuiConnect {
    param([string]$BaseDir = '', [string]$Workdir = '', [string]$SessionName = 'cnat',
        [switch]$NoTmux, [switch]$LaunchClaude, [string[]]$ExtraCommand = @(), [switch]$QuietExitCode)

    $paths = Get-CnatTuiStatePaths $BaseDir
    if (-not [IO.File]::Exists($paths.PrivateKey) -or -not [IO.File]::Exists($paths.KnownHosts)) {
        throw 'Run cnat tui setup and cnat tui install-guest before opening the workstation terminal.'
    }
    $null = Build-CnatPipeRelay -OutExe $paths.RelayExe
    $serial = Get-CnatVmxMap $CnatVmx.work
    $sshArgs = Build-CnatSshCommandArgs -RelayExe $paths.RelayExe -PrivateKey $paths.PrivateKey -KnownHosts $paths.KnownHosts `
        -PipeName $paths.PipeName -Workdir $Workdir -SessionName $SessionName -NoTmux:$NoTmux -LaunchClaude:$LaunchClaude `
        -ExtraCommand $ExtraCommand -LegacyPacing:($serial['serial0.tryNoRxLoss'] -ine 'TRUE')
    $sshExe = (Get-Command ssh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    # Windows PowerShell 5.1 joins native arguments without preserving embedded quotes.
    $sshArgs = @(foreach ($argument in $sshArgs) { $argument -replace '(\\*)"', '$1$1\"' })
    & $sshExe @sshArgs
    if (-not $QuietExitCode) { $LASTEXITCODE }
}

function Install-CnatDesktopShortcuts([string]$DesktopDir = '', [string]$ToolsDir = '') {
    if (-not $DesktopDir) { $DesktopDir = [Environment]::GetFolderPath('DesktopDirectory') }
    if (-not $DesktopDir) { throw 'Could not locate the Windows Desktop.' }
    if (-not $ToolsDir) { $ToolsDir = $CnatTuiTools }
    $DesktopDir = [IO.Path]::GetFullPath($DesktopDir)
    $ToolsDir = [IO.Path]::GetFullPath($ToolsDir)
    [void][IO.Directory]::CreateDirectory($DesktopDir)
    $shell = New-Object -ComObject WScript.Shell
    try {
        foreach ($item in @(
            @{ Name='CNAT 全屏终端.lnk'; Script='cnat.ps1'; Tail=' shell' }
            @{ Name='CNAT 拖放文件并脱敏推送.lnk'; Script='cnat_drop_push.ps1'; Tail='' }
        )) {
            $script = Join-Path $ToolsDir $item.Script
            $target = Join-Path $DesktopDir $item.Name
            $tmp = Join-Path $DesktopDir ('cnat-' + [Guid]::NewGuid().ToString('N') + '.lnk')
            $link = $null
            try {
                $link = $shell.CreateShortcut($tmp)
                $link.TargetPath = $CnatWindowsPs
                $link.WorkingDirectory = $ToolsDir
                $link.Arguments = '-NoProfile -ExecutionPolicy Bypass -InputFormat None -File "' + $script + '"' + $item.Tail
                $link.Save()
                Move-CnatTuiFile $tmp $target
                $target
            } finally {
                if ($link) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($link) }
                [IO.File]::Delete($tmp)
            }
        }
    } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
}
