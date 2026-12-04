# Unlazier context hook for Windows.
#
# Usage: inject.ps1 <harness> <event>, or inject.ps1 claude wait <session id>
#   prompt       prints the short reminder, the project rules line, and the usage line; runs on every
#                user prompt. Claude Code, which also runs it when a subagent hands back, gets the
#                reminder once per session and a pointer to the rule files on later prompts.
#   compact      prints the core principles (except in Claude Code, which reloads them itself), the
#                reminder, and the usage line; runs after context compaction, when the original
#                instructions may have been summarized away.
#   subagent     (Codex) prints only the usage line as PostToolUse context after each subagent call.
#   dispatch     (Claude Code, Codex) denies a subagent call that the usage band does not allow and
#                prints nothing otherwise; in Claude Code it counts each allowed call until its
#                subagent starts.
#   gate        (Claude Code) runs before every tool call, in the main agent and in subagents;
#                denies a call that a gate of the project's .unlazier/gates.json matches and
#                prints nothing otherwise.
#   tool         (Claude Code) runs after every tool call, in the main agent and in subagents; prints
#                the usage line when the band changed since that agent last heard it, or to the main
#                agent when it last heard it $UsageRefreshSeconds ago, asks the main agent for work
#                beside a lone background subagent in band 1, and tells subagents to wrap up in
#                band 4. Once per turn it gives the rule that governs the step: delegation after
#                the main agent's first Agent call, commit messages after a git commit. It also
#                records in the session state the skills that agents invoke.
#   stop         (Claude Code) keeps the turn going in band 4 until the waiter runs, once when the
#                agent ends the turn over usage in bands 2 and 3, and once per running subagent when
#                it ends the turn in bands 1 to 3 while subagents run; the first such hold of a turn
#                adds the rule against ending it over usage. It first forgets the subagents that
#                Claude Code no longer lists as running background tasks.
#   agent-start, agent-stop
#                (Claude Code) keep the count of running subagents that the gate reads in band 2.
#   wait         (Claude Code) started by the agent in the background in band 4: sleeps once until
#                the full window resets plus $WaitMarginSeconds and exits, which wakes the session.
#
# Rules loaded at session start lose weight as the context window fills, so the harness
# calls this hook to place a compact copy near the end of the context. Installed at
# <harness home>\unlazier\inject.ps1 next to reminder.md and AGENTS.md. The output is
# byte-for-byte the same as inject.sh. This file is kept ASCII-only because Windows
# PowerShell 5.1 reads scripts without a byte order mark in the legacy code page.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$ScriptDirectory = $PSScriptRoot
$HarnessHome = Split-Path -Parent $ScriptDirectory
$MaxReadingAgeSeconds = 900
# A reading further ahead than this (milliseconds instead of seconds, or a wrong clock) would never
# go stale, so it counts as stale at once.
$MaxClockSkewSeconds = 300
$MaxSectionTitles = 12
$MaxTitleCharacters = 60
$MaxTitleListCharacters = 400
$MaxProjectRulesBytes = 65536
$GatesFile = '.unlazier/gates.json'
$MaxGatesBytes = 65536
$MaxGates = 50
$MaxGateMessageCharacters = 300
# A pattern from the gates file runs before every tool call, so one that backtracks without end
# must not stall the call; jq has no such limit, so this only cuts patterns inject.sh would hang on.
$GatePatternTimeout = [System.TimeSpan]::FromSeconds(1)
# Control characters and the bidirectional controls U+202A-U+202E and U+2066-U+2069, built from
# code points so that this file stays ASCII.
$HiddenTitleCharacters = '[\p{Cc}' + [char]0x202A + '-' + [char]0x202E + [char]0x2066 + '-' + [char]0x2069 + ']'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Usage bands, as in rules/parallelism.md: a rounded percentage up to the first limit is band 1, up
# to the second band 2, up to the third band 3, and above it band 4. The stricter window sets the band.
$FiveHourBandLimits = @(70, 85, 95)
$WeeklyBandLimits = @(90, 95, 98)
$UnknownUsageBand = 2
$Band2SubagentLimit = 2
$WaitMarginSeconds = 180
$StateDirectory = [System.IO.Path]::Combine($ScriptDirectory, 'state')
# A subagent killed or cut by an API error may never report its end, and an allowed launch may never
# start (the user can refuse its permission), so their places in the count expire.
$MaxSubagentSeconds = 18000
$MaxReservationSeconds = 120
# The main agent hears the usage line again after this long in the same band, so that a long turn
# sees the percentages move.
$UsageRefreshSeconds = 600
# A command that runs git commit: "git", any "-C <dir>" or "-c <key>=<value>" options, then the word
# "commit", at the start of the command or of a line, or after &&, ; or |. A rare false positive
# costs only one rule section.
$GitCommitPattern = '(^|&&|;|\||\n)\s*git(\s+-[Cc]\s+\S+)*\s+commit(\s|$)'
$MaxSkillNameCharacters = 128
$MaxSessionFileDays = 7
# As long as inject.sh tries for its lock before it gives up.
$LockTimeoutMilliseconds = 5000
# A stop message that gives usage as the reason, in English, Portuguese, and Spanish; the i with an
# acute accent is built from its code point so that this file stays ASCII.
$UsageStopPattern = '(5-hour|five-hour|weekly|usage) (window|limit)|rate limit|janela (de 5 horas|semanal|de uso)|' +
    'limite (de uso|semanal)|ventana (de 5 horas|semanal|de uso)|l[i' + [char]0x00ED + ']mite (de uso|semanal)'
$HookInput = $null

# Opens the file with FileShare.ReadWrite because Codex keeps its session log open for
# writing; the default sharing mode would fail with a sharing violation.
function Read-SharedText {
    param([string]$Path)
    $stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $reader = New-Object System.IO.StreamReader($stream, $Utf8NoBom)
        try {
            return $reader.ReadToEnd()
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

# Reads at most the first $MaxBytes bytes, as head -c does in inject.sh. Like jq there, the decoder
# keeps a byte order mark as text and turns invalid or cut UTF-8 sequences into U+FFFD.
function Read-SharedTextPrefix {
    param([string]$Path, [int]$MaxBytes)
    $stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $buffer = New-Object byte[] $MaxBytes
        $count = 0
        do {
            $read = $stream.Read($buffer, $count, $MaxBytes - $count)
            $count += $read
        } while ($read -gt 0 -and $count -lt $MaxBytes)
        return $Utf8NoBom.GetString($buffer, 0, $count)
    } finally {
        $stream.Dispose()
    }
}

# A Windows checkout may convert the payload to CRLF; LF keeps the output identical to inject.sh.
function Read-PayloadText {
    param([string]$Name)
    return (Read-SharedText ([System.IO.Path]::Combine($ScriptDirectory, $Name))) -replace "`r`n", "`n"
}

function Get-JsonProperty {
    param($Object, [string]$Name)
    if ($Object -is [System.Management.Automation.PSCustomObject] -and $null -ne $Object.PSObject.Properties[$Name]) {
        return , $Object.PSObject.Properties[$Name].Value
    }
    return $null
}

function Get-UnixTimeNow {
    return [System.DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
}

# PowerShell 7 turns ISO dates into DateTime while 5.1 keeps strings; both are accepted.
# Fractions of a second are dropped, as jq's fromdateiso8601 does.
function ConvertTo-UnixSeconds {
    param($Value)
    if ($Value -is [System.DateTime]) {
        $utc = $Value
        if ($Value.Kind -eq [System.DateTimeKind]::Local) {
            $utc = $Value.ToUniversalTime()
        }
        return [double]([System.DateTimeOffset]::new([System.DateTime]::SpecifyKind($utc, 'Utc'))).ToUnixTimeSeconds()
    }
    if ($Value -is [string]) {
        $parsed = [System.DateTimeOffset]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal)
        return [double]$parsed.ToUnixTimeSeconds()
    }
    return $null
}

function Test-Number {
    param($Value)
    return ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or ($Value -is [decimal])
}

# A window as Percent and ResetsAt. A window whose reset time has passed has reset, so it counts as
# 0% until the next reading; a value that is not a number counts as missing, as in inject.sh.
function Get-UsageWindow {
    param($Percent, $ResetsAt, [double]$Now)
    if (-not (Test-Number $Percent)) {
        return @{ Percent = $null; ResetsAt = $null }
    }
    if (-not (Test-Number $ResetsAt)) {
        return @{ Percent = [double]$Percent; ResetsAt = $null }
    }
    if ([double]$ResetsAt -le $Now) {
        return @{ Percent = 0.0; ResetsAt = $null }
    }
    return @{ Percent = [double]$Percent; ResetsAt = [double]$ResetsAt }
}

function Read-ClaudeUsage {
    param([double]$Now)
    $stateFile = [System.IO.Path]::Combine($HarnessHome, 'state', 'rate_limits.json')
    if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) {
        return $null
    }
    $text = Read-SharedText $stateFile
    # Only a single JSON object is a reading, as in inject.sh. PowerShell 7 unwraps a one-element
    # array into its element, so the text tells an object from an array.
    if ($text -notmatch '^[ \t\r\n]*\{') {
        return $null
    }
    $state = $text | ConvertFrom-Json
    $fiveHour = Get-JsonProperty $state 'five_hour'
    $sevenDay = Get-JsonProperty $state 'seven_day'
    $capturedAt = Get-JsonProperty $state 'captured_at'
    if (-not (Test-Number $capturedAt)) {
        $capturedAt = $null
    }
    return @{
        FiveHour = Get-UsageWindow (Get-JsonProperty $fiveHour 'used_percentage') (Get-JsonProperty $fiveHour 'resets_at') $Now
        Weekly = Get-UsageWindow (Get-JsonProperty $sevenDay 'used_percentage') (Get-JsonProperty $sevenDay 'resets_at') $Now
        CapturedAt = $capturedAt
    }
}

