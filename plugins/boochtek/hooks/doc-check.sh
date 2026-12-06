#!/bin/bash
# Stop hook: ask Claude to check documentation before stopping, but only
# when it used a file-editing tool since the user's last prompt, and at
# most once per stop. Fails open: anything unexpected allows the stop.
#
# Only the main transcript's Edit/Write/NotebookEdit calls count. Edits made
# by subagents, Bash, or MCP tools are not seen here; bash-guard.sh's
# commit-time documentation gate still covers those.
set -euo pipefail
trap 'exit 0' ERR

input=$(cat)

# Already continuing because of a Stop hook: let Claude stop.
[ "$(jq -r '.stop_hook_active // false' <<<"$input")" = "true" ] && exit 0

transcript=$(jq -r '.transcript_path // empty' <<<"$input")
[ -f "$transcript" ] && [ -r "$transcript" ] || exit 0

# Mark each user prompt and each file edit, in order; keep the last state.
# A prompt is a non-meta user entry with no tool results. fromjson? skips a
# partly written line; try/catch skips any line with an unexpected shape.
edited=$(jq -rR '
  fromjson? | objects | try (
    if .type == "user" and (.isMeta | not) and
       ((.message.content | type) == "string" or
        all(.message.content[]; .type != "tool_result"))
    then "prompt"
    elif .type == "assistant" then
      .message.content[] |
      select(.type == "tool_use" and (.name | IN("Edit", "MultiEdit", "Write", "NotebookEdit"))) |
      "edit"
    else empty end
  ) catch empty
' "$transcript" | awk '$0 == "prompt" { e = 0 } $0 == "edit" { e = 1 } END { print e + 0 }')

[ "$edited" = "1" ] || exit 0

jq -n '{
  decision: "block",
  reason: "You edited files since the last user prompt. Before finishing, check whether any documentation (README, AGENTS.md, CLAUDE.md, docs/, code comments) describes behavior you changed, or should cover new behavior. Update it if needed, or say in one line why no update is needed. Trivial changes and doc-only changes need nothing. This check runs once per stop. See the documentation skill."
}'
