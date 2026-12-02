[CmdletBinding()]
param(
    [Parameter()]
    [string] $Root
)

# Unattended update for the facility PC. Task Scheduler starts this script in a hidden
# console every few minutes (see Setup-EpAutoPull.ps1). It runs Pull-EpFiles.ps1, keeps a
# log under .git, and shows a Windows notification when new machining data arrives or
# when updates keep failing. All safety checks stay in Pull-EpFiles.ps1.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent $PSScriptRoot
}

$rootPath = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
$pullScript = Join-Path $PSScriptRoot 'Pull-EpFiles.ps1'
$dataDirectory = Join-Path $rootPath '.git'
if (-not (Test-Path -LiteralPath $dataDirectory -PathType Container)) {
    $dataDirectory = $env:TEMP
}
$logPath = Join-Path $dataDirectory 'ep-autopull.log'
$statePath = Join-Path $dataDirectory 'ep-autopull-state.json'
$maxLogBytes = 1MB
# Exit code 1 (stopped to protect local files) is reported after two runs in a row, so a
# clash with a manual pull.cmd does not alarm anyone. Exit code 2 (GitHub unreachable) is
# reported only after it has lasted this long.
$networkAlertDelay = New-TimeSpan -Minutes 60
$toastFileLimit = 4

# A background run must never wait for a login window or a stalled connection.
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
$env:GIT_HTTP_LOW_SPEED_LIMIT = '1000'
$env:GIT_HTTP_LOW_SPEED_TIME = '60'

function Write-Log {
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Lines)

    try {
        if ((Test-Path -LiteralPath $logPath -PathType Leaf) -and ((Get-Item -LiteralPath $logPath).Length -gt $maxLogBytes)) {
            Move-Item -LiteralPath $logPath -Destination ($logPath + '.old') -Force
        }
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $text = @($Lines | ForEach-Object { "{0}  {1}" -f $stamp, $_ })
        Add-Content -LiteralPath $logPath -Value $text -Encoding UTF8
    }
    catch {
        # Logging must never stop the update itself.
    }
}

function Read-State {
    $state = [pscustomobject]@{
        lastRun          = ''
        lastExitCode     = 0
        lastMessage      = ''
        failureCount     = 0
        failureSince     = ''
        notifiedFailure  = ''
    }
    try {
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            $saved = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($property in $saved.PSObject.Properties) {
                if ($null -ne $state.PSObject.Properties[$property.Name]) {
                    $state.($property.Name) = $property.Value
                }
            }
        }
    }
    catch {
        # A damaged state file only resets the notification history.
    }
    return $state
}

function Save-State {
    param([Parameter(Mandatory)] $State)

    try {
        $State | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
    }
    catch {
    }
}

function Get-GitOutput {
    param([Parameter(Mandatory)][string[]] $Arguments)

    # Git writes paths as UTF-8; Windows PowerShell 5.1 would decode them with CP932.
    # 'Stop' would turn a redirected stderr line into an exception in PowerShell 5.1.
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
        return $null
    }
    return , $output
}

function Get-HeadCommit {
    $output = Get-GitOutput -Arguments @('rev-parse', 'HEAD')
    if (($null -eq $output) -or ($output.Count -eq 0)) {
        return ''
    }
    return [string] $output[0]
}

function Show-Toast {
    param(
        [Parameter(Mandatory)][string] $Title,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Lines,
        [Parameter()][string] $OpenPath
    )

    try {
        [void] [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void] [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]

        $launch = ''
        if (-not [string]::IsNullOrWhiteSpace($OpenPath)) {
            # Clicking the notification opens this folder in Explorer.
            $launch = ' activationType="protocol" launch="{0}"' -f [System.Security.SecurityElement]::Escape(([Uri] $OpenPath).AbsoluteUri)
        }
        $body = ($Lines | ForEach-Object { [System.Security.SecurityElement]::Escape($_) }) -join "`n"
        $xmlText = '<toast{0}><visual><binding template="ToastGeneric"><text>{1}</text><text>{2}</text><text placement="attribution">ep_files</text></binding></visual></toast>' -f $launch, [System.Security.SecurityElement]::Escape($Title), $body

        $xml = [Windows.Data.Xml.Dom.XmlDocument]::new()
        $xml.LoadXml($xmlText)
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        # Windows PowerShell's own app ID, so no extra registration is needed.
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
    }
    catch {
        Write-Log -Lines @("Notification failed: {0}" -f $_.Exception.Message)
    }
}

trap {
    Write-Log -Lines @("AutoPull error: {0}" -f $_.Exception.Message)
    exit 1
}

$now = Get-Date
$state = Read-State
$headBefore = Get-HeadCommit

# Run the normal pull in a child process so its exit code and messages can be recorded.
$powershellPath = Join-Path $PSHOME 'powershell.exe'
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $pullOutput = @(& $powershellPath -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $pullScript -Root $rootPath 2>&1 |
        ForEach-Object {
            # Git's stderr arrives as ErrorRecords; their message is the original line.
            $line = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string] $_ }
            $line.TrimEnd()
        } |
        Where-Object { $_ -ne '' })
    $pullExitCode = $LASTEXITCODE
}
finally {
    $ErrorActionPreference = $previousPreference
}
if ($null -eq $pullExitCode) {
    $pullExitCode = 1
}
if ($pullExitCode -eq 3) {
    # push.cmd or repair.cmd is running on this PC; simply try again next time.
    exit 3
}

