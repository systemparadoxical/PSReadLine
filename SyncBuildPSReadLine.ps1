#Requires -Version 7.4
<#
.SYNOPSIS
    Synchronize, build, deploy and publish the PSReadLine fork.
.DESCRIPTION
    Default: fetch origin and official upstream, preserve incoming customizations,
    consolidate local changes into one commit, build and smoke-test a detached
    copy, deploy it at a stable real directory, then push with an explicit lease.
    Stops on ambiguous remote divergence or Git conflicts. No automatic merge
    commits, no unqualified force pushes, no terminating running shells.
    Recovery refs and deployment audit are local. Never normalizes line endings.
    On dev, fetch and fast-forward only; require explicitly committed changes.
    Dev deployments and history are isolated from the stable module. No history
    rewrites on dev. Use -Launch to start an isolated interactive test shell.
    If synchronization changes this script, release locks and reinvoke the
    updated script with the original arguments before building or launching.
.PARAMETER Promote
    From dev, explicitly publish the currently deployed, reviewed development
    commit as one customization commit atop official upstream/master.
    Does not change either checkout or deploy the stable module. Requires a
    clean dev checkout, matching origin/dev and validated dev payload.
    Stops if master has independent changes or upstream advanced.
.PARAMETER Launch
    On dev, launch a fresh interactive pwsh with the development module and
    separate history after successful deployment. Does not load the user profile.
.PARAMETER NoPush
    Sync, build and deploy without publishing to origin.
.PARAMETER NoSync
    Offline local commit/build/deploy; implies NoPush. No upstream rebase.
.PARAMETER Clean
    Force a clean Release compilation even if the installed fingerprint matches.
.PARAMETER AcceptRemoteCommit
    Explicitly acknowledge the exact fetched origin commit after inspecting its
    changes. Permits replacing that remote patch with the local patch on divergence.
.PARAMETER AdoptExistingModule
    Permit replacement of an unmanaged flat PSReadLine module directory. Existing
    files are backed up; known legacy links to this checkout migrate automatically.
.PARAMETER Rollback
    Restore the previous installed payload without Git sync, build or push.
#>
[CmdletBinding()]
param(
    [switch] $Clean,
    [switch] $NoSync,
    [switch] $NoPush,
    [string] $AcceptRemoteCommit,
    [switch] $AdoptExistingModule,
    [switch] $Rollback,
    [switch] $Launch,
    [switch] $Promote,
    [Parameter(DontShow)]
    [ValidateRange(0, 3)]
    [int] $ReloadDepth = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OfficialRepoUrl = 'https://github.com/PowerShell/PSReadLine.git'
$LocalCommitMessage = 'LOCAL: PSReadLine customizations'
$RepoDir = $PSScriptRoot
$BuildDir = Join-Path $RepoDir 'bin/Release/PSReadLine'
$Manifest = Join-Path $BuildDir 'PSReadLine.psd1'
$RunId = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$MarkerName = '.psreadline-sync.json'
$RetiredPattern = '\.psrl-retired-[0-9a-f]{32}$'
$AuditPath = $null
$scriptPath = $PSCommandPath
$scriptHash = (Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash
$reloadArguments = @{} + $PSBoundParameters
$reload = $false

function Get-NormalizedPath
{
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    [IO.Path]::TrimEndingDirectorySeparator(
        [IO.Path]::GetFullPath($Path)
    )
}


function Invoke-Git
{
    param(
        [Parameter(ValueFromRemainingArguments)]
        [string[]] $Arguments
    )

    # Native stdout written from inside a PowerShell function becomes part of
    # that function's return value. Send it to the host instead so mutating Git
    # commands can never accidentally contaminate callers that return data.
    Write-SyncLog "git $($Arguments -join ' ')"
    & git -C $RepoDir @Arguments | Out-Host
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $exitCode."
    }
}


function Get-GitScalar
{
    param(
        [switch] $AllowEmpty,

        [Parameter(ValueFromRemainingArguments)]
        [string[]] $Arguments
    )

    $output = @(& git -C $RepoDir @Arguments)

    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }

    if ($output.Count -eq 0 -and $AllowEmpty) {
        return ''
    }

    if ($output.Count -ne 1) {
        throw "Expected one line from 'git $($Arguments -join ' ')'; got $($output.Count)."
    }

    return [string] $output[0]
}


function Get-GitLines
{
    param(
        [Parameter(ValueFromRemainingArguments)]
        [string[]] $Arguments
    )

    $output = @(& git -C $RepoDir @Arguments)

    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }

    $output
}


function Get-RemoteUrl
{
    param(
        [Parameter(Mandatory)]
        [string] $Remote
    )

    Get-GitScalar remote get-url $Remote
}


function Test-IsOfficialRepoUrl
{
    param(
        [Parameter(Mandatory)]
        [string] $Url
    )

    $normalized = $Url.Trim().TrimEnd('/') -replace '\.git$', ''

    return $normalized -match '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)(?i:PowerShell/PSReadLine)$'
}


function Ensure-UpstreamRemote
{
    $remotes = @(Get-GitLines remote)

    if ($remotes -contains 'upstream') {
        $url = Get-RemoteUrl upstream

        if (-not (Test-IsOfficialRepoUrl $url)) {
            throw "Remote 'upstream' exists but does not point to PowerShell/PSReadLine: $url"
        }

        return 'upstream'
    }

    Write-Host "Adding official remote 'upstream' -> $OfficialRepoUrl" -ForegroundColor Cyan
    Invoke-Git remote add upstream $OfficialRepoUrl
    return 'upstream'
}


function Get-LocalCommitCount
{
    param(
        [Parameter(Mandatory)]
        [string] $Upstream
    )

    # Do NOT index [0] here. A scalar string '1' indexed as [0] becomes the
    # character '1', and [int][char]'1' is 49. Ask me how we know.
    return [int](Get-GitScalar rev-list --count "$Upstream..HEAD")
}


function Get-WorkingTreeChanges
{
    @(Get-GitLines status --porcelain=v1 --untracked-files=all)
}


function Test-GitOperationInProgress
{
    $gitDir = Get-GitScalar rev-parse --git-dir

    if (-not [IO.Path]::IsPathFullyQualified($gitDir)) {
        $gitDir = Join-Path $RepoDir $gitDir
    }

    foreach ($name in @(
        'rebase-merge'
        'rebase-apply'
        'MERGE_HEAD'
        'CHERRY_PICK_HEAD'
        'REVERT_HEAD'
        'sequencer'
        'BISECT_START'
    )) {
        if (Test-Path -LiteralPath (Join-Path $gitDir $name)) {
            return $true
        }
    }

    return $false
}


