#!/bin/bash
# Measures how much work the main agent of Claude Code ran in parallel under usage band 1, from the
# session transcripts, so that a change to Unlazier's rules or hooks can be compared with the period
# before it: run it once for each period and compare the totals.
#
# Usage: scripts/measure-parallelism.sh --since <time> [--until <time>] [--projects <folder>]
#   --since, --until  UTC dates or times in ISO 8601 (2026-12-04 or 2026-12-04T15:00:00Z); records
#                     at or after --since and before --until count. Without --until, no end.
#   --projects        the folder of Claude Code transcripts; by default the projects folder of
#                     CLAUDE_CONFIG_DIR, or of ~/.claude.
# Requires bash and jq. Prints totals only, never conversation text.
#
# Only main-thread records count: subagents keep their transcripts in subfolders. A tool call counts
# under the band of the latest Unlazier usage line before it, and a tool call made before any usage
# line counts under no band. Sessions run from a folder under /tmp are left out: they are test
# runs, whose usage lines can be synthetic.

set -euo pipefail

TIME_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z)?$'

# One session: the Unlazier usage lines, waiting stops held, and capacity questions it received,
# and its band 1 assistant messages with their tool calls. One response is stored as one record per
# content block, so tool calls are grouped by message id. A line that is not JSON, as a crash can
# leave, is skipped. Fractions of a second are dropped so that times compare as text.
# shellcheck disable=SC2016  # jq program, not a shell expansion
SESSION_PROGRAM='
def in_window: (.timestamp | type) == "string"
    and ((.timestamp | sub("\\.[0-9]+Z$"; "Z")) as $time | $time >= $since and ($until == "" or $time < $until));
def stated_band: [match("Usage: [^()]*\\([^()]*\\)\\. Band ([1-4])"; "g") | .captures[0].string | tonumber] | last;
reduce (inputs | fromjson? | objects | select(in_window)) as $record (
    {band: null, readings: 0, holds: 0, capacity: 0, messages: {}};
    if $record.type == "attachment" then
        ($record.attachment | tostring) as $text
        | ($text | stated_band) as $band
        | if $band == null then . else .band = $band | .readings += 1 end
        | if $record.attachment.type == "hook_blocking_error" and ($text | contains("subagent(s) still running"))
            then .holds += 1 else . end
        | if $text | contains("1 subagent running in band 1: is there independent work")
            then .capacity += 1 else . end
    elif $record.type == "assistant" and ($record.isSidechain | not) then
        [$record.message.content[]? | objects | select(.type == "tool_use") | .name] as $tools
        | if $tools == [] then . else
            ($record.message.id // $record.uuid) as $id
            | .messages[$id] = ((.messages[$id] // {band: .band, tools: 0, launches: 0})
                | .tools += ($tools | length)
                | .launches += ([$tools[] | select(. == "Agent" or . == "Task")] | length))
          end
    else . end)
| {readings, holds, capacity, messages: [.messages[] | select(.band == 1)]}
'

# The totals of the sessions that received at least one usage line.
# shellcheck disable=SC2016  # jq program, not a shell expansion
TOTALS_PROGRAM='
def ratio($part; $whole; $scale): if $whole == 0 then "n/a" else ($part * $scale * 10 / $whole | round) / 10 end;
def percent($part; $whole): ratio($part; $whole; 100) | if type == "number" then "\(.)%" else . end;
[inputs | select(.readings > 0)] as $sessions
| [$sessions[].messages[]] as $messages
| ([$messages[].tools] | add // 0) as $calls
| ([$messages[].launches] | add // 0) as $launches
| ([$messages[] | select(.tools >= 2)] | length) as $parallel
| "Sessions with Unlazier usage lines: \($sessions | length)",
  "Band 1 tool calls: \($calls)",
  "Band 1 subagent launches: \($launches) (\(ratio($launches; $calls; 100)) per 100 tool calls)",
  "Band 1 messages with 2 or more tool calls: \($parallel) of \($messages | length) (\(percent($parallel; $messages | length)))",
  "Band 1 messages launching 2 or more subagents: \([$messages[] | select(.launches >= 2)] | length)",
  "Waiting stops held: \([$sessions[].holds] | add // 0)",
  "Capacity questions: \([$sessions[].capacity] | add // 0)"
'

usage_error() {
    echo "measure-parallelism.sh: $1" >&2
    echo "Usage: scripts/measure-parallelism.sh --since <time> [--until <time>] [--projects <folder>]" >&2
    exit 2
}

main() {
    local since="" until="" projects="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" transcript
    while [ "$#" -gt 0 ]; do
        [ "$#" -ge 2 ] || usage_error "$1 needs a value"
        case "$1" in
            --since) since="$2" ;;
            --until) until="$2" ;;
            --projects) projects="$2" ;;
            *) usage_error "unknown option '$1'" ;;
        esac
        shift 2
    done
    [ -n "$since" ] || usage_error "--since is required"
    [[ "$since" =~ $TIME_PATTERN ]] || usage_error "--since '$since' is not a UTC date or time in ISO 8601"
    if [ -n "$until" ] && [[ ! "$until" =~ $TIME_PATTERN ]]; then
        usage_error "--until '$until' is not a UTC date or time in ISO 8601"
    fi
    if [ ! -d "$projects" ]; then
        echo "measure-parallelism.sh: no transcript folder at $projects" >&2
        exit 1
    fi
    find "$projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' ! -path "$projects/-tmp-*" -print0 \
        | while IFS= read -r -d '' transcript; do
            jq -cnR --arg since "$since" --arg until "$until" "$SESSION_PROGRAM" < "$transcript"
        done \
        | jq -rn "$TOTALS_PROGRAM"
}

main "$@"
