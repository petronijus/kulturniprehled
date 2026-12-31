# Kulturní přehled on the claudebox

Headless Claude runs on server-linux (the claudebox), modeled on
ai-config's repo-maintenance runner: `claude -p` on the operator
subscription, tool allow-list, systemd user units, logs under
`~/.config/kulturni-prehled/logs/`.

Two runs live here, and one token for ad-hoc sessions:

| Run | Trigger | Playbook | Token |
| --- | --- | --- | --- |
| **Weekly novelty watcher** | `kulturni-prehled-weekly.timer`, Sat 11:00 Europe/Prague | `skills/kulturni-prehled/claudebox-routine.md` | scoped PAT from `~/.config/kulturni-prehled/kp-token` (0600) |
| **Season planning** | manual `run-sezona.sh` (via `ssh -t`) | `skills/kulturni-sezona/SKILL.md` + inline substitutions | the same scoped PAT as the weekly run, `~/.config/kulturni-prehled/kp-token` (season, `events:read`, digest — every call the season skill makes) |
| **Ticket ingest** | any Claude session on the box asked to add a bought ticket | `skills/ticket-parser/SKILL.md` | scoped PAT (`events:read events:ingest`) from `~/.config/kulturni-prehled/kp-ingest-token` (0600) — see [Ingest PAT](#ingest-pat) |

## One-time setup

1. Repo checkout at `~/Documents/Dev/kulturniprehled`, on `main` tracking
   `origin/main`. The run scripts sync it on every start and refuse to run
   on anything else — see [Checkout discipline](#checkout-discipline).
2. KP skills symlinked into `~/.claude/skills` (loop in
   `skills/kulturni-prehled/README.md`) — for interactive sessions on the
   box only. The headless runs are restricted and do not load
   `~/.claude/skills`; they get the skills as a plugin (see
   [The boundary](#the-boundary)).
3. **Sandbox prerequisites** (the runs refuse to start without them):
   `bubblewrap` and `socat`, and on Ubuntu 24.04 an AppArmor profile that
   lets `bwrap` create user namespaces, because
   `kernel.apparmor_restrict_unprivileged_userns=1` otherwise fails it with
   `setting up uid map: Permission denied`:

   ```bash
   sudo apt install bubblewrap socat
   sudo tee /etc/apparmor.d/bwrap >/dev/null <<'PROFILE'
   abi <abi/4.0>,
   include <tunables/global>

   profile bwrap /usr/bin/bwrap flags=(unconfined) {
     userns,
     include if exists <local/bwrap>
   }
   PROFILE
   sudo apparmor_parser -r /etc/apparmor.d/bwrap
   bwrap --unshare-user --ro-bind / / --dev /dev --proc /proc unshare --user --map-root-user true && echo ok
   ```

   Installed on the claudebox on 2026-10-10.

   Ubuntu 26.04 brings its own profile for the same program,
   `bwrap-userns-restrict`. It is loaded after this one, replaces it, and
   forbids the second user namespace Claude Code makes inside the first
   (2.1.353 still ran, 2.1.358 does not): `apply-seccomp: write /proc/self/setgroups …
   Permission denied`. Leave only the profile above:

   ```bash
   sudo mkdir -p /etc/apparmor.d/disable
   sudo ln -s /etc/apparmor.d/bwrap-userns-restrict /etc/apparmor.d/disable/
   sudo apparmor_parser -R /etc/apparmor.d/bwrap-userns-restrict
   sudo apparmor_parser -r /etc/apparmor.d/bwrap
   ```

   What it gives up: whatever is started through `bwrap` may again make user
   namespaces of its own. The runs check the sandbox before they start
   (`require_sandbox`) and report when it does not work.
4. **Scoped PAT** — mint in the API's container and place on the claudebox
   without it ever touching a terminal:

   ```bash
   # on the Proxmox host; with Compose: docker compose -f infra/docker-compose.yml
   # --env-file .env exec -T api python -m kp_api.cli … on the Compose host
   ct=$(pct list | awk '$2 == "running" && $NF == "kulturniprehled" {print $1}')
   pct exec "$ct" -- sh -c 'cd /app && exec python -m kp_api.cli "$@"' sh \
     mint-pat --email <owner-email> --name claudebox-weekly --quiet \
     --scope digest:read --scope feedback:sign --scope digest:send \
     --scope events:read --scope season:read --scope season:write
   # pipe the output straight into:
   #   ssh claudebox 'umask 077; mkdir -p ~/.config/kulturni-prehled; cat > ~/.config/kulturni-prehled/kp-token'
   ```

   This token is the weekly run's only. Ticket ingest has its own,
   narrower one in a separate file — [Ingest PAT](#ingest-pat) — so neither
   run's token can do the other's job.

5. Optional — blocked-day checks: nothing to do on this box. The shared
   calendar's **secret iCal address** (Google Calendar → Settings →
   Kocourek&Prdelčička → "Secret address in iCal format") belongs in the
   API's `.env` as `CALENDAR_ICS_URL` on the app VM; the routine reads
   the classification from `GET /v1/season/calendar`. Without it the
   weekly email just notes that calendar conflicts were not checked.
6. Install units:

   ```bash
   ln -sf ~/Documents/Dev/kulturniprehled/infra/claudebox/kulturni-prehled-weekly.{service,timer} \
     ~/.config/systemd/user/
   systemctl --user daemon-reload
   systemctl --user enable --now kulturni-prehled-weekly.timer
   ```

7. Notify hook: executable `~/.config/kulturni-prehled/notify`, called as
   `notify "<subject>"` with a Markdown body on stdin, for anything that
   needs a human — a failed run, a missing login, changes parked out of the
   checkout. Non-zero exit = delivery failed. The box's hook forwards to
   Ústředna's `/alert` endpoint (Home Assistant push); it lives in the
   private overlay (`private/claudebox/notify`) because it names internal
   hosts. Without a hook the alert only reaches the journal — which is how
   three stale weekly runs went unnoticed in 2026-09, so install one.
   Successful runs do not notify: the digest e-mail is the report.

## Ingest PAT

A Claude session on the box that is asked to add a bought concert runs
the `ticket-parser` skill (`kulturni-prehled-ingest`). `op` is not signed in
here, so the skill's 1Password lookup comes back empty and it falls back to
`~/.config/kulturni-prehled/kp-ingest-token`. That token is scoped to
`events:read events:ingest`: it can list, create, read and PATCH events,
request presigned image and ticket uploads, register tickets, list an
event's tickets with their decoded codes, add costs and send a manual
notification — every call the skill makes — and nothing else. Deletes,
ticket downloads, cost edits, the season planner, digest and sync answer
403. The scope's leak analysis is next to `SCOPE_EVENTS_INGEST` in
`apps/api/src/kp_api/domain/scopes.py`.

Mint it in the API's container and place it on the claudebox without it touching a
terminal or another process's argv:

```bash
# on the Proxmox host ($ct as in step 4 above)
pct exec "$ct" -- sh -c 'cd /app && exec python -m kp_api.cli "$@"' sh \
  mint-pat --email <owner-email> --name claudebox-ingest --quiet \
  --scope events:read --scope events:ingest \
  | ssh claudebox 'umask 077; mkdir -p ~/.config/kulturni-prehled \
      && f=~/.config/kulturni-prehled/kp-ingest-token \
      && cat > "$f.new" && test -s "$f.new" && mv -f "$f.new" "$f"'
```

(`scripts/mint-pat.sh <owner-email> claudebox-ingest --to-file PATH
--scope events:read --scope events:ingest` does the same into a local file
when you run it from a checkout that has the stack's `.env`.) The
`test -s` keeps a failed mint from replacing a working token with an empty
file.

Check it from the box (expect `200`; `401` means a wrong or revoked token):

```bash
f=~/.config/kulturni-prehled/kp-ingest-token
printf 'Authorization: Bearer %s\n' "$(cat "$f")" \
  | curl -sS -o /dev/null -w '%{http_code}\n' -A 'kp-skill/1.0' -H @- \
    "$KP_API_BASE/v1/events?limit=1"
```

The restricted runs (weekly, season planning) cannot read the file: it is
in `denied-tools.txt`, like `kp-token`. To revoke it, delete its row
(`name = 'claudebox-ingest'`) from `auth_personal_tokens` in the database and mint
a fresh one.

## No 1Password on this box

Since 2026-12-04 the claudebox has no 1Password sign-in and no service
account, on purpose. Every skill finds what it needs another way:

- **KP API**: `skills/lib/kp-token.sh` falls through to the scoped token
  files above (`--ingest` for ticket-parser, otherwise `kp-token`).
- **Spotify** (ticket-parser's playlist, program-links) and **Discogs**
  (klasika-expert standalone): the `spotify-api` / `discogs-api` helpers
  from ai-config and `skills/lib/spotify_web.py` go through credproxy,
  which holds the 1Password items and allows only the calls these skills
  make (credproxy `config/rules.yaml`). Nothing secret is on this box. The
  sandboxed runs reach neither (no Spotify there; Discogs comes from the
  digest context).
- **Shared calendar ID** (ticket-parser step 10): not a credential, but kept
  out of this public repo. On the box it is a 0600 file, placed once from a
  machine with 1Password:

  ```bash
  op item get 'Kulturni prehled shared calendar' --account my --fields label=calendar_id --reveal \
    | ssh claudebox 'umask 077; cat > ~/.config/kulturni-prehled/calendar-id'
  ```

## The boundary

Both runs start the same session (`lib.sh`: `prepare_session`,
`run_session`): `claude -p --restricted --strict-mcp-config --settings
<generated> --plugin-dir <kp plugin> --permission-mode dontAsk --add-dir /tmp`,
started in the checkout.

- **`--restricted`** keeps the box's user, project and local settings out.
  Before 2026-10-10 the allow-list only added to them (the synced user
  allow-list, the autosync hooks).
- **The Bash sandbox** (bubblewrap). The runs need the shell whole —
  multi-line python heredocs, jq pipelines, `$(…)` — and they read
  untrusted web pages, so no command list could bound them. The sandbox
  does: writes only to the checkout, `/tmp` and the scrapers' page cache
  (`~/.cache/kulturni-prehled`, see below); no reads of
  `denied-tools.txt`'s places (the gh token, SSH keys, the other runners'
  tokens, ai-config — whose scripts run on every machine after an
  autosync); network only to the KP API (the host of `$KP_API_BASE`), the
  public hosts in `sandbox-domains.txt` (the scrapers' sites) and the
  box-local `~/.config/kulturni-prehled/sandbox-domains.local` (private
  hosts such as the tickets host, kept out of this public repo); no
  unsandboxed retry (`allowUnsandboxedCommands:
  false`), and no run at all if the sandbox cannot start
  (`failIfUnavailable: true`). WebFetch runs outside the sandbox, read-only,
  and is how the experts read every other site.
- **`session_settings.py`** builds the `--settings` file from
  `allowed-tools-weekly.txt`, `denied-tools.txt`, the domain lists and
  `$KP_API_BASE`;
  every `Read(…)` deny rule also lands in the sandbox's `denyRead`, so the
  file tools and the shell share one list.
- **Skills**: restricted mode does not load `~/.claude/skills`, so
  `prepare_session` links `session-skills.txt` from the checkout into a
  throwaway plugin `kp`; the session calls them as `kp:<name>`.
- **`--strict-mcp-config`**: no MCP servers, the claude.ai connectors
  included.

**The scrapers' page cache.** Every venue page goes through
`skills/lib/kp_fetch.py`: cached in `~/.cache/kulturni-prehled/fetch`,
re-checked about monthly (club feeds weekly, the ticket watchdog's pages
every few days) with conditional requests, under a per-host daily budget and
a cooldown that closes a refusing host for 6 h up to 7 days. fok.cz banned
this network when every run re-read all of it; now a normal week costs it
nothing. `python3 skills/lib/kp_fetch.py status` shows each host's budget
and cooldown.

A scraper on a new host needs its line in `sandbox-domains.txt` (a
private host: in `sandbox-domains.local` on the box), or its curl fails
with `CONNECT tunnel failed, response 403`.

**Rehearse** after changing any of it — the same session and boundary, but
without the KP token (the API answers 401, so nothing can be sent, acked or
written) and with a probe checklist instead of the routine; the final
message is a table of what worked and what was refused:

```bash
infra/claudebox/run-weekly.sh --rehearsal
infra/claudebox/run-sezona.sh --rehearsal
```

Verified on 2026-10-10: skills load as `kp:*`, heredocs, `$(…)` and loops
run, the scraper and the validator work, writes outside the checkout and
`/tmp` fail read-only, `~/.config/gh` and ai-config are invisible, and
example.com and github.com are refused by the proxy.

## Checkout discipline

The checkout is not scratch space: `~/.claude/skills` links into it, so its
working tree is the code every run loads. `lib.sh` (shared by both run
scripts) holds three rules:

- **Clean before and after.** Anything found in the working tree — before a
  run, or left by the agent after one — is saved as
  `logs/<run>-<stamp>-{pre,post}-run.patch`, stashed with the same label
  (`git stash list`), and alerted. Nothing is discarded; nothing lingers.
  A run may still patch a scraper in place when a bug would poison its own
  data (the playbook says so), but the fix only lands for good by being
  committed upstream.
- **Origin or nothing.** A failed fetch or a checkout that cannot
  fast-forward fails the run. The old `pull || echo "[warn] …"` let the
  2026-09-05 run's uncommitted scraper fix block every later pull, and three
  weekly runs went out on code frozen at 2026-08-31.
- **Fail loudly.** A missing `claude` login is checked up front, and any
  non-zero exit sends an alert with the stage and the tail of the log.

`test_lib.sh` covers these, and the session setup, without network, box or claude:

```bash
infra/claudebox/test_lib.sh
```

## Environment differences (vs. the old Anthropic-cloud routine)

The claudebox has the full repo, so `ensembles/*.sh` scrapers and
`kp_validate.py` run natively (inside the sandbox) and experts are
invoked via the real Skill tool (as `kp:<name>`). What it does NOT have: interactive MCP connectors — no
Spotify (skipped), no google-workspace (calendar comes from the ICS
URL, e-mail goes through `POST /v1/digest/send`).

The `cloud-routine.md` playbook is retired with the /schedule routine —
kept in git history only.


## Seat watcher (`kp-seat-watch.timer`)

A sold-out concert leaks seats back one cancellation at a time, at no
particular hour. Petr adds a watch in the planner (👁 on a sold-out card,
pasting the ticketing system's hall link); this timer is the thing that
actually looks. One timer serves every watch, so nothing needs configuring
per concert.

```bash
cp seat-watch.env.example ~/.config/kulturni-prehled/seat-watch.env
chmod 600 ~/.config/kulturni-prehled/seat-watch.env   # it holds a PAT
$EDITOR ~/.config/kulturni-prehled/seat-watch.env     # KP_TOKEN, SMTP_*
mkdir -p ~/.config/systemd/user
cp kp-seat-watch.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now kp-seat-watch.timer
systemctl --user list-timers kp-seat-watch.timer
```

The PAT needs `season:read` + `season:write` (`scripts/mint-pat.sh`).

Checks every 10 minutes. It reads the hall the way a browser does — through
the waiting room to the seat map — and needs no login and no browser,
because the hall link carries its own session in the path. That is also why
the link expires: the check then reports `content_expired`, the planner shows
"odkaz vypršel" on the card, and a fresh link revives the watch.

**It never puts a seat in a basket.** A hit sends one mail with the seats and
the link; the twenty-minute hold is Petr's to start by clicking.

Test the seat logic without a network or a hall:

```bash
python3 test_seat_watch.py     # stdlib only, same deal as kp_validate
./seat-watch.py --verbose      # one pass against the real watches
```
