#!/bin/bash
# Unlazier context hook for Linux and macOS.
#
# Usage: inject.sh <harness> <event>, or inject.sh claude wait <session id>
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
#   gate         (Claude Code) runs before every tool call, in the main agent and in subagents;
#                denies a call that a gate of the project's .unlazier/gates.json matches and
#                prints nothing otherwise.
#   tool         (Claude Code) runs after every tool call, in the main agent and in subagents; prints
#                the usage line when the band changed since that agent last heard it, or to the main
#                agent when it last heard it USAGE_REFRESH_SECONDS ago, asks the main agent for work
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
#                the full window resets plus WAIT_MARGIN_SECONDS and exits, which wakes the session.
#
# Rules loaded at session start lose weight as the context window fills, so the harness
# calls this hook to place a compact copy near the end of the context. Installed at
# <harness home>/unlazier/inject.sh next to reminder.md and AGENTS.md; requires jq.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_HOME="$(dirname "$SCRIPT_DIR")"
MAX_READING_AGE_SECONDS=900
# A reading further ahead than this (milliseconds instead of seconds, or a wrong clock) would never
# go stale, so it counts as stale at once.
MAX_CLOCK_SKEW_SECONDS=300
MAX_SECTION_TITLES=12
MAX_TITLE_CHARACTERS=60
MAX_TITLE_LIST_CHARACTERS=400
MAX_PROJECT_RULES_BYTES=65536
GATES_FILE=".unlazier/gates.json"
MAX_GATES_BYTES=65536
MAX_GATES=50
MAX_GATE_MESSAGE_CHARACTERS=300

# Usage bands, as in rules/parallelism.md: a rounded percentage up to the first limit is band 1, up
# to the second band 2, up to the third band 3, and above it band 4. The stricter window sets the band.
FIVE_HOUR_BAND_LIMITS='[70, 85, 95]'
WEEKLY_BAND_LIMITS='[90, 95, 98]'
UNKNOWN_USAGE_BAND=2
BAND_2_SUBAGENT_LIMIT=2
WAIT_MARGIN_SECONDS=180
STATE_DIR="$SCRIPT_DIR/state"
# A subagent killed or cut by an API error may never report its end, and an allowed launch may never
# start (the user can refuse its permission), so their places in the count expire.
MAX_SUBAGENT_SECONDS=18000
MAX_RESERVATION_SECONDS=120
# The main agent hears the usage line again after this long in the same band, so that a long turn
# sees the percentages move.
USAGE_REFRESH_SECONDS=600
# A command that runs git commit: "git", any "-C <dir>" or "-c <key>=<value>" options, then the word
# "commit", at the start of the command or of a line, or after &&, ; or |. A rare false positive
# costs only one rule section.
GIT_COMMIT_PATTERN='(^|&&|;|\||\n)\s*git(\s+-[Cc]\s+\S+)*\s+commit(\s|$)'
MAX_SKILL_NAME_CHARACTERS=128
# A stop message that gives usage as the reason, in English, Portuguese, and Spanish.
USAGE_STOP_PATTERN='(5-hour|five-hour|weekly|usage) (window|limit)|rate limit|janela (de 5 horas|semanal|de uso)|limite (de uso|semanal)|ventana (de 5 horas|semanal|de uso)|l[ií]mite (de uso|semanal)'
HOOK_INPUT=""


# The project rules line, from the "## " titles of a Markdown file read on standard input. The file
# comes from the repository but reaches the model as Unlazier's own text, so headings hidden from
# readers (in fenced code or HTML comments) are skipped, control and bidirectional characters are
# removed, and titles and their list are capped. Lengths count code points, as in inject.ps1.
# shellcheck disable=SC2016  # jq program, not a shell expansion
PROJECT_RULES_PROGRAM='
def fence: startswith("```") or startswith("~~~");
# The part of a line outside HTML comments, and whether a comment is still open at its end.
def outside_comments($commented):
    if $commented then
        if index("-->") != null then sub("^.*?-->"; "") | outside_comments(false) else {text: "", commented: true} end
    elif index("<!--") != null then
        gsub("<!--.*?-->"; "")
        | if index("<!--") != null then {text: sub("<!--.*$"; ""), commented: true} else {text: ., commented: false} end
    else {text: ., commented: false} end;
# Code points of category Cc, and the bidirectional controls U+202A-U+202E and U+2066-U+2069.
def control: . < 32 or (. >= 127 and . < 160);
def bidirectional: (. >= 8234 and . <= 8238) or (. >= 8294 and . <= 8297);
def title: .[3:] | explode | map(select(control or bidirectional | not))
    | until(length == 0 or .[0] != 32; .[1:]) | until(length == 0 or .[-1] != 32; .[:-1])
    | if length > $max_title then (.[:$max_title] | implode) + "..." else implode end;
# One title past the cap is enough to know that the list leaves some out.
(reduce inputs as $line ({fenced: false, commented: false, titles: []};
    if (.titles | length) > $max_titles then .
    elif .fenced then .fenced = ($line | fence | not)
    elif (.commented | not) and ($line | fence) then .fenced = true
    else .commented as $commented
        | ($line | outside_comments($commented)) as $visible
        | .commented = $visible.commented
        | if ($commented | not) and ($line | startswith("## ")) then
            .titles += [$visible.text | title | select(. != "")]
          else . end
    end).titles
    | reduce .[] as $title ({titles: [], characters: 0, omitted: false};
        (.characters + (if .titles == [] then 0 else 2 end) + ($title | length)) as $characters
        | if .omitted then .
          elif (.titles | length) == $max_titles or $characters > $max_characters then .omitted = true
          else .titles += [$title] | .characters = $characters end)
    | (.titles | join(", ")) + (if .omitted then ", ..." else "" end)) as $titles
| ($path | explode | map(select(control | not)) | implode) as $file
| if $titles == "" then "- Project rules: \($file) apply; re-read the relevant section before acting on it."
    else "- Project rules: \($file) apply (\($titles)); re-read the relevant section before acting on it." end
'

