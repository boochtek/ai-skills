#!/bin/bash
# PreToolUse hook: Enforce Bash tool usage rules.
# Safe rule violations are rewritten (updatedInput); the rest block with a reason.
# Block checks run against the rewritten command, so a rewrite never bypasses them.
set -euo pipefail

# Read the tool input JSON from stdin
input=$(cat)

# Extract the command field from the tool input
command=$(echo "$input" | jq -r '.tool_input.command // empty')

cleaned="$command"
rewrite_notes=""

# Emit the rewrite (if any) and allow. Used on every allow path so that
# rewrites survive the fall-through checks below.
finish() {
    if [[ "$cleaned" != "$command" ]]; then
        jq -n --arg cmd "$cleaned" --arg note "bash-guard: ${rewrite_notes}. Do not use these patterns; see the bash-tool skill." '{
            hookSpecificOutput: {
                hookEventName: "PreToolUse",
                updatedInput: {command: $cmd},
                additionalContext: $note
            }
        }'
    fi
    exit 0
}

# Rewrite trailing stderr redirections: ` 2>&1` / ` 2>/dev/null` at the very
# end of a single-line command is semantically safe to strip (the Bash tool
# captures both streams), and stripping restores permission-rule matching.
# Mid-command redirections (e.g. `cmd 2>&1 | grep`) would change semantics
# if stripped, so those still block below.
if [[ "$cleaned" != *$'\n'* ]]; then
    while [[ "$cleaned" == *" 2>&1" || "$cleaned" == *" 2>/dev/null" ]]; do
        cleaned="${cleaned% 2>&1}"
        cleaned="${cleaned% 2>/dev/null}"
        rewrite_notes="stripped the trailing stderr redirection (the Bash tool captures both stdout and stderr; redirections break permission matching)"
    done
fi

# Rewrite `cd DIR && git ...` to `git -C DIR ...` when it is safe: a
# single-line command, a single unquoted DIR token not starting with `-`
# (a leading dash would inject options into git), and exactly one git
# command after the && (no further ;/&/| — a pipe would smuggle an
# unexamined second command through the rewrite). Anything more complex
# (multiline, multiple commands, quoted paths, non-git tools) still
# blocks below.
if [[ "$cleaned" != *$'\n'* ]] &&
    echo "$cleaned" | grep -qE '^cd +[^- ;&|"'"'"'][^ ;&|"'"'"']* +&& +git [^;&|]+$'; then
    cleaned=$(echo "$cleaned" | sed -E 's|^cd +([^ ;&|]+) +&& +git |git -C \1 |')
    rewrite_notes="${rewrite_notes:+${rewrite_notes}; }rewrote \`cd DIR && git ...\` to \`git -C DIR ...\` (cd persists across Bash tool calls)"
fi

# Block remaining stderr redirections: mid-command 2>&1, 2>/dev/null, 2>file.
if echo "$cleaned" | grep -qE '2>[>&/]'; then
    echo '{"decision": "block", "reason": "Stderr redirections (2>&1, 2>/dev/null, etc.) are not allowed. The Bash tool already captures both stdout and stderr. Run the command without the redirection."}'
    exit 0
fi

# Block git commit with Co-Authored-By for AI attribution.
# Must use AI-Assisted-By or AI-Generated-By trailers instead.
if echo "$cleaned" | grep -qiE 'git\s+(--no-pager\s+)?commit' && echo "$cleaned" | grep -qiE 'Co-Authored-By:.*Claude'; then
    echo '{"decision": "block", "reason": "Do not use Co-Authored-By for AI attribution. Use AI-Assisted-By or AI-Generated-By trailers per the commits skill. See: commits skill for correct format."}'
    exit 0
fi

# Block remaining cd && command patterns: use tool-specific flags instead.
# Allowed: plain "cd /some/dir" to change session directory.
# Blocked: "cd /some/dir && make test" or "cd dir; make test".
if echo "$cleaned" | grep -qE '^cd\s+\S.*[;&]'; then
    echo '{"decision": "block", "reason": "Do not use cd with && or ; for single commands. Use tool-specific flags instead: git -C <dir>, npm --prefix <dir>, hugo -s <dir>, or absolute paths."}'
    exit 0
fi

# Documentation gate: block git commit unless docs were addressed.
# Skip if: only doc files staged, or documentation skill was invoked,
# or agent attested that docs are handled.
if echo "$cleaned" | grep -qE 'git\s+(--no-pager\s+)?(-C\s+\S+\s+)?(--no-pager\s+)?commit'; then
    # Get the git directory context from the command (-C flag), or use cwd.
    # `|| true`: grep exits 1 on no match, which would kill the script under
    # `set -euo pipefail` and silently disable this gate.
    git_dir=$(echo "$cleaned" | grep -oE -- '-C\s+\S+' | sed -E 's/-C[[:space:]]*//' | head -1 || true)

    # Get staged files
    if [ -n "$git_dir" ]; then
        staged=$(git -C "$git_dir" diff --cached --name-only 2>/dev/null || true)
    else
        staged=$(git diff --cached --name-only 2>/dev/null || true)
    fi

    # If no staged files, let git handle the error
    if [ -z "$staged" ]; then
        finish
    fi

    # Check if ALL staged files are documentation
    all_docs=true
    while IFS= read -r file; do
        case "$file" in
        doc/* | docs/* | Doc/* | Docs/*) continue ;; # doc directories
        *.md | *.txt | *.rst | *.adoc) continue ;;   # doc extensions
        *)
            all_docs=false
            break
            ;;
        esac
    done <<<"$staged"

    if [ "$all_docs" = true ]; then
        finish
    fi

    # Check transcript for documentation skill invocation or attestation
    transcript_check=$(echo "$input" | jq -r '
        . as $root |
        # Check for skill invocation in recent assistant messages
        if ($root | has("transcript_path")) then "check_transcript"
        else "no_transcript"
        end
    ')

    # For now, allow if we cannot read the transcript (the Stop hook catches it)
    if [ "$transcript_check" = "no_transcript" ]; then
        finish
    fi
fi

finish
