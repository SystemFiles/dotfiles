#!/usr/bin/env bash
# Grok Build PostToolUse hook — run shellcheck on shell scripts the agent
# creates or modifies.
#
# `-e` is intentionally omitted: a hook must never abort the edit flow on an
# internal hiccup. Every step is guarded and the script always exits 0.
set -uo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH:-}"

input="$(cat)"

if command -v jq >/dev/null 2>&1; then
  file_path="$(printf '%s' "${input}" | jq -r '.tool_input.path // .tool_input.file_path // .file_path // empty' 2>/dev/null || true)"
else
  file_path="$(printf '%s' "${input}" | sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
fi

[ -n "${file_path}" ] && [ -f "${file_path}" ] || exit 0

# Skip chezmoi/Go templates: not valid shell until rendered.
case "${file_path}" in
  *.tmpl) exit 0 ;;
esac

is_shell=false
case "${file_path}" in
  *.sh | *.bash | *.ksh | *.zsh) is_shell=true ;;
  *)
    first_line="$(head -n1 "${file_path}" 2>/dev/null || true)"
    if grep -Eq '^#!.*(/(ba|da|k|z)?sh|env[[:space:]]+(ba|da|k|z)?sh)([[:space:]]|$)' <<<"${first_line}"; then
      is_shell=true
    fi
    ;;
esac
${is_shell} || exit 0

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "shellcheck-hook: shellcheck not installed; skipping ${file_path}. Install with 'brew install shellcheck'." >&2
  exit 0
fi

echo "shellcheck-hook: linting ${file_path}" >&2
shellcheck "${file_path}" >&2 || true
exit 0