# Normalized usage reading: {five_hour, weekly: <percent|null>, five_hour_resets_at,
# weekly_resets_at: <epoch|null>, captured_at: <epoch|null>}. A window whose reset time has passed
# has reset, so it counts as 0% until the next reading. A field that is not a number counts as
# missing, so a damaged reading becomes unknown usage instead of a jq error. The Claude file is
# slurped so that anything but a single JSON object is rejected.
# shellcheck disable=SC2016  # jq programs, not shell expansions
CLAUDE_USAGE_PROGRAM='
def number: if type == "number" then . else null end;
def window: if type != "object" or (.used_percentage | number) == null then {percent: null, resets_at: null}
    elif (.resets_at | number) != null and .resets_at <= now then {percent: 0, resets_at: null}
    else {percent: .used_percentage, resets_at: (.resets_at | number)} end;
if length == 1 and (.[0] | type) == "object" then
    .[0] | (.five_hour | window) as $five | (.seven_day | window) as $weekly
    | {five_hour: $five.percent, weekly: $weekly.percent, five_hour_resets_at: $five.resets_at,
       weekly_resets_at: $weekly.resets_at, captured_at: (.captured_at | number)}
else error("the usage file is not one JSON object") end
'

# shellcheck disable=SC2016
CODEX_USAGE_PROGRAM='
def number: if type == "number" then . else null end;
def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
(.timestamp | epoch) as $captured_at
| [.payload.rate_limits.primary, .payload.rate_limits.secondary] | map(objects)
| map(. + {resets_epoch: ((.resets_at | number)
    // (if (.resets_in_seconds | number) != null then $captured_at + .resets_in_seconds else null end))})
| def pick($minutes): (map(select(.window_minutes == $minutes and (.used_percent | number) != null)) | first)
    | if . == null then {percent: null, resets_at: null}
      elif .resets_epoch != null and .resets_epoch <= now then {percent: 0, resets_at: null}
      else {percent: .used_percent, resets_at: .resets_epoch} end;
pick(300) as $five | pick(10080) as $weekly
| {five_hour: $five.percent, weekly: $weekly.percent, five_hour_resets_at: $five.resets_at,
   weekly_resets_at: $weekly.resets_at, captured_at: $captured_at}
'

# The band, the time the full windows reset (0 when none is full or its reset is unknown), and the
# usage line of a normalized reading (null when there is none), separated by tabs. Percentages are
# rounded as shown, so the band agrees with the numbers the model reads. A window without a
# reading counts as band 2, and so does a stale reading.
# shellcheck disable=SC2016
USAGE_STATUS_PROGRAM='
def rounded: if . == null then null else (. + 0.5 | floor) end;
def percent: if . == null then "unknown" else "\(.)%" end;
def band($limits): if . == null then $unknown_band elif . <= $limits[0] then 1 elif . <= $limits[1] then 2
    elif . <= $limits[2] then 3 else 4 end;
if . == null then [$unknown_band, 0, "Usage: unknown (\($missing))"]
elif .captured_at == null or (now - .captured_at) > $max_age or (.captured_at - now) > $max_skew then
    [$unknown_band, 0, "Usage: unknown (no usage reading from the last 15 minutes)"]
else
    (.five_hour | rounded) as $five | (.weekly | rounded) as $weekly
    | ($five | band($five_limits)) as $five_band | ($weekly | band($weekly_limits)) as $weekly_band
    | [([$five_band, $weekly_band] | max),
       ([(if $five_band == 4 then .five_hour_resets_at else empty end),
         (if $weekly_band == 4 then .weekly_resets_at else empty end)] | map(numbers) | max | . // 0 | floor),
       "Usage: 5h \($five | percent) | weekly \($weekly | percent) (source: \($source), \((now - .captured_at) / 60 | floor) min old)"]
end
| map(tostring) | join("\t")
'

# The session state with expired entries dropped: {agents: {<agent id>: <start epoch>},
# reservations: [<epoch of an allowed launch not started yet>], announced: {<"main" or agent id>:
# <band last told>}, held: {<agent id>: true once a stop was held while it ran}, usage_told: <epoch
# the main agent last heard the usage line, 0 for never>, reminded: <true once the session had the
# full reminder>, sections: {<"main" or agent id>: [<names of the rule sections given in the current
# turn>]}, skills: {<name of a skill an agent invoked>: true}, waiter: {pid, until}}. Anything
# damaged starts over empty.
# shellcheck disable=SC2016
STATE_PROGRAM='
def current: (if type == "object" then . else {} end)
    | .agents = ((.agents // {}) | if type == "object"
        then with_entries(select((.value | type) == "number" and .value > now - $max_agent_age)) else {} end)
    | .reservations = ((.reservations // []) | if type == "array"
        then map(select(type == "number" and . > now - $max_reservation_age)) else [] end)
    | .announced = ((.announced // {}) | if type == "object" then . else {} end)
    | .held = ((.held // {}) | if type == "object" then . else {} end)
    | .usage_told = (.usage_told | if type == "number" then . else 0 end)
    | .sections = ((.sections // {}) | if type == "object"
        then map_values(if type == "array" then . else [] end) else {} end)
    | .skills = ((.skills // {}) | if type == "object" then . else {} end);
'

# The facts of a tool call that the tool event acts on, from the hook input: the tool name, whether
# the call launched a subagent in the background, whether it ran git commit, and the name of the
# skill it invoked (null for none, an empty name, or one longer than MAX_SKILL_NAME_CHARACTERS).
# shellcheck disable=SC2016
TOOL_CALL_PROGRAM='
def field($name): if type == "object" then .[$name] else null end;
{tool: .tool_name, launched: ((.tool_response | field("status")) == "async_launched"),
 commit: (.tool_name == "Bash" and ((.tool_input | field("command")) | type == "string" and test($commit_pattern))),
 skill: ((.tool_input | field("skill")) as $skill
     | if .tool_name == "Skill" and ($skill | type) == "string" and ($skill | length) > 0
         and ($skill | length) <= $max_skill then $skill else null end)}
'

# What the tool event owes the agent, as words separated by spaces, from the session state and the
# facts of the call: band when the band changed since the agent heard it; usage when the main agent
# is due the usage line (after a band change, when it last heard it USAGE_REFRESH_SECONDS ago, or
# with the delegate section); capacity when the main agent launched a subagent in the background
# in band 1 and it is the only one counted, running or about to start; and the names of the rule
# sections for the step not given in this turn: delegate after an Agent call of the main agent,
# commit after a git commit; and skill for a skill not recorded yet. Empty when nothing is owed, the
# common case. The state of a missing file has no usage_told, so it is due.
# shellcheck disable=SC2016
TOOL_OWED_PROGRAM='
((.announced[$key] // "none" | tostring) != ($band | tostring)) as $band_changed
| ([if $key == "main" and $call.tool == "Agent" then "delegate" else empty end,
    if $call.commit == true then "commit" else empty end] - (.sections[$key] // [])) as $sections
| [if $band_changed then "band" else empty end,
   if $key == "main" and ($band_changed or now - (.usage_told // 0) >= $refresh or ($sections | index("delegate") != null))
       then "usage" else empty end,
   if $key == "main" and $call.tool == "Agent" and $call.launched == true and $band == 1
       and (.agents | length) + (.reservations | length) == 1 then "capacity" else empty end]
  + $sections
  + [if $call.skill != null and .skills[$call.skill] != true then "skill" else empty end]
| join(" ")
'

# Records in the session state what the tool event gives the agent, and the skill it invoked.
# shellcheck disable=SC2016
TOOL_RECORD_PROGRAM='
($owed | split(" ")) as $owed
| if $owed | index("band") then .announced[$key] = $band else . end
| if $owed | index("usage") then .usage_told = now else . end
| [$owed[] | select(. == "delegate" or . == "commit")] as $sections
| if $sections == [] then . else .sections[$key] += $sections end
| if $owed | index("skill") then .skills[$call.skill] = true else . end
'

read_claude_usage() {
    local state_file="$HARNESS_HOME/state/rate_limits.json"
    [ -f "$state_file" ] || return 1
    jq -cs "$CLAUDE_USAGE_PROGRAM" "$state_file" 2>/dev/null
}

read_codex_usage() {
    local sessions_dir="$HARNESS_HOME/sessions" newest_rollout last_event
    [ -d "$sessions_dir" ] || return 1
    # Rollout paths are sessions/YYYY/MM/DD/rollout-<timestamp>-<id>.jsonl, so the
    # lexicographic maximum is the most recent session.
    newest_rollout="$(find "$sessions_dir" -type f -name 'rollout-*.jsonl' | sort | tail -n 1)"
    [ -n "$newest_rollout" ] || return 1
    # The log grows with the session and is read before and after every subagent call, so grep keeps
    # only token_count lines and awk puts the newest first, letting jq stop at the first reading.
    # Each line is parsed on its own: one broken by a crash or still being written hides no other.
    last_event="$(grep -F '"token_count"' "$newest_rollout" 2>/dev/null \
        | awk '{ lines[NR] = $0 } END { for (number = NR; number > 0; number--) print lines[number] }' \
        | jq -cnR 'first(inputs | (fromjson | select(.type == "event_msg" and .payload.type == "token_count"
            and .payload.rate_limits != null))?)')"
    [ -n "$last_event" ] || return 1
    printf '%s' "$last_event" | jq -c "$CODEX_USAGE_PROGRAM" 2>/dev/null
}

# The normalized usage reading of a harness that exposes one; fails for the others.
read_usage() {
    case "$1" in
        claude) read_claude_usage ;;
        codex) read_codex_usage ;;
        *) return 1 ;;
    esac
}

# Prints the band, the reset time of the full windows, and the usage line of the harness, separated
# by tabs. Usage data never fails the hook: a failing usage line would make Claude Code block the prompt.
usage_status() {
    local harness="$1" reading="null" source="" missing="no usage reading available"
    case "$harness" in
        claude) source="Claude Code status line" ;;
        codex) source="Codex session log" ;;
        *) missing="this tool does not expose usage windows" ;;
    esac
    if [ -n "$source" ]; then
        reading="$(read_usage "$harness")" || reading=""
        [ -n "$reading" ] || reading="null"
    fi
    printf '%s' "$reading" | jq -r --arg source "$source" --arg missing "$missing" \
        --argjson max_age "$MAX_READING_AGE_SECONDS" --argjson max_skew "$MAX_CLOCK_SKEW_SECONDS" \
        --argjson five_limits "$FIVE_HOUR_BAND_LIMITS" --argjson weekly_limits "$WEEKLY_BAND_LIMITS" \
        --argjson unknown_band "$UNKNOWN_USAGE_BAND" "$USAGE_STATUS_PROGRAM" 2>/dev/null \
        || printf '%s\t0\t%s\n' "$UNKNOWN_USAGE_BAND" "Usage: unknown (no usage reading available)"
}

# What the band asks of the agent. Only Claude Code can wake a session from a background command,
# so only there does band 4 end in a wait instead of a report to the user.
band_rule() {
    local harness="$1" band="$2"
    case "$band" in
        1) echo "Band 1: maximum parallelism." ;;
        2) echo "Band 2: start a subagent only while fewer than $BAND_2_SUBAGENT_LIMIT are running." ;;
        3) echo "Band 3: start no subagent; continue the work yourself in this session." ;;
        4)
            if [ "$harness" = claude ]; then
                echo "Band 4: start nothing new; running subagents wrap up, then start the waiter and end the turn."
            else
                echo "Band 4: start nothing new; finish the current step, report, and wait for the user."
            fi
            ;;
        *)
            echo "inject.sh: unknown band '$band'" >&2
            return 1
            ;;
    esac
}

# Sets BAND, RESUME_AT, USAGE_TEXT (the reading alone), and USAGE_LINE (the reading and its band).
load_usage() {
    local harness="$1"
    IFS=$'\t' read -r BAND RESUME_AT USAGE_TEXT <<< "$(usage_status "$harness")"
    USAGE_LINE="$USAGE_TEXT. $(band_rule "$harness" "$BAND")"
}

waiter_instruction() {
    printf 'Start the waiter now with run_in_background: bash "%s/inject.sh" claude wait %s. Let the running subagents wrap up, then end the turn; the waiter wakes the session after the reset.' \
        "$SCRIPT_DIR" "$1"
}

# Claude Code passes the hook input as JSON on standard input.
read_hook_input() {
    [ -t 0 ] && return 0
    HOOK_INPUT="$(cat 2>/dev/null)"
}

hook_field() {
    printf '%s' "$HOOK_INPUT" | jq -r --arg name "$1" '.[$name] // "" | tostring' 2>/dev/null
}

# Session and agent ids come from the hook input and name files or JSON keys, so anything but a
# plain id is refused.
is_plain_id() {
    case "$1" in
        ""|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ "${#1}" -le 128 ]
}

session_file() { printf '%s/session-%s.json' "$STATE_DIR" "$1"; }

# The file is slurped so that an empty file, left by a full disk for example, reads as empty state.
# jq still prints the empty state for a file it cannot open before failing, so its output is printed
# only when it succeeds: callers always get exactly one document.
read_state() {
    local state
    if [ -f "$1" ] && state="$(jq -cs --argjson max_agent_age "$MAX_SUBAGENT_SECONDS" \
        --argjson max_reservation_age "$MAX_RESERVATION_SECONDS" "$STATE_PROGRAM .[0] | current" "$1" 2>/dev/null)"; then
        printf '%s\n' "$state"
        return 0
    fi
    echo '{"agents":{},"reservations":[],"announced":{}}'
}

# Applies a jq program to the session state; the caller holds the lock. The new state replaces the
# old one in a single rename, so a hook that only reads never sees half a file.
write_state() {
    local file="$1" program="$2" temporary
    shift 2
    temporary="$(mktemp "$file.XXXXXX")" || return 1
    if read_state "$file" | jq -c --argjson max_agent_age "$MAX_SUBAGENT_SECONDS" \
        --argjson max_reservation_age "$MAX_RESERVATION_SECONDS" "$@" "$STATE_PROGRAM current | $program" > "$temporary"; then
        mv "$temporary" "$file"
    else
        rm -f "$temporary"
        return 1
    fi
}

# Runs a command while holding the lock of the session file. Hooks of parallel tool calls run at the
# same time, so every change to the state is made under it. The lock is a file bash creates under
# noclobber, an exclusive open made by bash itself: mkdir is not atomic in every coreutils (uutils
# mkdir 0.10, the default in recent Ubuntu, lets two callers create the same directory), and flock
# is missing on macOS. A lock older than a minute was left by a hook that died and is taken over.
# Returns the command's status, or 75 when the lock cannot be taken.
with_lock() {
    local file="$1" lock="$1.lock" status
    shift
    if ! mkdir -p "$STATE_DIR" || [ ! -w "$STATE_DIR" ]; then
        echo "inject.sh: cannot write $STATE_DIR" >&2
        return 75
    fi
    for _ in $(seq 1 100); do
        if (set -C; : > "$lock") 2>/dev/null; then
            "$@"
            status=$?
            rm -f "$lock"
            return "$status"
        fi
        if [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
            rm -f "$lock"
        fi
        sleep 0.05
    done
    echo "inject.sh: could not lock $file" >&2
    return 75
}

# The harness runs the hook from the project, so the repository root comes from the working
# directory, or the directory itself outside a repository.
project_root() { git rev-parse --show-toplevel 2>/dev/null || pwd -P; }

# Prints the project's own instruction file for the harness; fails for harnesses without one.
project_rules_file() {
    local harness="$1" root name names
    case "$harness" in
        claude) names="CLAUDE.md .claude/CLAUDE.md" ;;
        codex|opencode|amp) names="AGENTS.md" ;;
        gemini) names="GEMINI.md" ;;
        *) return 1 ;;
    esac
    root="$(project_root)"
    for name in $names; do
        if [ -f "$root/$name" ]; then
            echo "$root/$name"
            return 0
        fi
    done
    return 1
}

# The project's rules lose weight between compactions like the global ones, but repeating the
# whole file on every prompt would fill the context, so the reminder names it and its sections.
project_rules_line() {
    local file
    file="$(project_rules_file "$1")" || return 0
    # A file that cannot be read still gets its line, without sections: the reminder must not
    # break, and the path lets the agent open the file and see the error itself.
    head -c "$MAX_PROJECT_RULES_BYTES" "$file" 2>/dev/null | jq -nrR --arg path "$file" \
        --argjson max_titles "$MAX_SECTION_TITLES" --argjson max_title "$MAX_TITLE_CHARACTERS" \
        --argjson max_characters "$MAX_TITLE_LIST_CHARACTERS" "$PROJECT_RULES_PROGRAM"
}

# The prompt carries the usage line, so the main agent has heard the current band, and the full
# reminder once; it starts a turn of the main agent, which may hear the rule sections again.
# Succeeds when the session already had the full reminder. The caller holds the lock.
mark_prompt() {
    local file="$1" reminded
    reminded="$(read_state "$file" | jq '.reminded == true')" || return 1
    # shellcheck disable=SC2016  # jq program, not a shell expansion
    write_state "$file" '.announced.main = $band | .usage_told = now | .reminded = true | .sections.main = []' \
        --argjson band "$BAND" || return 1
    [ "$reminded" = true ]
}

# Records the prompt of the session; succeeds when the session already had the full reminder.
# Session files older than a week belong to sessions long closed.
remember_prompt() {
    local file status
    file="$(session_file "$1")"
    with_lock "$file" mark_prompt "$file"
    status=$?
    find "$STATE_DIR" -maxdepth 1 -name 'session-*' -mtime +7 -exec rm -rf {} + 2>/dev/null
    return "$status"
}

full_reminder() {
    cat "$SCRIPT_DIR/reminder.md"
    project_rules_line "$1"
}

# Claude Code also fires the prompt event when a subagent hands back, so the full reminder goes out
# once per session and later prompts point to the rule files. A prompt that cannot be recorded gets
# the full reminder, so that it is never lost. In band 4 the waiter command names the session.
claude_prompt_context() {
    local session
    session="$(hook_field session_id)"
    if is_plain_id "$session" && remember_prompt "$session"; then
        echo "Unlazier rules are active (summary given at the start of this session; rule files: $HARNESS_HOME/rules/unlazier-*.md). Re-read the relevant rule before acting on it."
    else
        full_reminder claude
    fi
    echo "$USAGE_LINE"
    if is_plain_id "$session" && [ "$BAND" = 4 ]; then
        waiter_instruction "$session"
        echo
    fi
}

# Takes a place among the running subagents when fewer than the band 2 limit are taken; the caller
# holds the lock. Returns 1 when the places are taken, and 2 when the state cannot be used.
reserve_subagent() {
    local file="$1" taken
    taken="$(read_state "$file" | jq '(.agents | length) + (.reservations | length)')" || return 2
    [ "$taken" -lt "$BAND_2_SUBAGENT_LIMIT" ] || return 1
    write_state "$file" '.reservations += [now]' || return 2
}

# Why the band forbids a new subagent, or nothing when it allows one. Codex reports no subagent
# start or end, so only Claude Code counts the running subagents in band 2.
dispatch_reason() {
    local harness="$1" session file status
    load_usage "$harness"
    session="$(hook_field session_id)"
    case "$BAND" in
        1)
            # Band 1 allows every launch but still counts it, so that the tool event can tell a
            # launch sent alone from several sent in one message.
            if [ "$harness" = claude ] && is_plain_id "$session"; then
                file="$(session_file "$session")"
                with_lock "$file" write_state "$file" '.reservations += [now]' || true
            fi
            ;;
        2)
            # Without a session id or a usable state the running subagents cannot be counted, so the
            # call is allowed.
            if [ "$harness" = claude ] && is_plain_id "$session"; then
                file="$(session_file "$session")"
                with_lock "$file" reserve_subagent "$file"
                status=$?
                if [ "$status" = 1 ]; then
                    echo "$USAGE_LINE $BAND_2_SUBAGENT_LIMIT subagents are running: wait for one to finish, or do this task yourself."
                fi
            fi
            ;;
        3) echo "$USAGE_LINE" ;;
        4)
            if [ "$harness" = claude ] && is_plain_id "$session"; then
                echo "$USAGE_LINE $(waiter_instruction "$session")"
            else
                echo "$USAGE_LINE"
            fi
            ;;
        *)
            echo "inject.sh: unknown band '$BAND'" >&2
            return 1
            ;;
    esac
}

