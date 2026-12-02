[CmdletBinding()]
param(
    [Parameter()]
    [string] $Root
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Exit codes: 0 = published (or nothing new), 1 = stopped, 3 = another ep_files task is running.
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
$configPath = Join-Path $PSScriptRoot 'organize.config.json'
$organizerPath = Join-Path $PSScriptRoot 'Organize-EpFiles.ps1'
. (Join-Path $PSScriptRoot 'EpFilesCommon.ps1')

function Assert-TrackedFilesClean {
    $trackedState = @(Get-GitOutput -Arguments @('status', '--porcelain', '--untracked-files=no') -FailureMessage 'Could not inspect the repository status.')
    if ($trackedState.Count -gt 0) {
        Write-Host 'Tracked file changes were found:' -ForegroundColor Yellow
        $trackedState | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor Yellow }
        throw 'Publish stopped to avoid uploading a modification or deletion. If these changes are not needed, run repair.cmd (changed files are copied to _backup first).'
    }
}

function Test-RebaseInProgress {
    return ((Get-GitOperationInProgress -GitDirectory $gitDirectory) -contains 'rebase')
}

function Reset-DataStaging {
    param([Parameter(Mandatory)][string[]] $Directories)

    if ($Directories.Count -gt 0) {
        & git -C $rootPath reset --quiet HEAD -- @Directories
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not restore the staging area after a validation failure.'
        }
    }
}

function Undo-PublishCommit {
    # Undo only the commit made by this run, so a failed upload never leaves a commit that
    # exists only on this PC (that used to block pull.cmd). The files stay in their folders
    # as new files and the next successful push.cmd uploads them.
    if (-not $script:commitCreated) {
        return $false
    }
    $subject = @(Get-GitOutput -Arguments @('log', '-1', '--format=%s') -FailureMessage 'Could not read the last commit.')
    if (($subject.Count -eq 0) -or ($subject[0] -ne $commitMessage)) {
        return $false
    }
    & git -C $rootPath reset --quiet --mixed HEAD~1
    return ($LASTEXITCODE -eq 0)
}

function Stop-AfterUploadFailure {
    param([Parameter(Mandatory)][string] $Reason)

    if (Undo-PublishCommit) {
        Write-Host ''
        Write-Host ("The {0} new file(s) stay on this PC in their folders and are uploaded by the next successful push.cmd." -f $stagedEntries.Count) -ForegroundColor Yellow
        Write-Host 'pull.cmd and the automatic update keep working.' -ForegroundColor Yellow
        throw ("{0} Check the network connection and the GitHub login on this PC, then run push.cmd again." -f $Reason)
    }
    throw ("{0} Local files and commits were kept; run push.cmd again after checking login and network access." -f $Reason)
}

if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) {
    throw "Repository directory not found: $rootPath"
}
if (-not (Test-Path -LiteralPath $organizerPath -PathType Leaf)) {
    throw "Organizer script not found: $organizerPath"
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
    throw 'Another ep_files task (pull.cmd, automatic update or repair.cmd) is running on this PC. Try again in a minute.'
}

$branchOutput = @(Get-GitOutput -Arguments @('rev-parse', '--abbrev-ref', 'HEAD') -FailureMessage 'Could not determine the current branch.')
$branch = [string] $branchOutput[0]
if ([string]::IsNullOrWhiteSpace($branch) -or ($branch -eq 'HEAD')) {
    throw 'Sync requires a checked-out branch. Detached HEAD is not supported. Run repair.cmd to restore this PC.'
}

[void] (Get-GitOutput -Arguments @('remote', 'get-url', 'origin') -FailureMessage 'The origin remote is not configured.')

if (Test-RebaseInProgress) {
    throw 'A Git rebase is already in progress (for example from a closed push.cmd window). Run repair.cmd to restore this PC.'
}
Assert-TrackedFilesClean

$rules = Get-OrganizeRules -ConfigPath $configPath
$equipmentDirectories = $rules.EquipmentDirectories
$script:commitCreated = $false
$commitMessage = ''
$stagedEntries = @()

Write-Host ("[1/5] Pulling origin/{0}..." -f $branch) -ForegroundColor Cyan
Invoke-Git -Arguments @('pull', '--rebase', 'origin', $branch) -FailureMessage 'Pull failed. No local machining data was deleted.'
Assert-TrackedFilesClean

Write-Host '[2/5] Organizing new machining data...' -ForegroundColor Cyan
& $organizerPath -Root $rootPath -ConfigPath $configPath -UntrackedOnly
Assert-TrackedFilesClean

Write-Host '[3/5] Validating and staging additions...' -ForegroundColor Cyan
$existingEquipmentDirectories = @($equipmentDirectories | Where-Object {
    Test-Path -LiteralPath (Join-Path $rootPath $_) -PathType Container
})
if ($existingEquipmentDirectories.Count -gt 0) {
    Invoke-Git -Arguments (@('add', '--ignore-removal', '--') + $existingEquipmentDirectories) -FailureMessage 'Could not stage machining data.'
}