function Save-WorkingTreeToLocalPatch
{
    param(
        [Parameter(Mandatory)]
        [string] $Upstream
    )

    $changes = @(Get-WorkingTreeChanges)

    if ($changes.Count -eq 0) {
        return
    }

    Write-Host
    Write-Host 'Folding working-tree changes into local patch...' -ForegroundColor Cyan

    $changes | ForEach-Object {
        Write-SyncLog "  $_"
    }

    $localCommitCount = Get-LocalCommitCount $Upstream

    Invoke-Git add --all
    & git -C $RepoDir diff --cached --quiet --
    if ($LASTEXITCODE -eq 0) { return }
    if ($LASTEXITCODE -ne 1) { throw 'Could not inspect staged changes.' }

    if ($localCommitCount -eq 0) {
        Invoke-Git -Arguments @('commit', '-m', $LocalCommitMessage)
    }
    else {
        # Amend the current tip first. If there are multiple local commits they
        # are collapsed, after rebasing, by Collapse-LocalCommits.
        Invoke-Git commit --amend --no-edit
    }
}


function Collapse-LocalCommits
{
    param(
        [Parameter(Mandatory)]
        [string] $Upstream
    )

    $count = Get-LocalCommitCount $Upstream

    if ($count -le 1) {
        return
    }

    Write-Host
    Write-Host "Collapsing $count local commits into one patch commit..." -ForegroundColor Cyan

    # After a successful rebase, Upstream is an ancestor of HEAD. A soft reset
    # keeps the combined local diff staged while discarding the local commit
    # boundaries, then we recreate exactly one customization commit.
    Invoke-Git reset --soft $Upstream
    & git -C $RepoDir diff --cached --quiet --
    if ($LASTEXITCODE -eq 0) { return }
    if ($LASTEXITCODE -ne 1) { throw 'Could not inspect squashed changes.' }
    Invoke-Git -Arguments @('commit', '-m', $LocalCommitMessage)
}


function Get-UserModuleRoot
{
    $homePath = Get-NormalizedPath $HOME
    $comparison = if ($IsWindows) {
        [StringComparison]::OrdinalIgnoreCase
    }
    else {
        [StringComparison]::Ordinal
    }

    # Prefer the user's actual PSModulePath instead of guessing from $PROFILE.
    # On Linux this normally finds ~/.local/share/powershell/Modules.
    foreach ($candidate in $env:PSModulePath -split [IO.Path]::PathSeparator) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        try {
            $full = Get-NormalizedPath $candidate
            $prefix = $homePath + [IO.Path]::DirectorySeparatorChar

            if (
                [string]::Equals($full, $homePath, $comparison) -or
                $full.StartsWith($prefix, $comparison)
            ) {
                return $full
            }
        }
        catch {
        }
    }

    if ($IsWindows) {
        $documents = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
        return Join-Path $documents 'PowerShell/Modules'
    }

    return Join-Path $HOME '.local/share/powershell/Modules'
}


function Test-PathInPSModulePath
{
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $wanted = Get-NormalizedPath $Path
    $comparison = if ($IsWindows) {
        [StringComparison]::OrdinalIgnoreCase
    }
    else {
        [StringComparison]::Ordinal
    }

    foreach ($candidate in $env:PSModulePath -split [IO.Path]::PathSeparator) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        try {
            if ([string]::Equals((Get-NormalizedPath $candidate), $wanted, $comparison)) {
                return $true
            }
        }
        catch {
        }
    }

    return $false
}


function Select-DotnetHost
{
    # global.json resolution is relative to the current directory, so call this
    # while RepoDir is current.

    $candidates = [Collections.Generic.List[string]]::new()

    foreach ($command in @(Get-Command dotnet -CommandType Application -All -ErrorAction Ignore)) {
        if ($command.Source) {
            $candidates.Add($command.Source)
        }
    }

    if ($env:DOTNET_ROOT) {
        $candidates.Add((Join-Path $env:DOTNET_ROOT $(if ($IsWindows) { 'dotnet.exe' } else { 'dotnet' })))
    }

    $candidates.Add((Join-Path $HOME $(if ($IsWindows) { '.dotnet/dotnet.exe' } else { '.dotnet/dotnet' })))

    if ($IsWindows) {
        if ($env:ProgramFiles) {
            $candidates.Add((Join-Path $env:ProgramFiles 'dotnet/dotnet.exe'))
        }

        if ($env:LOCALAPPDATA) {
            $candidates.Add((Join-Path $env:LOCALAPPDATA 'Microsoft/dotnet/dotnet.exe'))
        }
    }

    $seen = [Collections.Generic.HashSet[string]]::new(
        $IsWindows ? [StringComparer]::OrdinalIgnoreCase : [StringComparer]::Ordinal)

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        $candidate = Get-NormalizedPath $candidate

        if (-not $seen.Add($candidate)) {
            continue
        }

        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            continue
        }

        $version = @(& $candidate --version 2>$null)

        if ($LASTEXITCODE -ne 0 -or $version.Count -eq 0) {
            continue
        }

        $version = ([string] $version[0]).Trim()

        if (-not $version) {
            continue
        }

        $dotnetDir = Split-Path -Parent $candidate
        $wantedDir = Get-NormalizedPath $dotnetDir
        $comparison = if ($IsWindows) {
            [StringComparison]::OrdinalIgnoreCase
        }
        else {
            [StringComparison]::Ordinal
        }

        $remainingPath = @(
            $env:PATH -split [IO.Path]::PathSeparator |
                Where-Object {
                    if ([string]::IsNullOrWhiteSpace($_)) {
                        return $false
                    }

                    try {
                        -not [string]::Equals(
                            (Get-NormalizedPath $_),
                            $wantedDir,
                            $comparison
                        )
                    }
                    catch {
                        $true
                    }
                }
        )

        $env:PATH = @($dotnetDir; $remainingPath) -join [IO.Path]::PathSeparator

        Write-Host
        Write-Host "Using .NET SDK $version" -ForegroundColor Green
        Write-Host "  $candidate"
        return [pscustomobject]@{ Path = $candidate; Version = $version }
    }

    throw "No dotnet installation could satisfy '$RepoDir/global.json'."
}


function Ensure-InvokeBuild
{
    if (Get-Module InvokeBuild -ListAvailable) {
        return
    }

    Write-Host 'Installing InvokeBuild...' -ForegroundColor Cyan

    if (Get-Command Install-PSResource -ErrorAction Ignore) {
        $gallery = Get-PSResourceRepository |
            Where-Object Name -EQ 'PSGallery' |
            Select-Object -First 1

        if (-not $gallery) {
            Register-PSResourceRepository -PSGallery
        }

        Install-PSResource InvokeBuild `
            -Repository PSGallery `
            -Scope CurrentUser `
            -TrustRepository

        return
    }

    if (Get-Command Install-Module -ErrorAction Ignore) {
        Install-Module InvokeBuild `
            -Repository PSGallery `
            -Scope CurrentUser `
            -Force

        return
    }

    throw 'Neither Install-PSResource nor Install-Module is available to install InvokeBuild.'
}


function Write-SyncLog {
    param([string] $Message)
    Write-Host $Message -ForegroundColor Cyan
    if ($AuditPath) {
        [IO.File]::AppendAllText($AuditPath, "$( [DateTime]::UtcNow.ToString('o') ) [$RunId] $Message`n")
    }
}

