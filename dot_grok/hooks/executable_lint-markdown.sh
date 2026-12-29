#!/usr/bin/env bash
# Grok Build PostToolUse hook — deterministic Markdown lint/format + spellcheck
# for documentation files the agent creates or modifies (*.md / *.markdown).
#
# Two deterministic tools run, in order:
#   1. markdownlint-cli2 --fix  — lint + auto-fix formatting rules, written in place
#   2. codespell                — report common misspellings (report-only)
#
# `-e` is intentionally omitted so one tool failing never skips the other or
# aborts the edit flow; every step is guarded and the script always exits 0.
set -uo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:${PATH:-}"

input="$(cat)"

if command -v jq >/dev/null 2>&1; then
  file_path="$(printf '%s' "${input}" | jq -r '.tool_input.path // .tool_input.file_path // .file_path // empty' 2>/dev/null || true)"
else
  file_path="$(printf '%s' "${input}" | sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
fi

[ -n "${file_path}" ] && [ -f "${file_path}" ] || exit 0

case "${file_path}" in
  *.md | *.markdown) ;;
  *) exit 0 ;;
esac

echo "markdown-hook: lint/format + spellcheck ${file_path}" >&2

markdownlint-cli2 --fix "${file_path}" >&2 || true
codespell "${file_path}" >&2 || true

exit 0