function Find-NewestRollout {
    $sessionsDirectory = [System.IO.Path]::Combine($HarnessHome, 'sessions')
    if (-not (Test-Path -LiteralPath $sessionsDirectory -PathType Container)) {
        return $null
    }
    [string[]]$rollouts = @(Get-ChildItem -LiteralPath $sessionsDirectory -Recurse -File -Force |
        Where-Object { $_.Name -like 'rollout-*.jsonl' } |
        ForEach-Object { $_.FullName })
    if ($rollouts.Count -eq 0) {
        return $null
    }
    # Rollout paths are sessions\YYYY\MM\DD\rollout-<timestamp>-<id>.jsonl, so the ordinal
    # maximum is the most recent session.
    [System.Array]::Sort($rollouts, [System.StringComparer]::Ordinal)
    return $rollouts[$rollouts.Count - 1]
}

function Find-LastRateLimitEvent {
    param([string]$Path)
    $lines = (Read-SharedText $Path) -split "`n"
    for ($index = $lines.Count - 1; $index -ge 0; $index--) {
        # Parsing every line of a long session is slow; only token_count lines can match.
        if (-not $lines[$index].Contains('"token_count"')) {
            continue
        }
        try {
            $record = $lines[$index] | ConvertFrom-Json
        } catch {
            # The last line can be half-written while Codex appends to the log; the previous
            # complete event is the latest reading, as with jq in inject.sh.
            continue
        }
        $payload = Get-JsonProperty $record 'payload'
        if ((Get-JsonProperty $record 'type') -eq 'event_msg' -and (Get-JsonProperty $payload 'type') -eq 'token_count' `
                -and $null -ne (Get-JsonProperty $payload 'rate_limits')) {
            return $record
        }
    }
    return $null
}

function Read-CodexUsage {
    param([double]$Now)
    $rollout = Find-NewestRollout
    if ($null -eq $rollout) {
        return $null
    }
    $record = Find-LastRateLimitEvent $rollout
    if ($null -eq $record) {
        return $null
    }
    $capturedAt = ConvertTo-UnixSeconds (Get-JsonProperty $record 'timestamp')
    if ($null -eq $capturedAt) {
        return $null
    }
    $rateLimits = Get-JsonProperty (Get-JsonProperty $record 'payload') 'rate_limits'
    $windows = @(@((Get-JsonProperty $rateLimits 'primary'), (Get-JsonProperty $rateLimits 'secondary')) |
        Where-Object { $null -ne $_ })
    return @{
        FiveHour = Select-CodexWindow $windows 300 $capturedAt $Now
        Weekly = Select-CodexWindow $windows 10080 $capturedAt $Now
        CapturedAt = $capturedAt
    }
}

# Windows are matched by length (300 minutes = 5 hours, 10080 = one week), not by position; the
# first one of that length with a percentage counts.
function Select-CodexWindow {
    param([object[]]$Windows, [int]$Minutes, [double]$CapturedAt, [double]$Now)
    foreach ($window in $Windows) {
        $percent = Get-JsonProperty $window 'used_percent'
        if ((Get-JsonProperty $window 'window_minutes') -ne $Minutes -or -not (Test-Number $percent)) {
            continue
        }
        $resetsAt = Get-JsonProperty $window 'resets_at'
        $resetsInSeconds = Get-JsonProperty $window 'resets_in_seconds'
        if (-not (Test-Number $resetsAt) -and (Test-Number $resetsInSeconds)) {
            $resetsAt = $CapturedAt + $resetsInSeconds
        }
        return Get-UsageWindow $percent $resetsAt $Now
    }
    return Get-UsageWindow $null $null $Now
}

function Format-Percent {
    param($Value)
    if ($null -eq $Value) {
        return 'unknown'
    }
    return $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture) + '%'
}

# The usage reading of the harness, or $null. A missing or corrupt usage file must not break the
# hook: the reading becomes unknown, as in inject.sh, and the cause goes to stderr where the
# harness logs it.
function Read-Usage {
    param([string]$Harness, [double]$Now)
    try {
        if ($Harness -eq 'claude') {
            return Read-ClaudeUsage $Now
        }
        return Read-CodexUsage $Now
    } catch {
        [Console]::Error.WriteLine("inject.ps1: usage reading failed: $($_.Exception.Message)")
        return $null
    }
}

function Test-StaleReading {
    param($CapturedAt, [double]$Now)
    return $null -eq $CapturedAt -or ($Now - $CapturedAt) -gt $MaxReadingAgeSeconds -or
        ($CapturedAt - $Now) -gt $MaxClockSkewSeconds
}

# A window with its percentage rounded as shown, so the band agrees with the number the model
# reads: one band above the first for each limit the percentage passes. A window without a
# reading counts as band 2.
function Get-BandedWindow {
    param($Window, [int[]]$Limits)
    if ($null -eq $Window.Percent) {
        return @{ Percent = $null; Band = $UnknownUsageBand; ResetsAt = $null }
    }
    $percent = [long][System.Math]::Floor($Window.Percent + 0.5)
    $band = 1 + @($Limits | Where-Object { $percent -gt $_ }).Count
    return @{ Percent = $percent; Band = $band; ResetsAt = $Window.ResetsAt }
}

# The latest known reset of the full windows, or 0 when no full window has one.
function Get-ResumeTime {
    param([object[]]$Windows)
    $resets = @($Windows | Where-Object { $_.Band -eq 4 -and $null -ne $_.ResetsAt } | ForEach-Object { $_.ResetsAt })
    if ($resets.Count -eq 0) {
        return [long]0
    }
    return [long][System.Math]::Floor(($resets | Measure-Object -Maximum).Maximum)
}

# The band, the time the full windows reset (0 when none is full or its reset is unknown), and the
# usage text of the harness. A stale reading counts as band 2.
function Get-UsageSummary {
    param([string]$Harness)
    $now = Get-UnixTimeNow
    switch ($Harness) {
        'claude' { $source = 'Claude Code status line' }
        'codex' { $source = 'Codex session log' }
        default { return @{ Band = $UnknownUsageBand; ResumeAt = [long]0; Text = 'Usage: unknown (this tool does not expose usage windows)' } }
    }
    $reading = Read-Usage $Harness $now
    if ($null -eq $reading) {
        return @{ Band = $UnknownUsageBand; ResumeAt = [long]0; Text = 'Usage: unknown (no usage reading available)' }
    }
    if (Test-StaleReading $reading.CapturedAt $now) {
        return @{ Band = $UnknownUsageBand; ResumeAt = [long]0; Text = 'Usage: unknown (no usage reading from the last 15 minutes)' }
    }
    $fiveHour = Get-BandedWindow $reading.FiveHour $FiveHourBandLimits
    $weekly = Get-BandedWindow $reading.Weekly $WeeklyBandLimits
    $ageMinutes = ([long][System.Math]::Floor(($now - $reading.CapturedAt) / 60)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    return @{
        Band = [System.Math]::Max($fiveHour.Band, $weekly.Band)
        ResumeAt = Get-ResumeTime @($fiveHour, $weekly)
        Text = "Usage: 5h $(Format-Percent $fiveHour.Percent) | weekly $(Format-Percent $weekly.Percent) (source: $source, $ageMinutes min old)"
    }
}

# What the band asks of the agent. Only Claude Code can wake a session from a background command,
# so only there does band 4 end in a wait instead of a report to the user.
function Get-BandRule {
    param([string]$Harness, [int]$Band)
    switch ($Band) {
        1 { return 'Band 1: maximum parallelism.' }
        2 { return "Band 2: start a subagent only while fewer than $Band2SubagentLimit are running." }
        3 { return 'Band 3: start no subagent; continue the work yourself in this session.' }
        4 {
            if ($Harness -eq 'claude') {
                return 'Band 4: start nothing new; running subagents wrap up, then start the waiter and end the turn.'
            }
            return 'Band 4: start nothing new; finish the current step, report, and wait for the user.'
        }
        default { throw "unknown band '$Band'" }
    }
}

# The usage summary with Line, the usage text followed by the rule of its band.
function Get-UsageStatus {
    param([string]$Harness)
    $status = Get-UsageSummary $Harness
    $status.Line = "$($status.Text). $(Get-BandRule $Harness $status.Band)"
    return $status
}

# Windows PowerShell by its full path, as the installer writes the hook commands, so the command
# can never pick up a powershell script that the repository ships.
function Get-WaiterInstruction {
    param([string]$Session)
    $powerShell = 'powershell'
    if (-not [string]::IsNullOrEmpty($env:SystemRoot)) {
        $powerShell = [System.IO.Path]::Combine($env:SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe') -replace '\\', '/'
    }
    $command = '{0} -NoProfile -ExecutionPolicy Bypass -File "{1}/inject.ps1" claude wait {2}' -f $powerShell, ($ScriptDirectory -replace '\\', '/'), $Session
    return "Start the waiter now with run_in_background: $command. Let the running subagents wrap up, then end the turn; the waiter wakes the session after the reset."
}

function Write-HookError {
    param([string]$Message)
    [Console]::Error.WriteLine("inject.ps1: $Message")
}

# Claude Code passes the hook input as JSON on standard input, in UTF-8 whatever the console code
# page, so the bytes are decoded directly. Input that is not a JSON object carries no field, as
# with jq in inject.sh; PowerShell 7 unwraps a one-element array, so the text tells them apart.
function Read-HookInput {
    if (-not [Console]::IsInputRedirected) {
        return $null
    }
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $Utf8NoBom)
    try {
        $text = $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }
    if ($text -notmatch '^[ \t\r\n]*\{') {
        return $null
    }
    try {
        return $text | ConvertFrom-Json
    } catch {
        Write-HookError "the hook input is not JSON: $($_.Exception.Message)"
        return $null
    }
}

# A hook input field as text, as jq's '.[$name] // "" | tostring' gives the strings, numbers, and
# booleans the hooks compare. Objects and arrays, never a plain id or "true", become ''.
function Get-HookField {
    param([string]$Name)
    $value = Get-JsonProperty $HookInput $Name
    if ($value -is [string]) {
        return $value
    }
    if ($value -is [bool]) {
        if ($value) {
            return 'true'
        }
        return ''
    }
    if (Test-Number $value) {
        return [System.Convert]::ToString($value, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    return ''
}

# Session and agent ids come from the hook input and name files or JSON keys, so anything but a
# plain id is refused.
function Test-PlainId {
    param([string]$Id)
    return $Id -cmatch '^[A-Za-z0-9_-]{1,128}\z'
}

function Get-SessionFile {
    param([string]$Session)
    return [System.IO.Path]::Combine($StateDirectory, "session-$Session.json")
}

# Hooks of parallel tool calls run at the same time, so every access to the session state, reads
# included, holds its lock. A named mutex is exclusive in Windows PowerShell 5.1 and PowerShell 7,
# costs next to nothing when free, and Windows releases it when its holder dies, so no stale lock
# outlives a killed hook. Its name cannot hold a backslash, hence the hash of the path, which
# Windows compares without case.
function Enter-StateLock {
    param([string]$Path)
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = [System.BitConverter]::ToString($hash.ComputeHash($Utf8NoBom.GetBytes($Path.ToUpperInvariant()))) -replace '-', ''
    } finally {
        $hash.Dispose()
    }
    $mutex = New-Object System.Threading.Mutex($false, "Local\unlazier-$digest")
    $isLocked = $false
    try {
        try {
            $isLocked = $mutex.WaitOne($LockTimeoutMilliseconds)
        } catch [System.Threading.AbandonedMutexException] {
            # The previous holder died while holding the lock and Windows handed it over; the state
            # it left is whole, because every write replaces the file in one step.
            $isLocked = $true
        }
    } finally {
        if (-not $isLocked) {
            $mutex.Dispose()
        }
    }
    if (-not $isLocked) {
        throw "could not lock $Path"
    }
    return $mutex
}

function Exit-StateLock {
    param([System.Threading.Mutex]$Mutex)
    try {
        $Mutex.ReleaseMutex()
    } finally {
        $Mutex.Dispose()
    }
}

# The properties of a JSON object, or none for anything else.
function Get-ObjectProperties {
    param($Object)
    if ($Object -is [System.Management.Automation.PSCustomObject]) {
        return @($Object.PSObject.Properties)
    }
    return @()
}

# The parsed session file, or $null when it is missing or holds no JSON object.
function Read-StateDocument {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    $text = Read-SharedText $Path
    if ($text -notmatch '^[ \t\r\n]*\{') {
        return $null
    }
    try {
        return $text | ConvertFrom-Json
    } catch {
        Write-HookError "the session state in $Path is damaged and starts over: $($_.Exception.Message)"
        return $null
    }
}

# The session state with expired entries dropped: Agents (agent id -> start epoch), Reservations
# (epochs of allowed launches not started yet), Announced ("main" or agent id -> band last told),
# Held (agent id -> $true once a stop was held while it ran), UsageTold (epoch the main agent last
# heard the usage line, 0 for never), Reminded ($true once the session had the full reminder),
# Sections ("main" or agent id -> names of the rule sections given in the current turn), Skills
# (name of a skill an agent invoked -> $true), and Waiter ({pid, until} or $null). Anything damaged
# starts over empty. The caller holds the lock.
function Read-SessionState {
    param([string]$Path)
    $now = Get-UnixTimeNow
    $document = Read-StateDocument $Path
    $agents = [ordered]@{}
    Get-ObjectProperties (Get-JsonProperty $document 'agents') |
        Where-Object { (Test-Number $_.Value) -and $_.Value -gt $now - $MaxSubagentSeconds } |
        ForEach-Object { $agents[$_.Name] = $_.Value }
    $reservations = Get-JsonProperty $document 'reservations'
    if ($reservations -isnot [array]) {
        $reservations = @()
    }
    $announced = [ordered]@{}
    Get-ObjectProperties (Get-JsonProperty $document 'announced') | ForEach-Object { $announced[$_.Name] = $_.Value }
    $held = [ordered]@{}
    Get-ObjectProperties (Get-JsonProperty $document 'held') | ForEach-Object { $held[$_.Name] = $_.Value }
    $usageTold = Get-JsonProperty $document 'usage_told'
    if (-not (Test-Number $usageTold)) {
        $usageTold = 0
    }
    $reminded = Get-JsonProperty $document 'reminded'
    $sections = [ordered]@{}
    Get-ObjectProperties (Get-JsonProperty $document 'sections') | ForEach-Object {
        $names = @()
        if ($_.Value -is [array]) {
            $names = $_.Value
        }
        $sections[$_.Name] = [object[]]$names
    }
    $skills = [ordered]@{}
    Get-ObjectProperties (Get-JsonProperty $document 'skills') | ForEach-Object { $skills[$_.Name] = $_.Value }
    return @{
        Held = $held
        Agents = $agents
        Reservations = [object[]]@($reservations | Where-Object { (Test-Number $_) -and $_ -gt $now - $MaxReservationSeconds })
        Announced = $announced
        UsageTold = $usageTold
        Reminded = $reminded -is [bool] -and $reminded
        Sections = $sections
        Skills = $skills
        Waiter = Get-JsonProperty $document 'waiter'
    }
}

# The names given to the agent of the key in the current turn, or none.
function Get-GivenSections {
    param($State, [string]$Key)
    if ($null -eq $State.Sections[$Key]) {
        return , [object[]]@()
    }
    return , [object[]]$State.Sections[$Key]
}

# Writes the state as inject.sh does, compact JSON on one line. The new file replaces the old one in
# a single step, so a hook killed while writing leaves the old state whole. The caller holds the lock.
function Write-SessionState {
    param([string]$Path, $State)
    $document = [ordered]@{ agents = $State.Agents; reservations = $State.Reservations; announced = $State.Announced; held = $State.Held
        usage_told = $State.UsageTold; reminded = $State.Reminded; sections = $State.Sections; skills = $State.Skills }
    if ($null -ne $State.Waiter) {
        $document['waiter'] = $State.Waiter
    }
    [void][System.IO.Directory]::CreateDirectory($StateDirectory)
    $temporary = "$Path.$([System.IO.Path]::GetRandomFileName())"
    try {
        [System.IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $document -Depth 10 -Compress) + "`n", $Utf8NoBom)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            # PowerShell passes $null to a string parameter as '', which Replace refuses as a backup path.
            [System.IO.File]::Replace($temporary, $Path, [NullString]::Value)
        } else {
            [System.IO.File]::Move($temporary, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $temporary) {
            Remove-Item -LiteralPath $temporary -Force
        }
    }
}

# Applies a change, a script block that receives the state and edits it, under the lock.
function Edit-SessionState {
    param([string]$Path, [scriptblock]$Change)
    $lock = Enter-StateLock $Path
    try {
        $state = Read-SessionState $Path
        & $Change $state
        Write-SessionState $Path $state
    } finally {
        Exit-StateLock $lock
    }
}

# The harness runs the hook from the project, so the repository root comes from the working
# directory, or the directory itself outside a repository or without git.
function Get-ProjectRoot {
    $location = (Get-Location).ProviderPath
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        return $location
    }
    # Windows PowerShell 5.1 turns native stderr into terminating errors under 'Stop'.
    $ErrorActionPreference = 'Continue'
    $root = & git rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $root) {
        return $location
    }
    return [System.IO.Path]::GetFullPath(@($root)[0])
}

