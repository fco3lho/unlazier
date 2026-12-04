#!/bin/bash
# Claude Code status line for Unlazier.
#
# Claude Code sends the usage windows (5-hour and weekly) only to the status line command.
# This script shows them and saves them to <claude home>/state/rate_limits.json, where the
# Unlazier hook reads them to tell the agent its current usage.
#
# Installed at <claude home>/unlazier/claude-statusline.sh; requires jq.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_HOME="$(dirname "$SCRIPT_DIR")"
STATE_FILE="$CLAUDE_HOME/state/rate_limits.json"
# How long after its reset a window missing from the payload still keeps its saved reading.
RESET_GRACE_SECONDS=900

# Renders one window as: "Session 5h: [██░░░░░░░░] 24% · resets in 1h 2m"
# shellcheck disable=SC2016  # jq program, not a shell expansion
FORMAT_PROGRAM='
def bar($percent):
    ([([($percent / 10 + 0.5 | floor), 10] | min), 0] | max) as $filled
    | ([range(0; $filled)] | map("█") | join("")) + ([range($filled; 10)] | map("░") | join(""));
def remaining($resets_at):
    if $resets_at == null then "?"
    else ([($resets_at - now | floor), 0] | max) as $seconds
        | ($seconds / 86400 | floor) as $days
        | (($seconds % 86400) / 3600 | floor) as $hours
        | (($seconds % 3600) / 60 | floor) as $minutes
        | if $days > 0 then "\($days)d \($hours)h \($minutes)m"
          elif $hours > 0 then "\($hours)h \($minutes)m"
          else "\($minutes)m" end
    end;
def window($label; $data):
    if $data == null or $data.used_percentage == null then "\($label): no data"
    else "\($label): [\(bar($data.used_percentage))] \($data.used_percentage + 0.5 | floor)% · resets in \(remaining($data.resets_at))"
    end;
window("Session 5h"; .five_hour), window("Weekly    "; .seven_day)
'

# Builds the file to save from the payload's rate_limits and the file saved before ($saved).
# Claude Code leaves a window out of the payload from its reset until the first response of the
# new window. Saved as missing, the window would read as unknown usage, and the hook would pace
# the session more strictly than its real 0% asks. So a window without a reading keeps the saved
# one while its reset time has passed, which the hook reads as 0%. The grace period keeps a
# window that stays missing from counting as 0% forever.
# shellcheck disable=SC2016  # jq program, not a shell expansion
SAVE_PROGRAM='
def number: if type == "number" then . else null end;
def has_reading: type == "object" and (.used_percentage | number) != null;
def has_just_reset: type == "object" and (.resets_at | number) != null
    and .resets_at <= $captured_at and $captured_at - .resets_at <= $grace;
reduce ("five_hour", "seven_day") as $name ({captured_at: $captured_at} + .;
    if (.[$name] | has_reading | not) and ($saved[$name] | has_just_reset) then .[$name] = $saved[$name]
    else . end)
'

# Prints the file saved before, or {} when it is missing, unreadable, or not one JSON object:
# there is then no window to keep. The output of a failed jq is dropped because jq still prints
# a result for a file it could not open.
read_saved_rate_limits() {
    local saved
    saved="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else {} end' "$STATE_FILE" 2>/dev/null)" \
        || saved='{}'
    printf '%s' "$saved"
}

# Two status lines can refresh at the same moment, so each writes its own temporary file and
# moves it into place in one step.
save_rate_limits() {
    local rate_limits="$1" state_folder temporary_file
    state_folder="$(dirname "$STATE_FILE")"
    mkdir -p "$state_folder" || return 1
    temporary_file="$(mktemp "$state_folder/.rate_limits.XXXXXX")" || return 1
    if printf '%s' "$rate_limits" \
        | jq -c --argjson captured_at "$(date +%s)" --argjson saved "$(read_saved_rate_limits)" \
            --argjson grace "$RESET_GRACE_SECONDS" "$SAVE_PROGRAM" > "$temporary_file" \
        && mv "$temporary_file" "$STATE_FILE"; then
        return 0
    fi
    rm -f "$temporary_file"
    return 1
}

main() {
    local payload rate_limits
    payload="$(cat)"
    if ! rate_limits="$(printf '%s' "$payload" | jq -c '.rate_limits // {}' 2>/dev/null)"; then
        # A broken payload should degrade the status line, not replace it with an error.
        echo "Usage: no data"
        return 0
    fi
    if [ "$rate_limits" != "{}" ]; then
        save_rate_limits "$rate_limits" || echo "rate_limits not saved to $STATE_FILE" >&2
    fi
    printf '%s' "$rate_limits" | jq -r "$FORMAT_PROGRAM"
}

main
