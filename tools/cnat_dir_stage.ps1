# Directory staging. Dot-source after the launch, file staging and review helpers.

function Get-CnatDirStageRoot([string]$DirStageRoot) {
    if (-not $DirStageRoot) { $DirStageRoot = Join-Path $CnatRoot '.cnat-dir-stage' }
    Get-CnatStageRoot $DirStageRoot
}

function Get-CnatDirectoryStageRecord([string]$DirStageRoot, [string]$Alias) {
    Assert-CnatShareAlias $Alias
    $directory = [IO.DirectoryInfo]::new((Join-Path $DirStageRoot $Alias))
    $manifest = [IO.FileInfo]::new((Join-Path $DirStageRoot ".manifest\$Alias.json"))
    Assert-CnatUnlinkedPath $directory
    Assert-CnatUnlinkedPath $manifest
    if (-not $manifest.Exists) { return }
    $record = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($manifest.FullName)) -ErrorAction Stop
    if ($record.schema -ne 1 -or $record.alias -ine $Alias -or $record.files -isnot [int] -or $record.files -lt 0) {
        throw 'Invalid sanitized directory manifest.'
    }
    [pscustomobject]@{ Alias=$record.alias; FileCount=$record.files; StagedDir=$directory.FullName
        ManifestPath=$manifest.FullName; GuestPath="/mnt/hgfs/$($record.alias)"; Exists=$directory.Exists }
}

function Get-CnatSanitizedDirectories([string]$DirStageRoot = '') {
    $root = Get-CnatDirStageRoot $DirStageRoot
    $manifests = [IO.DirectoryInfo]::new((Join-Path $root '.manifest'))
    Assert-CnatUnlinkedPath $manifests
    if (-not $manifests.Exists) { return }
    foreach ($manifest in $manifests.EnumerateFiles('*.json')) {
        Get-CnatDirectoryStageRecord $root ([IO.Path]::GetFileNameWithoutExtension($manifest.Name))
    }
}

function Get-CnatDirectoryStageFiles([IO.DirectoryInfo]$Root, [int]$Depth = 0) {
    if ($Depth -ge 16) { throw 'Sanitized directory exceeds the safe traversal depth.' }
    foreach ($entry in $Root.EnumerateFileSystemInfos()) {
        Assert-CnatUnlinkedPath $entry
        if ($entry -is [IO.DirectoryInfo]) { Get-CnatDirectoryStageFiles $entry ($Depth + 1) }
        else { $entry }
    }
}

function Remove-CnatDirectoryStageTree([string]$Root, [string]$Path) {
    $directory = [IO.DirectoryInfo]::new($Path)
    if ($directory.Parent.FullName -ine $Root) { throw 'Invalid sanitized directory staging path.' }
    Assert-CnatUnlinkedPath $directory
    if (-not $directory.Exists) { return }
    # Verify every descendant before recursive removal. Copies are created with normal attributes.
    $null = Get-CnatDirectoryStageFiles $directory
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        try { $directory.Delete($true); return }
        catch [IO.IOException] {
            if (-not [IO.Directory]::Exists($Path)) { return }
            if ($attempt -eq 9) { throw }
            Start-Sleep -Milliseconds 150
        } catch [UnauthorizedAccessException] {
            if ($attempt -eq 9) { throw }
            Start-Sleep -Milliseconds 150
        }
    }
}

function Remove-CnatDirectoryShare([string]$Vmx, [string]$Alias, [string]$Directory, [scriptblock]$VmCommand) {
    $map = Get-CnatVmxMap $Vmx
    $slots = @(Get-CnatShareAliasSlots $map $Alias)
    if (-not $slots.Count) { return }
    if ($slots.Count -ne 1 -or $map["$($slots[0]).hostPath"] -ine $Directory) {
        throw 'The VMware alias does not uniquely identify this staged directory.'
    }
    try { $null = & $VmCommand @('removeSharedFolder',$Vmx,$Alias) }
    finally {
        if (@(Get-CnatShareAliasSlots (Get-CnatVmxMap $Vmx) $Alias).Count) {
            throw 'Could not verify removal of the sanitized directory share.'
        }
    }
}