# The project's own instruction file for the harness, or $null for harnesses without one.
function Find-ProjectRulesFile {
    param([string]$Harness)
    switch ($Harness) {
        'claude' { $names = @('CLAUDE.md', '.claude/CLAUDE.md') }
        { $_ -in @('codex', 'opencode', 'amp') } { $names = @('AGENTS.md') }
        'gemini' { $names = @('GEMINI.md') }
        default { return $null }
    }
    $root = Get-ProjectRoot
    foreach ($name in $names) {
        $path = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $name))
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return $path
        }
    }
    return $null
}

# Removes control characters (category Cc) and bidirectional controls, trims spaces, and cuts the
# title to $MaxTitleCharacters code points, as inject.sh does.
function Format-SectionTitle {
    param([string]$Text)
    $title = ($Text -replace $HiddenTitleCharacters, '').Trim(' ')
    $codePoints = [System.Text.Encoding]::UTF32.GetBytes($title)
    if ($codePoints.Length -gt 4 * $MaxTitleCharacters) {
        return [System.Text.Encoding]::UTF32.GetString($codePoints, 0, 4 * $MaxTitleCharacters) + '...'
    }
    return $title
}

# Keeps at most $MaxSectionTitles titles and stops before the list would pass
# $MaxTitleListCharacters code points; ", ..." marks titles left out.
function Join-SectionTitles {
    param([System.Collections.Generic.List[string]]$Titles)
    $kept = New-Object System.Collections.Generic.List[string]
    $characters = 0
    foreach ($title in $Titles) {
        $length = $characters + [System.Text.Encoding]::UTF32.GetByteCount($title) / 4
        if ($kept.Count -gt 0) {
            $length += 2
        }
        if ($kept.Count -eq $MaxSectionTitles -or $length -gt $MaxTitleListCharacters) {
            return ($kept -join ', ') + ', ...'
        }
        $kept.Add($title)
        $characters = $length
    }
    return $kept -join ', '
}

