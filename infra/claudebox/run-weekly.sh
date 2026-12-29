#!/usr/bin/env bash
# Launch ONE headless weekly novelty-watcher session on the claudebox.
# Invoked by kulturni-prehled-weekly.timer (Sat 11:00 Europe/Prague) or by
# hand for a test run. Runs `claude -p` on the operator subscription (no
# Anthropic API key). Models ai-config's repo-maintenance runner.
#
# Secrets: ~/.config/kulturni-prehled/kp-token (0600) holds the scoped PAT
# (digest:read feedback:sign digest:send events:read season:read season:write) —
# provisioned per infra/claudebox/README.md. The shared calendar is NOT a
# secret of this box any more: the API holds the iCal address
# (CALENDAR_ICS_URL in its .env) and serves GET /v1/season/calendar.
#
#   run-weekly.sh               # the weekly run (what the timer starts)
#   run-weekly.sh --rehearsal   # the same session and boundary, WITHOUT the KP
#                               # token (so nothing can be sent, acked or
#                               # written to the API) and with a short probe
#                               # checklist instead of the routine
set -euo pipefail
REHEARSAL=""
[ "${1:-}" = "--rehearsal" ] && REHEARSAL=1

# Manual ssh runs come in with a bare non-login PATH — make claude et al.
# resolvable regardless of how we were invoked.
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CFG_DIR="${CFG_DIR:-$HOME/.config/kulturni-prehled}"
LOGDIR="$CFG_DIR/logs"; mkdir -p "$LOGDIR"
RUN="weekly${REHEARSAL:+-rehearsal}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$LOGDIR/$RUN-$STAMP.log"

# shellcheck source=infra/claudebox/lib.sh
. "$HERE/lib.sh"
install_run_trap

# The playbook and skills are read from this checkout, so it must match
# origin — a stale or dirty checkout stops the run (see lib.sh).
RUN_STAGE="sync"
sync_checkout
# The sync may have just replaced this very file. bash reads a script as it
# runs, so carrying on would execute the new file's bytes from the old
# file's offset, or finish as the old script (2026-10-10: `--rehearsal` was
# pulled in mid-run, and the old script, which did not know the flag, went
# on to start a real weekly session). Start over from the synced
# copy; the second sync is a no-op. exec skips the exit trap on purpose.
[ -n "${KP_SYNCED:-}" ] || KP_SYNCED=1 exec "$HERE/run-weekly.sh" "$@"
require_claude_login
require_sandbox

export KP_API_BASE="${KP_API_BASE:-https://kulturniprehled.bastla.com}"
if [ -z "$REHEARSAL" ]; then
  TOKEN_FILE="$CFG_DIR/kp-token"
  [ -r "$TOKEN_FILE" ] || fail "$TOKEN_FILE missing (see infra/claudebox/README.md)"
  KP_DIGEST_TOKEN="$(cat "$TOKEN_FILE")"
  export KP_DIGEST_TOKEN
  PROMPT="$(cat "$REPO/skills/kulturni-prehled/claudebox-routine.md")
Repo checkout: $REPO. Today (UTC): $STAMP.
The KP skills are the plugin \`kp\`: call the Skill tool with kp:<name>
(kp:klasika-expert, …)."
else
  unset KP_DIGEST_TOKEN KP_TOKEN
  PROMPT="$(rehearsal_prompt weekly)"
fi

RUN_STAGE="session"
prepare_session

echo "[$(date -u +%FT%TZ)] launching kulturni-prehled $RUN; log=$LOG"
RUN_STAGE="claude"
run_session "$PROMPT" 2>&1 | tee "$LOG"

RUN_STAGE="done"
echo "[$(date -u +%FT%TZ)] weekly run finished; report in $LOG"
# The exit trap now parks anything the agent left in the checkout.
