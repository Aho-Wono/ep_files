# Shared helpers for the ep_files scripts. Dot-source it after setting $rootPath:
#   . (Join-Path $PSScriptRoot 'EpFilesCommon.ps1')

function Invoke-Git {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $FailureMessage
    )

    & git -C $rootPath @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw ("{0} (Git exit code: {1})" -f $FailureMessage, $exitCode)
    }
}

function Get-GitOutput {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $FailureMessage
    )

    # Git writes paths as UTF-8. Windows PowerShell 5.1 decodes native output with
    # the console code page (CP932 on Japanese Windows), which garbles non-ASCII names.
    # With 'Stop', PowerShell 5.1 turns any redirected stderr line into an exception, so
    # the exit code below would never be checked.
    $ErrorActionPreference = 'Continue'
    $previousOutputEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $output = @(& git -C $rootPath -c core.quotepath=false @Arguments 2>$null)
        $exitCode = $LASTEXITCODE
    }
    finally {
        [Console]::OutputEncoding = $previousOutputEncoding
    }
    if ($exitCode -ne 0) {
        throw ("{0} (Git exit code: {1})" -f $FailureMessage, $exitCode)
    }
    return $output
}

function Get-GitDirectory {
    $output = @(Get-GitOutput -Arguments @('rev-parse', '--absolute-git-dir') -FailureMessage 'Could not locate the Git metadata directory.')
    return [System.IO.Path]::GetFullPath($output[0])
}

function Get-GitOperationInProgress {
    param([Parameter(Mandatory)][string] $GitDirectory)

    # Unfinished operations that a closed push.cmd window can leave behind.
    $operations = [System.Collections.Generic.List[string]]::new()
    if ((Test-Path -LiteralPath (Join-Path $GitDirectory 'rebase-merge')) -or
        (Test-Path -LiteralPath (Join-Path $GitDirectory 'rebase-apply'))) {
        $operations.Add('rebase')
    }
    if (Test-Path -LiteralPath (Join-Path $GitDirectory 'MERGE_HEAD')) {
        $operations.Add('merge')
    }
    if (Test-Path -LiteralPath (Join-Path $GitDirectory 'CHERRY_PICK_HEAD')) {
        $operations.Add('cherry-pick')
    }
    if (Test-Path -LiteralPath (Join-Path $GitDirectory 'REVERT_HEAD')) {
        $operations.Add('revert')
    }
    return , $operations.ToArray()
}

function Enter-EpFilesLock {
    param(
        [Parameter(Mandatory)][string] $GitDirectory,
        [Parameter()][int] $TimeoutSeconds = 0
    )

    # push.cmd, pull.cmd, the automatic update and repair.cmd must not run at the same time:
    # an automatic pull between push.cmd's commit and push would undo that commit.
    # The open handle is the lock. Windows releases it when the process ends, so a closed
    # window never leaves a stale lock behind.
    $lockPath = Join-Path $GitDirectory 'ep-files.lock'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            return [System.IO.FileStream]::new($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None, 1, [System.IO.FileOptions]::DeleteOnClose)
        }
        catch {
            if ((Get-Date) -ge $deadline) {
                return $null
            }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Get-OrganizeRules {
    param([Parameter(Mandatory)][string] $ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "Organizer config not found: $ConfigPath"
    }
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $extensionMap = @{}
    $unregisteredEquipment = 'others'
    foreach ($property in $config.extensionToEquipment.PSObject.Properties) {
        $extension = $property.Name.Trim().ToLowerInvariant()
        if (-not $extension.StartsWith('.')) {
            $extension = ".$extension"
        }
        $equipment = ([string] $property.Value).Trim()
        if ([string]::IsNullOrWhiteSpace($equipment) -or
            [System.IO.Path]::IsPathRooted($equipment) -or
            ($equipment -match '[\\/]') -or
            ($equipment -in @('.', '..'))) {
            throw "Invalid equipment directory in organizer config: $equipment"
        }
        $extensionMap[$extension] = $equipment
    }
    if ($extensionMap.Count -eq 0) {
        throw 'No extension rules were found in the organizer config.'
    }
    if ($null -ne $config.PSObject.Properties['unregisteredEquipment']) {
        $unregisteredEquipment = ([string] $config.unregisteredEquipment).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($unregisteredEquipment) -or
        [System.IO.Path]::IsPathRooted($unregisteredEquipment) -or
        ($unregisteredEquipment -match '[\\/]') -or
        ($unregisteredEquipment -in @('.', '..'))) {
        throw "Invalid unregistered equipment directory in organizer config: $unregisteredEquipment"
    }
    if ($extensionMap.Values -contains $unregisteredEquipment) {
        throw "unregisteredEquipment must differ from registered equipment directories: $unregisteredEquipment"
    }

    return [pscustomobject]@{
        ExtensionMap          = $extensionMap
        UnregisteredEquipment = $unregisteredEquipment
        EquipmentDirectories  = @((@($extensionMap.Values) + $unregisteredEquipment) | Sort-Object -Unique)
    }
}

function Test-DataPath {
    param(
        [Parameter(Mandatory)][string] $GitPath,
        [Parameter(Mandatory)] $Rules
    )

    # True for EQUIPMENT/YYYY-MM-DD/file where EQUIPMENT matches the file extension,
    # the only kind of file push.cmd ever adds.
    $segments = $GitPath.Replace('\', '/').Split('/')
    if ($segments.Count -ne 3) {
        return $false
    }

    $parsedDate = [DateTime]::MinValue
    $validDate = [DateTime]::TryParseExact(
        $segments[1],
        'yyyy-MM-dd',
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None,
        [ref] $parsedDate
    )
    if (-not $validDate) {
        return $false
    }

    $fileExtension = [System.IO.Path]::GetExtension($segments[2]).ToLowerInvariant()
    $expectedEquipment = if ($Rules.ExtensionMap.ContainsKey($fileExtension)) {
        $Rules.ExtensionMap[$fileExtension]
    }
    else {
        $Rules.UnregisteredEquipment
    }
    return $segments[0].Equals($expectedEquipment, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-UntrackedFiles {
    param([Parameter()][string[]] $Paths = @())

    $arguments = @('ls-files', '--others', '--exclude-standard')
    if ($Paths.Count -gt 0) {
        $arguments += '--'
        $arguments += $Paths
    }
    # Callers wrap the result in @() so that zero or one file still gives an array.
    return Get-GitOutput -Arguments $arguments -FailureMessage 'Could not list files that are not in Git.'
}

function Write-FileList {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Files,
        [Parameter()][int] $Limit = 15,
        [Parameter()][string] $Color = 'Yellow'
    )

    $Files | Select-Object -First $Limit | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor $Color }
    if ($Files.Count -gt $Limit) {
        Write-Host ("  ... and {0} more" -f ($Files.Count - $Limit)) -ForegroundColor $Color
    }
}
