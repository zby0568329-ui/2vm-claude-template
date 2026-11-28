# Sanitized workspace export and patch import. Dot-source after the inbound and staging helpers.

function Test-CnatRepoExcludedName([string]$Name) {
    $Name -in '.git','.hg','.sl','.jj' -or $Name -match '\A(?:\.env|\.cnat-usage-history)(?:\.|\z)' -or
        (Test-CnatHostOnlyReviewName $Name)
}

function Get-CnatRepoTreeFiles([IO.DirectoryInfo]$Directory, [int]$Depth = 0) {
    if ($Depth -ge 16) { throw 'Repo export exceeds the safe traversal depth.' }
    foreach ($entry in $Directory.EnumerateFileSystemInfos()) {
        Assert-CnatUnlinkedPath $entry
        if (Test-CnatRepoExcludedName $entry.Name) { continue }
        if ($entry -is [IO.DirectoryInfo]) {
            if (Test-CnatBareGitLayout $entry) { throw 'Repo export contains bare Git metadata.' }
            Get-CnatRepoTreeFiles $entry ($Depth + 1)
        } else {
            $entry
        }
    }
}

function Get-CnatRepoTrackedFiles([string]$Source) {
    $git = Get-Command git.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $environment = @{ GIT_OPTIONAL_LOCKS='0'; CNAT_WORK_PASS=$null; CNAT_GW_PASS=$null }
    foreach ($entry in (Get-ChildItem Env:GIT_*)) {
        if ($entry.Name -ne 'GIT_OPTIONAL_LOCKS') { $environment[$entry.Name] = $null }
    }
    $result = Invoke-CnatNative $git.Source @('-C',$Source,'-c','core.fsmonitor=false','ls-files','-z','--stage','--') 30 $environment `
        -WorkingDirectory $Source -OutputEncoding ([Text.UTF8Encoding]::new($false,$true))
    if ($result.Code -ne 0 -or $result.StdOut -isnot [string] -or
        ($result.StdOut.Length -and -not $result.StdOut.EndsWith([string][char]0))) {
        throw 'Could not enumerate the tracked Git workspace.'
    }
    foreach ($record in $result.StdOut.Split([char[]]@([char]0),[StringSplitOptions]::RemoveEmptyEntries)) {
        if ($record -cnotmatch '\A([0-7]{6}) [0-9a-f]+ ([0-3])\t([^\x00-\x1f\x7f\\:]+)\z') {
            throw 'Git returned an unsafe tracked path.'
        }
        $mode = $Matches[1]
        $stage = $Matches[2]
        $relative = $Matches[3]
        $parts = $relative.Split('/')
        if (@($parts | Where-Object { -not $_ -or $_ -in '.','..' -or $_ -match '[. ]$' }).Count) {
            throw 'Git returned an unsafe tracked path.'
        }
        if (@($parts | Where-Object { Test-CnatRepoExcludedName $_ }).Count) { continue }
        if ($stage -ne '0' -or $mode -notin '100644','100755') {
            throw 'Repo export contains an unmerged path, symbolic link, or Git submodule.'
        }
        $file = [IO.FileInfo]::new((Join-Path $Source ($relative.Replace('/','\'))))
        Assert-CnatUnlinkedPath $file
        if ([IO.Directory]::Exists($file.FullName)) { throw 'A tracked Git file is now a directory.' }
        if ($file.Exists) { [pscustomobject]@{ File=$file; Executable=($mode -eq '100755') } }
    }
}

function Invoke-CnatRepoPush {
    param(
        [Parameter(Mandatory)][string]$Alias, [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][scriptblock]$Inspector, [string]$Model = '', [string]$RulesPath = '',
        [ValidateRange(1,20000)][int]$MaxFiles = 200, [ValidateRange(1,52428800)][long]$MaxTotalBytes = 52428800,
        [switch]$AllowSensitive, [switch]$IncludeUntracked, [switch]$NoNotification, [string]$WorkPass = '',
        [scriptblock]$VmRunner = $null, [switch]$Force
    )
    $ErrorActionPreference = 'Stop'
    # The caller configures the supplied inspector with its model and redaction rules.
    $policy = $Inspector.CnatDirectoryReviewPolicy
    $NoNotification = $NoNotification -or [bool]$policy.NoNotification
    $temp = $guestArchive = ''
    $transferring = $reported = $false
    try {
        Assert-CnatShareAlias $Alias
        $source = Resolve-CnatShareDirectory $SourceDir
        $metadata = Join-Path $source '.git'
        Assert-CnatUnlinkedPath ([IO.FileInfo]::new($metadata))
        $trackedOnly = (-not $IncludeUntracked) -and ([IO.File]::Exists($metadata) -or [IO.Directory]::Exists($metadata))
        $entries = @(if ($trackedOnly) {
            Get-CnatRepoTrackedFiles $source | Select-Object -First ($MaxFiles + 1)
        } else {
            Get-CnatRepoTreeFiles ([IO.DirectoryInfo]::new($source)) | Select-Object -First ($MaxFiles + 1) |
                ForEach-Object { [pscustomobject]@{ File=$_; Executable=$false } }
        })
        if ($entries.Count -gt $MaxFiles) { throw "Repo export exceeds the MaxFiles limit ($MaxFiles)." }

        $temp = New-CnatReviewTempDirectory
        $snapshot = Join-Path $temp 'snapshot'
        [void][IO.Directory]::CreateDirectory($snapshot)
        $manifest = [Collections.Generic.Dictionary[string,bool]]::new([StringComparer]::OrdinalIgnoreCase)
        $remaining = $MaxTotalBytes
        foreach ($entry in $entries) {
            $original = Resolve-CnatShareFile $entry.File.FullName -AllowSensitive:$AllowSensitive
            if ([IO.FileInfo]::new($original).Length -gt $remaining) { throw 'Repo export exceeds the total byte limit.' }
            $bytes = Read-CnatReviewBytes $original
            $remaining -= $bytes.LongLength
            if ($remaining -lt 0) { throw 'Repo export exceeds the total byte limit.' }
            $relative = $original.Substring($source.Length + 1).Replace('\','/')
            $manifest.Add($relative,[bool]$entry.Executable)
            $target = Join-Path $snapshot ($relative.Replace('/','\'))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            Write-CnatReviewBytes $target $bytes
        }
        if (-not $AllowSensitive) { Assert-CnatShareContent $snapshot }

        Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem
        $zipPath = Join-Path $temp 'snapshot.zip'
        $zip = [IO.Compression.ZipFile]::Open($zipPath,[IO.Compression.ZipArchiveMode]::Create)
        try {
            $relativePaths = [string[]]@($manifest.Keys)
            [array]::Sort($relativePaths,[StringComparer]::Ordinal)
            $archived = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $remaining = $MaxTotalBytes
            $epoch = [DateTimeOffset]::new(2026,1,1,0,0,0,[TimeSpan]::Zero)
            foreach ($relative in $relativePaths) {
                $inputFile = Join-Path $snapshot ($relative.Replace('/','\'))
                $reported = [bool]$Inspector.CnatReportsValidationBlocks
                $review = Invoke-CnatOutboundCheck -FilePath $inputFile -Inspector $Inspector -AllowSensitive:$AllowSensitive
                if (-not $review.Allowed) { throw 'Repo export refused by the outbound inspector.' }
                $reported = $false
                $bytes = Read-CnatReviewBytes $review.OutputPath
                $remaining -= $bytes.LongLength
                if ($remaining -lt 0) { throw 'Sanitized repo export exceeds the total byte limit.' }
                $name = $relative
                if ($policy.PdfToMd -and [IO.Path]::GetExtension($name) -ieq '.pdf') {
                    $name = $name.Substring(0,$name.Length - 4) + '.sanitized.md'
                }
                if (-not $archived.Add($name)) { throw 'Sanitized repo export has a conflicting output filename.' }
                $zipEntry = $zip.CreateEntry($name,[IO.Compression.CompressionLevel]::Optimal)
                $zipEntry.LastWriteTime = $epoch
                $mode = if ($manifest[$relative]) { 33261 } else { 33188 }
                $zipEntry.ExternalAttributes = $mode -shl 16
                $stream = $zipEntry.Open()
                try { $stream.Write($bytes,0,$bytes.Length) } finally { $stream.Dispose() }
            }
        } finally { $zip.Dispose() }

        if (-not $WorkPass -and -not $VmRunner) { $WorkPass = Get-CnatWorkPassword }
        $guestArchive = '/tmp/cnat_repo_' + [Guid]::NewGuid().ToString('N') + '.zip'
        $guestRepo = "/home/dev/work/$Alias"
        $transferring = $true
        Invoke-CnatWorkVmci @('CopyFileFromHostToGuest',$zipPath,$guestArchive) 120 $WorkPass $VmRunner
        $unpack = @'
umask 077
exec /usr/bin/python3 - "$1" "$2" "$3" <<'CNAT_PY'
import fcntl
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

archive, target = map(Path, sys.argv[1:3])
force = sys.argv[3] == 'yes'
work = target.parent
if work.resolve() != work:
    raise SystemExit('Linked guest workspace root')
work.mkdir(mode=0o700, exist_ok=True)
filesystem = subprocess.check_output(
    ['/usr/bin/findmnt', '-n', '-o', 'FSTYPE', '-T', str(work)], text=True).strip()
if filesystem != 'ext4':
    raise SystemExit('Guest workspace requires native ext4')
with os.fdopen(os.open(archive, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as source:
    lock = os.open(work, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        exists = os.path.lexists(target)
        if exists and (not force or target.is_symlink() or not target.is_dir()):
            raise SystemExit('Guest workspace exists or is not a regular directory')
        with tempfile.TemporaryDirectory(prefix='.cnat-repo-', dir=work) as temp:
            staged = Path(temp, 'new')
            staged.mkdir()
            seen = set()
            with zipfile.ZipFile(source) as bundle:
                for entry in bundle.infolist():
                    name = entry.orig_filename
                    parts = name.split('/')
                    mode = entry.external_attr >> 16
                    if (name != entry.filename or any(part in ('', '.', '..') for part in parts)
                            or any(part.lower() in ('.git', '.hg', '.sl', '.jj') for part in parts)
                            or any(ord(char) < 32 or ord(char) == 127 for char in name)
                            or ':' in name or chr(92) in name or name in seen
                            or stat.S_IFMT(mode) not in (0, stat.S_IFREG)):
                        raise SystemExit('Unsafe archive entry')
                    seen.add(name)
                    dest = staged.joinpath(*parts)
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.open(entry) as content, dest.open('xb') as output:
                        shutil.copyfileobj(content, output)
                    dest.chmod(0o755 if mode & 0o111 else 0o644)
            env = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null',
                       GIT_ATTR_NOSYSTEM='1', GIT_AUTHOR_DATE='2026-01-01T00:00:00Z',
                       GIT_COMMITTER_DATE='2026-01-01T00:00:00Z')

            def git(*args):
                subprocess.run(['/usr/bin/git', '-c', 'core.hooksPath=/dev/null', *args],
                               cwd=staged, env=env, check=True)

            git('-c', 'init.templateDir=', 'init', '-q', '-b', 'main')
            git('config', 'user.name', 'Dev')
            git('config', 'user.email', 'dev@example.test')
            git('add', '-f', '-A')
            git('commit', '-q', '--allow-empty', '-m', 'Initial workspace baseline')
            git('update-ref', 'refs/cnat/baseline', 'HEAD')

            old = Path(temp, 'previous')
            if exists:
                target.rename(old)
            try:
                staged.rename(target)
            except BaseException:
                if exists:
                    old.rename(target)
                raise
    finally:
        os.close(lock)
CNAT_PY
'@
        $forceArg = if ($Force) { 'yes' } else { 'no' }
        $script = (Format-CnatPosixCommand @('/bin/sh','-c',($unpack.Replace("`r`n","`n")),'cnat',$guestArchive,$guestRepo,$forceArg))
        Invoke-CnatWorkShell $script 120 $WorkPass $VmRunner
        [pscustomobject]@{ Alias=$Alias; GuestRepo=$guestRepo; FileCount=$manifest.Count }
    } catch {
        if (-not $transferring -and -not $reported) {
            Write-CnatReviewBlock 'workspace' 'repo-export' 'Repo export failed validation or outbound review.' -NoNotification:$NoNotification
        }
        throw
    } finally {
        try {
            if ($guestArchive) {
                try { Invoke-CnatWorkShell ('rm -f -- ' + (Format-CnatPosixArg $guestArchive)) 15 $WorkPass $VmRunner }
                catch { [Console]::Error.WriteLine('[cnat] Could not remove the temporary guest repo archive.') }
            }
        } finally { Remove-CnatReviewTempDirectory $temp }
    }
}