function Get-OptionalRef([string] $Ref) {
    $value = @(& git -C $RepoDir rev-parse --verify --quiet $Ref 2>$null)
    if ($LASTEXITCODE -eq 1) { return '' }
    if ($LASTEXITCODE -ne 0 -or $value.Count -ne 1) { throw "Cannot resolve $Ref" }
    return [string]$value[0]
}

function Test-Ancestor([string] $Ancestor, [string] $Descendant) {
    & git -C $RepoDir merge-base --is-ancestor $Ancestor $Descendant
    switch ($LASTEXITCODE) {
        0 { return $true }
        1 { return $false }
        default { throw "Cannot compare $Ancestor and $Descendant" }
    }
}

function Save-RecoveryRef([string] $Label, [string] $Commit) {
    $ref = "refs/psreadline-sync/recovery/$RunId-$Label"
    Invoke-Git update-ref $ref $Commit
    Write-SyncLog "Recovery ref: $ref -> $Commit"
}

function Assert-ForkRemote {
    # Validate the actual push URL too: pushurl can differ from the fetch URL.
    $fetchUrls = @(Get-GitLines remote get-url --all origin)
    $pushUrls = @(Get-GitLines remote get-url --all --push origin)
    if ($fetchUrls.Count -ne 1 -or $pushUrls.Count -ne 1) { throw 'Expected exactly one origin fetch URL and one push URL.' }
    foreach ($url in @($fetchUrls + $pushUrls)) {
        if ($url.TrimEnd('/') -notmatch '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)(?i:systemparadoxical/PSReadLine)(?:\.git)?$') {
            throw "Refusing to publish to unexpected origin URL: $url"
        }
    }
}