function Get-CnatDirectoryCacheKey([byte[]]$Bytes, [string]$Model, [string]$RulesHash) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $suffix = [Text.Encoding]::UTF8.GetBytes("|$Model|$RulesHash|v1")
        [void]$hash.TransformBlock($Bytes,0,$Bytes.Length,$null,0)
        [void]$hash.TransformFinalBlock($suffix,0,$suffix.Length)
        [BitConverter]::ToString($hash.Hash).Replace('-','').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function New-CnatSanitizedDirectory {
    param(
        [Parameter(Mandatory)][string]$Alias, [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][scriptblock]$Inspector, [Parameter(Mandatory)][scriptblock]$VmCommand,
        [string]$Vmx = $CnatVmx.work, [string]$DirStageRoot = '', [string]$Model = '', [string]$RulesPath = '',
        [ValidateRange(1,20000)][int]$MaxFiles = 200, [ValidateRange(1,52428800)][long]$MaxTotalBytes = 52428800,
        [switch]$AllowSensitive, [switch]$NoCache, [switch]$PdfToMd, [switch]$NoNotification
    )
    $ErrorActionPreference = 'Stop'
    $policy = $Inspector.CnatDirectoryReviewPolicy
    if ($policy) {
        $Model = $policy.Model
        $RulesPath = $policy.RulesPath
        $PdfToMd = $policy.PdfToMd
        $NoNotification = $NoNotification -or $policy.NoNotification
        $NoCache = $NoCache -or $policy.NoCache
    }
    $leaf = 'directory'
    $aliasDir = $pending = $inputs = $manifest = ''
    $aliasCreated = $manifestCreated = $verified = $reported = $false
    $mutex = [Threading.Mutex]::new($false,'Local\2vm-claude_Cnat_DirectoryStage')
    $locked = $false
    $failure = 'Sanitized directory failed eligibility or size checks.'
    try {
        Assert-CnatShareAlias $Alias
        $root = Get-CnatDirStageRoot $DirStageRoot
        $source = Resolve-CnatShareDirectory $SourceDir
        if ($source -ieq $root -or $source.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase) -or
            $root.StartsWith($source + '\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Overlapping staging and source roots.' }
        Assert-CnatShareContent $source -AllowSensitive:$AllowSensitive
        $files = @(Get-CnatDirectoryStageFiles ([IO.DirectoryInfo]::new($source)) | Select-Object -First ($MaxFiles + 1))
        if ($files.Count -gt $MaxFiles) {
            $failure = "Directory exceeds the MaxFiles limit ($MaxFiles)."
            throw $failure
        }
        $remaining = $MaxTotalBytes
        foreach ($file in $files) {
            $remaining -= $file.Length
            if ($remaining -lt 0) {
                $failure = 'Directory exceeds the total byte limit.'
                throw $failure
            }
        }

        try { $locked = $mutex.WaitOne(10000) }
        catch [Threading.AbandonedMutexException] { $locked = $true }
        $failure = 'Sanitized directory staging is busy.'
        if (-not $locked) { throw $failure }
        $failure = 'Sanitized directory alias or staging storage is unavailable.'
        $aliasDir = Join-Path $root $Alias
        $manifest = Join-Path $root ".manifest\$Alias.json"
        $cacheRoot = Join-Path $root '.cache'
        foreach ($path in $aliasDir,$cacheRoot) { Assert-CnatUnlinkedPath ([IO.DirectoryInfo]::new($path)) }
        Assert-CnatUnlinkedPath ([IO.FileInfo]::new($manifest))
        if ([IO.Directory]::Exists($aliasDir) -or [IO.File]::Exists($aliasDir) -or [IO.File]::Exists($manifest) -or
            @(Get-CnatShareAliasSlots (Get-CnatVmxMap $Vmx) $Alias).Count) { throw 'Alias already exists.' }

        $failure = 'Could not prepare the sanitized directory staging or cache.'
        if (-not $NoCache) {
            $model = Get-CnatReviewModel $Model
            if (-not $RulesPath) { $RulesPath = Join-Path $CnatRoot '.cnat-redact-rules.json' }
            $rules = Get-CnatReviewStateFile $RulesPath
            $rulesHash = if ($rules.Exists) { (Get-FileHash -LiteralPath $rules.FullName -ErrorAction Stop).Hash.ToLowerInvariant() } else { 'none' }
        }
        $id = '.pending-' + [Guid]::NewGuid().ToString('N')
        $pendingPath = Join-Path $root $id
        Assert-CnatUnlinkedPath ([IO.DirectoryInfo]::new($pendingPath))
        [void][IO.Directory]::CreateDirectory($pendingPath)
        $pending = $pendingPath
        $inputs = New-CnatReviewTempDirectory
        $remaining = $MaxTotalBytes
        $outputRemaining = $MaxTotalBytes
        foreach ($file in $files) {
            $leaf = $file.Name
            $failure = 'A directory file failed outbound eligibility, size or staging checks.'
            $original = Resolve-CnatShareFile $file.FullName -AllowSensitive:$AllowSensitive
            $bytes = Read-CnatReviewBytes $original
            $remaining -= $bytes.LongLength
            if ($remaining -lt 0) { throw 'Source grew beyond the byte limit.' }
            $extension = $file.Extension.ToLowerInvariant()
            $extractPdf = $PdfToMd -and $extension -ceq '.pdf'
            $outputName = if ($extractPdf) { [IO.Path]::GetFileNameWithoutExtension($leaf) + '.sanitized.md' } else { $leaf }
            $relativeParent = $file.DirectoryName.Substring($source.Length).TrimStart('\')
            $targetDir = if ($relativeParent) { Join-Path $pending $relativeParent } else { $pending }
            Assert-CnatUnlinkedPath ([IO.DirectoryInfo]::new($targetDir))
            [void][IO.Directory]::CreateDirectory($targetDir)
            $target = Join-Path $targetDir $outputName
            Assert-CnatUnlinkedPath ([IO.FileInfo]::new($target))
            $cached = $null
            if (-not $NoCache) {
                # Restrict reuse to the same format and conversion mode, even for identical bytes.
                $format = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($extension)).Replace('+','-').Replace('/','_').TrimEnd('=')
                $mode = if ($extractPdf) { 'md' } else { 'file' }
                $bucket = Join-Path $cacheRoot "$mode-$format"
                $key = Get-CnatDirectoryCacheKey $bytes $model $rulesHash
                $cached = [IO.FileInfo]::new((Join-Path $bucket $key))
                Assert-CnatUnlinkedPath $cached
                if ($cached.Exists) {
                    $clean = Read-CnatReviewBytes $cached.FullName
                    $outputRemaining -= $clean.LongLength
                    if ($outputRemaining -lt 0) { throw 'Staged directory exceeds the byte limit.' }
                    Write-CnatReviewBytes $target $clean
                    continue
                }
            }
            $snapshot = New-CnatReviewOutputPath $inputs $leaf
            Write-CnatReviewBytes $snapshot $bytes
            $review = Invoke-CnatOutboundCheck -FilePath $snapshot -Inspector $Inspector -AllowSensitive:$AllowSensitive
            if (-not $review.Allowed) {
                $reported = $true
                $failure = 'Directory staging refused by the outbound inspector.'
                throw $failure
            }
            $clean = Read-CnatReviewBytes $review.OutputPath
            $outputRemaining -= $clean.LongLength
            if ($outputRemaining -lt 0) { throw 'Staged directory exceeds the byte limit.' }
            Write-CnatReviewBytes $target $clean
            if ($cached) {
                [void][IO.Directory]::CreateDirectory($cached.DirectoryName)
                Write-CnatReviewBytes $cached.FullName $clean
            }
        }

        $leaf = 'directory'
        $failure = 'Could not verify or publish the read-only sanitized directory share.'
        Assert-CnatShareContent $pending -AllowSensitive:$AllowSensitive
        $null = New-Item -ItemType Directory -Path $aliasDir -ErrorAction Stop
        $aliasCreated = $true
        $null = Add-CnatVerifiedShare -Vmx $Vmx -Alias $Alias -Path $aliasDir -ReadOnly -AllowSensitive:$AllowSensitive -VmCommand $VmCommand
        $verified = $true
        Assert-CnatUnlinkedPath ([IO.DirectoryInfo]::new($aliasDir))
        if ([IO.Directory]::EnumerateFileSystemEntries($aliasDir).GetEnumerator().MoveNext()) {
            throw 'The shared directory changed during access verification.'
        }
        foreach ($entry in ([IO.DirectoryInfo]::new($pending)).EnumerateFileSystemInfos()) {
            Assert-CnatUnlinkedPath $entry
            $destination = Join-Path $aliasDir $entry.Name
            if ($entry -is [IO.DirectoryInfo]) { [IO.Directory]::Move($entry.FullName,$destination) }
            else { [IO.File]::Move($entry.FullName,$destination) }
        }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($manifest))
        $json = ConvertTo-Json -Compress -InputObject @{schema=1; alias=$Alias; files=$files.Count}
        Write-CnatReviewBytes $manifest ([Text.Encoding]::UTF8.GetBytes($json))
        $manifestCreated = $true
        Get-CnatDirectoryStageRecord $root $Alias
    } catch {
        if (-not $reported) { Write-CnatReviewBlock $leaf 'directory' $failure -NoNotification:$NoNotification }
        if ($verified) {
            try { Remove-CnatDirectoryShare $Vmx $Alias $aliasDir $VmCommand }
            catch {
                try { $null = & $VmCommand @('disableSharedFolders',$Vmx) } catch {}
                [Console]::Error.WriteLine('[cnat-review] Check the workstation for residual share configuration.')
            }
        }
        if ($manifestCreated) { [IO.File]::Delete($manifest) }
        if ($aliasCreated) { Remove-CnatDirectoryStageTree $root $aliasDir }
        throw $failure
    } finally {
        try {
            if ($pending) { Remove-CnatDirectoryStageTree $root $pending }
        } finally {
            try { Remove-CnatReviewTempDirectory $inputs }
            finally {
                if ($locked) { $mutex.ReleaseMutex() }
                $mutex.Dispose()
            }
        }
    }
}

function Remove-CnatSanitizedDirectory {
    param([Parameter(Mandatory)][string]$Alias, [Parameter(Mandatory)][scriptblock]$VmCommand,
        [string]$Vmx = $CnatVmx.work, [string]$DirStageRoot = '')
    $ErrorActionPreference = 'Stop'
    $root = Get-CnatDirStageRoot $DirStageRoot
    $mutex = [Threading.Mutex]::new($false,'Local\2vm-claude_Cnat_DirectoryStage')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(10000) }
        catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Sanitized directory staging is busy.' }
        $record = Get-CnatDirectoryStageRecord $root $Alias
        if (-not $record) { return $false }
        Remove-CnatDirectoryShare $Vmx $record.Alias $record.StagedDir $VmCommand
        Remove-CnatDirectoryStageTree $root $record.StagedDir
        [IO.File]::Delete($record.ManifestPath)
        $true
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