# The "## " titles of a Markdown file, comma-separated. The file comes from the repository but
# reaches the model as Unlazier's own text, so headings hidden from readers (in fenced code or HTML
# comments) are skipped and titles are cleaned and capped, as in inject.sh.
function Get-SectionTitles {
    param([string]$Path)
    $titles = New-Object System.Collections.Generic.List[string]
    $isFenced = $false
    $isCommented = $false
    foreach ($line in ((Read-SharedTextPrefix $Path $MaxProjectRulesBytes) -split "`n")) {
        # One title past the cap is enough to know that the list leaves some out.
        if ($titles.Count -gt $MaxSectionTitles) {
            break
        }
        if ($isFenced) {
            $isFenced = $line -notmatch '^(```|~~~)'
            continue
        }
        if (-not $isCommented -and $line -match '^(```|~~~)') {
            $isFenced = $true
            continue
        }
        $isHeading = -not $isCommented -and $line.StartsWith('## ', [System.StringComparison]::Ordinal)
        $visible = $line
        if ($isCommented) {
            if (-not $line.Contains('-->')) {
                continue
            }
            $visible = $line -replace '^.*?-->', ''
            $isCommented = $false
        }
        $visible = $visible -replace '<!--.*?-->', ''
        if ($visible.Contains('<!--')) {
            $visible = $visible -replace '<!--.*$', ''
            $isCommented = $true
        }
        if ($isHeading) {
            $title = Format-SectionTitle $visible.Substring(3)
            if ($title -ne '') {
                $titles.Add($title)
            }
        }
    }
    return Join-SectionTitles $titles
}

# The project's rules lose weight between compactions like the global ones, but repeating the
# whole file on every prompt would fill the context, so the reminder names it and its sections.
function Get-ProjectRulesLine {
    param([string]$Harness)
    $path = Find-ProjectRulesFile $Harness
    if ($null -eq $path) {
        return ''
    }
    # A file that cannot be read still gets its line, without sections: the reminder must not
    # break, and the path lets the agent open the file and see the error itself.
    try {
        $titles = Get-SectionTitles $path
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        $titles = ''
    }
    $displayPath = $path -replace '\p{Cc}', ''
    if ($titles) {
        return "- Project rules: $displayPath apply ($titles); re-read the relevant section before acting on it.`n"
    }
    return "- Project rules: $displayPath apply; re-read the relevant section before acting on it.`n"
}

function Remove-OldSessionFiles {
    if (-not (Test-Path -LiteralPath $StateDirectory -PathType Container)) {
        return
    }
    $cutoff = [System.DateTime]::UtcNow.AddDays(-$MaxSessionFileDays)
    Get-ChildItem -LiteralPath $StateDirectory -Filter 'session-*' -Force |
        Where-Object { $_.LastWriteTimeUtc -lt $cutoff } |
        Remove-Item -Recurse -Force
}

# The prompt carries the usage line, so the main agent has heard the current band, and the full
# reminder once; it starts a turn of the main agent, which may hear the rule sections again.
# Returns $true when the session already had the full reminder, and $false when the prompt cannot be
# recorded, so that the reminder is never lost. Session files older than a week belong to sessions
# long closed. Neither step may fail the prompt.
function Save-Prompt {
    param([string]$Session, [int]$Band)
    $prompt = @{ WasReminded = $false }
    try {
        Edit-SessionState (Get-SessionFile $Session) {
            param($state)
            $prompt.WasReminded = $state.Reminded
            $state.Announced['main'] = $Band
            $state.UsageTold = Get-UnixTimeNow
            $state.Reminded = $true
            $state.Sections['main'] = [object[]]@()
        }
    } catch {
        Write-HookError "the prompt was not recorded, so it gets the full reminder: $($_.Exception.Message)"
        $prompt.WasReminded = $false
    }
    try {
        Remove-OldSessionFiles
    } catch {
        Write-HookError "old session files were not removed: $($_.Exception.Message)"
    }
    return $prompt.WasReminded
}

function Get-FullReminder {
    param([string]$Harness)
    return (Read-PayloadText 'reminder.md') + (Get-ProjectRulesLine $Harness)
}

# Claude Code also fires the prompt event when a subagent hands back, so the full reminder goes out
# once per session and later prompts point to the rule files. In band 4 the waiter command names
# the session.
function Get-ClaudePromptContext {
    param($Usage)
    $session = Get-HookField 'session_id'
    $isSession = Test-PlainId $session
    if ($isSession -and (Save-Prompt $session $Usage.Band)) {
        $ruleFiles = [System.IO.Path]::Combine($HarnessHome, 'rules', 'unlazier-*.md')
        $text = "Unlazier rules are active (summary given at the start of this session; rule files: $ruleFiles). Re-read the relevant rule before acting on it.`n"
    } else {
        $text = Get-FullReminder 'claude'
    }
    $text += $Usage.Line + "`n"
    if ($isSession -and $Usage.Band -eq 4) {
        $text += (Get-WaiterInstruction $session) + "`n"
    }
    return $text
}

# Takes a place among the running subagents when fewer than the band 2 limit are taken. A state
# that cannot be read or written allows the call, as a missing session id does: the gate never
# blocks over a failure of its own.
function Add-SubagentReservation {
    param([string]$Path)
    try {
        $lock = Enter-StateLock $Path
        try {
            $state = Read-SessionState $Path
            if ($state.Agents.Count + $state.Reservations.Count -ge $Band2SubagentLimit) {
                return $false
            }
            $state.Reservations += (Get-UnixTimeNow)
            Write-SessionState $Path $state
            return $true
        } finally {
            Exit-StateLock $lock
        }
    } catch {
        Write-HookError "the running subagents were not counted, so the call is allowed: $($_.Exception.Message)"
        return $true
    }
}

