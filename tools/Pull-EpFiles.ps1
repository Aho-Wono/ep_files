[CmdletBinding()]
param(
    [Parameter()]
    [string] $Root
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Exit codes: 0 = up to date, 1 = stopped to protect this PC (repair.cmd fixes it),
# 2 = could not reach GitHub, 3 = another ep_files task is running.
# AutoPull-EpFiles.ps1 uses the difference to ignore short outages and busy moments.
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
. (Join-Path $PSScriptRoot 'EpFilesCommon.ps1')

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
$script:lock = Enter-EpFilesLock -GitDirectory $gitDirectory -TimeoutSeconds 20
if ($null -eq $script:lock) {
    $script:failureExitCode = 3
    throw 'Another ep_files task (push.cmd, pull.cmd, automatic update or repair.cmd) is running on this PC. Try again in a minute.'
}

# Without the rules, unfinished pushes are not recovered automatically; repair.cmd still works.
$rules = $null
try {
    $rules = Get-OrganizeRules -ConfigPath $configPath
}
catch {
    Write-Host ("Organizer config could not be read: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
}

$operations = Get-GitOperationInProgress -GitDirectory $gitDirectory
if ($operations.Count -gt 0) {
    throw ("An unfinished Git {0} was left on this PC (for example by closing push.cmd). Run repair.cmd to restore this PC." -f ($operations -join ', '))
}

$branchOutput = @(Get-GitOutput -Arguments @('rev-parse', '--abbrev-ref', 'HEAD') -FailureMessage 'Could not determine the current branch.')
$branch = [string] $branchOutput[0]
if ([string]::IsNullOrWhiteSpace($branch) -or ($branch -eq 'HEAD')) {
    throw 'This PC is not on a branch (detached HEAD). Run repair.cmd to restore this PC.'
}
[void] (Get-GitOutput -Arguments @('remote', 'get-url', 'origin') -FailureMessage 'The origin remote is not configured.')

# Edited or deleted tracked files are never overwritten. Staged new data files are what a
# push.cmd that stopped between "add" and "commit" leaves behind; they are recovered below.
$workingTreeChanges = @(Get-GitOutput -Arguments @('diff', '--name-status', '--no-renames') -FailureMessage 'Could not inspect the repository status.')
$stagedChanges = @(Get-GitOutput -Arguments @('diff', '--cached', '--name-status', '--no-renames') -FailureMessage 'Could not inspect the repository status.')
$stagedOther = @($stagedChanges | Where-Object {
    $parts = $_ -split "`t", 2
    ($null -eq $rules) -or ($parts.Count -ne 2) -or ($parts[0] -ne 'A') -or (-not (Test-DataPath -GitPath $parts[1] -Rules $rules))
})
if (($workingTreeChanges.Count -gt 0) -or ($stagedOther.Count -gt 0)) {
    Write-Host 'Files tracked by Git were changed on this PC:' -ForegroundColor Yellow
    Write-FileList -Files @($workingTreeChanges + $stagedOther)
    throw 'Update stopped so these changes are not overwritten. Run repair.cmd to restore this PC (your versions are copied to _backup first).'
}

Write-Host ("[1/2] Fetching origin/{0}..." -f $branch) -ForegroundColor Cyan
$script:failureExitCode = 2
Invoke-Git -Arguments @('fetch', 'origin', $branch) -FailureMessage 'Could not download the latest repository data. Check the network connection.'
$script:failureExitCode = 1

$localCommit = [string] (@(Get-GitOutput -Arguments @('rev-parse', 'HEAD') -FailureMessage 'Could not inspect the local revision.'))[0]
$remoteCommit = [string] (@(Get-GitOutput -Arguments @('rev-parse', 'FETCH_HEAD') -FailureMessage 'Could not inspect the downloaded revision.'))[0]

# A push.cmd that could not upload (network, GitHub login, closed window) may have left
# commits that exist only on this PC. When they only add new machining data, turn them
# back into plain files: they stay where they are, and the next push.cmd uploads them.
$resetTarget = $null
$recoveredFiles = [System.Collections.Generic.List[string]]::new()
foreach ($entry in $stagedChanges) {
    $recoveredFiles.Add(($entry -split "`t", 2)[1])
}
if ($stagedChanges.Count -gt 0) {
    $resetTarget = 'HEAD'
}

if (-not $localCommit.Equals($remoteCommit, [System.StringComparison]::OrdinalIgnoreCase)) {
    & git -C $rootPath merge-base --is-ancestor HEAD FETCH_HEAD
    $ancestorExitCode = $LASTEXITCODE
    if ($ancestorExitCode -eq 1) {
        $baseCommit = [string] (@(Get-GitOutput -Arguments @('merge-base', 'HEAD', 'FETCH_HEAD') -FailureMessage 'Could not compare the local and remote histories.'))[0]
        $localChanges = @(Get-GitOutput -Arguments @('diff', '--name-status', '--no-renames', $baseCommit, 'HEAD') -FailureMessage 'Could not inspect the local commits.')
        $notData = @($localChanges | Where-Object {
            $parts = $_ -split "`t", 2
            ($null -eq $rules) -or ($parts.Count -ne 2) -or ($parts[0] -ne 'A') -or (-not (Test-DataPath -GitPath $parts[1] -Rules $rules))
        })
        if ($notData.Count -gt 0) {
            Write-Host 'This PC has commits that are not on GitHub and change more than new machining data:' -ForegroundColor Yellow
            Write-FileList -Files $notData
            throw 'No files were changed. Run repair.cmd to restore this PC (changed files are copied to _backup first).'
        }
        foreach ($entry in $localChanges) {
            $recoveredFiles.Add(($entry -split "`t", 2)[1])
        }
        $resetTarget = $baseCommit
    }
    elseif ($ancestorExitCode -ne 0) {
        throw 'Could not compare the local and remote histories.'
    }
}

if ($null -ne $resetTarget) {
    Write-Host ("Recovered {0} new file(s) from an unfinished push.cmd. They stay on this PC and push.cmd will upload them." -f $recoveredFiles.Count) -ForegroundColor Yellow
    Invoke-Git -Arguments @('reset', '--quiet', '--mixed', $resetTarget) -FailureMessage 'Could not recover the unfinished push.'
}

$currentCommit = [string] (@(Get-GitOutput -Arguments @('rev-parse', 'HEAD') -FailureMessage 'Could not inspect the local revision.'))[0]
if (-not $currentCommit.Equals($remoteCommit, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Host '[2/2] Applying the downloaded update...' -ForegroundColor Cyan
    Invoke-Git -Arguments @('merge', '--ff-only', 'FETCH_HEAD') -FailureMessage 'The update could not be applied, probably because a file on this PC has the same name as a new file on GitHub. Local files were kept. Run repair.cmd to restore this PC.'
}
else {
    Write-Host '[2/2] This PC is already up to date.' -ForegroundColor DarkGray
}

$latestCommit = @(Get-GitOutput -Arguments @('log', '-1', '--format=%h  %cd  %s', '--date=format-local:%Y-%m-%d %H:%M') -FailureMessage 'Could not display the latest revision.')
Write-Host 'Latest machining data is ready.' -ForegroundColor Green
Write-Host ("Revision: {0}" -f $latestCommit[0]) -ForegroundColor DarkGray

if ($null -ne $rules) {
    $existingEquipmentDirectories = @($rules.EquipmentDirectories | Where-Object {
        Test-Path -LiteralPath (Join-Path $rootPath $_) -PathType Container
    })
    if ($existingEquipmentDirectories.Count -gt 0) {
        $unsent = @(Get-UntrackedFiles -Paths $existingEquipmentDirectories)
        if ($unsent.Count -gt 0) {
            Write-Host ''
            Write-Host ("Files not yet on GitHub: {0} (push.cmd uploads them)" -f $unsent.Count) -ForegroundColor Yellow
            Write-FileList -Files $unsent -Limit 10
        }
    }
}

$script:lock.Dispose()
exit 0
