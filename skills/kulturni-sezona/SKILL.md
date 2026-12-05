---
name: kulturni-sezona
description: Season planner for Kulturní Přehled. Runs every domain expert in season mode, merges their candidates into the backend season pool, generates ~5 scenario dramaturgies per archetypes.md, validates each with bin/kp_validate.py, and pushes pool + scenarios to the KP API for Petr to finalize in the web planner (/app). Sends no email. Local-only — needs op, ensembles/*.sh scrapers and a full-power PAT; the cloud routine never runs this. Trigger phrases - "naplánuj sezónu", "season plan", "sezónní scrape".
---

## Task

Build (or refresh) the season-wide candidate pool and the scenario set for
the current cultural season, then hand off to the SPA. This is the
once-per-season heavy run (spring / late summer); the weekly
`kulturni-prehled` novelty watcher keeps the pool topped up afterwards.

**The pool is incremental by nature.** Orchestras and theatres publish full
seasons in spring — klasika/divadlo come back deep. Clubs publish 1–2
months ahead, cinemas 2–4 weeks — elektronika/film come back sparse, and
scenarios express the gap as `reserved_slots`, never as invented events.

### API contract (single edit point)

All season endpoints live under `/v1/season` and need a `season:write`
capable token (the local unrestricted PAT qualifies):

- `GET  /v1/season/plans/current` → active season `{id, label, starts_on, ends_on, novelty_ack_at}` (404 = none)
- `POST /v1/season/plans` `{label, starts_on, ends_on, archive_current}` (409 `active_season_exists` without the flag)
- `PUT  /v1/season/plans/{id}/pool` `{items: [CandidateUpsert]}` → `{created, updated, unchanged, total, vetoed, purged, rekeyed, merged}`
- `DELETE /v1/season/candidates/{id}?version=N` → 204; retires one pool row
  (past evenings, a cross-source twin). Soft delete — a later scrape that
  still lists the event simply creates it again.
- `GET  /v1/season/plans/{id}/pool?limit=1000&offset=N` → `{items, total}` (enrichment check)
- `PUT  /v1/season/plans/{id}/scenarios` `{scenarios: [{name, description_cs, rank, generated_at, candidate_keys, reserved_slots}], replace: true}`
- `POST /v1/season/plans/{id}/novelties/ack` `{through: <iso>}` — call after the initial push so week one's novelty email doesn't replay the whole pool

`CandidateUpsert`: `{dedup_key, lane, title, starts_at, ends_at?, venue?,
url?, price_czk?, program?, detail?, enriched_at?, score?, why_cs?,
source_type?, source_name?, season_event?, tickets_available?}`.
Updating a known key merges: omitted fields keep their stored value, and
enrichment (`program`, `detail`, `enriched_at`, `score`, `why_cs`,
`source_type`, `source_name`) is never cleared by null — send a value to
replace it. Details in `docs/api.md`.

**`dedup_key` recipe (identity across re-scrapes — never change casually;
changed once 2026-08-10, title→URL, with a DB key migration):**

Identity comes from the **event URL** when the source has one — titles
are marketing strings that the ranking LLM also tends to polish, which
made the same event hash differently between runs. Title is only the
fallback for URL-less candidates.

```python
import hashlib, re, unicodedata

# Venues that serve the same pages under more than one hostname — map all
# aliases to one canonical host or the key splits (found live 2026-08-10:
# ND links both narodni-divadlo.cz and nationaltheatre.cz).
HOST_ALIASES = {
    "nationaltheatre.cz": "narodni-divadlo.cz",
    "palacakropolis.com": "palacakropolis.cz",
}
# Sites that keep the event id in the query, not the path. Dropping the whole
# query there collapses a venue's entire evening listing into one key
# (found live 2026-09-13: every Akropolis night on one date hashed the same).
ID_PARAMS = ("event_id", "eventid")

def normalize(s):
    s = unicodedata.normalize("NFD", s.lower())
    s = "".join(c for c in s if unicodedata.category(c) != "Mn")
    return re.sub(r"\s+", " ", re.sub(r"[^a-z0-9 ]", " ", s)).strip()
def canonical_url(url):
    u = re.sub(r"^https?://(www\.)?", "", url.lower().split("#")[0]).rstrip("/")
    u, _, query = u.partition("?")
    host, _, path = u.partition("/")
    host = HOST_ALIASES.get(host, host)
    base = f"{host}/{path}" if path else host
    for name in ID_PARAMS:
        found = re.search(rf"(?:^|&){name}=(\d+)", query)
        if found:
            return f"{base}?{name}={found.group(1)}"
    return base
def dedup_key(lane, title, url, starts_at_date):
    ident = canonical_url(url) if url else normalize(title)
    return hashlib.sha256(f"{lane}|{ident}|{starts_at_date}".encode()).hexdigest()[:64]
```

The date stays in the key — multi-date productions share one URL.
**Never retitle a candidate after its key is computed; the key must be
derived from the raw scraped record.**

**A slug rewrite is the server's problem, not yours.** On 2026-09-12
ceskafilharmonie.cz flipped every slug from `<artist>-<series>` to
`<series>-<artist>` (old URLs still 301) and 38 concerts came back as
novelties next to their originals. The ingest now recognises the CMS id
inside the URL — `/event/35524-…` — plus the local date, rekeys the
existing row and merges the fork, reporting `rekeyed` / `merged` in the
`PUT …/pool` result. So: emit whatever URL the site serves today and never
hand-patch keys to chase a rewrite. Non-zero `merged` in a run is worth a
line in the report; it means the pool was carrying a fork.

**Cross-source merge (one event, two URLs).** A festival page and the
ensemble's own page publish the same concert under different URLs (ČF
subscription night vs its Dvořákova Praha listing), so URL keys alone
cannot merge them. Before emitting a candidate, check the pool (and the
current run's output) for a row with the same `lane` + same local DATE
whose normalized title shares ≥ 2 significant tokens (surnames, work
names) — if found, reuse THAT row's `dedup_key` and keep the richer
record's fields. When both sources are fresh in one run, prefer the
ensemble's own URL over an aggregator/festival URL as the key basis.

### 0. Resolve season + auth

```bash
KP_API_BASE="${KP_API_BASE:-https://kulturniprehled.example.com}"
# $KP_TOKEN from the caller, else 1Password, else .env, else the claudebox's scoped token
KP_TOKEN="$(~/Documents/Dev/kulturniprehled/skills/lib/kp-token.sh)" || exit 1
# Cloudflare WAF: every curl needs -A 'kp-skill/1.0'.

SEASON_ID_LABEL=$(python3 -c "
from datetime import date
t = date.today()
y = t.year if t.month >= 7 else t.year - 1
print(f'{y}-{str(y+1)[2:]}')")   # e.g. 2026-27
SEASON_DIR=/tmp/kp-season-${SEASON_ID_LABEL}
rm -rf "$SEASON_DIR" && mkdir -p "$SEASON_DIR"
```

Resolve the backend season: `GET /v1/season/plans/current`. If 404 or the
label differs from `$SEASON_ID_LABEL`, create it (label `2026/27`, window
Sep 1 – Jun 30, `archive_current: true` **only after telling Petr** — the
handover archives his old plan). Store the UUID as `$SEASON_UUID`.

### 1. Assemble context artifacts

Write these into `$SEASON_DIR`; they feed scenario generation AND the
validator:

- `context.json`:
  - `booked` ← `GET /v1/digest/context?horizon_days=330&lookback_days=365`
    (scope-free with the local PAT) — take the `booked` array verbatim.
  - `history_works_this_year` / `history_works_last_year` ← from the same
    context response's booked/history plus `GET /v1/events` queries as in
    klasika-expert step 6; reduce each attended concert program to
    normalized `"composer|work"` strings. When a historical event has no
    program metadata, match on title fragments — better a fuzzy entry than
    a missed hard veto.
- `blocked.json` ← `GET /v1/season/calendar?from=<season start>&to=<season end>`
  — the API classifies the shared **Kocourek&Prdelčička** feed
  (all-day spans + vacation-regex titles → `blocked_days`; other timed
  events → `conflicts` `{start_iso, end_iso, title}`) and the response is
  already in the shape `kp_validate.py` reads, so store it verbatim:

  ```bash
  curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
    "$KP_API_BASE/v1/season/calendar?from=$SEASON_START&to=$SEASON_END" \
    > "$SEASON_DIR/blocked.json"
  ```

  Do not read the calendar over an MCP connector and do not parse the
  iCal feed here — one implementation, in the API, keeps the planner SPA
  and the weekly watcher agreeing on which days are blocked.
  `available: false` → plan without calendar checks and say so in the
  final report.

### 2. Run experts in season mode

```bash
EXPERTS=$(grep -v '^#' ~/Documents/Dev/kulturniprehled/skills/kulturni-prehled/active-experts.txt | sed '/^$/d')
```

For each expert, call the `Skill` tool:
`Skill(skill: "<expert>", args: "mode=season season=${SEASON_ID_LABEL}")`.
Each writes `$SEASON_DIR/<lane>.json` (lane = name minus `-expert`).
Missing or empty lane file → warn and continue (expected for divadlo/film
until their preferences are filled, and elektronika is always partial).

**Source health gate:** before pushing, compare each lane's candidate count
with the current pool (`GET pool?lane=<lane>` total). A lane returning
< 30 % of its existing pool size means a scraper probably broke — warn
loudly in the report. The pool upsert is additive-only, so a broken scrape
can never delete anything; it can only fail to add.

### 3. Merge + push the pool

Concatenate lane files, compute `dedup_key` per candidate (recipe above),
drop intra-run duplicates (same key from two sources — keep the richer
record), pack lane-specific fields (`soloists`, `conductor`, `director`,
`production`, `year`) into `detail`, set `enriched_at` for candidates whose
program came from a detail-page fetch. Write `$SEASON_DIR/pool.json`
(array of CandidateUpsert objects).

Push in chunks of ~100:

```bash
jq -c '[_chunk]' … | curl -sS -A 'kp-skill/1.0' -X PUT \
  -H "Authorization: Bearer $KP_TOKEN" -H 'Content-Type: application/json' \
  -d "{\"items\": $CHUNK}" "$KP_API_BASE/v1/season/plans/$SEASON_UUID/pool"
```

Sum the `{created, updated, unchanged}` echoes; retry a failed chunk once,
then report it. After the LAST chunk of an **initial** season push, ack the
novelty cursor: `POST …/novelties/ack {"through": "<now>"}` — otherwise
Saturday's watcher emails the entire pool as "news".

### 3.5. Resolve programme links — not optional

Run `/program-links` once the pool push is in. It folds every candidate's
programme into distinct pieces and resolves each one to a Spotify recording,
so the planner's ▶ buttons play the work instead of opening a search. Cheap
to re-run (already-linked pieces are skipped), non-fatal per piece (an
unresolved one keeps the search fallback), and plan-neutral.

**A season run is not finished until this step has run.** Leaving it for
later ships a planner whose ▶ buttons mostly do nothing, and the pool only
grows — 259 unlinked pieces after the 2026-09-13 scrape, which is nobody's
idea of a follow-up. `skills/program-links/bin/resolve.py` and
`skills/program-links/bin/tracks.py` do the mechanical pass, so the cost is
one run, not one call per piece.

### 4. Generate scenarios (LLM step — you are the LLM)

Read `archetypes.md`. For each archetype, select events from
`$SEASON_DIR/pool.json` honoring the brief: 25–35 events, reserved slots
for sparse lanes, per-event Czech `why_cs`, scenario `motto_cs`. Use
`context.json` history for era dramaturgy. Write
`$SEASON_DIR/scenario-<archetype>.json`:

```json
{"archetype": "vyvazeny-mix", "title_cs": "Vyvážený mix", "motto_cs": "…",
 "events": [{"dedup_key": "…", "why_cs": "…"}],
 "reserved_slots": [{"lane": "elektronika", "month": "2026-11", "note_cs": "…"}]}
```

### 5. Validate — the gate no scenario skips

```bash
python3 ~/Documents/Dev/kulturniprehled/skills/kulturni-sezona/bin/kp_validate.py \
  scenario --scenario "$SEASON_DIR/scenario-<a>.json" --pool "$SEASON_DIR/pool.json" \
  --context "$SEASON_DIR/context.json" --blocked "$SEASON_DIR/blocked.json"
```

On violations: fix the scenario (swap the event for another date of the
same production, drop the weaker of a colliding pair, move month focus),
re-run. **Max 3 iterations per scenario**; if violations persist, drop the
offending events and note it in the scenario's `motto_cs` suffix
`(kráceno validátorem)`. Warnings are allowed and travel with the scenario.
**Never push a scenario with violations.**

### 6. Push scenarios

Map each scenario file to the API shape — `name` = `title_cs`,
`description_cs` = `motto_cs`, `rank` = archetype order in archetypes.md,
`candidate_keys` = the events' dedup keys, `generated_at` = now — and PUT
all of them in one request with `replace: true`.

### 7. Report (Czech, chat only — no email, ever)

- Pool per lane: counts + coverage window, e.g. „elektronika: 9 akcí,
  pokrývá jen září–říjen — pool se doplňuje týdně".
- One line per scenario: name, event count, reserved slots, validator
  iterations used.
- Source health warnings from step 2.
- Finish with the SPA link: `https://kulturniprehled-plan.bastla.com/app`
  (**home-only** — split-horizon DNS name, works on LAN and over
  Tailscale-with-home-DNS; the public Cloudflare path 404s `/app` by
  design).

## When to use

- Once per season (spring for the next season, or late summer catch-up).
- Re-runnable anytime: pool upsert is idempotent, scenarios replace by
  name, Petr's plan state on candidates is never touched by ingest.

## When NOT to use

- Not from the cloud routine (no `op`, no ensembles/*.sh, no full PAT).
- Not weekly — that is `kulturni-prehled`'s novelty flow.
- Never run more than once per day (scraper + WebFetch politeness).