# Succeeds when the list of words separated by spaces holds the word.
has_word() {
    case " $2 " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# The facts of the tool call as JSON; a hook input they cannot be read from gives none.
tool_call_facts() {
    printf '%s' "$HOOK_INPUT" | jq -c --arg commit_pattern "$GIT_COMMIT_PATTERN" \
        --argjson max_skill "$MAX_SKILL_NAME_CHARACTERS" "$TOOL_CALL_PROGRAM" 2>/dev/null || echo '{}'
}

# What the tool event owes the agent of the given key for the call of the given facts; reads the
# session state on standard input.
owed_by_tool() {
    jq -r --arg key "$1" --argjson call "$2" --argjson band "$BAND" \
        --argjson refresh "$USAGE_REFRESH_SECONDS" "$TOOL_OWED_PROGRAM"
}

# Prints what the tool event owes the agent and records it, so that the hooks of parallel tool calls
# give each line once; fails when nothing is owed. The caller holds the lock.
claim_owed() {
    local file="$1" key="$2" facts="$3" owed
    owed="$(read_state "$file" | owed_by_tool "$key" "$facts")" || return 1
    [ -n "$owed" ] || return 1
    write_state "$file" "$TOOL_RECORD_PROGRAM" --arg owed "$owed" --arg key "$key" --argjson band "$BAND" \
        --argjson call "$facts" || return 1
    echo "$owed"
}

# The bullet of a Markdown rule file that starts with the given text, with its nested lines.
rule_bullet() {
    awk -v anchor="$2" 'found && !/^[ \t]/ { exit }
        index($0, anchor) == 1 { found = 1 }
        found { print }' "$1" 2>/dev/null
}

# The "## " section of a Markdown file with the given title, numbered or not, up to the next "## "
# or "---" line.
markdown_section() {
    awk -v title="$2" 'found && /^(## |---)/ { exit }
        /^## / { heading = substr($0, 4); sub(/^[0-9]+\. /, "", heading); found = (heading == title) }
        found { print }' "$1" 2>/dev/null
}

# The text of a rule section, read from the installed rule files so that the hook holds no copy of
# it; nothing when the file or its anchor is missing.
section_text() {
    local parallelism="$HARNESS_HOME/rules/unlazier-parallelism.md"
    case "$1" in
        delegate) rule_bullet "$parallelism" '- **Delegate by Criteria**' ;;
        stop) rule_bullet "$parallelism" '- **Usage Is Not a Reason to Stop**' ;;
        commit) markdown_section "$SCRIPT_DIR/AGENTS.md" 'Commit Messages' ;;
        *)
            echo "inject.sh: unknown rule section '$1'" >&2
            return 1
            ;;
    esac
}