function Publish-DevToStable {
    if ($Branch -cne 'dev') { throw 'Promotion is only supported from dev.' }
    if (Test-GitOperationInProgress) { throw 'Resolve the Git operation before promotion.' }
    if (@(Get-WorkingTreeChanges).Count) { throw 'Promotion requires a clean dev checkout.' }
    Assert-ForkRemote
    $null = Ensure-UpstreamRemote
    Invoke-Git fetch --prune upstream
    Invoke-Git fetch --no-tags origin '+refs/heads/dev:refs/remotes/origin/dev' '+refs/heads/master:refs/remotes/origin/master'
    $head = Get-GitScalar rev-parse HEAD
    $remoteDev = Get-GitScalar rev-parse refs/remotes/origin/dev
    $stable = Get-GitScalar rev-parse refs/remotes/origin/master
    $upstream = Get-GitScalar rev-parse refs/remotes/upstream/master
    if ($head -cne $remoteDev) { throw 'Dev checkout differs from origin/dev. Sync, build and test before promoting.' }
    Assert-InstallDirectory
    $meta = Read-DeploymentMarker $InstallDir
    if (-not $meta -or $meta.Commit -cne $head -or -not (Test-PayloadHashes $InstallDir $meta.Hashes)) {
        throw 'The installed dev payload does not match HEAD. Build and test it before promoting.'
    }

    $devTree = Get-GitScalar rev-parse "$head^{tree}"
    $stableTree = Get-GitScalar rev-parse "$stable^{tree}"
    if ($devTree -ceq $stableTree) {
        Write-SyncLog "Already promoted: dev=$head; master=$stable; tree=$devTree"
        return
    }

    # Never rebase a reviewed snapshot during promotion. A new upstream
    # revision must first be integrated into dev, built and tested.
    if (-not (Test-Ancestor $upstream $head)) {
        throw 'Dev is missing current upstream/master. Integrate upstream and retest before promotion.'
    }
    if ($stable -cne $upstream) {
        $parents = (Get-GitScalar -Arguments @('rev-list', '--parents', '-n', '1', $stable)) -split ' '
        if ($parents.Count -ne 2 -or -not (Test-Ancestor $parents[1] $upstream) -or
            (Get-GitScalar -Arguments @('log', '-1', '--format=%s', $stable)) -cne $LocalCommitMessage) {
            throw 'Master is not a recognized single customization commit. Reconcile manually.'
        }
    }

    if (-not (Test-Ancestor $stable $head)) {
        # After a squash promotion, master is intentionally not an ancestor
        # of dev. Its recorded source must still be in dev history AND have
        # exactly the same tree; an amended master with independent changes
        # must never be silently overwritten.
        $trailers = @(Get-GitLines -Arguments @('log', '-1', '--format=%(trailers:key=Promoted-Dev,valueonly)', $stable) |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($trailers.Count -ne 1 -or $trailers[0] -cnotmatch '^[0-9a-f]{40}$') {
            throw 'Master is not an ancestor of dev and has no valid promotion provenance. Reconcile manually.'
        }
        $previousDev = $trailers[0]
        if (-not (Test-Ancestor $previousDev $head) -or
            (Get-GitScalar rev-parse "$previousDev^{tree}") -cne $stableTree) {
            throw 'Master has independent changes or dev lost the previous promotion. Reconcile and retest.'
        }
    }

    if ((Get-GitScalar branch --show-current) -cne 'dev' -or
        (Get-GitScalar rev-parse HEAD) -cne $head -or @(Get-WorkingTreeChanges).Count) {
        throw 'Source changed during promotion.'
    }
    # Construct a new commit without checking out or resetting master.
    # The commit points to the exact tested dev tree, not a merge result.
    Save-RecoveryRef 'pre-promotion-master' $stable
    Save-RecoveryRef 'promotion-dev' $head
    $promoted = Get-GitScalar -Arguments @('commit-tree', $devTree, '-p', $upstream, '-m', $LocalCommitMessage, '-m', "Promoted-Dev: $head")
    if ((Get-GitScalar rev-parse "$promoted^{tree}") -cne $devTree) { throw 'Promotion tree verification failed.' }
    Save-RecoveryRef 'promotion-candidate' $promoted
    # Check both remote tips again; the actual master write uses an exact lease.
    $actualDev = ((Get-GitScalar ls-remote --exit-code origin refs/heads/dev) -split '\s+')[0]
    if ($actualDev -cne $head) { throw 'Remote dev advanced during promotion. Sync and review again.' }
    Write-SyncLog "PROMOTION: dev=$head; old-master=$stable; new-master=$promoted; upstream=$upstream; tree=$devTree"
    Invoke-Git push --no-follow-tags "--force-with-lease=refs/heads/master:$stable" origin "${promoted}:refs/heads/master"
    $actualMaster = ((Get-GitScalar ls-remote --exit-code origin refs/heads/master) -split '\s+')[0]
    if ($actualMaster -cne $promoted) { throw "Master changed after promotion: $actualMaster" }
    Write-SyncLog 'Promotion published. Dev history and both local checkouts unchanged.'
    Write-Host 'Run SyncBuildPSReadLine.ps1 from the master worktree to install stable.'
}

function Sync-DevRepository {
    if (Test-GitOperationInProgress) { throw 'Git operation already in progress.' }
    if ((Get-GitScalar branch --show-current) -cne 'dev') { throw 'Expected dev branch.' }
    if (@(Get-WorkingTreeChanges).Count) { throw 'Dev has uncommitted changes. Commit explicitly before building; no automatic staging or amend.' }
    Assert-ForkRemote
    if (-not $NoSync) {
        $null = Ensure-UpstreamRemote
        Invoke-Git fetch --prune upstream
        Invoke-Git fetch --no-tags origin '+refs/heads/dev:refs/remotes/origin/dev'
        $remote = Get-OptionalRef 'refs/remotes/origin/dev'
        if (-not $remote) { throw 'origin/dev is missing.' }
        if (Test-Ancestor HEAD $remote) {
            Invoke-Git merge --ff-only $remote
        } elseif (-not (Test-Ancestor $remote HEAD)) {
            throw 'Dev has diverged from origin/dev. Reconcile manually; no automatic rebase or merge.'
        }
    } else {
        $remote = Get-OptionalRef 'refs/remotes/origin/dev'
    }
    $upstream = Get-OptionalRef 'refs/remotes/upstream/master'
    $head = Get-GitScalar rev-parse HEAD
    Write-SyncLog "Development source: $head; observed upstream: $upstream; origin/dev: $remote"
    return [pscustomobject]@{ Head = $head; Upstream = $upstream; Remote = $remote }
}

function Sync-Repository {
    if (Test-GitOperationInProgress) { throw 'Git operation already in progress; resolve or abort it first.' }
    if ((Get-GitScalar -AllowEmpty branch --show-current) -cne 'master') {
        throw 'This script manages master only. Switch to master before running it.'
    }
    Assert-ForkRemote
    Invoke-Git config --local core.autocrlf false
    Invoke-Git config --local rerere.enabled true
    Invoke-Git config --local rerere.autoupdate true
    # Refuse accidental merge commits when the user invokes ordinary git pull.
    Invoke-Git config --local pull.ff only
    $null = Ensure-UpstreamRemote
    $remoteRef = 'refs/remotes/origin/master'
    $anchorRef = 'refs/psreadline-sync/integrated-origin'
    $preparedRef = 'refs/psreadline-sync/prepared-head'
    $oldTracking = Get-OptionalRef $remoteRef
    $anchor = Get-OptionalRef $anchorRef
    $prepared = Get-OptionalRef $preparedRef
    $head = Get-GitScalar rev-parse HEAD
    if (-not $NoSync) {
        Write-SyncLog 'Fetching official upstream and origin/master...'
        Invoke-Git fetch --prune upstream
        Invoke-Git fetch --prune --no-tags origin '+refs/heads/master:refs/remotes/origin/master'
    }
    $upstream = Get-OptionalRef 'refs/remotes/upstream/master'
    if (-not $upstream) { throw 'No upstream/master available; run once without -NoSync.' }
    $remote = Get-OptionalRef $remoteRef
    if (-not $NoSync -and -not $remote) { throw 'origin/master is missing.' }
    $dirty = @(Get-WorkingTreeChanges).Count -gt 0
    $offlineTrusted = $anchor -and $prepared -and (Test-Ancestor $prepared $head)
    if (-not $NoSync) {
        if ($AcceptRemoteCommit -and $AcceptRemoteCommit -cne $remote) {
            throw "-AcceptRemoteCommit must match the exact fetched origin SHA: $remote"
        }
        if (Test-Ancestor $remote $head) {
            Write-SyncLog 'Origin commit already incorporated in local history.'
        }
        elseif ((Test-Ancestor $head $remote) -or ($head -eq $anchor -and $anchor) -or ($head -eq $oldTracking -and $oldTracking)) {
            if ($dirty) { throw 'Origin changed while local edits exist. Commit/back up those edits and reconcile; no automatic reset.' }
            Save-RecoveryRef 'before-origin-update' $head
            Write-SyncLog "Adopting remote customization $remote (clean checkout with no separate local patch)."
            # --keep refuses to overwrite local changes; no reset --hard.
            Invoke-Git reset --keep $remote
            $head = Get-GitScalar rev-parse HEAD
        }
        elseif (Test-Ancestor $remote $upstream) {
            Write-SyncLog 'Origin contains only official history; local customization is preserved.'
        }
        elseif ($anchor -and $remote -eq $anchor -and $prepared -and (Test-Ancestor $prepared $head)) {
            Write-SyncLog 'Origin is unchanged since the previously integrated revision; continuing local rewrite.'
        }
        elseif ($AcceptRemoteCommit -ceq $remote) {
            Save-RecoveryRef 'acknowledged-origin' $remote
            Write-SyncLog "EXPLICIT ACKNOWLEDGMENT: replacing divergent origin commit $remote."
        }
        else {
            $remoteBase = Get-GitScalar merge-base $upstream $remote
            $localBase = Get-GitScalar merge-base $upstream HEAD
            throw @"
Origin has a divergent customization; refusing to overwrite it.
Local HEAD: $head
Origin:     $remote
Inspect: git range-diff '$remoteBase..$remote' '$localBase..HEAD'
Integrate the changes manually, or if the local patch already includes everything
and you deliberately want to replace origin, rerun with -AcceptRemoteCommit $remote.
"@
        }
        # Record the integrated baseline BEFORE rewriting it locally. A failed
        # build/push can be retried without mistaking our own rewrite for new work.
        Invoke-Git update-ref $anchorRef $remote
        Invoke-Git update-ref $preparedRef $head
    }
    if (@(Get-WorkingTreeChanges).Count -gt 0) {
        Save-RecoveryRef 'before-commit' (Get-GitScalar rev-parse HEAD)
        Save-WorkingTreeToLocalPatch $upstream
        if (-not $NoSync -or $offlineTrusted) {
            Invoke-Git update-ref $preparedRef (Get-GitScalar rev-parse HEAD)
        }
    }
    if (-not $NoSync) {
        if (-not (Test-Ancestor $upstream HEAD)) {
            Save-RecoveryRef 'before-rebase' (Get-GitScalar rev-parse HEAD)
            if ((Get-LocalCommitCount $upstream) -eq 0) {
                Invoke-Git merge --ff-only $upstream
            } else {
                Write-SyncLog "Rebasing customization onto $upstream..."
                Invoke-Git rebase --no-autostash --no-autosquash --no-update-refs $upstream
            }
            Invoke-Git update-ref $preparedRef (Get-GitScalar rev-parse HEAD)
        }
        if ((Get-LocalCommitCount $upstream) -gt 1) {
            Save-RecoveryRef 'before-squash' (Get-GitScalar rev-parse HEAD)
            Collapse-LocalCommits $upstream
        }
        if (-not (Test-Ancestor $upstream HEAD) -or (Get-LocalCommitCount $upstream) -gt 1) {
            throw 'Upstream + at most one customization invariant failed.'
        }
    } elseif (Test-Ancestor $upstream HEAD) {
        if ((Get-LocalCommitCount $upstream) -gt 1) {
            Save-RecoveryRef 'before-squash' (Get-GitScalar rev-parse HEAD)
            Collapse-LocalCommits $upstream
        }
    }
    $head = Get-GitScalar rev-parse HEAD
    # Offline mode must not certify an unrelated new HEAD as integrated.
    if (-not $NoSync -or $offlineTrusted) {
        Invoke-Git update-ref $preparedRef $head
    }
    if (@(Get-WorkingTreeChanges).Count) { throw 'Working tree is not clean after sync.' }
    Write-SyncLog "Source commit: $head; official upstream: $upstream; origin lease: $remote"
    return [pscustomobject]@{ Head = $head; Upstream = $upstream; Remote = $remote }
}

function Publish-Fork($Sync) {
    if ($NoSync -or $NoPush) { Write-SyncLog 'Push disabled.'; return }
    if ((Get-GitScalar rev-parse HEAD) -ne $Sync.Head -or @(Get-WorkingTreeChanges).Count) {
        throw 'Source changed during build; refusing to push.'
    }
    Assert-ForkRemote
    if ((Get-GitScalar branch --show-current) -cne $Branch) { throw 'Branch changed during build; refusing to push.' }
    if ($Branch -eq 'dev') {
        if (-not (Test-Ancestor $Sync.Remote $Sync.Head)) { throw 'Dev push would not be a fast-forward.' }
        if ($Sync.Head -ne $Sync.Remote) {
            Invoke-Git push --no-follow-tags origin "$($Sync.Head):refs/heads/dev"
        }
        Write-SyncLog 'Dev publish complete; master unchanged.'
        return
    }
    if ($Sync.Head -ne $Sync.Remote) {
        Write-SyncLog "Publishing $($Sync.Head) with explicit lease $($Sync.Remote)..."
        Invoke-Git push --no-follow-tags "--force-with-lease=refs/heads/master:$($Sync.Remote)" origin "$($Sync.Head):refs/heads/master"
    } else {
        $line = Get-GitScalar ls-remote --exit-code origin refs/heads/master
        $actual = ($line -split '\s+')[0]
        if ($actual -ne $Sync.Remote) { throw "Origin changed during build: $actual. Rerun to reconcile." }
        Write-SyncLog 'Fork already synchronized.'
    }
    Invoke-Git update-ref 'refs/psreadline-sync/integrated-origin' $Sync.Head
    Invoke-Git update-ref 'refs/psreadline-sync/prepared-head' $Sync.Head
}

# The current PSReadLine Release layout is flat. Refuse unknown subdirectories
# rather than silently deleting or adopting another module's versioned layout.
function Get-PayloadFiles([string] $Directory) {
    $items = @(Get-ChildItem -LiteralPath $Directory -Force)
    if (@($items | Where-Object { $_.PSIsContainer -or $_.LinkType }).Count) {
        throw "Unexpected directory or link in flat module layout: $Directory"
    }
    $items | Where-Object {
        $_.Name -ne $MarkerName -and $_.Name -notmatch $RetiredPattern -and
        $_.Name -notmatch '\.old\.[0-9a-f]{32}$'
    }
}

function Get-PayloadHashes([string] $Directory) {
    $result = [ordered]@{}
    foreach ($file in @(Get-PayloadFiles $Directory | Sort-Object Name)) {
        $result[$file.Name] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return $result
}

function Test-PayloadHashes([string] $Directory, $Hashes) {
    try {
        $actual = Get-PayloadHashes $Directory
        if ($actual.Count -ne $Hashes.Count) { return $false }
        foreach ($name in $Hashes.Keys) {
            if (-not $actual.Contains($name) -or $actual[$name] -ne $Hashes[$name]) { return $false }
        }
        return $true
    } catch { return $false }
}

function Read-DeploymentMarker([string] $Directory) {
    $path = Join-Path $Directory $MarkerName
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable)
    }
    return $null
}

