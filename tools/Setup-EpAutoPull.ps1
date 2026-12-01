[CmdletBinding()]
param(
    [Parameter()]
    [string] $Root,

    [Parameter()]
    [switch] $Enable,

    [Parameter()]
    [switch] $Disable,

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $IntervalMinutes = 2,

    [Parameter()]
    [string] $TaskName = 'ep_files auto pull'
)

# Turns the facility PC's automatic update on or off. It registers a Task Scheduler task
# for the current Windows user that runs AutoPull-EpFiles.ps1 every few minutes and at
# logon. No administrator rights are needed. Without -Enable or -Disable it shows the
# current state and asks what to do.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

trap {
    Write-Host ''
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}

if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent $PSScriptRoot
}

$rootPath = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
$autoPullScript = Join-Path $PSScriptRoot 'AutoPull-EpFiles.ps1'
$pullScript = Join-Path $PSScriptRoot 'Pull-EpFiles.ps1'
$statePath = Join-Path $rootPath '.git\ep-autopull-state.json'
$logPath = Join-Path $rootPath '.git\ep-autopull.log'
$powershellPath = Join-Path $PSHOME 'powershell.exe'

if ($Enable -and $Disable) {
    throw 'Use either -Enable or -Disable, not both.'
}
foreach ($requiredScript in @($autoPullScript, $pullScript)) {
    if (-not (Test-Path -LiteralPath $requiredScript -PathType Leaf)) {
        throw "Script not found: $requiredScript"
    }
}
if ($null -eq (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) {
    throw 'The ScheduledTasks PowerShell module is not available on this Windows version.'
}

function Get-AutoPullTask {
    return Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Test-TaskUsesThisFolder {
    param([Parameter(Mandatory)] $Task)

    foreach ($action in $Task.Actions) {
        if (([string] $action.Arguments).IndexOf($autoPullScript, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }
    return $false
}

function Get-TaskInterval {
    param([Parameter(Mandatory)] $Task)

    foreach ($trigger in $Task.Triggers) {
        if (($null -ne $trigger.Repetition) -and (-not [string]::IsNullOrEmpty($trigger.Repetition.Interval))) {
            return [System.Xml.XmlConvert]::ToTimeSpan($trigger.Repetition.Interval)
        }
    }
    return $null
}

function Show-Status {
    $task = Get-AutoPullTask
    Write-Host ("Folder: {0}" -f $rootPath) -ForegroundColor DarkGray
    if ($null -eq $task) {
        Write-Host 'Automatic update: OFF' -ForegroundColor Yellow
        return
    }

    $interval = Get-TaskInterval -Task $task
    $intervalText = if ($null -ne $interval) { "every {0} min" -f [int] $interval.TotalMinutes } else { 'interval unknown' }
    if (Test-TaskUsesThisFolder -Task $task) {
        Write-Host ("Automatic update: ON ({0}, and at logon)" -f $intervalText) -ForegroundColor Green
    }
    else {
        Write-Host ("Automatic update: ON for ANOTHER folder ({0})" -f $intervalText) -ForegroundColor Yellow
        $task.Actions | ForEach-Object { Write-Host ("  {0} {1}" -f $_.Execute, $_.Arguments) -ForegroundColor DarkGray }
        return
    }

    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $lastRun = [DateTime]::Parse([string] $state.lastRun, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $resultText = switch ([int] $state.lastExitCode) {
            0 { 'OK' }
            2 { 'GitHub unreachable' }
            default { 'STOPPED' }
        }
        $color = if ([int] $state.lastExitCode -eq 0) { 'Green' } else { 'Yellow' }
        Write-Host ("Last check: {0}  {1}" -f $lastRun.ToString('yyyy-MM-dd HH:mm'), $resultText) -ForegroundColor $color
        if (-not [string]::IsNullOrEmpty([string] $state.lastMessage)) {
            Write-Host ("  {0}" -f $state.lastMessage) -ForegroundColor Yellow
        }
    }
    else {
        Write-Host 'Last check: not run yet' -ForegroundColor DarkGray
    }
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        Write-Host 'Recent log:' -ForegroundColor DarkGray
        Get-Content -LiteralPath $logPath -Encoding UTF8 -Tail 8 | ForEach-Object { Write-Host ("  {0}" -f $_) -ForegroundColor DarkGray }
    }
}

function Enable-AutoPull {
    Write-Host '[1/3] Checking that this PC can update from GitHub...' -ForegroundColor Cyan
    & $powershellPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $pullScript -Root $rootPath
    if ($LASTEXITCODE -ne 0) {
        throw 'Automatic update was not turned on because the update above failed. Fix it, then run autopull.cmd again.'
    }

    Write-Host ''
    Write-Host ("[2/3] Registering the task '{0}'..." -f $TaskName) -ForegroundColor Cyan
    $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $powershellArguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Root "{1}"' -f $autoPullScript, $rootPath
    $conhostPath = Join-Path $env:SystemRoot 'System32\conhost.exe'
    if (([Environment]::OSVersion.Version.Build -ge 17763) -and (Test-Path -LiteralPath $conhostPath -PathType Leaf)) {
        # A headless console keeps Windows Terminal from flashing a window every few minutes.
        $action = New-ScheduledTaskAction -Execute $conhostPath -Argument ('--headless "{0}" {1}' -f $powershellPath, $powershellArguments) -WorkingDirectory $rootPath
    }
    else {
        $action = New-ScheduledTaskAction -Execute $powershellPath -Argument $powershellArguments -WorkingDirectory $rootPath
    }

    # Omitting RepetitionDuration repeats the trigger indefinitely.
    $repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $logonTrigger.Delay = 'PT30S'
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
    $description = "Downloads new machining data from GitHub into $rootPath every $IntervalMinutes minutes. Turn off with autopull.cmd in that folder."

    [void] (Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($repeatTrigger, $logonTrigger) `
        -Settings $settings -Principal $principal -Description $description -Force)

    # Start the notification history fresh.
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        Remove-Item -LiteralPath $statePath -Force
    }

    Write-Host '[3/3] Test run in the background...' -ForegroundColor Cyan
    $startedAt = (Get-Date).AddSeconds(-2)
    Start-ScheduledTask -TaskName $TaskName
    $deadline = (Get-Date).AddMinutes(3)
    do {
        Start-Sleep -Seconds 2
        $task = Get-AutoPullTask
        $info = Get-ScheduledTaskInfo -TaskName $TaskName
        $finished = ($task.State -ne 'Running') -and ($info.LastRunTime -ge $startedAt)
    } until ($finished -or ((Get-Date) -gt $deadline))

    if (-not $finished) {
        Write-Host 'The test run has not finished yet. Run autopull.cmd later to check the result.' -ForegroundColor Yellow
    }
    elseif ($info.LastTaskResult -eq 0) {
        Write-Host ''
        Write-Host ("Automatic update is ON. This PC checks GitHub every {0} min while you are logged on." -f $IntervalMinutes) -ForegroundColor Green
        Write-Host 'A Windows notification appears when new machining data arrives.' -ForegroundColor Green
    }
    else {
        Write-Host ("The test run ended with code {0}. Run autopull.cmd again to see the log." -f $info.LastTaskResult) -ForegroundColor Yellow
    }
}

function Disable-AutoPull {
    $task = Get-AutoPullTask
    if ($null -eq $task) {
        Write-Host 'Automatic update is already OFF.' -ForegroundColor DarkGray
        return
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        Remove-Item -LiteralPath $statePath -Force
    }
    Write-Host 'Automatic update is OFF. Use pull.cmd to update by hand.' -ForegroundColor Green
}

if ($Enable) {
    Enable-AutoPull
    exit 0
}
if ($Disable) {
    Disable-AutoPull
    exit 0
}

Show-Status
Write-Host ''
$task = Get-AutoPullTask
if ($null -eq $task) {
    $answer = Read-Host ("Turn automatic update ON (check every {0} minutes)? [Y/n]" -f $IntervalMinutes)
    if ($answer -notmatch '^\s*[nN]') {
        Write-Host ''
        Enable-AutoPull
    }
}
elseif (-not (Test-TaskUsesThisFolder -Task $task)) {
    $answer = Read-Host 'Switch automatic update to THIS folder? [Y/n]'
    if ($answer -notmatch '^\s*[nN]') {
        Write-Host ''
        Enable-AutoPull
    }
}
else {
    $answer = Read-Host 'Turn automatic update OFF? [y/N]'
    if ($answer -match '^\s*[yY]') {
        Disable-AutoPull
    }
}
exit 0