# Why the band forbids a new subagent, or '' when it allows one. Codex reports no subagent start or
# end, so only Claude Code counts the running subagents in band 2.
function Get-DispatchReason {
    param([string]$Harness)
    $usage = Get-UsageStatus $Harness
    $session = Get-HookField 'session_id'
    # Without a session id the running subagents cannot be counted, so the call is allowed.
    $isClaudeSession = $Harness -eq 'claude' -and (Test-PlainId $session)
    switch ($usage.Band) {
        1 {
            # Band 1 allows every launch but still counts it, so that the tool event can tell a
            # launch sent alone from several sent in one message.
            if ($isClaudeSession) {
                try {
                    Edit-SessionState (Get-SessionFile $session) { param($state) $state.Reservations += (Get-UnixTimeNow) }
                } catch {
                    Write-HookError "the allowed launch was not counted: $($_.Exception.Message)"
                }
            }
            return ''
        }
        2 {
            if (-not $isClaudeSession -or (Add-SubagentReservation (Get-SessionFile $session))) {
                return ''
            }
            return "$($usage.Line) $Band2SubagentLimit subagents are running: wait for one to finish, or do this task yourself."
        }
        3 { return $usage.Line }
        4 {
            if ($isClaudeSession) {
                return "$($usage.Line) $(Get-WaiterInstruction $session)"
            }
            return $usage.Line
        }
        default { throw "unknown band '$($usage.Band)'" }
    }
}

# The facts of a tool call that the tool event acts on: the tool name, whether the call launched a
# subagent in the background, whether it ran git commit, and the name of the skill it invoked
# ($null for none, an empty name, or one longer than $MaxSkillNameCharacters code points).
function Get-ToolCallFacts {
    $tool = Get-HookField 'tool_name'
    $toolInput = Get-JsonProperty $HookInput 'tool_input'
    $command = Get-JsonProperty $toolInput 'command'
    $skill = Get-JsonProperty $toolInput 'skill'
    if ($tool -cne 'Skill' -or $skill -isnot [string] -or $skill -eq '' -or
        [System.Text.Encoding]::UTF32.GetByteCount($skill) / 4 -gt $MaxSkillNameCharacters) {
        $skill = $null
    }
    return @{
        Tool = $tool
        IsLaunched = (Get-JsonProperty (Get-JsonProperty $HookInput 'tool_response') 'status') -ceq 'async_launched'
        IsCommit = $tool -ceq 'Bash' -and $command -is [string] -and [regex]::IsMatch($command, $GitCommitPattern)
        Skill = $skill
    }
}

# What the tool event owes the agent of the key for the call: band when the band changed since the
# agent heard it; usage when the main agent is due the usage line (after a band change, when it last
# heard it $UsageRefreshSeconds ago, or with the delegate section); capacity when the main agent
# launched a subagent in the background in band 1 and it is the only one counted, running or about
# to start; the rule sections for the step not given in this turn: delegate after an Agent call of
# the main agent, commit after a git commit; and skill for a skill not recorded yet.
function Get-OwedByTool {
    param($State, [string]$Key, $Call, [int]$Band)
    $isMain = $Key -ceq 'main'
    $isBandChanged = "$($State.Announced[$Key])" -cne "$Band"
    $given = Get-GivenSections $State $Key
    $sections = @()
    if ($isMain -and $Call.Tool -ceq 'Agent' -and $given -cnotcontains 'delegate') {
        $sections += 'delegate'
    }
    if ($Call.IsCommit -and $given -cnotcontains 'commit') {
        $sections += 'commit'
    }
    $owed = @()
    if ($isBandChanged) {
        $owed += 'band'
    }
    $isUsageDue = $isBandChanged -or ((Get-UnixTimeNow) - $State.UsageTold -ge $UsageRefreshSeconds) -or ($sections -ccontains 'delegate')
    if ($isMain -and $isUsageDue) {
        $owed += 'usage'
    }
    if ($isMain -and $Call.Tool -ceq 'Agent' -and $Call.IsLaunched -and $Band -eq 1 -and
        ($State.Agents.Count + $State.Reservations.Count) -eq 1) {
        $owed += 'capacity'
    }
    $owed += $sections
    if ($null -ne $Call.Skill -and -not ($State.Skills[$Call.Skill] -is [bool] -and $State.Skills[$Call.Skill])) {
        $owed += 'skill'
    }
    return , [string[]]$owed
}

# Returns what the tool event owes the agent and records it under the lock, so that the hooks of
# parallel tool calls give each line once.
function Save-OwedByTool {
    param([string]$Path, [string]$Key, $Call, [int]$Band)
    $lock = Enter-StateLock $Path
    try {
        $state = Read-SessionState $Path
        $owed = Get-OwedByTool $state $Key $Call $Band
        if ($owed.Count -eq 0) {
            return , $owed
        }
        if ($owed -ccontains 'band') {
            $state.Announced[$Key] = $Band
        }
        if ($owed -ccontains 'usage') {
            $state.UsageTold = Get-UnixTimeNow
        }
        $sections = @($owed | Where-Object { $_ -cin @('delegate', 'commit') })
        if ($sections.Count -gt 0) {
            $state.Sections[$Key] = [object[]]((Get-GivenSections $state $Key) + $sections)
        }
        if ($owed -ccontains 'skill') {
            $state.Skills[$Call.Skill] = $true
        }
        Write-SessionState $Path $state
        return , $owed
    } finally {
        Exit-StateLock $lock
    }
}

# The lines of an installed rule file; a Windows checkout may have turned them into CRLF.
function Read-RuleLines {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return , [string[]]@()
    }
    return , [string[]](((Read-SharedText $Path) -replace "`r`n", "`n") -split "`n")
}

# The bullet of a Markdown rule file that starts with the given text, with its nested lines.
function Get-RuleBullet {
    param([string]$Path, [string]$Anchor)
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in (Read-RuleLines $Path)) {
        if ($kept.Count -gt 0 -and $line -notmatch '^[ \t]') {
            break
        }
        if ($kept.Count -gt 0 -or $line.StartsWith($Anchor, [System.StringComparison]::Ordinal)) {
            $kept.Add($line)
        }
    }
    return ($kept -join "`n").TrimEnd("`n")
}

# The "## " section of a Markdown file with the given title, numbered or not, up to the next "## "
# or "---" line.
function Get-MarkdownSection {
    param([string]$Path, [string]$Title)
    $kept = New-Object System.Collections.Generic.List[string]
    $isFound = $false
    foreach ($line in (Read-RuleLines $Path)) {
        if ($isFound -and $line -match '^(## |---)') {
            break
        }
        if ($line.StartsWith('## ', [System.StringComparison]::Ordinal)) {
            $isFound = ($line.Substring(3) -replace '^[0-9]+\. ', '') -ceq $Title
        }
        if ($isFound) {
            $kept.Add($line)
        }
    }
    return ($kept -join "`n").TrimEnd("`n")
}

# The text of a rule section, read from the installed rule files so that the hook holds no copy of
# it; '' when the file or its anchor is missing.
function Get-SectionText {
    param([string]$Name)
    $parallelism = [System.IO.Path]::Combine($HarnessHome, 'rules', 'unlazier-parallelism.md')
    try {
        switch ($Name) {
            'delegate' { return Get-RuleBullet $parallelism '- **Delegate by Criteria**' }
            'stop' { return Get-RuleBullet $parallelism '- **Usage Is Not a Reason to Stop**' }
            'commit' { return Get-MarkdownSection ([System.IO.Path]::Combine($ScriptDirectory, 'AGENTS.md')) 'Commit Messages' }
            default { throw "unknown rule section '$Name'" }
        }
    } catch {
        Write-HookError "the rule section '$Name' was not read: $($_.Exception.Message)"
        return ''
    }
}

# A rule section under its header, or '' when its text is missing.
function Get-RuleForStep {
    param([string]$Name)
    $text = Get-SectionText $Name
    if ($text -eq '') {
        return ''
    }
    return "Unlazier rule for this step:`n$text"
}

# The rule sections for the step come first. The main agent hears the usage line, with the waiter
# command in band 4, and after a lone launch in band 1 a question about work beside it. A subagent
# hears only band 4, its signal to wrap up; the gate enforces the other bands.
function Format-OwedContext {
    param([string]$Key, [string]$Session, [string[]]$Owed, $Usage)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('delegate', 'commit')) {
        if ($Owed -ccontains $name) {
            $rule = Get-RuleForStep $name
            if ($rule -ne '') {
                $lines.Add($rule)
            }
        }
    }
    if ($Key -cne 'main') {
        if ($Owed -ccontains 'band' -and $Usage.Band -eq 4) {
            $lines.Add("$($Usage.Text). Band 4. Wrap up now: finish the current step at a consistent point (commit or checkpoint), report what is done and what is left, and end your run.")
        }
        return $lines -join "`n"
    }
    if ($Owed -ccontains 'usage') {
        $lines.Add($Usage.Line)
        if ($Usage.Band -eq 4) {
            $lines.Add((Get-WaiterInstruction $Session))
        }
    }
    if ($Owed -ccontains 'capacity') {
        $lines.Add('1 subagent running in band 1: is there independent work for another one, or for this session, while it runs?')
    }
    return $lines -join "`n"
}