function Copy-Payload([string] $Source, [string] $Destination) {
    [IO.Directory]::CreateDirectory($Destination) | Out-Null
    foreach ($file in @(Get-PayloadFiles $Source)) {
        Copy-Item -LiteralPath $file.FullName -Destination $Destination
    }
    $marker = Join-Path $Source $MarkerName
    if (Test-Path -LiteralPath $marker -PathType Leaf) { Copy-Item -LiteralPath $marker -Destination $Destination }
    if (-not (Test-PayloadHashes $Destination (Get-PayloadHashes $Source))) { throw "Copy verification failed: $Destination" }
}

function Remove-RetiredFiles([string] $Directory, [switch] $Legacy) {
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -File -Force | Where-Object { -not $_.LinkType -and ($_.Name -match $RetiredPattern -or ($Legacy -and $_.Name -match '\.dll\.old\.[0-9a-f]{32}$')) })) {
        try {
            [IO.File]::Delete($file.FullName)
            Write-SyncLog "Collected retired file: $($file.FullName)"
        } catch {
            Write-SyncLog "Retaining retired file (in use or inaccessible): $($file.FullName)"
        }
    }
}

function Get-NewStage([string] $Name) {
    $path = Join-Path $StateDir "$Name-$RunId-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    [IO.Directory]::CreateDirectory($path) | Out-Null
    return $path
}

function Test-ModuleImport([string] $Directory) {
    $manifestPath = Join-Path $Directory 'PSReadLine.psd1'
    foreach ($name in 'PSReadLine.psd1','PSReadLine.psm1','Microsoft.PowerShell.PSReadLine.dll','Microsoft.PowerShell.Pager.dll') {
        if (-not (Test-Path -LiteralPath (Join-Path $Directory $name) -PathType Leaf)) { throw "Missing module file: $name" }
    }
    $exe = (Get-Process -Id $PID).Path
    $old = $env:PSRL_SYNC_TEST_MANIFEST
    try {
        $env:PSRL_SYNC_TEST_MANIFEST = $manifestPath
        & $exe -NoProfile -NonInteractive -Command @'
$ErrorActionPreference = 'Stop'
try {
    $p = $env:PSRL_SYNC_TEST_MANIFEST
    Import-Module -Name $p -Force -ErrorAction Stop
    $expected = [IO.Path]::GetFullPath((Join-Path (Split-Path $p) 'Microsoft.PowerShell.PSReadLine.dll'))
    $actual = [Microsoft.PowerShell.PSConsoleReadLine].Assembly.Location
    if ($actual -ne $expected) { throw "Wrong assembly: $actual; expected $expected" }
    exit 0
} catch { Write-Error $_ -ErrorAction Continue; exit 1 }
'@ | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "Module import smoke test failed: $Directory" }
    } finally { $env:PSRL_SYNC_TEST_MANIFEST = $old }
}