# A rule section under its header, or nothing when its text is missing.
rule_for_step() {
    local text
    text="$(section_text "$1")"
    [ -n "$text" ] || return 0
    echo "Unlazier rule for this step:"
    printf '%s\n' "$text"
}

# The rule sections for the step come first. The main agent hears the usage line, with the waiter
# command in band 4, and after a lone launch in band 1 a question about work beside it. A subagent
# hears only band 4, its signal to wrap up; the gate enforces the other bands.
print_owed() {
    local key="$1" session="$2" owed="$3" name
    for name in delegate commit; do
        if has_word "$name" "$owed"; then
            rule_for_step "$name"
        fi
    done
    if [ "$key" != main ]; then
        if has_word band "$owed" && [ "$BAND" = 4 ]; then
            echo "$USAGE_TEXT. Band 4. Wrap up now: finish the current step at a consistent point (commit or checkpoint), report what is done and what is left, and end your run."
        fi
        return 0
    fi
    if has_word usage "$owed"; then
        echo "$USAGE_LINE"
        if [ "$BAND" = 4 ]; then
            waiter_instruction "$session"
            echo
        fi
    fi
    if has_word capacity "$owed"; then
        echo "1 subagent running in band 1: is there independent work for another one, or for this session, while it runs?"
    fi
    return 0
}

