# Loaded only when the on-demand live checker requests a Git baseline.
function Invoke-CnatBaselineGit([hashtable]$Git, [string]$Step, [string[]]$Arguments,
    [int]$TimeoutSeconds = 15, [switch]$AllowNoMatches) {
    $result = Invoke-CnatNative $Git.Executable ($Git.Options + $Arguments) $TimeoutSeconds $Git.Environment
    if ($AllowNoMatches -and $result.Code -eq 1 -and -not $result.StdOut -and -not $result.StdErr) { return '' }
    if ($result.Code -eq 124) { throw "Git baseline timed out while $Step." }
    if ($result.Code -ne 0 -or $result.StdErr) {
        # Git errors and credential helpers can echo an authenticated URL.
        throw "Git baseline failed while $Step (exit=$($result.Code))."
    }
    $result.StdOut.TrimEnd([char]13,[char]10)
}

function Test-CnatGitBaseline([string]$RepoRoot, [switch]$VerifyRemoteOrigin) {
    $command = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) { throw 'Git baseline requires git on PATH.' }
    $directory = Get-Item -LiteralPath $RepoRoot -ErrorAction Stop
    if ($directory -isnot [IO.DirectoryInfo]) { throw 'Git baseline requires a repository directory.' }
    $scope = @('tools','gateway_bundle','.gitignore','.gitattributes')
    $git = @{
        Executable = $command.Source
        Options = @('-C',$directory.FullName,'--no-optional-locks','--literal-pathspecs',
            '-c','core.fsmonitor=false','-c','core.hooksPath=/dev/null','-c','core.quotePath=true')
        Environment = @{
            GIT_DIR=$null; GIT_WORK_TREE=$null; GIT_COMMON_DIR=$null; GIT_INDEX_FILE=$null
            GIT_OBJECT_DIRECTORY=$null; GIT_ALTERNATE_OBJECT_DIRECTORIES=$null
            GIT_CONFIG=$null; GIT_CONFIG_COUNT=$null; GIT_CONFIG_PARAMETERS=$null
            GIT_PREFIX=$null; GIT_NAMESPACE=$null; GIT_QUARANTINE_PATH=$null
            GIT_CEILING_DIRECTORIES=$directory.Parent.FullName
            GIT_TERMINAL_PROMPT='0'; GIT_OPTIONAL_LOCKS='0'; GIT_NO_REPLACE_OBJECTS='1'
            GIT_ALLOW_PROTOCOL=''; GIT_NO_LAZY_FETCH='1'
            GIT_TRACE='0'; GIT_TRACE_PACKET='0'; GIT_TRACE_CURL='0'; GIT_CURL_VERBOSE=$null
            GIT_TRACE2='0'; GIT_TRACE2_EVENT='0'; GIT_TRACE2_PERF='0'; GCM_TRACE=$null; GCM_TRACE_SECRETS=$null
        }
    }
    $top = Invoke-CnatBaselineGit $git 'verifying the repository root' @('rev-parse','--show-toplevel')
    if ([IO.Path]::GetFullPath($top).TrimEnd('\') -ine $directory.FullName.TrimEnd('\')) {
        throw 'Git baseline requires the root of the intended working tree.'
    }
    $head = Invoke-CnatBaselineGit $git 'resolving HEAD' @('rev-parse','--verify','HEAD^{commit}')
    if ($head -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw 'Git returned an invalid HEAD commit ID.' }

    # Status must inspect every scoped file and must not run external clean filters.
    $filters = Invoke-CnatBaselineGit $git 'checking configured Git filters' @(
        'config','--name-only','--get-regexp','^filter\..*\.(clean|process|required)$'
    ) -AllowNoMatches
    if ($filters) {
        foreach ($key in $filters -split '\r?\n') {
            if ($key -cnotmatch '^(filter\..+)\.(?:clean|process|required)$') {
                throw 'Git returned an unsupported filter configuration key.'
            }
            $filter = $Matches[1]
            $git.Options += @('-c',"$filter.clean=",'-c',"$filter.process=",'-c',"$filter.required=false")
        }
    }
    $index = Invoke-CnatBaselineGit $git 'checking scoped index entries' (@('ls-files','-v','--stage','--') + $scope)
    if ($index -cmatch '(?m)^(?:[a-zS] |[A-Z] 160000 )') {
        throw 'Git baseline cannot verify scoped submodules, skipped worktree entries, or assume-unchanged entries.'
    }
    $statusArgs = @('status','--porcelain=v1','--untracked-files=all','--ignore-submodules=none','--') + $scope
    $status = Invoke-CnatBaselineGit $git 'checking scoped worktree and index status' $statusArgs
    if ($status) { throw "Git baseline has staged, unstaged, or untracked paths:$([Environment]::NewLine)$status" }

    $headShort = $head.Substring(0,12)
    if (-not $VerifyRemoteOrigin) {
        return [pscustomobject]@{ GitBaseline='Clean'; LocalCommit=$headShort }
    }

    $origin = Invoke-CnatBaselineGit $git 'resolving configured origin' @('remote','get-url','origin')
    $uri = $null
    if ($origin -cmatch '^https://' -and [Uri]::TryCreate($origin,[UriKind]::Absolute,[ref]$uri) -and
        -not $uri.UserInfo -and -not $uri.Query -and -not $uri.Fragment) {
        $protocol = 'https'
    } elseif ($origin -match '^[a-z]:[\\/]' -and [IO.Directory]::Exists($origin)) {
        $protocol = 'file'
    } else {
        throw 'Git baseline origin must be a credential-free HTTPS URL or an absolute local directory.'
    }
    $objectFormat = Invoke-CnatBaselineGit $git 'reading the repository object format' @('rev-parse','--show-object-format')
    if ($objectFormat -cnotin 'sha1','sha256') { throw 'Git returned an unsupported object format.' }
    $objects = Invoke-CnatBaselineGit $git 'locating the local object database' @(
        'rev-parse','--path-format=absolute','--git-path','objects'
    )
    if (-not [IO.Path]::IsPathRooted($objects) -or -not [IO.Directory]::Exists($objects)) {
        throw 'Git returned an invalid local object database path.'
    }

    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    $temp = Join-Path $tempParent ('cnat-git-baseline-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        $null = Invoke-CnatBaselineGit $git 'initializing temporary object storage' @(
            'init','--bare','--quiet','--template=',"--object-format=$objectFormat",$temp
        )
        $remoteGit = @{
            Executable=$git.Executable
            Options=$git.Options + @("--git-dir=$temp",'-c','credential.interactive=false','-c','core.askPass=')
            Environment=$git.Environment.Clone()
        }
        $remoteGit.Environment['GIT_ASKPASS'] = $null
        $remoteGit.Environment['GCM_INTERACTIVE'] = 'Never'
        $remoteGit.Environment['GIT_ALLOW_PROTOCOL'] = $protocol
        $remoteGit.Environment['GIT_ALTERNATE_OBJECT_DIRECTORIES'] = $objects
        $remoteGit.Environment['GIT_CONFIG_COUNT'] = '1'
        $remoteGit.Environment['GIT_CONFIG_KEY_0'] = 'remote.origin.url'
        $remoteGit.Environment['GIT_CONFIG_VALUE_0'] = $origin

        $null = Invoke-CnatBaselineGit $remoteGit 'fetching origin/main into temporary storage' @(
            'fetch','--quiet','--no-tags','--no-recurse-submodules','--no-auto-gc',
            '--no-write-commit-graph','--refmap=','origin','refs/heads/main'
        ) 60
        $remote = Invoke-CnatBaselineGit $remoteGit 'resolving fetched origin/main' @('rev-parse','--verify','FETCH_HEAD^{commit}')
        if ($remote -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw 'Git returned an invalid origin/main commit ID.' }
        $remoteShort = $remote.Substring(0,12)
        if ($remote -cne $head) {
            $paths = Invoke-CnatBaselineGit $remoteGit 'comparing scoped commit trees' (
                @('diff','--name-status','--no-renames','--no-ext-diff','--no-textconv',$head,$remote,'--') + $scope
            )
            if (-not $paths) { $paths = '(no scoped paths differ)' }
            throw "Git baseline HEAD $headShort differs from origin/main $remoteShort.$([Environment]::NewLine)$paths"
        }
        $finalStatus = Invoke-CnatBaselineGit $git 'rechecking scoped worktree and index status' $statusArgs
        if ($finalStatus) { throw "Git baseline changed during the origin check:$([Environment]::NewLine)$finalStatus" }
        $finalHead = Invoke-CnatBaselineGit $git 'rechecking local HEAD' @('rev-parse','--verify','HEAD^{commit}')
        if ($finalHead -cne $head) { throw 'Local HEAD changed during the origin check. Run the check again.' }
        [pscustomobject]@{ GitBaseline='Aligned'; LocalCommit=$headShort; RemoteCommit=$remoteShort }
    } finally {
        $verifiedTemp = [IO.Path]::GetFullPath($temp)
        if ((Split-Path $verifiedTemp -Parent) -ieq $tempParent -and
            (Split-Path $verifiedTemp -Leaf) -cmatch '^cnat-git-baseline-[0-9a-f]{32}$') {
            Remove-Item -LiteralPath $verifiedTemp -Recurse -Force
        }
    }
}