function Migrate-LegacyLink {
    $existing = Get-Item -LiteralPath $InstallDir -Force -ErrorAction Ignore
    if (-not $existing -or -not $existing.LinkType) { return }
    if ($existing.LinkType -notin 'SymbolicLink','Junction') { throw "Unsupported installation link: $InstallDir" }
    $targets = @($existing.Target)
    if ($targets.Count -ne 1 -or -not $targets[0]) { throw "Cannot determine legacy link target: $InstallDir" }
    $target = [string]$targets[0]
    if (-not [IO.Path]::IsPathFullyQualified($target)) { $target = Join-Path $UserModulesDir $target }
    $comparison = $IsWindows ? [StringComparison]::OrdinalIgnoreCase : [StringComparison]::Ordinal
    if (-not [string]::Equals((Get-NormalizedPath $target), (Get-NormalizedPath $BuildDir), $comparison)) {
        throw "Refusing to replace unrelated module link: $InstallDir -> $target"
    }
    $stage = Get-NewStage 'legacy'
    if (Test-Path -LiteralPath $BuildDir -PathType Container) {
        Copy-Payload $BuildDir $stage
    }
    # Store migration marker before replacing the link so later runs know this
    # is a managed installation, even if the subsequent compilation fails.
    $meta = @{ Schema = 1; Fingerprint = 'legacy'; Commit = 'unknown'; Hashes = (Get-PayloadHashes $stage) }
    $meta | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $stage $MarkerName) -Encoding utf8
    Write-SyncLog "Migrating legacy link $InstallDir -> $BuildDir to an independent copy."
    $linkType = $existing.LinkType
    # Directory.Delete without recursion removes a directory symlink/junction,
    # not the directory it refers to. Never use recursive deletion here.
    @{ Run = $RunId; Operation = 'migrate-legacy-link'; Install = $InstallDir; Target = $target; Stage = $stage } |
        ConvertTo-Json | Set-Content -LiteralPath $JournalPath -Encoding utf8
    [IO.Directory]::Delete($InstallDir, $false)
    try { [IO.Directory]::Move($stage, $InstallDir) }
    catch {
        New-Item -ItemType $linkType -Path $InstallDir -Target $target | Out-Null
        Remove-Item -LiteralPath $JournalPath -Force
        throw
    }
    Remove-Item -LiteralPath $JournalPath -Force
}

function Assert-InstallDirectory {
    $item = Get-Item -LiteralPath $InstallDir -Force -ErrorAction Ignore
    if (-not $item) { return }
    if (-not $item.PSIsContainer -or $item.LinkType) { throw "Unexpected install path: $InstallDir" }
    $null = @(Get-PayloadFiles $InstallDir)
    if (-not (Read-DeploymentMarker $InstallDir) -and -not $AdoptExistingModule) {
        throw "Unmanaged PSReadLine directory: $InstallDir. Use -AdoptExistingModule to back it up and replace it."
    }
}

function Install-Payload([string] $Stage) {
    $metadata = Read-DeploymentMarker $Stage
    if (-not $metadata -or -not (Test-PayloadHashes $Stage $metadata.Hashes)) { throw 'Staged payload failed hash validation.' }
    Assert-InstallDirectory
    $createdInstall = -not (Test-Path -LiteralPath $InstallDir)
    [IO.Directory]::CreateDirectory($InstallDir) | Out-Null
    $snapshot = Get-NewStage 'previous'
    Copy-Payload $InstallDir $snapshot
    $snapshotFiles = @(Get-PayloadFiles $snapshot)
    $snapshotMeta = Read-DeploymentMarker $snapshot
    if ($snapshotFiles.Count -and (-not $snapshotMeta -or -not (Test-PayloadHashes $snapshot $snapshotMeta.Hashes))) {
        @{ Schema = 1; Fingerprint = 'adopted'; Commit = 'unknown'; Hashes = (Get-PayloadHashes $snapshot) } |
            ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $snapshot $MarkerName) -Encoding utf8
    }
    $retired = [Collections.Generic.List[object]]::new()
    $installed = [Collections.Generic.List[string]]::new()
    $oldFiles = @((Get-PayloadFiles $InstallDir) | Sort-Object @{ Expression = { $_.Name -ne 'PSReadLine.psd1' } },Name)
    $oldMarker = Get-Item -LiteralPath (Join-Path $InstallDir $MarkerName) -Force -ErrorAction Ignore
    if ($oldMarker) { $oldFiles += $oldMarker }
    $newFiles = @((Get-PayloadFiles $Stage) | Sort-Object @{ Expression = { $_.Name -eq 'PSReadLine.psd1' } },Name)
    $newFiles += Get-Item -LiteralPath (Join-Path $Stage $MarkerName)
    # Persistent recovery information remains if the process is killed or if
    # restoring renamed files fails. Stage/snapshot are not deleted on failure.
    $plan = @(
        foreach ($file in $oldFiles) {
            @{ Original = $file.FullName; Retired = "$($file.FullName).psrl-retired-$([guid]::NewGuid().ToString('N'))" }
        }
    )
    $journal = @{ Run = $RunId; Install = $InstallDir; Snapshot = $snapshot; Stage = $Stage; Renames = $plan }
    $journal | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $JournalPath -Encoding utf8
    Write-SyncLog "Deploying $($metadata.Commit) into $InstallDir; recovery snapshot: $snapshot"
    try {
        # Retire old files by rename, including loaded DLLs. Manifest removed
        # first and installed last to minimize partially discoverable modules.
        foreach ($op in $plan) {
            [IO.File]::Move($op.Original, $op.Retired)
            $retired.Add($op)
            Write-SyncLog "Retired $($op.Original) -> $($op.Retired)"
        }
        foreach ($file in $newFiles) {
            $destination = Join-Path $InstallDir $file.Name
            [IO.File]::Move($file.FullName, $destination)
            $installed.Add($destination)
        }
        if (-not (Test-PayloadHashes $InstallDir $metadata.Hashes)) { throw 'Installed payload failed hash verification.' }
        # Smoke-test the installed path too, in a separate process.
        Test-ModuleImport $InstallDir
    } catch {
        $failure = $_
        $restored = $true
        foreach ($path in $installed) {
            try { [IO.File]::Move($path, "$path.psrl-retired-$([guid]::NewGuid().ToString('N'))") }
            catch { $restored = $false; Write-Warning "Could not retire failed deployment file $path : $_" }
        }
        for ($i = $retired.Count - 1; $i -ge 0; $i--) {
            try { [IO.File]::Move($retired[$i].Retired, $retired[$i].Original) }
            catch { $restored = $false; Write-Warning "Could not restore $($retired[$i].Original): $_" }
        }
        if ($restored) {
            Remove-Item -LiteralPath $JournalPath -Force
            if ($createdInstall) {
                Remove-RetiredFiles $InstallDir
                if (@(Get-ChildItem -LiteralPath $InstallDir -Force).Count -eq 0) {
                    [IO.Directory]::Delete($InstallDir, $false)
                }
            }
        }
        throw "Deployment failed: $failure. Rollback restored: $restored. Snapshot: $snapshot"
    }
    # Preserve exactly one complete previous payload for explicit rollback.
    # Loaded retired files are separate from this snapshot.
    if ($snapshotFiles.Count) {
        $oldRollback = Join-Path $StateDir "superseded-$RunId"
        if (Test-Path -LiteralPath $RollbackDir) { [IO.Directory]::Move($RollbackDir, $oldRollback) }
        [IO.Directory]::Move($snapshot, $RollbackDir)
        if (Test-Path -LiteralPath $oldRollback) { Remove-Item -LiteralPath $oldRollback -Recurse -Force }
    } else { Remove-Item -LiteralPath $snapshot -Recurse -Force }
    Remove-Item -LiteralPath $JournalPath -Force
    Remove-Item -LiteralPath $Stage -Recurse -Force
    Remove-RetiredFiles $InstallDir
}

