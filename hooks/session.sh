#!/bin/bash
# ai-infra SessionStart emitter. Raw stdout is injected as context (verified: plain text, exit 0). Never fails: hooks.json appends `; exit 0`.
cat >/dev/null                      # drain stdin JSON; unused here
ROOT="${CLAUDE_PLUGIN_ROOT:?}"
sed "s|{{PLUGIN_ROOT}}|$ROOT|g" "$ROOT/hooks/rules.md"
exit 0
