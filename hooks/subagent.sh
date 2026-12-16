#!/bin/bash
# ai-infra SubagentStart emitter. Raw stdout is DROPPED for SubagentStart (verified 2026-09); the JSON form below is the only one that lands. Never fails: hooks.json appends `; exit 0`.
cat >/dev/null
ROOT="${CLAUDE_PLUGIN_ROOT:?}"
sed "s|{{PLUGIN_ROOT}}|$ROOT|g" "$ROOT/hooks/rules.md" | python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput":{"hookEventName":"SubagentStart","additionalContext":sys.stdin.read()}}))'
exit 0