function Build-Release($Sdk) {
    $helperPath = Get-NormalizedPath (Join-Path $RepoDir 'tools/helper.psm1')
    Get-Module | Where-Object { $_.Path -and (Get-NormalizedPath $_.Path) -eq $helperPath } | Remove-Module -Force
    Ensure-InvokeBuild
    ./build.ps1 -Bootstrap | Out-Host
    # In the legacy symlink deployment, Windows may still have the original
    # layout DLLs mapped. Retire those names before running LayoutModule.
    # The compiler's own publish directory is separate and was never installed.
    Remove-RetiredFiles $BuildDir -Legacy
    if ($IsWindows -and (Test-Path -LiteralPath $BuildDir -PathType Container)) {
        foreach ($file in @(Get-PayloadFiles $BuildDir | Where-Object Extension -EQ '.dll')) {
            $retired = "$($file.FullName).psrl-retired-$([guid]::NewGuid().ToString('N'))"
            [IO.File]::Move($file.FullName, $retired)
            Write-SyncLog "Retired legacy build DLL $($file.FullName) -> $retired"
        }
    }
    # A changed commit or SDK must never reuse the previous commit's compiler
    # output merely because checkout timestamps happen to match.
    Write-SyncLog 'Cleaning and compiling Release project output...'
    & $Sdk.Path clean -c Release './PSReadLine/PSReadLine.csproj' | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'dotnet clean failed.' }
    & $Sdk.Path publish -c Release './PSReadLine/PSReadLine.csproj' | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'dotnet publish failed.' }
    # Build the module layout, not ZipRelease: a legacy in-use DLL renamed in
    # this directory must not accidentally be included in a release archive.
    Import-Module InvokeBuild -ErrorAction Stop
    Invoke-Build -Task LayoutModule -File (Join-Path $RepoDir 'PSReadLine.build.ps1') -Configuration Release | Out-Host
    if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) { throw "Missing build output: $Manifest" }
    Remove-RetiredFiles $BuildDir -Legacy
}

function Start-DevShell {
    $manifestPath = Join-Path $InstallDir 'PSReadLine.psd1'
    $historyPath = Join-Path $StateDir 'history.txt'
    $exe = (Get-Process -Id $PID).Path
    $oldManifest = $env:PSRL_DEV_MANIFEST
    $oldHistory = $env:PSRL_DEV_HISTORY
    $oldOriginalPath = $env:PSRL_DEV_ORIGINAL_MODULE_PATH
    $oldModulePath = $env:PSModulePath
    try {
        $env:PSRL_DEV_MANIFEST = $manifestPath
        $env:PSRL_DEV_HISTORY = $historyPath
        $env:PSRL_DEV_ORIGINAL_MODULE_PATH = $oldModulePath
        # ConsoleHost imports PSReadLine before executing -Command, even with
        # -NoProfile. Prepend the dev root before starting the process.
        # Keep the existing paths present so startup does not prepend them again.
        $env:PSModulePath = @((Split-Path -Parent $InstallDir), $oldModulePath) -join [IO.Path]::PathSeparator
        & $exe -NoProfile -NoExit -Command @'
$oldErrorActionPreference = $ErrorActionPreference
$ErrorActionPreference = 'Stop'
try {
    $expected = [IO.Path]::GetFullPath((Join-Path (Split-Path $env:PSRL_DEV_MANIFEST) 'Microsoft.PowerShell.PSReadLine.dll'))
    $loaded = @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Microsoft.PowerShell.PSReadLine' })
    if ($loaded.Count -gt 0 -and ($loaded.Count -ne 1 -or $loaded[0].Location -ne $expected)) {
        throw "Incorrect PSReadLine loaded at startup: $($loaded.Location -join ', '); expected $expected. PSModulePath=$env:PSModulePath"
    }
    if (-not (Get-Module PSReadLine)) {
        Import-Module -Name $env:PSRL_DEV_MANIFEST -ErrorAction Stop
    }
    if ([Microsoft.PowerShell.PSConsoleReadLine].Assembly.Location -ne $expected) {
        throw 'Development assembly did not load.'
    }
    Set-PSReadLineOption -HistorySavePath $env:PSRL_DEV_HISTORY -PredictionSource History -PredictionViewStyle ListView
    if ((Get-PSReadLineOption).HistorySavePath -ne $env:PSRL_DEV_HISTORY) {
        throw 'Development history isolation failed.'
    }
    # Keep the dev module loaded, but do not propagate its discovery path
    # to ordinary pwsh subprocesses started from the development shell.
    $env:PSModulePath = $env:PSRL_DEV_ORIGINAL_MODULE_PATH
    Remove-Item Env:PSRL_DEV_MANIFEST, Env:PSRL_DEV_HISTORY, Env:PSRL_DEV_ORIGINAL_MODULE_PATH -ErrorAction Ignore
    function global:prompt { "[PSRL DEV] $($executionContext.SessionState.Path.CurrentLocation)> " }
    Write-Host "Development PSReadLine: $expected" -ForegroundColor Cyan
    Write-Host "Development history: $((Get-PSReadLineOption).HistorySavePath)" -ForegroundColor Cyan
} catch { Write-Error $_ -ErrorAction Continue; exit 1 }
finally { $ErrorActionPreference = $oldErrorActionPreference }
'@
        if ($LASTEXITCODE -ne 0) { throw "Development shell exited with code $LASTEXITCODE." }
    } finally {
        $env:PSModulePath = $oldModulePath
        $env:PSRL_DEV_MANIFEST = $oldManifest
        $env:PSRL_DEV_HISTORY = $oldHistory
        $env:PSRL_DEV_ORIGINAL_MODULE_PATH = $oldOriginalPath
    }
}