function Invoke-CnatRepoPull {
    param(
        [Parameter(Mandatory)][string]$Alias, [Parameter(Mandatory)][string]$OutPatchPath,
        [hashtable]$AuditOptions = @{}, [switch]$Restore, [switch]$Overwrite, [string]$VaultPath = '',
        [string]$WorkPass = '', [scriptblock]$VmRunner = $null
    )
    $ErrorActionPreference = 'Stop'
    Assert-CnatShareAlias $Alias
    $destination = Get-CnatInboundDestination $OutPatchPath -Overwrite:$Overwrite
    if ($destination.Extension -ine '.patch') { throw 'Specify a .patch output file.' }
    for ($parent = $destination.Directory; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Name -in '.git','.hg','.sl','.jj' -or (Test-CnatBareGitLayout $parent)) {
            throw 'Repo pull cannot write into version-control metadata.'
        }
    }
    if (-not $WorkPass -and -not $VmRunner) { $WorkPass = Get-CnatWorkPassword }
    $guestPatch = '/tmp/cnat_patch_' + [Guid]::NewGuid().ToString('N') + '.patch'
    $diff = @'
set -eu
umask 077
repo=$1
patch=$2
cd "$repo"
[ "$(pwd -P)" = "$repo" ]
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 GIT_OPTIONAL_LOCKS=0
git_safe() { /usr/bin/git --no-replace-objects -c core.splitIndex=false -c core.fsmonitor=false "$@"; }
[ "$(git_safe rev-parse --show-toplevel)" = "$repo" ]
base=$(git_safe rev-parse --verify 'refs/cnat/baseline^{commit}')
real_index=$(git_safe rev-parse --git-path index)
index_dir=$(mktemp -d /tmp/cnat_index_XXXXXXXX)
trap 'rm -f -- "$index_dir/index" "$index_dir/index.lock"; rmdir -- "$index_dir"' EXIT
export GIT_INDEX_FILE="$index_dir/index"
if [ -f "$real_index" ]; then
    cp -- "$real_index" "$GIT_INDEX_FILE"
else
    git_safe read-tree HEAD
fi
git_safe add -N -A -- .
(
    set -C
    git_safe diff --no-ext-diff --no-textconv --no-color --full-index --binary --no-renames \
        --ignore-submodules=none --src-prefix=a/ --dst-prefix=b/ "$base" -- . > "$patch"
)
[ "$(wc -c < "$patch")" -le 52428800 ]
'@
    try {
        $script = Format-CnatPosixCommand @('/bin/sh','-c',($diff.Replace("`r`n","`n")),'cnat',"/home/dev/work/$Alias",$guestPatch)
        Invoke-CnatWorkShell $script 120 $WorkPass $VmRunner
        Invoke-CnatWorkPull -GuestPath $guestPatch -HostDest $destination.FullName -AuditOptions $AuditOptions `
            -Restore:$Restore -Overwrite:$Overwrite -VaultPath $VaultPath -WorkPass $WorkPass -VmRunner $VmRunner
    } finally {
        try { Invoke-CnatWorkShell ('rm -f -- ' + (Format-CnatPosixArg $guestPatch)) 15 $WorkPass $VmRunner }
        catch { [Console]::Error.WriteLine('[cnat] Could not remove the temporary guest patch.') }
    }
}
