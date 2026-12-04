# Claude Code status line for Unlazier (Windows).
#
# Claude Code sends the usage windows (5-hour and weekly) only to the status line command.
# This script shows them and saves them to <claude home>\state\rate_limits.json, where the
# Unlazier hook reads them to tell the agent its current usage.
#
# Installed at <claude home>\unlazier\claude-statusline.ps1. This file is kept ASCII-only
# because Windows PowerShell 5.1 reads scripts without a byte order mark in the legacy code
# page; the bar characters are built from their code points instead.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$ClaudeHome = Split-Path -Parent $PSScriptRoot
$StateFile = [System.IO.Path]::Combine($ClaudeHome, 'state', 'rate_limits.json')
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$BarWidth = 10
$FilledCharacter = [string][char]0x2588
$EmptyCharacter = [string][char]0x2591
$MiddleDot = [string][char]0x00B7
$WindowNames = @('five_hour', 'seven_day')
# How long after its reset a window missing from the payload still keeps its saved reading.
$ResetGraceSeconds = 900

function Get-JsonProperty {
    param($Object, [string]$Name)
    if ($Object -is [System.Management.Automation.PSCustomObject] -and $null -ne $Object.PSObject.Properties[$Name]) {
        return , $Object.PSObject.Properties[$Name].Value
    }
    return $null
}

function Test-Number {
    param($Value)
    return ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or ($Value -is [decimal])
}

function Format-Bar {
    param([double]$Percent)
    $filled = [System.Math]::Max(0, [System.Math]::Min($BarWidth, [int][System.Math]::Floor($Percent / 10 + 0.5)))
    return ($FilledCharacter * $filled) + ($EmptyCharacter * ($BarWidth - $filled))
}

function Format-Remaining {
    param($ResetsAt, [double]$Now)
    if ($null -eq $ResetsAt) {
        return '?'
    }
    $seconds = [long][System.Math]::Max([System.Math]::Floor([double]$ResetsAt - $Now), 0)
    $days = [long][System.Math]::Floor($seconds / 86400)
    $hours = [long][System.Math]::Floor(($seconds % 86400) / 3600)
    $minutes = [long][System.Math]::Floor(($seconds % 3600) / 60)
    if ($days -gt 0) {
        return "${days}d ${hours}h ${minutes}m"
    }
    if ($hours -gt 0) {
        return "${hours}h ${minutes}m"
    }
    return "${minutes}m"
}

# Renders one window as: "Session 5h: [##........] 24% . resets in 1h 2m" (with block characters).
function Format-Window {
    param([string]$Label, $Window, [double]$Now)
    $percent = Get-JsonProperty $Window 'used_percentage'
    if ($null -eq $percent) {
        return "${Label}: no data"
    }
    $rounded = [long][System.Math]::Floor([double]$percent + 0.5)
    $remaining = Format-Remaining (Get-JsonProperty $Window 'resets_at') $Now
    return "${Label}: [$(Format-Bar ([double]$percent))] $rounded% $MiddleDot resets in $remaining"
}

# The file saved before, or $null when it is missing, unreadable, or not one JSON object: there is
# then no window to keep.
function Read-SavedRateLimits {
    try {
        $text = [System.IO.File]::ReadAllText($StateFile)
        # PowerShell 7 unwraps a one-element array into its element, so the text tells an object
        # from an array.
        if ($text -notmatch '^[ \t\r\n]*\{') {
            return $null
        }
        return $text | ConvertFrom-Json
    } catch {
        return $null
    }
}

# True when the reset time of the window has passed, by the grace period at most.
function Test-JustReset {
    param($Window, [long]$Now)
    $resetsAt = Get-JsonProperty $Window 'resets_at'
    if (-not (Test-Number $resetsAt)) {
        return $false
    }
    $secondsSinceReset = $Now - [double]$resetsAt
    return $secondsSinceReset -ge 0 -and $secondsSinceReset -le $ResetGraceSeconds
}

# Two status lines can refresh at the same moment, so each writes its own temporary file, under
# a name nobody can guess, and moves it into place in one step.
function Save-RateLimits {
    param($RateLimits)
    $capturedAt = [System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $snapshot = [ordered]@{ captured_at = $capturedAt }
    foreach ($property in $RateLimits.PSObject.Properties) {
        $snapshot[$property.Name] = $property.Value
    }
    # Claude Code leaves a window out of the payload from its reset until the first response of
    # the new window. Saved as missing, the window would read as unknown usage, and the hook would
    # pace the session more strictly than its real 0% asks. So a window without a reading keeps
    # the saved one while its reset time has passed, which the hook reads as 0%. The grace period
    # keeps a window that stays missing from counting as 0% forever.
    $saved = Read-SavedRateLimits
    foreach ($name in $WindowNames) {
        $hasReading = Test-Number (Get-JsonProperty (Get-JsonProperty $RateLimits $name) 'used_percentage')
        $savedWindow = Get-JsonProperty $saved $name
        if (-not $hasReading -and (Test-JustReset $savedWindow $capturedAt)) {
            $snapshot[$name] = $savedWindow
        }
    }
    $json = ConvertTo-Json -InputObject ([pscustomobject]$snapshot) -Depth 20 -Compress
    $stateFolder = Split-Path -Parent $StateFile
    $temporaryFile = [System.IO.Path]::Combine($stateFolder, ".rate_limits.$([guid]::NewGuid().ToString('N'))")
    [void][System.IO.Directory]::CreateDirectory($stateFolder)
    try {
        [System.IO.File]::WriteAllText($temporaryFile, $json, $Utf8NoBom)
        Move-Item -LiteralPath $temporaryFile -Destination $StateFile -Force
    } finally {
        if (Test-Path -LiteralPath $temporaryFile) {
            Remove-Item -LiteralPath $temporaryFile -Force
        }
    }
}

function Write-Text {
    param([string]$Text)
    # Raw UTF-8 bytes: the console code page cannot represent the bar characters.
    $bytes = $Utf8NoBom.GetBytes($Text)
    $standardOutput = [Console]::OpenStandardOutput()
    try {
        $standardOutput.Write($bytes, 0, $bytes.Length)
        $standardOutput.Flush()
    } finally {
        $standardOutput.Dispose()
    }
}

function Invoke-Main {
    $payloadText = [Console]::In.ReadToEnd()
    try {
        $payload = $payloadText | ConvertFrom-Json
    } catch {
        # A broken payload should degrade the status line, not replace it with an error.
        Write-Text "Usage: no data`n"
        return
    }
    $rateLimits = Get-JsonProperty $payload 'rate_limits'
    if ($rateLimits -is [System.Management.Automation.PSCustomObject] -and @($rateLimits.PSObject.Properties).Count -gt 0) {
        try {
            Save-RateLimits $rateLimits
        } catch {
            [Console]::Error.WriteLine("rate_limits not saved to ${StateFile}: $($_.Exception.Message)")
        }
    }
    $now = [System.DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
    $lines = @(
        (Format-Window 'Session 5h' (Get-JsonProperty $rateLimits 'five_hour') $now),
        (Format-Window 'Weekly    ' (Get-JsonProperty $rateLimits 'seven_day') $now)
    )
    Write-Text (($lines -join "`n") + "`n")
}

Invoke-Main