# Main. Lock both the checkout and the destination for cooperating runs. The
# lock files remain on disk; closing their streams releases the actual lock.
$Branch = Get-GitScalar -AllowEmpty branch --show-current
if ($Branch -cnotin 'master','dev') { throw 'Only master and dev are supported.' }
if ($Promote -and ($Branch -ne 'dev' -or $Clean -or $NoSync -or $NoPush -or $AcceptRemoteCommit -or $AdoptExistingModule -or $Rollback -or $Launch)) {
    throw '-Promote is a standalone publishing operation from dev.'
}
if ($Launch -and $Branch -ne 'dev') { throw '-Launch is only supported on dev.' }
if ($Branch -eq 'dev' -and $AcceptRemoteCommit) { throw '-AcceptRemoteCommit is not supported on dev.' }
$UserModulesDir = Get-UserModuleRoot
# A dev shell must not change the stable module root or inherit a dev module
# search path. Keep the experimental payload outside PSModulePath.
$StateDir = Join-Path (Split-Path -Parent $UserModulesDir) '.psreadline-sync'
if ($Branch -eq 'dev') {
    $StateDir = Join-Path $StateDir 'dev'
    $InstallDir = Join-Path $StateDir 'module/PSReadLine'
} else {
    $InstallDir = Join-Path $UserModulesDir 'PSReadLine'
}
$RollbackDir = Join-Path $StateDir 'rollback'
$JournalPath = Join-Path $StateDir 'deployment-in-progress.json'
$AuditPath = Join-Path $StateDir 'audit.log'
$repoLock = $null
$deployLock = $null
$originalPath = $env:PATH
$locationPushed = $false
try {
    if ($NoSync -and $AcceptRemoteCommit) { throw '-AcceptRemoteCommit requires a fresh remote fetch.' }
    if ($Rollback -and ($Clean -or $NoSync -or $NoPush -or $AcceptRemoteCommit -or $Launch)) {
        throw '-Rollback is a standalone deployment operation.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $RepoDir '.git'))) {
        throw "Place this script at the root of the PSReadLine checkout: $RepoDir"
    }
    $gitDir = Get-GitScalar rev-parse --path-format=absolute --git-common-dir
    $repoLock = [IO.File]::Open((Join-Path $gitDir 'psreadline-sync.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    if ($Branch -eq 'master') { [IO.Directory]::CreateDirectory($UserModulesDir) | Out-Null }
    if ($Branch -eq 'dev') {
        foreach ($dir in @((Split-Path -Parent $StateDir), $StateDir, (Split-Path -Parent $InstallDir))) {
            $item = Get-Item -LiteralPath $dir -Force -ErrorAction Ignore
            if ($item -and ($item.LinkType -or -not $item.PSIsContainer)) { throw "Unexpected development directory: $dir" }
        }
    }
    [IO.Directory]::CreateDirectory($StateDir) | Out-Null
    $deployLock = [IO.File]::Open((Join-Path $StateDir 'deployment.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    Write-SyncLog "Begin: branch=$Branch; source=$RepoDir; destination=$InstallDir; NoSync=$NoSync; NoPush=$NoPush; Clean=$Clean; Rollback=$Rollback; Promote=$Promote"
    if (Test-Path -LiteralPath $JournalPath) {
        throw "An interrupted deployment needs recovery before another update. Inspect $JournalPath and the recovery paths it references. No cleanup attempted."
    }
    if (-not (Test-PathInPSModulePath $UserModulesDir)) {
        Write-Warning "User module path not currently in PSModulePath: $UserModulesDir"
    }
    if ($Rollback) {
        if (-not (Test-Path -LiteralPath $RollbackDir -PathType Container)) { throw 'No previous deployment is available.' }
        $meta = Read-DeploymentMarker $RollbackDir
        if (-not $meta -or -not (Test-PayloadHashes $RollbackDir $meta.Hashes)) { throw 'Rollback snapshot failed validation.' }
        $stage = Get-NewStage 'rollback-stage'
        Copy-Payload $RollbackDir $stage
        Test-ModuleImport $stage
        Install-Payload $stage
        Write-SyncLog "Rolled back installed module to $($meta.Commit); Git unchanged."
        return
    }
    if ($Promote) {
        Publish-DevToStable
        return
    }
    $sync = if ($Branch -eq 'dev') { Sync-DevRepository } else { Sync-Repository }
    # A script already executing in PowerShell retains its parsed source even
    # when Git updates the file on disk. Never build or launch from stale code.
    $newScriptHash = (Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash
    if ($newScriptHash -cne $scriptHash) {
        if ($ReloadDepth -ge 3) { throw 'Script changed repeatedly during sync; refusing further automatic reloads.' }
        if ((Get-GitScalar branch --show-current) -cne $Branch) { throw 'Branch changed during sync; refusing to reload.' }
        Write-SyncLog "Script changed during synchronization: $scriptHash -> $newScriptHash"
        Write-SyncLog "Reinvoking updated script at $($sync.Head) after releasing locks."
        $reloadArguments['ReloadDepth'] = $ReloadDepth + 1
        $reload = $true
    } else {
        # Break the live build-output link BEFORE compilation. Existing sessions
        # retain their mapped DLL, while fresh sessions can use the independent copy.
        if ($Branch -eq 'master') { Migrate-LegacyLink }
        Assert-InstallDirectory
        Remove-RetiredFiles $InstallDir
        Remove-RetiredFiles $BuildDir -Legacy
        Push-Location $RepoDir
        $locationPushed = $true
        $sdk = Select-DotnetHost
        $identity = [ordered]@{
            Commit = $sync.Head
            SDK = $sdk.Version
            SDKPath = $sdk.Path
            Configuration = 'Release'
            Platform = [Runtime.InteropServices.RuntimeInformation]::OSDescription
            Architecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
            PowerShell = $PSVersionTable.PSVersion.ToString()
        }
        $fingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes(($identity | ConvertTo-Json -Compress))))
        $current = $null
        if (Test-Path -LiteralPath $InstallDir -PathType Container) { $current = Read-DeploymentMarker $InstallDir }
        if (-not $Clean -and $current -and $current.Fingerprint -eq $fingerprint -and (Test-PayloadHashes $InstallDir $current.Hashes)) {
            Write-SyncLog "Installed payload already matches source and toolchain fingerprint $fingerprint; skipping build and deployment."
        } else {
            Build-Release $sdk
            if ((Get-GitScalar rev-parse HEAD) -ne $sync.Head -or @(Get-WorkingTreeChanges).Count) {
                throw 'Source changed during build; refusing to deploy or push.'
            }
            $stage = Get-NewStage 'stage'
            Copy-Payload $BuildDir $stage
            $meta = [ordered]@{
                Schema = 1; Fingerprint = $fingerprint; Commit = $sync.Head; Upstream = $sync.Upstream
                BuiltUtc = [DateTime]::UtcNow.ToString('o'); Toolchain = $identity
                Hashes = (Get-PayloadHashes $stage)
            }
            $meta | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $stage $MarkerName) -Encoding utf8
            Test-ModuleImport $stage
            Install-Payload $stage
        }
        Publish-Fork $sync
        Write-SyncLog "Ready: $InstallDir; source=$($sync.Head); fingerprint=$fingerprint"
        Write-Host "Audit:    $AuditPath"
        Write-Host "Rollback: $RollbackDir"
        if ($Branch -eq 'dev') {
            Write-Host 'Stable installation unchanged. Use -Launch to start a development shell.'
        } else {
            Write-Host 'Existing PowerShell sessions keep their already-loaded assembly. Start a new pwsh to use the replacement.'
        }
    }
} catch {
    if ($deployLock) { Write-SyncLog "FAILED: $($_.Exception.Message)" }
    throw
} finally {
    if ($locationPushed) { Pop-Location }
    $env:PATH = $originalPath
    if ($deployLock) { $deployLock.Dispose() }
    if ($repoLock) { $repoLock.Dispose() }
}
if ($reload) {
    # The finally block above has restored PATH/location and released both locks.
    # Invoke in a new script scope so PowerShell parses the new on-disk source.
    & $scriptPath @reloadArguments
    return
}
if ($Launch) { Start-DevShell }