# The usage line after any tool call, when the band changed since the agent last heard it or, for
# the main agent, when it last heard it $UsageRefreshSeconds ago; the capacity question after a
# lone background launch in band 1; the rule sections that govern the step, once per turn. Records
# the skill the call invoked.
function Get-ToolContext {
    $session = Get-HookField 'session_id'
    $agent = Get-HookField 'agent_id'
    if (-not (Test-PlainId $session)) {
        return ''
    }
    $key = 'main'
    if ($agent -ne '') {
        if (-not (Test-PlainId $agent)) {
            return ''
        }
        $key = $agent
    }
    $usage = Get-UsageStatus 'claude'
    try {
        $owed = Save-OwedByTool (Get-SessionFile $session) $key (Get-ToolCallFacts) $usage.Band
    } catch {
        Write-HookError "the tool call was not recorded: $($_.Exception.Message)"
        return ''
    }
    return Format-OwedContext $key $session $owed $usage
}

# The waiter runs while its record is current and its process lives.
function Test-WaiterRunning {
    param([string]$Path)
    $lock = Enter-StateLock $Path
    try {
        $waiter = (Read-SessionState $Path).Waiter
    } finally {
        Exit-StateLock $lock
    }
    $until = Get-JsonProperty $waiter 'until'
    $processId = 0
    $isProcessId = [int]::TryParse("$(Get-JsonProperty $waiter 'pid')", [System.Globalization.NumberStyles]::None,
        [System.Globalization.CultureInfo]::InvariantCulture, [ref]$processId)
    if (-not $isProcessId -or -not (Test-Number $until) -or $until -le (Get-UnixTimeNow)) {
        return $false
    }
    return $null -ne (Get-Process -Id $processId -ErrorAction SilentlyContinue)
}

