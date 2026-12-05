#!/usr/bin/env bash
# kp-token.sh [--ingest] — print the Kulturní Přehled API token a skill should use, on stdout.
#
#   KP_TOKEN="$(~/Documents/Dev/kulturniprehled/skills/lib/kp-token.sh)" || exit 1
#
# One lookup for every skill, on every machine. The first source that has a token wins:
#
#   1. $KP_TOKEN, when the caller already holds one (the claudebox runners export the run's token
#      before the session starts; inside their sandbox nothing else is readable).
#   2. 1Password, item "Kulturni Prehled API Token" — the unrestricted token of the desktop and the
#      MacBook.
#   3. KP_API_TOKEN in the checkout's .env — the dev stack.
#   4. A scoped token file on the claudebox, which has no 1Password on purpose
#      (infra/claudebox/README.md): ~/.config/kulturni-prehled/kp-ingest-token with --ingest
#      (events:read events:ingest, ticket-parser), otherwise ~/.config/kulturni-prehled/kp-token
#      (digest, events:read, season:read/write — the weekly and season work, program-links).
#
# The token goes to stdout only (capture it into a variable, never echo it); which source answered
# goes to stderr, without the value.
set -euo pipefail

ingest=0
case "${1:-}" in
  --ingest) ingest=1 ;;
  "") ;;
  *) echo "usage: kp-token.sh [--ingest]" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${KP_REPO:-$(cd "$here/../.." && pwd)}"
cfg="${KP_CONFIG_DIR:-$HOME/.config/kulturni-prehled}"

emit() { printf 'kp-token: using %s\n' "$2" >&2; printf '%s' "$1"; exit 0; }

[ -z "${KP_TOKEN:-}" ] || emit "$KP_TOKEN" "\$KP_TOKEN from the caller"

if command -v op >/dev/null 2>&1; then
  # A host without a 1Password session (the claudebox) answers at once with an error.
  limit=()  # macOS has no timeout(1) unless coreutils is installed
  command -v timeout >/dev/null 2>&1 && limit=(timeout 60)
  tok="$(${limit[@]+"${limit[@]}"} op item get 'Kulturni Prehled API Token' --account "${OP_ACCOUNT:-my}" \
    --fields label=credential --reveal 2>/dev/null || true)"
  [ -z "$tok" ] || emit "$tok" "1Password"
fi

if [ -r "$repo/.env" ]; then
  # shellcheck source=/dev/null
  tok="$(set -a; . "$repo/.env" >/dev/null 2>&1; printf '%s' "${KP_API_TOKEN:-}")"
  [ -z "$tok" ] || emit "$tok" "KP_API_TOKEN from $repo/.env"
fi

if [ "$ingest" = 1 ]; then file="$cfg/kp-ingest-token"; else file="$cfg/kp-token"; fi
if [ -r "$file" ]; then
  tok="$(tr -d '[:space:]' <"$file")"
  [ -z "$tok" ] || emit "$tok" "the scoped token in $file"
fi

{
  echo "kp-token: no Kulturní Přehled token. Tried \$KP_TOKEN, 1Password item"
  echo "  'Kulturni Prehled API Token' (op signed in?), KP_API_TOKEN in $repo/.env and $file."
  echo "  On the claudebox, mint the scoped token: infra/claudebox/README.md."
} >&2
exit 1