$stagedEntries = @(Get-GitOutput -Arguments @('diff', '--cached', '--name-status') -FailureMessage 'Could not validate staged files.')
$invalidEntries = [System.Collections.Generic.List[string]]::new()
$oversizedEntries = [System.Collections.Generic.List[string]]::new()
# Restore the staging area if validation fails unexpectedly, so the next run is not blocked.
try {
    foreach ($entry in $stagedEntries) {
        $parts = $entry -split "`t", 2
        if (($parts.Count -ne 2) -or ($parts[0] -ne 'A') -or (-not (Test-DataPath -GitPath $parts[1] -Rules $rules))) {
            $invalidEntries.Add($entry)
            continue
        }

        $gitPath = $parts[1].Replace('\', '/')
        $workingFilePath = Join-Path $rootPath $gitPath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
        $workingFile = Get-Item -LiteralPath $workingFilePath
        if ($workingFile.Length -gt 100MB) {
            $oversizedEntries.Add(("{0} ({1:N1} MiB)" -f $gitPath, ($workingFile.Length / 1MB)))
        }
    }
}
catch {
    Reset-DataStaging -Directories $existingEquipmentDirectories
    throw
}

if ($invalidEntries.Count -gt 0) {
    Reset-DataStaging -Directories $existingEquipmentDirectories
    Write-Host 'Files rejected by the add-only safety check:' -ForegroundColor Yellow
    $invalidEntries | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor Yellow }
    throw 'Only newly organized files under EQUIPMENT/YYYY-MM-DD can be uploaded.'
}
if ($oversizedEntries.Count -gt 0) {
    Reset-DataStaging -Directories $existingEquipmentDirectories
    Write-Host 'Files larger than the GitHub 100 MiB limit:' -ForegroundColor Yellow
    $oversizedEntries | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor Yellow }
    throw 'Oversized files were not committed. Reduce or separately transfer them before syncing again.'
}

if ($stagedEntries.Count -gt 0) {
    $extensionCounts = @{}
    foreach ($entry in $stagedEntries) {
        $entryParts = $entry -split "`t", 2
        $entryExtension = [System.IO.Path]::GetExtension($entryParts[1]).ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($entryExtension)) {
            $entryExtension = '<no extension>'
        }
        if ($extensionCounts.ContainsKey($entryExtension)) {
            $extensionCounts[$entryExtension]++
        }
        else {
            $extensionCounts[$entryExtension] = 1
        }
    }

    $summaryParts = @($extensionCounts.GetEnumerator() | Sort-Object Name | ForEach-Object {
        "{0}: {1}" -f $_.Name, $_.Value
    })
    $fileWord = if ($stagedEntries.Count -eq 1) { 'file' } else { 'files' }
    $commitMessage = "Add {0} machining {1} ({2})" -f $stagedEntries.Count, $fileWord, ($summaryParts -join ', ')

    Write-Host 'Files to publish:' -ForegroundColor Cyan
    $extensionCounts.GetEnumerator() | Sort-Object Name | ForEach-Object {
        Write-Host ("  {0}: {1}" -f $_.Name, $_.Value) -ForegroundColor Cyan
    }
    Write-Host ("  Total: {0}" -f $stagedEntries.Count) -ForegroundColor Cyan
    Write-Host ("Commit message: {0}" -f $commitMessage) -ForegroundColor DarkGray

    $userName = @(& git -C $rootPath config --get user.name 2>$null)
    if (($LASTEXITCODE -ne 0) -or ($userName.Count -eq 0) -or [string]::IsNullOrWhiteSpace($userName[0])) {
        Invoke-Git -Arguments @('config', 'user.name', 'EP Files Facility') -FailureMessage 'Could not configure the local Git author name.'
        Write-Host 'Local Git author name set to: EP Files Facility' -ForegroundColor DarkGray
    }
    $userEmail = @(& git -C $rootPath config --get user.email 2>$null)
    if (($LASTEXITCODE -ne 0) -or ($userEmail.Count -eq 0) -or [string]::IsNullOrWhiteSpace($userEmail[0])) {
        Invoke-Git -Arguments @('config', 'user.email', 'ep-files-facility@localhost.invalid') -FailureMessage 'Could not configure the local Git author email.'
        Write-Host 'A private local-only Git author email was configured.' -ForegroundColor DarkGray
    }

    try {
        Invoke-Git -Arguments @('commit', '-m', $commitMessage) -FailureMessage 'Could not create the local commit.'
    }
    catch {
        # Leave nothing staged, so pull.cmd is not blocked by a half-finished publish.
        Reset-DataStaging -Directories $existingEquipmentDirectories
        throw
    }
    $script:commitCreated = $true
}
else {
    Write-Host 'No new machining files were found.' -ForegroundColor DarkGray
}

Write-Host ("[4/5] Checking origin/{0} again..." -f $branch) -ForegroundColor Cyan
& git -C $rootPath pull --rebase origin $branch
$secondPullExitCode = $LASTEXITCODE
if ($secondPullExitCode -ne 0) {
    if (Test-RebaseInProgress) {
        & git -C $rootPath rebase --abort
    }
    Stop-AfterUploadFailure -Reason 'The final pull found a conflict or network error.'
}

Write-Host ("[5/5] Pushing origin/{0}..." -f $branch) -ForegroundColor Cyan
& git -C $rootPath push --set-upstream origin $branch
if ($LASTEXITCODE -ne 0) {
    Stop-AfterUploadFailure -Reason ("Push failed (Git exit code: {0})." -f $LASTEXITCODE)
}

$remainingStatus = @(Get-GitOutput -Arguments @('status', '--short') -FailureMessage 'Could not read the final repository status.')
Write-Host 'Publish complete.' -ForegroundColor Green
if ($remainingStatus.Count -gt 0) {
    Write-Host 'Some files were intentionally not uploaded:' -ForegroundColor Yellow
    $remainingStatus | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor Yellow }
}

$script:lock.Dispose()
exit 0