# Devin also runs the hooks it finds in the Claude Code settings, so only a session whose transcript
# lives in this Claude Code folder may be held. Windows paths take either slash and ignore case.
function Test-ClaudeCodeSession {
    $transcript = (Get-HookField 'transcript_path') -replace '/', '\'
    $projects = ([System.IO.Path]::Combine($HarnessHome, 'projects') -replace '/', '\') + '\'
    return $transcript.StartsWith($projects, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-StopBlamesUsage {
    $options = [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant'
    return [regex]::IsMatch((Get-HookField 'last_assistant_message'), $UsageStopPattern, $options)
}

# Returns how many subagents are running, how many places the gate counts as taken, and whether the
# stop rule section is still owed in this turn, then marks the running ones as held and the section
# as given; returns $null when none of them is new since the last hold, so a session with nothing
# else to do is not held again.
function Set-WaitingStopMark {
    param([string]$Path)
    $lock = Enter-StateLock $Path
    try {
        $state = Read-SessionState $Path
        $running = @($state.Agents.Keys)
        if (@($running | Where-Object { $state.Held[$_] -ne $true }).Count -eq 0) {
            return $null
        }
        $given = Get-GivenSections $state 'main'
        $mark = @{
            Running = $running.Count
            Taken = $state.Agents.Count + $state.Reservations.Count
            IsStopOwed = $given -cnotcontains 'stop'
        }
        $held = [ordered]@{}
        $running | ForEach-Object { $held[$_] = $true }
        $state.Held = $held
        $state.Sections['main'] = [object[]](@($given | Where-Object { $_ -cne 'stop' }) + 'stop')
        Write-SessionState $Path $state
        return $mark
    } finally {
        Exit-StateLock $lock
    }
}

# Why a turn that ends while subagents run must go on once, or ''. In band 2 the message offers a
# launch only while the gate would allow one, so it counts the places as Add-SubagentReservation
# does. The first hold of a turn adds the rule against ending it over usage.
function Get-WaitingStopReason {
    param($Usage, [string]$Session)
    try {
        $mark = Set-WaitingStopMark (Get-SessionFile $Session)
    } catch {
        # The hook never holds a turn over a failure of its own.
        Write-HookError "the running subagents could not be checked: $($_.Exception.Message)"
        return ''
    }
    if ($null -eq $mark) {
        return ''
    }
    if ($Usage.Band -eq 1 -or ($Usage.Band -eq 2 -and $mark.Taken -lt $Band2SubagentLimit)) {
        $action = 'start or continue work that is independent of them'
    } else {
        $action = 'continue, without starting a subagent, work in this session that is independent of them'
    }
    $reason = "$($Usage.Line) $($mark.Running) subagent(s) still running. Before ending the turn, ${action}: other tasks of the request, preparation of the next step, checks of what already finished. End the turn only if nothing independent is left or a decision belongs to the user, and say which."
    if ($mark.IsStopOwed) {
        $rule = Get-SectionText 'stop'
        if ($rule -ne '') {
            $reason += "`n$rule"
        }
    }
    return $reason
}

# The ids of the subagents Claude Code lists as running background tasks when the main agent ends
# its turn, or $null when the hook input has no such list, as with older versions.
function Get-RunningSubagentIds {
    $tasks = Get-JsonProperty $HookInput 'background_tasks'
    if ($tasks -isnot [array]) {
        return $null
    }
    return , [string[]]@($tasks | Where-Object {
        ($_ -is [System.Management.Automation.PSCustomObject]) -and ((Get-JsonProperty $_ 'type') -ceq 'subagent') -and
        ((Get-JsonProperty $_ 'status') -cnotin @('completed', 'failed', 'killed', 'stopped')) -and ((Get-JsonProperty $_ 'id') -is [string])
    } | ForEach-Object { Get-JsonProperty $_ 'id' })
}

# When the main agent ends its turn, each of its subagents has either ended or gone to the
# background, where Claude Code lists it. A subagent stopped by an API error never reports its end
# and would stay counted for $MaxSubagentSeconds, holding turns and filling band 2, so the ones
# missing from the list are forgotten. Without the list the count stays as it is.
function Remove-EndedSubagents {
    param([string]$Path)
    $running = Get-RunningSubagentIds
    if ($null -eq $running) {
        return
    }
    try {
        Edit-SessionState $Path {
            param($state)
            foreach ($agent in @($state.Agents.Keys)) {
                if ($running -cnotcontains $agent) {
                    $state.Agents.Remove($agent)
                    $state.Announced.Remove($agent)
                    $state.Held.Remove($agent)
                    $state.Sections.Remove($agent)
                }
            }
        }
    } catch {
        Write-HookError "the ended subagents were not forgotten: $($_.Exception.Message)"
    }
}

# Why the turn must go on, or '' to let it end. A stop the hook already continued always ends, so
# the hook never holds a turn twice for the same reason; it still forgets the ended subagents.
function Get-StopReason {
    $session = Get-HookField 'session_id'
    if (-not (Test-PlainId $session) -or -not (Test-ClaudeCodeSession)) {
        return ''
    }
    Remove-EndedSubagents (Get-SessionFile $session)
    if ((Get-HookField 'stop_hook_active') -ceq 'true') {
        return ''
    }
    $usage = Get-UsageStatus 'claude'
    switch ($usage.Band) {
        4 {
            try {
                $isWaiting = Test-WaiterRunning (Get-SessionFile $session)
            } catch {
                # The hook never holds a turn over a failure of its own.
                Write-HookError "the waiter could not be checked: $($_.Exception.Message)"
                return ''
            }
            if ($isWaiting) {
                return ''
            }
            return "$($usage.Line) $(Get-WaiterInstruction $session)"
        }
        { $_ -in @(1, 2, 3) } {
            if ($usage.Band -ne 1 -and (Test-StopBlamesUsage)) {
                return "$($usage.Line) Usage is not a reason to end the turn in band $($usage.Band): continue the remaining work. End the turn only when the task is done or needs a decision from the user."
            }
            return Get-WaitingStopReason $usage $session
        }
        default { throw "unknown band '$($usage.Band)'" }
    }
}

# Keeps the count of running subagents. These events must never fail: a failing SubagentStop hook
# would keep the subagent from stopping.
function Update-SubagentCount {
    param([string]$EventName)
    $session = Get-HookField 'session_id'
    $agent = Get-HookField 'agent_id'
    if (-not (Test-PlainId $session) -or -not (Test-PlainId $agent)) {
        return
    }
    $path = Get-SessionFile $session
    try {
        if ($EventName -eq 'agent-start') {
            # A started subagent takes the place its launch reserved.
            Edit-SessionState $path {
                param($state)
                $state.Agents[$agent] = Get-UnixTimeNow
                $state.Reservations = [object[]]@($state.Reservations | Select-Object -Skip 1)
            }
        } else {
            Edit-SessionState $path {
                param($state)
                $state.Agents.Remove($agent)
                $state.Announced.Remove($agent)
                $state.Held.Remove($agent)
                $state.Sections.Remove($agent)
            }
        }
    } catch {
        Write-HookError "the running subagents were not updated: $($_.Exception.Message)"
    }
}

function Clear-Waiter {
    param([string]$Path)
    try {
        Edit-SessionState $Path { param($state) $state.Waiter = $null }
    } catch {
        Write-HookError "the waiter record was not removed: $($_.Exception.Message)"
    }
}

# Sleeps once until the full windows reset plus the margin, then exits: Claude Code wakes the
# session when a background command ends. One sleep instead of a polling loop, because the
# machine is expected to stay awake; a suspended machine wakes the session late. Returns the
# exit code.
function Wait-ForReset {
    param([string]$Session)
    if (-not (Test-PlainId $Session)) {
        Write-HookError 'wait needs the session id given in the hook message'
        return 2
    }
    $usage = Get-UsageStatus 'claude'
    if ($usage.Band -ne 4) {
        Write-StandardOutput "No wait needed: $($usage.Line)`n"
        return 0
    }
    if ($usage.ResumeAt -eq 0) {
        [Console]::Error.WriteLine('The reset time of the full usage window is unknown, so the waiter cannot wake the session: finish the current step, report, and wait for the user.')
        return 1
    }
    $wakeAt = $usage.ResumeAt + $WaitMarginSeconds
    $path = Get-SessionFile $Session
    try {
        Edit-SessionState $path { param($state) $state.Waiter = [pscustomobject]@{ pid = $PID; until = $wakeAt } }
    } catch {
        Write-HookError "the waiter was not recorded: $($_.Exception.Message)"
        return 1
    }
    try {
        Start-Sleep -Seconds ([System.Math]::Max([long]0, $wakeAt - [System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()))
        $resetAt = [System.DateTimeOffset]::FromUnixTimeSeconds($usage.ResumeAt).UtcDateTime.ToString(
            "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        Write-StandardOutput "The usage window reset at $resetAt. Resume the plan where it stopped; read the usage line before starting subagents.`n"
    } finally {
        Clear-Waiter $path
    }
    return 0
}

# Reports a gates file that exists but cannot be used, and lets the call through: a broken file
# must not stop every tool call of the project.
function Write-GatesIgnored {
    param([string]$Reason)
    Write-HookError "ignoring ${GatesFile}: $Reason"
}

function Test-HasProperty {
    param($Object, [string]$Name)
    return $Object -is [System.Management.Automation.PSCustomObject] -and $null -ne $Object.PSObject.Properties[$Name]
}

# A gate is skipped unless its fields have the expected types, so a mistake in the file never
# blocks a call; a field present with null is malformed, as in inject.sh.
function Test-WellFormedGate {
    param($Gate)
    if ($Gate -isnot [System.Management.Automation.PSCustomObject] -or (Get-JsonProperty $Gate 'tool') -isnot [string]) {
        return $false
    }
    $deny = Get-JsonProperty $Gate 'deny'
    if ($deny -isnot [string] -or $deny -eq '') {
        return $false
    }
    foreach ($name in @('command_matches', 'requires_skill')) {
        if ((Test-HasProperty $Gate $name) -and (Get-JsonProperty $Gate $name) -isnot [string]) {
            return $false
        }
    }
    if (Test-HasProperty $Gate 'paths') {
        $paths = Get-JsonProperty $Gate 'paths'
        return $paths -is [array] -and @($paths | Where-Object { $_ -isnot [string] }).Count -eq 0
    }
    return $true
}

# An invalid or runaway pattern disables only its own gate.
function Test-GatePattern {
    param([string]$Text, [string]$Pattern)
    try {
        return [regex]::IsMatch($Text, $Pattern, [System.Text.RegularExpressions.RegexOptions]::None, $GatePatternTimeout)
    } catch {
        return $false
    }
}

# A glob becomes an anchored regular expression: ** matches anything, * and ? anything but a
# slash, the rest is literal.
function ConvertTo-GlobPattern {
    param([string]$Glob)
    $anyDepth = @($Glob -split '\*\*' | ForEach-Object {
        @($_ -split '\*' | ForEach-Object {
            @($_ -split '\?' | ForEach-Object { [regex]::Escape($_) }) -join '[^/]'
        }) -join '[^/]*'
    }) -join '[\s\S]*'
    return '\A' + $anyDepth + '\z'
}

# The paths a call names, relative to the project root: the file arguments of file tools and every
# word of a command, quotes removed. Windows paths use backslashes and the globs slashes, so both
# are compared with slashes, and the root without regard to case, as Windows compares paths.
function Get-GateCandidates {
    param($ToolInput, $Command, [string]$Root)
    $words = @()
    if ($null -ne $Command) {
        $words = @($Command -split '\s+' | ForEach-Object { $_.Trim([char[]]@([char]34, [char]39)) })
    }
    $paths = @(@('file_path', 'notebook_path') | ForEach-Object { Get-JsonProperty $ToolInput $_ } | Where-Object { $_ -is [string] })
    $rootPrefix = ($Root -replace '\\', '/') + '/'
    # The comma keeps an empty list a list: unrolled, it would reach the caller as $null.
    return , [string[]]@(($paths + $words) | ForEach-Object {
        $candidate = $_ -replace '\\', '/'
        if ($candidate.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $candidate = $candidate.Substring($rootPrefix.Length)
        }
        if ($candidate.StartsWith('./')) {
            $candidate = $candidate.Substring(2)
        }
        $candidate
    } | Where-Object { $_ -ne '' })
}

# The skills invoked in this session; without a session or a readable state, none counts.
function Get-InvokedSkills {
    $session = Get-HookField 'session_id'
    if (-not (Test-PlainId $session)) {
        return , [string[]]@()
    }
    $path = Get-SessionFile $session
    try {
        $lock = Enter-StateLock $path
        try {
            $document = Read-StateDocument $path
        } finally {
            Exit-StateLock $lock
        }
    } catch {
        Write-HookError "no skill counts as invoked, because the session state cannot be read: $($_.Exception.Message)"
        return , [string[]]@()
    }
    return , [string[]]@(Get-ObjectProperties (Get-JsonProperty $document 'skills') | ForEach-Object { $_.Name })
}

function Test-AnyPathMatches {
    param([string[]]$Candidates, [string[]]$Patterns)
    foreach ($candidate in $Candidates) {
        foreach ($pattern in $Patterns) {
            if (Test-GatePattern $candidate $pattern) {
                return $true
            }
        }
    }
    return $false
}

function Test-GateDenies {
    param($Gate, [string]$ToolName, $Command, [string[]]$Candidates, [string[]]$Skills)
    if ((Get-JsonProperty $Gate 'tool') -cne $ToolName) {
        return $false
    }
    if ((Test-HasProperty $Gate 'command_matches') -and
        ($null -eq $Command -or -not (Test-GatePattern $Command (Get-JsonProperty $Gate 'command_matches')))) {
        return $false
    }
    if (Test-HasProperty $Gate 'paths') {
        $patterns = @(foreach ($glob in (Get-JsonProperty $Gate 'paths')) { ConvertTo-GlobPattern $glob })
        if (-not (Test-AnyPathMatches $Candidates $patterns)) {
            return $false
        }
    }
    if (Test-HasProperty $Gate 'requires_skill') {
        $skill = Get-JsonProperty $Gate 'requires_skill'
        foreach ($invoked in $Skills) {
            if ($invoked -ceq $skill -or $invoked.EndsWith(":$skill", [System.StringComparison]::Ordinal)) {
                return $false
            }
        }
    }
    return $true
}

# The message comes from the repository but reaches the model as hook output, so it is cleaned and
# capped in code points like the project rule titles, without their trimming.
function Format-GateMessage {
    param([string]$Text)
    $message = $Text -replace $HiddenTitleCharacters, ''
    $codePoints = [System.Text.Encoding]::UTF32.GetBytes($message)
    if ($codePoints.Length -gt 4 * $MaxGateMessageCharacters) {
        return [System.Text.Encoding]::UTF32.GetString($codePoints, 0, 4 * $MaxGateMessageCharacters) + '...'
    }
    return $message
}

# The parsed gates of the project, or $null after reporting a file that cannot be used.
function Read-ProjectGates {
    param([string]$Path)
    try {
        $length = (New-Object System.IO.FileInfo($Path)).Length
        $text = ''
        if ($length -le $MaxGatesBytes) {
            $text = Read-SharedText $Path
        }
    } catch {
        Write-GatesIgnored 'it cannot be read'
        return $null
    }
    if ($length -gt $MaxGatesBytes) {
        Write-GatesIgnored "it is larger than $MaxGatesBytes bytes"
        return $null
    }
    try {
        $document = $text | ConvertFrom-Json
    } catch {
        Write-GatesIgnored 'it is not valid JSON'
        return $null
    }
    # PowerShell 7 unwraps a one-element array, so the text tells an object from an array.
    $gates = Get-JsonProperty $document 'gates'
    if ($text -notmatch '^[ \t\r\n]*\{' -or $gates -isnot [array]) {
        Write-GatesIgnored 'it is not a JSON object with a gates array'
        return $null
    }
    return , $gates
}

# Why a gate of the project's gates file denies the tool call, or ''. This hook runs before every
# tool call of every project, so a project without the file is left before any JSON is parsed.
function Get-GateReason {
    $root = Get-ProjectRoot
    $path = [System.IO.Path]::Combine($root, '.unlazier', 'gates.json')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return ''
    }
    $gates = Read-ProjectGates $path
    if ($null -eq $gates) {
        return ''
    }
    $toolInput = Get-JsonProperty $HookInput 'tool_input'
    $command = Get-JsonProperty $toolInput 'command'
    if ($command -isnot [string]) {
        $command = $null
    }
    $candidates = Get-GateCandidates $toolInput $command $root
    $skills = Get-InvokedSkills
    $toolName = Get-HookField 'tool_name'
    $count = [System.Math]::Min($gates.Count, $MaxGates)
    for ($index = 0; $index -lt $count; $index++) {
        $gate = $gates[$index]
        if ((Test-WellFormedGate $gate) -and (Test-GateDenies $gate $toolName $command $candidates $skills)) {
            return "Project gate (${GatesFile}): $(Format-GateMessage (Get-JsonProperty $gate 'deny'))"
        }
    }
    return ''
}

function Test-HarnessAllowed {
    param([string]$EventName, [string]$Harness, [string[]]$Harnesses)
    if ($Harness -in $Harnesses) {
        return $true
    }
    Write-HookError "the $EventName event is only for $($Harnesses -join ' ')"
    return $false
}

# Mirrors the shell version: the pieces are printed in order and command substitution
# strips the trailing newlines before the final one is added. Returns $null when the event
# cannot run for the harness.
function Get-Context {
    param([string]$Harness, [string]$EventName)
    switch ($EventName) {
        'prompt' {
            $usage = Get-UsageStatus $Harness
            if ($Harness -eq 'claude') {
                $text = Get-ClaudePromptContext $usage
            } else {
                $text = (Get-FullReminder $Harness) + $usage.Line + "`n"
            }
        }
        'compact' {
            # Claude Code reloads the rule files and the project CLAUDE.md after a compaction, so a
            # copy of the principles would only repeat them; the reminder and the band still return.
            $principles = ''
            if ($Harness -ne 'claude') {
                $principles = (Read-PayloadText 'AGENTS.md') + "`n"
            }
            $text = $principles + (Read-PayloadText 'reminder.md') + (Get-UsageStatus $Harness).Line + "`n"
        }
        'subagent' {
            # Claude Code hears usage changes through the tool event instead.
            if (-not (Test-HarnessAllowed $EventName $Harness @('codex'))) {
                return $null
            }
            $text = (Get-UsageStatus $Harness).Line
        }
        'dispatch' {
            if (-not (Test-HarnessAllowed $EventName $Harness @('claude', 'codex'))) {
                return $null
            }
            $text = Get-DispatchReason $Harness
        }
        'gate' {
            if (-not (Test-HarnessAllowed $EventName $Harness @('claude'))) {
                return $null
            }
            $text = Get-GateReason
        }
        'tool' {
            if (-not (Test-HarnessAllowed $EventName $Harness @('claude'))) {
                return $null
            }
            $text = Get-ToolContext
        }
        'stop' {
            if (-not (Test-HarnessAllowed $EventName $Harness @('claude'))) {
                return $null
            }
            $text = Get-StopReason
        }
        { $_ -in @('agent-start', 'agent-stop') } {
            if (-not (Test-HarnessAllowed $EventName $Harness @('claude'))) {
                return $null
            }
            Update-SubagentCount $EventName
            $text = ''
        }
        default {
            Write-HookError "unknown event '$EventName'"
            return $null
        }
    }
    return $text.TrimEnd("`n")
}

# Escapes a string the way jq does: control characters as \u00xx, non-ASCII left as UTF-8.
function ConvertTo-JsonString {
    param([string]$Text)
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    foreach ($character in $Text.ToCharArray()) {
        $code = [int]$character
        switch ($code) {
            0x22 { [void]$builder.Append('\"') }
            0x5C { [void]$builder.Append('\\') }
            0x0A { [void]$builder.Append('\n') }
            0x0D { [void]$builder.Append('\r') }
            0x09 { [void]$builder.Append('\t') }
            0x08 { [void]$builder.Append('\b') }
            0x0C { [void]$builder.Append('\f') }
            default {
                if ($code -lt 0x20 -or $code -eq 0x7F) {
                    [void]$builder.Append('\u').Append($code.ToString('x4'))
                } else {
                    [void]$builder.Append($character)
                }
            }
        }
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

# Each harness expects its own output shape; see the adapter table in README.md. The JSON is
# laid out exactly as jq prints it.
function Format-HookOutput {
    param([string]$Harness, [string]$EventName, [string]$Context)
    $value = ConvertTo-JsonString $Context
    switch ($Harness) {
        { $_ -in @('claude', 'codex') } {
            switch ($EventName) {
                { $_ -in @('subagent', 'tool') } {
                    # After a tool call, both tools pass hook output to the model only as JSON.
                    if ($Context -eq '') {
                        return ''
                    }
                    return "{`n  `"hookSpecificOutput`": {`n    `"hookEventName`": `"PostToolUse`",`n    `"additionalContext`": $value`n  }`n}`n"
                }
                { $_ -in @('dispatch', 'gate') } {
                    # No output lets the call through; a deny decision blocks it and tells the model why.
                    if ($Context -eq '') {
                        return ''
                    }
                    return "{`n  `"hookSpecificOutput`": {`n    `"hookEventName`": `"PreToolUse`",`n    `"permissionDecision`": `"deny`",`n    `"permissionDecisionReason`": $value`n  }`n}`n"
                }
                'stop' {
                    # No output lets the turn end; a block decision continues it with the reason.
                    if ($Context -eq '') {
                        return ''
                    }
                    return "{`n  `"decision`": `"block`",`n  `"reason`": $value`n}`n"
                }
                { $_ -in @('agent-start', 'agent-stop') } {
                    return ''
                }
                default {
                    return $Context + "`n"
                }
            }
        }
        { $_ -in @('kiro', 'opencode', 'amp') } {
            return $Context + "`n"
        }
        'gemini' {
            return "{`n  `"hookSpecificOutput`": {`n    `"hookEventName`": `"BeforeAgent`",`n    `"additionalContext`": $value`n  }`n}`n"
        }
        'devin' {
            return "{`n  `"hookSpecificOutput`": {`n    `"hookEventName`": `"UserPromptSubmit`",`n    `"additionalContext`": $value`n  }`n}`n"
        }
        'cline' {
            return "{`n  `"cancel`": false,`n  `"contextModification`": $value`n}`n"
        }
        default {
            return $null
        }
    }
}

# Raw UTF-8 bytes on stdout: Console.OutputEncoding defaults to the legacy code page and
# setting it fails when the hook runs without a console.
function Write-StandardOutput {
    param([string]$Text)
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
    param([string[]]$Arguments)
    if ($Arguments.Count -eq 3 -and $Arguments[1] -eq 'wait') {
        if (-not (Test-HarnessAllowed 'wait' $Arguments[0] @('claude'))) {
            exit 2
        }
        exit (Wait-ForReset $Arguments[2])
    }
    if ($Arguments.Count -ne 2 -or $Arguments[1] -eq 'wait') {
        [Console]::Error.WriteLine('Usage: inject.ps1 <harness> <prompt|compact|subagent|dispatch|gate|tool|stop|agent-start|agent-stop>')
        [Console]::Error.WriteLine('       inject.ps1 claude wait <session id>')
        exit 2
    }
    $harness = $Arguments[0]
    $eventName = $Arguments[1]
    if ($harness -eq 'claude') {
        $script:HookInput = Read-HookInput
    }
    $context = Get-Context $harness $eventName
    if ($null -eq $context) {
        exit 2
    }
    $output = Format-HookOutput $harness $eventName $context
    if ($null -eq $output) {
        Write-HookError "unknown harness '$harness'"
        exit 1
    }
    Write-StandardOutput $output
}

Invoke-Main -Arguments $args
