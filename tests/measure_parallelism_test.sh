#!/bin/bash
# Tests for scripts/measure-parallelism.sh.
#
# Usage: bash tests/measure_parallelism_test.sh
# Requires bash, jq, and standard POSIX tools. The transcripts are written to a temporary folder.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MEASURE_SCRIPT="$REPO_DIR/scripts/measure-parallelism.sh"
WORK_DIR="$(mktemp -d)"
PROJECTS="$WORK_DIR/projects"
PASSED=0
FAILED=0
trap 'rm -rf "$WORK_DIR"' EXIT

pass() { PASSED=$((PASSED + 1)); printf '  ok    %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; }

check() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then pass "$description"; else fail "$description"; fi
}

measure() { bash "$MEASURE_SCRIPT" --projects "$PROJECTS" "$@" 2>&1; }

# Succeeds when the report of the given options has the line.
reports() {
    local line="$1"
    shift
    measure "$@" | grep -qxF "$line"
}

exits_with() {
    local status="$1"
    shift
    bash "$MEASURE_SCRIPT" "$@" >/dev/null 2>&1
    test "$?" = "$status"
}

usage_line() {
    printf 'Usage: 5h %s%% | weekly 5%% (source: Claude Code status line, 0 min old). Band %s: rule.' "$1" "$2"
}

hook_success() {
    jq -cn --arg time "$1" --arg text "$2" \
        '{type: "attachment", timestamp: $time, attachment: {type: "hook_success", stdout: $text, content: $text}}'
}

hook_block() {
    jq -cn --arg time "$1" --arg text "$2" \
        '{type: "attachment", timestamp: $time, attachment: {type: "hook_blocking_error", blockingError: {blockingError: $text}}}'
}

# An assistant record with one tool_use block per tool name given after the time and message id.
tool_calls() {
    local time="$1" id="$2"
    shift 2
    jq -cn --arg time "$time" --arg id "$id" --args '{type: "assistant", timestamp: $time,
        message: {id: $id, content: [$ARGS.positional[] | {type: "tool_use", id: ("t-" + .), name: ., input: {}}]}}' "$@"
}

write_transcripts() {
    local session="$PROJECTS/-home-user-project"
    mkdir -p "$session/s1/subagents" "$PROJECTS/-tmp-scratch"
    {
        tool_calls 2026-11-20T09:00:00.000Z m0 Agent
        hook_success 2026-12-01T10:00:00.000Z "$(usage_line 10 1)"
        tool_calls 2026-12-01T10:00:01.000Z m1 Read
        tool_calls 2026-12-01T10:00:01.500Z m1 Grep
        tool_calls 2026-12-01T10:00:03.000Z m2 Agent Agent
        tool_calls 2026-12-01T10:00:04.000Z m3 Bash | jq -c '. + {isSidechain: true}'
        hook_success 2026-12-01T10:00:05.000Z \
            "1 subagent running in band 1: is there independent work for another one, or for this session, while it runs?"
        hook_block 2026-12-01T10:00:06.000Z "$(usage_line 10 1) 1 subagent(s) still running. Before ending the turn, work."
        echo '{"type": "assistant", "timestamp": "2026-12-01T10:00:07.000Z", broken'
        hook_success 2026-12-01T10:05:00.000Z "$(usage_line 80 2)"
        tool_calls 2026-12-01T10:05:01.000Z m4 Agent
    } > "$session/s1.jsonl"
    tool_calls 2026-12-01T11:00:00.000Z m5 Read > "$session/s2.jsonl"
    { hook_success 2026-12-01T10:00:00.000Z "$(usage_line 10 1)"; tool_calls 2026-12-01T10:00:01.000Z x1 Agent Agent; } \
        > "$session/s1/subagents/agent-a1.jsonl"
    { hook_success 2026-12-01T10:00:00.000Z "$(usage_line 10 1)"; tool_calls 2026-12-01T10:00:01.000Z x2 Agent; } \
        > "$PROJECTS/-tmp-scratch/s3.jsonl"
}

test_counts_band_1_work() {
    echo "the report counts the main thread's band 1 work in the window"
    check "sessions with usage lines" reports "Sessions with Unlazier usage lines: 1" --since 2026-12-01
    check "tool calls under band 1 only" reports "Band 1 tool calls: 4" --since 2026-12-01
    check "launches and their rate" reports "Band 1 subagent launches: 2 (50 per 100 tool calls)" --since 2026-12-01
    check "messages with parallel tool calls, grouped by message id" \
        reports "Band 1 messages with 2 or more tool calls: 2 of 2 (100%)" --since 2026-12-01
    check "messages launching several subagents" reports "Band 1 messages launching 2 or more subagents: 1" --since 2026-12-01
    check "waiting stops held" reports "Waiting stops held: 1" --since 2026-12-01
    check "capacity questions" reports "Capacity questions: 1" --since 2026-12-01
}

test_window_limits() {
    echo "the window keeps records at or after --since and before --until"
    check "an earlier --since adds the older launch only under a band" \
        reports "Band 1 subagent launches: 2 (50 per 100 tool calls)" --since 2026-11-01
    check "--until leaves out later records" reports "Band 1 tool calls: 2" --since 2026-12-01 --until 2026-12-01T10:00:02Z
    check "a record at --since counts despite its fraction of a second" \
        reports "Band 1 tool calls: 2" --since 2026-12-01T10:00:00Z --until 2026-12-01T10:00:02Z
    check "an empty window reports no rate" \
        reports "Band 1 subagent launches: 0 (n/a per 100 tool calls)" --since 2027-01-01
    check "an empty window reports no share" \
        reports "Band 1 messages with 2 or more tool calls: 0 of 0 (n/a)" --since 2027-01-01
}

test_rejects_bad_options() {
    echo "the script rejects bad options and a missing folder"
    check "--since is required" exits_with 2 --projects "$PROJECTS"
    check "a date that is not ISO 8601 is refused" exits_with 2 --since 01/12/2026 --projects "$PROJECTS"
    check "a bad --until is refused" exits_with 2 --since 2026-12-01 --until tomorrow --projects "$PROJECTS"
    check "an option without a value is refused" exits_with 2 --since
    check "an unknown option is refused" exits_with 2 --since 2026-12-01 --verbose yes
    check "a missing transcript folder fails" exits_with 1 --since 2026-12-01 --projects "$WORK_DIR/missing"
}

main() {
    write_transcripts
    test_counts_band_1_work
    test_window_limits
    test_rejects_bad_options
    echo
    echo "$PASSED passed, $FAILED failed"
    [ "$FAILED" -eq 0 ]
}

main