$headAfter = Get-HeadCommit
$errorLines = @($pullOutput | Where-Object { $_ -like 'ERROR: *' })
$message = if ($errorLines.Count -gt 0) { $errorLines[-1].Substring(7) } elseif ($pullExitCode -ne 0) { "Pull failed with exit code $pullExitCode." } else { '' }

if ($pullExitCode -eq 0) {
    if ($state.failureCount -gt 0) {
        Write-Log -Lines @('Automatic update is working again.')
    }
    if (-not [string]::IsNullOrEmpty([string] $state.notifiedFailure)) {
        Show-Toast -Title 'Machining data updates resumed' -Lines @('This PC is receiving new files again.')
    }
    $state.failureCount = 0
    $state.failureSince = ''
    $state.notifiedFailure = ''

    # Pull-EpFiles.ps1 turns commits left by a failed push.cmd back into plain files.
    $recoveredLines = @($pullOutput | Where-Object { $_ -match '^Recovered (\d+) new file' })
    if ($recoveredLines.Count -gt 0) {
        $recoveredCount = [int] ([regex]::Match($recoveredLines[0], '^Recovered (\d+)').Groups[1].Value)
        Write-Log -Lines @($recoveredLines[0])
        Show-Toast -Title ("{0} file(s) from this PC are not on GitHub" -f $recoveredCount) `
            -Lines @('The last push.cmd on this PC did not finish. The files were kept.', 'Run push.cmd to upload them.') -OpenPath $rootPath
    }

    if ((-not [string]::IsNullOrEmpty($headBefore)) -and ($headBefore -ne $headAfter)) {
        # Compare from the common ancestor: after a recovery, HEAD moved back first, and the
        # recovered files must not be reported as deleted.
        $baseOutput = Get-GitOutput -Arguments @('merge-base', $headBefore, $headAfter)
        $baseCommit = if (($null -ne $baseOutput) -and ($baseOutput.Count -gt 0)) { [string] $baseOutput[0] } else { $headBefore }
        $changes = Get-GitOutput -Arguments @('diff', '--name-status', '--no-renames', $baseCommit, $headAfter)
        if ($null -eq $changes) {
            $changes = @()
        }
        Write-Log -Lines (@("Updated {0} -> {1}" -f $headBefore.Substring(0, 7), $headAfter.Substring(0, 7)) + @($changes | ForEach-Object { "  $_" }))

        # Notify only about machining data (EQUIPMENT/YYYY-MM-DD/file), not tool updates.
        $addedData = @($changes | ForEach-Object {
            $parts = $_ -split "`t", 2
            if (($parts.Count -eq 2) -and ($parts[0] -eq 'A') -and ($parts[1].Split('/').Count -eq 3) -and (-not $parts[1].StartsWith('tools/'))) {
                $parts[1]
            }
        })
        if ($addedData.Count -gt 0) {
            $fileWord = if ($addedData.Count -eq 1) { 'file' } else { 'files' }
            $shown = @($addedData | Select-Object -First $toastFileLimit)
            if ($addedData.Count -gt $toastFileLimit) {
                $shown += ("... and {0} more" -f ($addedData.Count - $toastFileLimit))
            }
            $folder = Join-Path $rootPath ([System.IO.Path]::GetDirectoryName($addedData[0].Replace('/', '\')))
            Show-Toast -Title ("New machining data: {0} {1}" -f $addedData.Count, $fileWord) -Lines $shown -OpenPath $folder
        }
    }
}
else {
    if (([int] $state.failureCount -eq 0) -or [string]::IsNullOrEmpty([string] $state.failureSince)) {
        $state.failureSince = $now.ToString('o')
    }
    $state.failureCount = [int] $state.failureCount + 1
    $failureSince = [DateTime]::Parse([string] $state.failureSince, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)

    $isRepeated = $message -eq [string] $state.lastMessage
    if (($state.failureCount -eq 1) -or (-not $isRepeated)) {
        Write-Log -Lines (@("Automatic update failed (exit code $pullExitCode).") + @($pullOutput | ForEach-Object { "  $_" }))
    }

    $shouldNotify = if ($pullExitCode -eq 2) {
        ($now - $failureSince) -ge $networkAlertDelay
    }
    else {
        $state.failureCount -ge 2
    }
    if ($shouldNotify -and ($message -ne [string] $state.notifiedFailure)) {
        $detail = if ($pullExitCode -eq 2) {
            "GitHub has been unreachable since {0}." -f $failureSince.ToString('MM-dd HH:mm')
        }
        else {
            $message
        }
        $action = if ($pullExitCode -eq 2) { 'Check the network. pull.cmd shows the details.' } else { 'Double-click repair.cmd to fix it. pull.cmd shows the details.' }
        Show-Toast -Title 'Machining data is NOT updating' -Lines @($detail, $action) -OpenPath $rootPath
        Write-Log -Lines @("Notified: $detail")
        $state.notifiedFailure = $message
    }
}

$state.lastRun = $now.ToString('o')
$state.lastExitCode = $pullExitCode
$state.lastMessage = $message
Save-State -State $state
exit $pullExitCode
