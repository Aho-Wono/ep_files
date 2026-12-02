[CmdletBinding()]
param(
    [Parameter()]
    [string] $Root,

    # Skip the confirmation (pull.cmd already asked).
    [Parameter()]
    [switch] $Yes
)

# Restores this PC to the GitHub version when pull.cmd cannot update it: unfinished Git
# operations, a leftover index.lock, commits that exist only on this PC, edited or deleted
# tracked files, or a local file with the same name as a new file on GitHub.
# Nothing made on this PC is deleted: tracked files that differ from GitHub are copied to
# _backup\<date_time>\ first, and files that are not on GitHub stay where they are.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Exit codes: 0 = restored or nothing to do, 1 = stopped, 2 = GitHub unreachable (nothing
# was changed), 3 = another ep_files task is running.
$script:failureExitCode = 1
$script:lock = $null

trap {
    Write-Host ''
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    if ($null -ne $script:lock) {
        $script:lock.Dispose()
    }
    exit $script:failureExitCode
}

if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent $PSScriptRoot
}

$rootPath = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
. (Join-Path $PSScriptRoot 'EpFilesCommon.ps1')

function Get-GitValue {
    param([Parameter(Mandatory)][string[]] $Arguments)

    # Returns the first output line, or '' when Git reports an error.
    try {
        $output = @(Get-GitOutput -Arguments $Arguments -FailureMessage 'git failed')
        if ($output.Count -gt 0) {
            return [string] $output[0]
        }
    }
    catch {
    }
    return ''
}