# The usage line after any tool call, when the band changed since the agent last heard it or, for
# the main agent, when it last heard it USAGE_REFRESH_SECONDS ago; the capacity question after a
# lone background launch in band 1; the rule sections that govern the step, once per turn. Records
# the skill the call invoked.
tool_context() {
    local session agent key file facts owed
    session="$(hook_field session_id)"
    agent="$(hook_field agent_id)"
    is_plain_id "$session" || return 0
    key="main"
    if [ -n "$agent" ]; then
        is_plain_id "$agent" || return 0
        key="$agent"
    fi
    file="$(session_file "$session")"
    load_usage claude
    facts="$(tool_call_facts)"
    # Nothing owed, the common case, needs no lock.
    [ -n "$(read_state "$file" | owed_by_tool "$key" "$facts")" ] || return 0
    owed="$(with_lock "$file" claim_owed "$file" "$key" "$facts")" || return 0
    print_owed "$key" "$session" "$owed"
}

waiter_is_running() {
    local pid
    pid="$(read_state "$1" | jq -r 'if (.waiter.until | type) == "number" and .waiter.until > now
        then .waiter.pid // "" | tostring else "" end')"
    case "$pid" in
        ""|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null
}

# Devin also runs the hooks it finds in the Claude Code settings, so only a session whose transcript
# lives in this Claude Code folder may be held.
is_claude_code_session() {
    case "$(hook_field transcript_path)" in
        "$HARNESS_HOME"/projects/*) return 0 ;;
        *) return 1 ;;
    esac
}

stop_blames_usage() {
    printf '%s' "$HOOK_INPUT" | jq -e --arg pattern "$USAGE_STOP_PATTERN" \
        '(.last_assistant_message // "") | tostring | test($pattern; "i")' >/dev/null 2>&1
}

# Prints how many subagents are running, how many places the gate counts as taken, and whether the
# stop rule section is still owed in this turn, then marks the running ones as held and the section
# as given; fails when none of them is new since the last hold, so a session with nothing else to
# do is not held again. The caller holds the lock.
mark_waiting_stop() {
    local file="$1" counts
    counts="$(read_state "$file" | jq -r '.held as $held
        | if any(.agents | keys[]; $held[.] != true)
          then "\(.agents | length) \((.agents | length) + (.reservations | length)) \(.sections.main // [] | index("stop") == null)"
          else "" end')" || return 1
    [ -n "$counts" ] || return 1
    write_state "$file" '.held = (.agents | map_values(true)) | .sections.main = ((.sections.main // []) - ["stop"] + ["stop"])' \
        || return 1
    echo "$counts"
}

# Why a turn that ends while subagents run must go on once, or nothing. In band 2 the message offers
# a launch only while the gate would allow one, so it counts the places as reserve_subagent does.
# The first hold of a turn adds the rule against ending it over usage.
waiting_stop_reason() {
    local file counts running taken stop_owed action
    file="$(session_file "$1")"
    counts="$(with_lock "$file" mark_waiting_stop "$file")" || return 0
    read -r running taken stop_owed <<< "$counts"
    if [ "$BAND" = 1 ] || { [ "$BAND" = 2 ] && [ "$taken" -lt "$BAND_2_SUBAGENT_LIMIT" ]; }; then
        action="start or continue work that is independent of them"
    else
        action="continue, without starting a subagent, work in this session that is independent of them"
    fi
    echo "$USAGE_LINE $running subagent(s) still running. Before ending the turn, $action: other tasks of the request, preparation of the next step, checks of what already finished. End the turn only if nothing independent is left or a decision belongs to the user, and say which."
    if [ "$stop_owed" = true ]; then
        section_text stop
    fi
}

# The ids of the subagents Claude Code lists as running background tasks when the main agent ends
# its turn, as a JSON array; nothing when the hook input has no such list, as with older versions.
# shellcheck disable=SC2016  # jq program, not a shell expansion
RUNNING_SUBAGENTS_PROGRAM='
if (.background_tasks | type) == "array" then
    [.background_tasks[] | objects | select(.type == "subagent"
        and ((.status // "") | IN("completed", "failed", "killed", "stopped") | not)) | .id | strings]
else empty end
'

# When the main agent ends its turn, each of its subagents has either ended or gone to the
# background, where Claude Code lists it. A subagent stopped by an API error never reports its end
# and would stay counted for MAX_SUBAGENT_SECONDS, holding turns and filling band 2, so the ones
# missing from the list are forgotten. Without the list the count stays as it is.
forget_ended_subagents() {
    local file="$1" running
    running="$(printf '%s' "$HOOK_INPUT" | jq -c "$RUNNING_SUBAGENTS_PROGRAM" 2>/dev/null)"
    [ -n "$running" ] || return 0
    # shellcheck disable=SC2016  # jq program, not a shell expansion
    with_lock "$file" write_state "$file" 'reduce (.agents | keys - $running)[] as $agent (.;
        del(.agents[$agent], .announced[$agent], .held[$agent], .sections[$agent]))' --argjson running "$running" || true
}

# Why the turn must go on, or nothing to let it end. A stop the hook already continued always ends,
# so the hook never holds a turn twice for the same reason; it still forgets the ended subagents.
stop_reason() {
    local session
    session="$(hook_field session_id)"
    if ! is_plain_id "$session" || ! is_claude_code_session; then
        return 0
    fi
    forget_ended_subagents "$(session_file "$session")"
    [ "$(hook_field stop_hook_active)" = true ] && return 0
    load_usage claude
    case "$BAND" in
        4)
            if ! waiter_is_running "$(session_file "$session")"; then
                echo "$USAGE_LINE $(waiter_instruction "$session")"
            fi
            ;;
        1|2|3)
            if [ "$BAND" != 1 ] && stop_blames_usage; then
                echo "$USAGE_LINE Usage is not a reason to end the turn in band $BAND: continue the remaining work. End the turn only when the task is done or needs a decision from the user."
            else
                waiting_stop_reason "$session"
            fi
            ;;
        *)
            echo "inject.sh: unknown band '$BAND'" >&2
            return 1
            ;;
    esac
    return 0
}

# Keeps the count of running subagents. These hooks must never fail: a failing SubagentStop hook
# would keep the subagent from stopping.
count_subagent() {
    local event="$1" session agent file
    session="$(hook_field session_id)"
    agent="$(hook_field agent_id)"
    if ! is_plain_id "$session" || ! is_plain_id "$agent"; then
        return 0
    fi
    file="$(session_file "$session")"
    # shellcheck disable=SC2016  # jq programs, not shell expansions
    if [ "$event" = agent-start ]; then
        with_lock "$file" write_state "$file" '.agents[$agent] = now | .reservations |= .[1:]' --arg agent "$agent"
    else
        with_lock "$file" write_state "$file" 'del(.agents[$agent], .announced[$agent], .held[$agent], .sections[$agent])' \
            --arg agent "$agent"
    fi
    return 0
}

clear_waiter() { with_lock "$WAITER_FILE" write_state "$WAITER_FILE" 'del(.waiter)'; }

# Sleeps once until the full windows reset plus the margin, then exits: Claude Code wakes the
# session when a background command ends. One sleep instead of a polling loop, because the
# machine is expected to stay awake; a suspended machine wakes the session late.
wait_for_reset() {
    local session="$1" wake_at
    if ! is_plain_id "$session"; then
        echo "inject.sh: wait needs the session id given in the hook message" >&2
        return 2
    fi
    load_usage claude
    if [ "$BAND" != 4 ]; then
        echo "No wait needed: $USAGE_LINE"
        return 0
    fi
    if [ "$RESUME_AT" = 0 ]; then
        echo "The reset time of the full usage window is unknown, so the waiter cannot wake the session: finish the current step, report, and wait for the user." >&2
        return 1
    fi
    wake_at=$((RESUME_AT + WAIT_MARGIN_SECONDS))
    WAITER_FILE="$(session_file "$session")"
    # shellcheck disable=SC2016  # jq program, not a shell expansion
    with_lock "$WAITER_FILE" write_state "$WAITER_FILE" '.waiter = {pid: $pid, until: $wake_at}' \
        --argjson pid "$$" --argjson wake_at "$wake_at" || return 1
    trap clear_waiter EXIT
    sleep "$(( wake_at > $(date +%s) ? wake_at - $(date +%s) : 0 ))"
    echo "The usage window reset at $(jq -rn --argjson epoch "$RESUME_AT" '$epoch | todate'). Resume the plan where it stopped; read the usage line before starting subagents."
}

# The first gate of the gates file ($gates_text, raw) that denies the tool call on standard input,
# as "deny<TAB><message>"; "ignore<TAB><reason>" for a file that cannot be used as a whole; or
# nothing. A malformed gate is skipped and an invalid pattern disables only its own gate, so a
# mistake in the file never blocks a call. The message comes from the repository but reaches the
# model as hook output, so it is cleaned and capped like the project rule titles. A glob becomes an
# anchored regular expression: ** matches anything, * and ? anything but a slash, the rest is literal.
# shellcheck disable=SC2016  # jq program, not a shell expansion
GATES_PROGRAM='
def control: . < 32 or (. >= 127 and . < 160);
def bidirectional: (. >= 8234 and . <= 8238) or (. >= 8294 and . <= 8297);
def message: explode | map(select(control or bidirectional | not))
    | if length > $max_message then (.[:$max_message] | implode) + "..." else implode end;
def escaped: explode | map([.] | implode | if test("[\\\\.^$|()\\[\\]{}+]") then "\\" + . else . end) | join("");
# [\s\S] also matches a newline, as [^/] does.
def glob_regex: "\\A" + (split("**") | map(split("*") | map(split("?") | map(escaped) | join("[^/]"))
    | join("[^/]*")) | join("[\\s\\S]*")) + "\\z";
# Code points 34 and 39 are the double and the single quote.
def quote: . == 34 or . == 39;
def unquoted: explode | until(length == 0 or (.[0] | quote | not); .[1:])
    | until(length == 0 or (.[-1] | quote | not); .[:-1]) | implode;
def optional($key; condition): (has($key) | not) or (.[$key] | condition);
def well_formed: type == "object" and (.tool | type) == "string" and (.deny | type) == "string" and .deny != ""
    and optional("command_matches"; type == "string") and optional("requires_skill"; type == "string")
    and optional("paths"; type == "array" and all(.[]; type == "string"));
def command_matches($command): optional("command_matches";
    . as $pattern | $command != null and (try ($command | test($pattern)) catch false));
def paths_match($candidates): optional("paths"; map(glob_regex) as $regexes
    | any($candidates[]; . as $candidate | any($regexes[]; . as $regex | $candidate | test($regex))));
def satisfied($skills): has("requires_skill")
    and (.requires_skill as $skill | any($skills[]; . == $skill or endswith(":" + $skill)));
($gates_text | try {content: fromjson} catch null) as $parsed
| if $parsed == null then "ignore\tit is not valid JSON"
  elif ($parsed.content | type) != "object" or ($parsed.content.gates | type) != "array" then
    "ignore\tit is not a JSON object with a gates array"
  else
    (.tool_input | if type == "object" then . else {} end) as $input
    | (if ($input.command | type) == "string" then $input.command else null end) as $command
    # Paths are the file arguments of file tools and every word of a command, quotes removed.
    | ([$input.file_path, $input.notebook_path | strings]
        + [$command // empty | splits("\\s+") | unquoted]
        | map(ltrimstr($root + "/") | ltrimstr("./") | select(. != ""))) as $candidates
    | ($state.skills | if type == "object" then keys else [] end) as $skills
    | .tool_name as $tool
    | first($parsed.content.gates[:$max_gates][] | select(well_formed and .tool == $tool
        and command_matches($command) and paths_match($candidates) and (satisfied($skills) | not)))
    | "deny\t\(.deny | message)"
  end
'

# Reports a gates file that exists but cannot be used, and lets the call through: a broken file
# must not stop every tool call of the project.
ignore_gates() { echo "inject.sh: ignoring $GATES_FILE: $1" >&2; }

# Why a gate of the project's gates file denies the tool call, or nothing. This hook runs before
# every tool call of every project, so a project without the file is left before jq starts. Skills
# invoked in the session satisfy the gates that require them; without a session, none counts.
gate_reason() {
    local root file session state='{}' verdict text
    root="$(project_root)"
    file="$root/$GATES_FILE"
    [ -f "$file" ] || return 0
    if [ ! -r "$file" ]; then
        ignore_gates "it cannot be read"
        return 0
    fi
    if [ "$(wc -c < "$file" | tr -d ' ')" -gt "$MAX_GATES_BYTES" ]; then
        ignore_gates "it is larger than $MAX_GATES_BYTES bytes"
        return 0
    fi
    session="$(hook_field session_id)"
    if is_plain_id "$session"; then
        state="$(read_state "$(session_file "$session")")"
    fi
    IFS=$'\t' read -r verdict text <<< "$(printf '%s' "$HOOK_INPUT" | jq -r --rawfile gates_text "$file" \
        --argjson state "$state" --arg root "$root" --argjson max_gates "$MAX_GATES" \
        --argjson max_message "$MAX_GATE_MESSAGE_CHARACTERS" "$GATES_PROGRAM" 2>/dev/null)"
    case "$verdict" in
        deny) echo "Project gate ($GATES_FILE): $text" ;;
        ignore) ignore_gates "$text" ;;
        # No gate denies the call, or jq failed, which must not block it either.
        *) ;;
    esac
    return 0
}

require_harness() {
    local event="$1" harness="$2"
    shift 2
    case " $* " in
        *" $harness "*) return 0 ;;
    esac
    echo "inject.sh: the $event event is only for $*" >&2
    return 1
}

build_context() {
    local harness="$1" event="$2"
    case "$event" in
        prompt)
            load_usage "$harness"
            if [ "$harness" = claude ]; then
                claude_prompt_context
            else
                full_reminder "$harness"
                echo "$USAGE_LINE"
            fi
            ;;
        compact)
            # Claude Code reloads the rule files and the project CLAUDE.md after a compaction, so a
            # copy of the principles would only repeat them; the reminder and the band still return.
            if [ "$harness" != claude ]; then
                cat "$SCRIPT_DIR/AGENTS.md"
                echo
            fi
            cat "$SCRIPT_DIR/reminder.md"
            load_usage "$harness"
            echo "$USAGE_LINE"
            ;;
        subagent)
            # Claude Code hears usage changes through the tool event instead.
            require_harness "$event" "$harness" codex || return 1
            load_usage "$harness"
            echo "$USAGE_LINE"
            ;;
        dispatch)
            require_harness "$event" "$harness" claude codex || return 1
            dispatch_reason "$harness"
            ;;
        gate)
            require_harness "$event" "$harness" claude || return 1
            gate_reason
            ;;
        tool)
            require_harness "$event" "$harness" claude || return 1
            tool_context
            ;;
        stop)
            require_harness "$event" "$harness" claude || return 1
            stop_reason
            ;;
        agent-start|agent-stop)
            require_harness "$event" "$harness" claude || return 1
            count_subagent "$event"
            ;;
        *)
            echo "inject.sh: unknown event '$event'" >&2
            return 1
            ;;
    esac
}

# Each harness expects its own output shape; see the adapter table in README.md.
emit() {
    local harness="$1" event="$2" context="$3"
    case "$harness" in
        claude|codex)
            case "$event" in
                subagent|tool)
                    # After a tool call, both tools pass hook output to the model only as JSON.
                    if [ -n "$context" ]; then
                        jq -n --arg context "$context" \
                            '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $context}}'
                    fi
                    ;;
                dispatch|gate)
                    # No output lets the call through; a deny decision blocks it and tells the model why.
                    if [ -n "$context" ]; then
                        jq -n --arg reason "$context" '{hookSpecificOutput: {hookEventName: "PreToolUse",
                            permissionDecision: "deny", permissionDecisionReason: $reason}}'
                    fi
                    ;;
                stop)
                    # No output lets the turn end; a block decision continues it with the reason.
                    if [ -n "$context" ]; then
                        jq -n --arg reason "$context" '{decision: "block", reason: $reason}'
                    fi
                    ;;
                agent-start|agent-stop) ;;
                *)
                    printf '%s\n' "$context"
                    ;;
            esac
            ;;
        # The OpenCode and Amp plugins read this plain text and hand it to the model themselves.
        kiro|opencode|amp)
            printf '%s\n' "$context"
            ;;
        gemini)
            jq -n --arg context "$context" \
                '{hookSpecificOutput: {hookEventName: "BeforeAgent", additionalContext: $context}}'
            ;;
        devin)
            jq -n --arg context "$context" \
                '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $context}}'
            ;;
        cline)
            jq -n --arg context "$context" '{cancel: false, contextModification: $context}'
            ;;
        *)
            echo "inject.sh: unknown harness '$harness'" >&2
            return 1
            ;;
    esac
}

main() {
    local context
    # With standard input closed, the pipe of a command substitution could take its place and a
    # command reading the hook input would read its own output.
    { : <&0; } 2>/dev/null || exec </dev/null
    if [ "$#" = 3 ] && [ "$2" = wait ]; then
        require_harness wait "$1" claude || exit 2
        wait_for_reset "$3"
        exit $?
    fi
    if [ "$#" -ne 2 ] || [ "$2" = wait ]; then
        echo "Usage: inject.sh <harness> <prompt|compact|subagent|dispatch|gate|tool|stop|agent-start|agent-stop>" >&2
        echo "       inject.sh claude wait <session id>" >&2
        exit 2
    fi
    if [ "$1" = claude ]; then
        read_hook_input
    fi
    context="$(build_context "$1" "$2")" || exit 2
    emit "$1" "$2" "$context"
}

main "$@"
