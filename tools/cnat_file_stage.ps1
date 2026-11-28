# Single-file staging and outbound inspection. Dot-source after cnat_launch_common.ps1.

function Assert-CnatSafeGuestFileName([string]$FileName) {
    if ([string]::IsNullOrWhiteSpace($FileName) -or $FileName -ne $FileName.Trim() -or
        $FileName -in '.', '..' -or $FileName.Length -gt 128 -or $FileName -match '[/\\:]') {
        throw 'Invalid guest filename. Specify a single filename of at most 128 characters.'
    }
    foreach ($character in $FileName.ToCharArray()) {
        if ([char]::IsControl($character)) { throw 'Guest filename contains a control character.' }
    }
}

function Assert-CnatUnlinkedPath([IO.FileSystemInfo]$Item) {
    for ($entry = $Item; $null -ne $entry;) {
        if ([int]$entry.Attributes -ne -1 -and
            ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Path traverses a reparse point (symbolic link or junction).'
        }
        $entry = if ($entry -is [IO.FileInfo]) { $entry.Directory } else { $entry.Parent }
    }
}

function Resolve-CnatShareFile([string]$Path, [switch]$AllowSensitive) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Specify a host file.' }
    try { $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch { throw 'Share file is unavailable.' }
    if ($file -isnot [IO.FileInfo]) { throw 'Share path must be a regular file.' }
    Assert-CnatUnlinkedPath $file
    if (-not $file.Exists) { throw 'Share path must be a regular file.' }
    $full = $file.FullName
    $vmDir = Join-Path $CnatRoot 'vms'
    if ($full -match '^[A-Za-z]:\\Windows(\\|$)' -or
        $full.StartsWith($vmDir + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $full -match '^\\\\[?.]\\|(?:^|\\)[^\\]*~[0-9]+(?:[.\\]|$)' -or
        $file.Name.Contains(':')) {
        throw 'Refused file in a forbidden host location or an ambiguous Windows path.'
    }
    for ($ancestor = $file.Directory; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
        if ($ancestor.Name -in '.git','.hg','.sl','.jj','.husky','.githooks' -or (Test-CnatBareGitLayout $ancestor)) {
            throw 'Refused file inside version-control metadata, a hook directory, or a bare Git repository.'
        }
        if (-not $AllowSensitive -and $ancestor.Name -in '.ssh','.aws','.kube','.docker','.gnupg','.claude','.vscode','.idea') {
            throw 'Refused file inside a sensitive directory. Review the file before using -AllowSensitive.'
        }
    }
    if (Test-CnatHostOnlyReviewName $file.Name) { throw 'Refused host-only CNAT redaction state.' }
    if ($file.Name -in '.git','.hg','.sl','.jj') {
        throw 'Refused version-control metadata file.'
    }
    if (-not $AllowSensitive -and (
        $file.Name -match '^(?:\.env(?:\..*)?|\.mcp\.json|CLAUDE\.md|id_(?:rsa|ed25519).*|\.npmrc|\.pypirc|\.netrc|desktop\.ini|Thumbs\.db)$|\.(pem|key|pfx|p12|kdbx|ovpn)$' -or
        $full -match '(?:^|\\)gateway_bundle\\etc\\mihomo\\config\.yaml$')) {
        throw 'Refused sensitive filename. Review the file before using -AllowSensitive.'
    }
    $full
}

function Invoke-CnatOutboundCheck {
    param([string]$FilePath, [string]$TextContent, [long]$MaxBytes = 52428800,
        [switch]$AllowSensitive, [scriptblock]$Inspector, [string]$PayloadLabel)

    $ErrorActionPreference = 'Stop'
    $isFile = $PSBoundParameters.ContainsKey('FilePath')
    if ($isFile -eq $PSBoundParameters.ContainsKey('TextContent')) {
        throw 'Specify exactly one outbound file or text payload.'
    }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $resolvedPath = ''
    try {
        if ($isFile) {
            $resolvedPath = Resolve-CnatShareFile $FilePath -AllowSensitive:$AllowSensitive
            $size = [IO.FileInfo]::new($resolvedPath).Length
        } else {
            $size = $utf8.GetByteCount($TextContent)
        }
        if ($size -gt $MaxBytes) { throw "Outbound payload exceeds the $MaxBytes byte limit." }
    } catch {
        Send-CnatOutboundValidationBlock $Inspector $FilePath $PayloadLabel
        throw
    }

    $result = [pscustomobject]@{
        Allowed=$true; Findings=@(); Reason=''; OriginalPath=$resolvedPath; OutputPath=$resolvedPath; OutputText=$TextContent
    }
    if (-not $Inspector) { return $result }
    $inspection = & $Inspector ([pscustomobject]@{
        Kind=$(if ($isFile) { 'file' } else { 'text' }); FilePath=$resolvedPath
        TextContent=$TextContent; SizeBytes=$size; Label=$PayloadLabel
    })
    if ($null -eq $inspection -or ($inspection -is [bool] -and $inspection)) { return $result }
    if ($inspection -is [array] -or ($inspection -isnot [bool] -and
        $null -eq $inspection.Allowed -and $null -eq $inspection.OutputPath -and $null -eq $inspection.OutputText)) {
        throw 'Outbound inspector returned an invalid result.'
    }
    if ($inspection -isnot [bool]) { $result.Findings = @($inspection.Findings | Where-Object { $null -ne $_ }) }
    if (($inspection -is [bool] -and -not $inspection) -or $inspection.Allowed -eq $false) {
        $result.Allowed = $false
        $result.Reason = if ($inspection.Reason) { [string]$inspection.Reason } else { 'Blocked by the outbound inspector.' }
        $result.OutputPath = $FilePath
        return $result
    }
    try {
        if ($null -ne $inspection.OutputPath) {
            $result.OutputPath = (Invoke-CnatOutboundCheck -FilePath $inspection.OutputPath -MaxBytes $MaxBytes -AllowSensitive:$AllowSensitive).OutputPath
        }
        if ($null -ne $inspection.OutputText) {
            $result.OutputText = (Invoke-CnatOutboundCheck -TextContent $inspection.OutputText -MaxBytes $MaxBytes).OutputText
        }
    } catch {
        Send-CnatOutboundValidationBlock $Inspector $FilePath $PayloadLabel
        throw
    }
    $result
}


function Send-CnatOutboundValidationBlock([scriptblock]$Inspector, [string]$FilePath, [string]$Label) {
    if (-not $Inspector -or -not $Inspector.CnatReportsValidationBlocks) { return }
    try {
        if ($FilePath) { $Label = [IO.Path]::GetFileName($FilePath) }
    } catch { $Label = 'payload' }
    $null = & $Inspector ([pscustomobject]@{ Kind='validation-block'; Label=$Label })
}

function Get-CnatStageRoot([string]$StageRoot) {
    if (-not $StageRoot) { $StageRoot = Join-Path $CnatRoot '.cnat-file-stage' }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StageRoot)
    $root = [IO.DirectoryInfo]::new($full)
    Assert-CnatUnlinkedPath $root
    $vmDir = Join-Path $CnatRoot 'vms'
    if ($root.FullName -ieq $root.Root.FullName -or $root.FullName -match '^[A-Za-z]:\\Windows(\\|$)' -or
        $root.FullName -ieq $vmDir -or $root.FullName.StartsWith($vmDir + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $vmDir.StartsWith($root.FullName.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Staging root overlaps a protected host directory.'
    }
    $root.FullName.TrimEnd('\')
}

function Get-CnatStageManifest([string]$ManifestPath, [string]$Alias) {
    Assert-CnatUnlinkedPath ([IO.FileInfo]::new($ManifestPath))
    $record = [IO.File]::ReadAllText($ManifestPath) | ConvertFrom-Json -ErrorAction Stop
    if ($record.schema -ne 1 -or $record.alias -ine $Alias -or $record.mode -notin 'copy','copy_fallback','hardlink') {
        throw 'Invalid staged file manifest.'
    }
    Assert-CnatSafeGuestFileName $record.guestName
    $record
}

function New-CnatStagedFile {
    param([Parameter(Mandatory)][string]$Alias, [Parameter(Mandatory)][string]$SourcePath,
        [string]$GuestName = '', [string]$StageRoot = '', [switch]$CopyOnly, [switch]$NormalizeTimestamp,
        [switch]$AllowSensitive, [scriptblock]$Inspector)

    Assert-CnatShareAlias $Alias
    $check = Invoke-CnatOutboundCheck -FilePath $SourcePath -AllowSensitive:$AllowSensitive -Inspector $Inspector
    if (-not $check.Allowed) { throw 'Outbound file refused by the inspector.' }
    $resolvedOrigSource = $check.OriginalPath
    $effectiveSource = $check.OutputPath
    if ($effectiveSource -ine $resolvedOrigSource) { $CopyOnly = $true }
    $leaf = if ($GuestName) { $GuestName } else { [IO.Path]::GetFileName($effectiveSource) }
    Assert-CnatSafeGuestFileName $leaf
    if ($leaf.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $leaf.EndsWith('.') -or
        $leaf -match '^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]) *(?:\.|$)') {
        throw 'Invalid guest filename for the Windows staging filesystem.'
    }

    $StageRoot = Get-CnatStageRoot $StageRoot
    $manifestDir = Join-Path $StageRoot '.manifest'
    $aliasDir = Join-Path $StageRoot $Alias
    $stagedFile = Join-Path $aliasDir $leaf
    $manifestPath = Join-Path $manifestDir "$Alias.json"
    Assert-CnatUnlinkedPath ([IO.FileInfo]::new($manifestPath))
    Assert-CnatUnlinkedPath ([IO.FileInfo]::new($stagedFile))
    if ([IO.Directory]::Exists($aliasDir) -or [IO.File]::Exists($aliasDir) -or [IO.File]::Exists($manifestPath)) {
        throw "Staging alias '$Alias' already exists. Remove the existing alias before reusing it."
    }

    [void][IO.Directory]::CreateDirectory($manifestDir)
    $null = New-Item -ItemType Directory -Path $aliasDir -ErrorAction Stop
    $manifestCreated = $false
    $mode = 'copy'
    try {
        if ($CopyOnly -or $NormalizeTimestamp) {
            [IO.File]::Copy($effectiveSource, $stagedFile, $false)
            $mode = 'copy'
            if ($NormalizeTimestamp) {
                $stagedInfo = [IO.FileInfo]::new($stagedFile)
                if ($stagedInfo.IsReadOnly) { $stagedInfo.IsReadOnly = $false }
                $timestamp = [DateTime]::new(2026,1,1,0,0,0,[DateTimeKind]::Utc)
                [IO.File]::SetCreationTimeUtc($stagedFile, $timestamp)
                [IO.File]::SetLastWriteTimeUtc($stagedFile, $timestamp)
                [IO.File]::SetLastAccessTimeUtc($stagedFile, $timestamp)
            }
        } else {
            try {
                if ([IO.FileInfo]::new($effectiveSource).IsReadOnly) { throw 'Source is read-only.' }
                $null = New-Item -ItemType HardLink -Path $stagedFile -Value $effectiveSource -ErrorAction Stop
                $mode = 'hardlink'
            } catch {
                [IO.File]::Copy($effectiveSource, $stagedFile, $false)
                $mode = 'copy_fallback'
                Write-Warning 'Hardlink unavailable (for example, across volumes or with a read-only source). Staged a copy; live edits require re-staging.'
            }
        }
        $record = @{
            schema=1; alias=$Alias; guestName=$leaf; mode=$mode; stagedDir=$aliasDir
            stagedFile=$stagedFile; createdUtc=[DateTime]::UtcNow.ToString('o')
        } | ConvertTo-Json -Compress
        $stream = [IO.File]::Open($manifestPath, [IO.FileMode]::CreateNew)
        $manifestCreated = $true
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($record)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        [pscustomobject]@{ Alias=$Alias; GuestName=$leaf; Mode=$mode; StagedDir=$aliasDir
            StagedFile=$stagedFile; ManifestPath=$manifestPath }
    } catch {
        if ($manifestCreated) { [IO.File]::Delete($manifestPath) }
        Assert-CnatUnlinkedPath ([IO.FileInfo]::new($stagedFile))
        if ([IO.File]::Exists($stagedFile)) { Remove-CnatStageLeaf ([IO.FileInfo]::new($stagedFile)) $mode }
        [IO.Directory]::Delete($aliasDir, $false)
        $null = Remove-CnatStagedFile $Alias $StageRoot
        throw
    }
}

function Get-CnatStagedFiles([string]$StageRoot = '') {
    $StageRoot = Get-CnatStageRoot $StageRoot
    $manifestDir = [IO.DirectoryInfo]::new((Join-Path $StageRoot '.manifest'))
    Assert-CnatUnlinkedPath $manifestDir
    if (-not $manifestDir.Exists) { return }
    foreach ($manifest in $manifestDir.GetFiles('*.json')) {
        $alias = [IO.Path]::GetFileNameWithoutExtension($manifest.Name)
        Assert-CnatShareAlias $alias
        $record = Get-CnatStageManifest $manifest.FullName $alias
        $directory = Join-Path $StageRoot $alias
        $file = [IO.FileInfo]::new((Join-Path $directory $record.guestName))
        Assert-CnatUnlinkedPath $file
        [pscustomobject]@{ Alias=$record.alias; GuestName=$record.guestName; Mode=$record.mode
            StagedDir=$directory; Exists=$file.Exists }
    }
}

function Remove-CnatStagedFile([string]$Alias, [string]$StageRoot = '') {
    Assert-CnatShareAlias $Alias
    $StageRoot = Get-CnatStageRoot $StageRoot
    $aliasDir = [IO.DirectoryInfo]::new((Join-Path $StageRoot $Alias))
    if ($aliasDir.Parent.FullName -ine $StageRoot) { throw 'Invalid staged alias directory.' }
    Assert-CnatUnlinkedPath $aliasDir
    $manifestDir = Join-Path $StageRoot '.manifest'
    $manifest = [IO.FileInfo]::new((Join-Path $manifestDir "$Alias.json"))
    Assert-CnatUnlinkedPath $manifest
    $removed = $false
    if ($manifest.Exists) {
        $record = Get-CnatStageManifest $manifest.FullName $Alias
        if ($aliasDir.Exists) {
            $entries = @($aliasDir.EnumerateFileSystemInfos())
            if ($entries.Count -gt 1 -or ($entries.Count -eq 1 -and
                ($entries[0] -isnot [IO.FileInfo] -or $entries[0].Name -cne $record.guestName))) {
                throw 'Unexpected content in the staged alias directory. Refused automatic removal.'
            }
            if ($entries.Count) {
                Assert-CnatUnlinkedPath $entries[0]
                Remove-CnatStageLeaf $entries[0] $record.mode
            }
            $aliasDir.Delete($false)
        }
        $manifest.Delete()
        $removed = $true
    }
    foreach ($directory in $manifestDir,$StageRoot) {
        if ([IO.Directory]::Exists($directory) -and -not [IO.Directory]::EnumerateFileSystemEntries($directory).GetEnumerator().MoveNext()) {
            try { [IO.Directory]::Delete($directory, $false) }
            catch [IO.IOException] {
                if ([IO.Directory]::Exists($directory) -and
                    -not [IO.Directory]::EnumerateFileSystemEntries($directory).GetEnumerator().MoveNext()) { throw }
            }
        }
    }
    $removed
}

function Remove-CnatStageLeaf([IO.FileInfo]$File, [string]$Mode) {
    if ($File.IsReadOnly -and $Mode -ne 'hardlink') { $File.IsReadOnly = $false }
    $File.Delete()
}

function Add-CnatStagedShare([string]$Vmx, [object]$Staged, [switch]$AllowSensitive, [scriptblock]$VmCommand) {
    Assert-CnatShareContent $Staged.StagedDir -AllowSensitive:$AllowSensitive
    $pending = $Staged.ManifestPath + '.pending'
    Assert-CnatUnlinkedPath ([IO.FileInfo]::new($pending))
    # VMware creates a share before applying its access mode. Publish the file only after verification.
    [IO.File]::Move($Staged.StagedFile, $pending)
    $verified = $false
    try {
        $share = @{ Vmx=$Vmx; Alias=$Staged.Alias; Path=$Staged.StagedDir; ReadOnly=$true
            AllowSensitive=$AllowSensitive; VmCommand=$VmCommand }
        $null = Add-CnatVerifiedShare @share
        $verified = $true
        Assert-CnatUnlinkedPath ([IO.DirectoryInfo]::new($Staged.StagedDir))
        if ([IO.Directory]::EnumerateFileSystemEntries($Staged.StagedDir).GetEnumerator().MoveNext()) {
            throw 'The staging directory changed while VMware configured access. Refused to publish the file.'
        }
        [IO.File]::Move($pending, $Staged.StagedFile)
    } catch {
        if ($verified) {
            try {
                $null = & $VmCommand @('removeSharedFolder',$Vmx,$Staged.Alias)
                if (@(Get-CnatShareAliasSlots (Get-CnatVmxMap $Vmx) $Staged.Alias).Count) {
                    throw 'The staged alias remains in the VMX.'
                }
            } catch {
                try { $null = & $VmCommand @('disableSharedFolders',$Vmx) } catch {}
                Write-Warning 'Could not verify removal of the unpublished share. Inspect the workstation VMX.'
            }
        }
        throw
    } finally {
        if ([IO.File]::Exists($pending)) {
            Assert-CnatUnlinkedPath ([IO.FileInfo]::new($pending))
            Remove-CnatStageLeaf ([IO.FileInfo]::new($pending)) $Staged.Mode
        }
    }
}