if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) {
    throw "Repository directory not found: $rootPath"
}
if ($null -eq (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is not installed or is not available in PATH.'
}

$repositoryTopOutput = @(Get-GitOutput -Arguments @('rev-parse', '--show-toplevel') -FailureMessage 'This directory is not a Git repository.')
$repositoryTop = [System.IO.Path]::GetFullPath($repositoryTopOutput[0]).TrimEnd('\', '/')
if (-not $repositoryTop.Equals($rootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Repository root mismatch. Expected: $rootPath, actual: $repositoryTop"
}

$gitDirectory = Get-GitDirectory
$script:lock = Enter-EpFilesLock -GitDirectory $gitDirectory -TimeoutSeconds 60
if ($null -eq $script:lock) {
    $script:failureExitCode = 3
    throw 'Another ep_files task (push.cmd, pull.cmd or the automatic update) is running on this PC. Try again in a minute.'
}

# The branch this PC should follow: GitHub's default branch, usually main.
$branch = 'main'
$remoteDefault = Get-GitValue -Arguments @('symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD')
if ($remoteDefault.StartsWith('origin/')) {
    $branch = $remoteDefault.Substring(7)
}
$currentBranch = Get-GitValue -Arguments @('symbolic-ref', '--quiet', '--short', 'HEAD')

# Download first. If GitHub cannot be reached, nothing on this PC is changed.
Write-Host ("[1/4] Downloading origin/{0}..." -f $branch) -ForegroundColor Cyan
$script:failureExitCode = 2
Invoke-Git -Arguments @('fetch', 'origin', $branch) -FailureMessage 'Could not download the latest repository data. Check the network connection. Nothing was changed.'
$script:failureExitCode = 1
$remoteCommit = Get-GitValue -Arguments @('rev-parse', 'FETCH_HEAD')
$headCommit = Get-GitValue -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD')

# Look at what is wrong before changing anything.
$operations = Get-GitOperationInProgress -GitDirectory $gitDirectory
$indexLockPath = Join-Path $gitDirectory 'index.lock'
$hasIndexLock = Test-Path -LiteralPath $indexLockPath -PathType Leaf
$trackedChanges = @()
try {
    $trackedChanges = @(Get-GitOutput -Arguments @('status', '--porcelain', '--untracked-files=no') -FailureMessage 'status failed')
}
catch {
}
$localOnlyCount = 0
if (-not [string]::IsNullOrEmpty($headCommit)) {
    $localOnlyCount = [int] (Get-GitValue -Arguments @('rev-list', '--count', 'FETCH_HEAD..HEAD'))
}
$remoteFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
@(Get-GitOutput -Arguments @('ls-tree', '-r', '--name-only', 'FETCH_HEAD') -FailureMessage 'Could not list the files on GitHub.') |
    ForEach-Object { [void] $remoteFiles.Add($_) }
$sameNameFiles = @(@(Get-UntrackedFiles) | Where-Object { $remoteFiles.Contains($_) })

$problems = [System.Collections.Generic.List[string]]::new()
if ($operations.Count -gt 0) {
    $problems.Add(("Unfinished Git operation: {0}" -f ($operations -join ', ')))
}
if ($hasIndexLock) {
    $problems.Add('Leftover Git lock file (.git\index.lock)')
}
if ($currentBranch -ne $branch) {
    $problems.Add(("Not on branch {0}" -f $branch))
}
if ($localOnlyCount -gt 0) {
    $problems.Add(("Commits that exist only on this PC: {0}" -f $localOnlyCount))
}
if ($trackedChanges.Count -gt 0) {
    $problems.Add(("Tracked files changed on this PC: {0}" -f $trackedChanges.Count))
}
if ($sameNameFiles.Count -gt 0) {
    $problems.Add(("Files on this PC with the same name as files on GitHub: {0}" -f $sameNameFiles.Count))
}

if ($problems.Count -eq 0) {
    Write-Host 'No problems were found. pull.cmd can update this PC.' -ForegroundColor Green
    $script:lock.Dispose()
    exit 0
}

Write-Host 'Problems found:' -ForegroundColor Yellow
Write-FileList -Files $problems.ToArray()
if ($trackedChanges.Count -gt 0) {
    Write-Host 'Changed tracked files:' -ForegroundColor DarkGray
    Write-FileList -Files $trackedChanges -Color DarkGray
}
if ($sameNameFiles.Count -gt 0) {
    Write-Host 'Same-name files:' -ForegroundColor DarkGray
    Write-FileList -Files $sameNameFiles -Color DarkGray
}
Write-Host ''
Write-Host 'Repair makes this PC match GitHub. Files that differ from GitHub are copied to _backup first;' -ForegroundColor Cyan
Write-Host 'files that are not on GitHub are kept where they are.' -ForegroundColor Cyan
if (-not $Yes) {
    $answer = Read-Host 'Repair this PC now? [Y/n]'
    if ($answer -match '^\s*[nN]') {
        Write-Host 'Nothing was changed.' -ForegroundColor DarkGray
        $script:lock.Dispose()
        exit 1
    }
}

Write-Host ''
Write-Host '[2/4] Finishing unfinished Git operations...' -ForegroundColor Cyan
if ($hasIndexLock) {
    if ($null -ne (Get-Process -Name git -ErrorAction SilentlyContinue)) {
        throw 'Git is still running on this PC (another window or Git app). Close it and run repair.cmd again.'
    }
    Remove-Item -LiteralPath $indexLockPath -Force
    Write-Host '  Removed the leftover .git\index.lock' -ForegroundColor DarkGray
}
foreach ($operation in $operations) {
    # --abort returns to the state before the operation, including the commit that push.cmd
    # was trying to upload, so its files are back in the folder.
    & git -C $rootPath $operation --abort
    if ($LASTEXITCODE -ne 0) {
        throw ("Could not cancel the unfinished Git {0}. Ask a Git user to look at this PC." -f $operation)
    }
    Write-Host ("  Cancelled the unfinished {0}" -f $operation) -ForegroundColor DarkGray
}

# Files added by commits that exist only on this PC must survive the reset. Put back any
# that are missing from the folder (for example when HEAD was moved away from the branch).
$tips = @(@('HEAD', ("refs/heads/{0}" -f $branch)) | Where-Object {
    -not [string]::IsNullOrEmpty((Get-GitValue -Arguments @('rev-parse', '--verify', '--quiet', $_)))
})
foreach ($tip in $tips) {
    $baseCommit = Get-GitValue -Arguments @('merge-base', $tip, 'FETCH_HEAD')
    if ([string]::IsNullOrEmpty($baseCommit)) {
        continue
    }
    $added = @(Get-GitOutput -Arguments @('diff', '--name-only', '--no-renames', '--diff-filter=A', $baseCommit, $tip) -FailureMessage 'Could not inspect the local commits.')
    foreach ($path in $added) {
        $fullPath = Join-Path $rootPath $path.Replace('/', '\')
        if ((-not $remoteFiles.Contains($path)) -and (-not (Test-Path -LiteralPath $fullPath))) {
            Invoke-Git -Arguments @('checkout', $tip, '--', $path) -FailureMessage "Could not keep the local file: $path"
        }
    }
}

Write-Host '[3/4] Restoring the GitHub version...' -ForegroundColor Cyan
# A file that still equals an older GitHub version was not made on this PC; it is only
# outdated and needs no backup.
$oldHead = Get-GitValue -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD')
$sharedBase = ''
if (-not [string]::IsNullOrEmpty($oldHead)) {
    $sharedBase = Get-GitValue -Arguments @('merge-base', $oldHead, 'FETCH_HEAD')
}
if ($currentBranch -ne $branch) {
    Invoke-Git -Arguments @('symbolic-ref', 'HEAD', ("refs/heads/{0}" -f $branch)) -FailureMessage "Could not switch to branch $branch."
}
# A mixed reset moves the branch and the index to GitHub's version but leaves every file
# in the folder untouched, so the differences can be saved before anything is replaced.
Invoke-Git -Arguments @('reset', '--quiet', '--mixed', 'FETCH_HEAD') -FailureMessage 'Could not move this PC to the GitHub version.'

$differences = @(Get-GitOutput -Arguments @('diff', '--name-status', '--no-renames') -FailureMessage 'Could not compare the files with GitHub.')
$backupRelative = '_backup\' + (Get-Date).ToString('yyyy-MM-dd_HHmmss')
$backupDirectory = Join-Path $rootPath $backupRelative
$backedUp = [System.Collections.Generic.List[string]]::new()
foreach ($entry in $differences) {
    $parts = $entry -split "`t", 2
    if (($parts.Count -ne 2) -or ($parts[0] -eq 'D')) {
        continue
    }
    $source = Join-Path $rootPath $parts[1].Replace('/', '\')
    if (-not [string]::IsNullOrEmpty($sharedBase)) {
        $oldBlob = Get-GitValue -Arguments @('rev-parse', '--verify', '--quiet', ("{0}:{1}" -f $sharedBase, $parts[1]))
        $localBlob = Get-GitValue -Arguments @('hash-object', '--', $parts[1])
        if ((-not [string]::IsNullOrEmpty($oldBlob)) -and ($oldBlob -eq $localBlob)) {
            continue
        }
    }
    if (Test-Path -LiteralPath $source -PathType Leaf) {
        $destination = Join-Path $backupDirectory $parts[1].Replace('/', '\')
        $destinationParent = Split-Path -Parent $destination
        if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
        }
        Copy-Item -LiteralPath $source -Destination $destination
        $backedUp.Add($parts[1])
    }
}
if ($differences.Count -gt 0) {
    Invoke-Git -Arguments @('checkout', '--', '.') -FailureMessage 'Could not restore the GitHub version of the files. Your versions are in _backup.'
}
try {
    [void] (Get-GitOutput -Arguments @('branch', '--quiet', ("--set-upstream-to=origin/{0}" -f $branch), $branch) -FailureMessage 'upstream')
}
catch {
    # Only affects what "git status" shows; pull.cmd names origin explicitly.
}

Write-Host '[4/4] Checking...' -ForegroundColor Cyan
$remaining = @(Get-GitOutput -Arguments @('status', '--porcelain', '--untracked-files=no') -FailureMessage 'Could not inspect the repository status.')
$finalCommit = Get-GitValue -Arguments @('rev-parse', 'HEAD')
if (($remaining.Count -gt 0) -or ($finalCommit -ne $remoteCommit)) {
    Write-FileList -Files $remaining
    throw 'This PC still differs from GitHub. Ask a Git user to look at this PC.'
}

Write-Host ''
Write-Host ("Restored {0} file(s) to the GitHub version." -f $differences.Count) -ForegroundColor Green
if ($backedUp.Count -gt 0) {
    Write-Host ("Your versions of {0} file(s) were copied to: {1}" -f $backedUp.Count, $backupRelative) -ForegroundColor Yellow
    Write-FileList -Files $backedUp.ToArray() -Limit 10
}
$notOnGitHub = @(Get-UntrackedFiles)
if ($notOnGitHub.Count -gt 0) {
    Write-Host ("Files on this PC that are not on GitHub (kept): {0}" -f $notOnGitHub.Count) -ForegroundColor Yellow
    Write-FileList -Files $notOnGitHub -Limit 10
    Write-Host 'push.cmd uploads new machining data. Delete files you do not need.' -ForegroundColor Yellow
}
Write-Host 'This PC matches GitHub again. pull.cmd and the automatic update work again.' -ForegroundColor Green

$script:lock.Dispose()
exit 0
