---
name: klasika-expert
description: Domain-expert agent for vážná hudba (klasika + soudobá vážná + jazz s klasickým přesahem). Pulls Petr's Spotify classical/jazz taste + Discogs collection + hand-edited preferences, scrapes upcoming concerts of the favourite Prague orchestras via static scrapers, hits a list of festival URLs via WebFetch, and produces a ranked top-N list of candidates as structured JSON. **Sends no email — output is consumed by the kulturni-prehled aggregator.** Can also be invoked directly when the user wants a klasika snapshot in chat.
---

## Task

Build a ranked list of upcoming **vážná hudba** events Petr should
consider. Write the result as JSON to a known location; **never send
email**. Two callers consume the file: the weekly `kulturni-prehled`
novelty watcher and the once-per-season `kulturni-sezona` orchestrator.

## Modes

The caller passes the mode via the Skill tool's `args` parameter
(`Skill(skill: "klasika-expert", args: "mode=season season=2026-27")`).
No args → `weekly`, so standalone `/klasika-expert` chat use is unchanged.
Env vars are NOT used — shell state resets between Bash calls.

| | `weekly` (default) | `season` |
|---|---|---|
| Candidate window | rolling 180 days | fixed season: Sep 1 – Jun 30 of `season=` (run in Jul/Aug → the upcoming season) |
| Output file | `/tmp/kp-digest-CW<n>/klasika.json` (`<n>` = `date +%V`) | `/tmp/kp-season-<season>/klasika.json` |
| Candidate count (step 7) | 8–12 | 30–60, **no trimming** — every above-threshold event |
| Detail enrichment (step 5d) | cap 50 **productions**, skip what the scrapers and the backend pool already filled | cap 60, same skips |
| History dedup | as written | same rules over the whole season |

Everything not listed behaves identically in both modes.

### 0. Output contract — write this file at the end

Write to the mode's output path (table above). The caller looks there
after invoking the expert and skips the lane if the file is missing or
malformed.

The JSON shape:

```json
{
  "lane": "klasika",
  "label": "Vážná hudba",
  "generated_at": "2026-05-22T19:00:00+02:00",
  "missing_sources": ["discogs"],
  "items": [
    {"title": "Mahler 5 — Česká filharmonie / Bychkov",
     "ensemble": "Česká filharmonie",
     "venue": "Rudolfinum",
     "starts_at": "2026-06-12T19:30:00+02:00",
     "date_human": "Čt 12. 6. 2026, 19:30",
     "url": "https://...",
     "price_czk": "1 200–2 900",
     "tickets_available": true,
     "source_type": "sezona",
     "source_name": "Česká filharmonie",
     "program": [
       {"composer": "Gustav Mahler", "work": "Symfonie č. 5 cis moll"}
     ],
     "soloists": [],
     "conductor": "Semyon Bychkov",
     "score": 0.92,
     "season_event": false,
     "why_cs": "Mahlerovu 5. máš ve sbírce na vinylu — tady ji hraje ČF pod Bychkovem, kterého jsi ještě naživo neslyšel. Symfonická (weight 1.0), ČF je tvůj oblíbený orchestr."}
  ]
}
```

Pick **8–12 candidates**, not 5 — the aggregator will trim down to ~2
when it applies spacing rules across all lanes. Be generous.

`date_human` MUST be computed programmatically from `starts_at` — never
guess the day of week. Use:

```python
from datetime import datetime
dt = datetime.fromisoformat(starts_at)
DAYS_CS = ["Po", "Út", "St", "Čt", "Pá", "So", "Ne"]
date_human = f"{DAYS_CS[dt.weekday()]} {dt.day}. {dt.month}. {dt.year}, {dt.strftime('%H:%M')}"
```

`tickets_available` must reflect the specific date, not the production
in general. Multi-date productions (opera repertoire) sell per-date —
one date can be sold out while another has seats. When WebFetch returns
availability, ask about the specific date. If ambiguous, set `null`.

`score` is 0.0–1.0. Don't agonise over absolute calibration; use it
to express relative ranking within this lane.

`season_event: true` for the 1–2 picks that are genuinely
once-a-season material (Vienna Phil visiting, world premiere by a
composer Petr loves, soloist near retirement). The aggregator will
allow these to break the 1-event-per-week spacing rule.

`source_type` + `source_name` — where the tip came from. The
aggregator renders these as a colored badge in the email:

| `source_type` | Meaning | Badge color | Example `source_name` |
|---|---|---|---|
| `festival` | One-off festival event | orange | "Dvořákova Praha", "Pražské jaro", "Prague Sounds" |
| `sezona` | Regular ensemble subscription concert | grey | "Česká filharmonie", "FOK – Symfonický orchestr hl. m. Prahy", "PKF – Prague Philharmonia" |
| `objev` | Off-radar pick, not from usual sources | green | "MeetFactory program", "tip from Spotify" |

The expert sets `source_type` based on where it found the candidate:
- Ensemble scraper → `sezona`, `source_name` = the scraper's `ensemble`
  field, verbatim. Never shorten it: the pool keeps whatever it is sent, and
  a weekly "FOK" against a seasonal "FOK – Symfonický orchestr hl. m. Prahy"
  splits one ensemble's badge in two.
- Festival WebFetch → `festival`, `source_name` = festival name
- Spotify/other discovery → `objev`, `source_name` = how it was found

`why_cs` is mandatory and must be specific. **Lead with composers + works**, not
conductors. Petr's primary signal is "I want to hear Shostakovich", not "I want
to see Conductor X". Reference the Discogs collection qualitatively.
Generic blurbs ("zajímavá hudba!") are forbidden.

`program` is an array of `{composer, work}` pairs and is the most important
ranking input. Fill it from the venue's event detail page (step 5d). If the
detail page lookup failed, leave `program: []` and surface
`MISSING_PROGRAM=<event_url>` in the run log.

### 1. Resolve KP API base + bearer token

```bash
KP_API_BASE="${KP_API_BASE:-https://kulturniprehled.example.com}"
# $KP_TOKEN from the caller, else 1Password, else .env, else the claudebox's scoped token
KP_TOKEN="$(~/Documents/Dev/kulturniprehled/skills/lib/kp-token.sh)" || exit 1
```

**Cloudflare WAF gotcha** — every `curl` to `$KP_API_BASE` must pass
`-A 'kp-skill/1.0'` (default curl UA returns 403 error 1010).

### 2. Discogs access (optional)

Discogs goes through `discogs-api` (ai-config `scripts/discogs-api`, linked
into `~/.local/bin`): it reads the 1Password item `Discogs API key` (vault
Agents) on the desktop and the MacBook, and goes through credproxy on the
claudebox, which allows collection reads only. No token reaches this shell.

```bash
command -v discogs-api >/dev/null || MISSING_DISCOGS=1
```

A missing helper or a failing call is **not fatal** — the Discogs step (4b)
skips itself and the ranking runs with Spotify + preferences only. Record
`MISSING_DISCOGS=1` and surface it in the output JSON's
`missing_sources`.

### 3. Load preferences

```bash
SKILL_DIR=~/Documents/Dev/kulturniprehled/skills/klasika-expert
PREFS=$(cat "$SKILL_DIR/preferences.md")
ENSEMBLE_SCRAPERS=$(grep -A40 'Active ensemble scrapers' "$SKILL_DIR/preferences.md" \
  | sed -n 's/^- *//p' | awk '{print $1}')
WEBFETCH_URLS=$(grep -A40 'Active festival WebFetch URLs' "$SKILL_DIR/preferences.md" \
  | sed -n 's/^- *\(https\?:\/\/[^ ]\+\).*/\1/p')
DISCOGS_USERNAME=$(awk '/^## Discogs username/{flag=1; next} flag && NF{print; exit}' \
  "$SKILL_DIR/preferences.md")
```

### 4. Gather taste inputs

#### 4a. Spotify

Spotify is the **recency + breadth** signal; the long-term anchor is
Discogs (4b). Pull BOTH horizons so a quiet recent month doesn't erase
years of taste — query the connector once per line:

Call `mcp__claude_ai_Spotify__search` with `language: "en"`:

- `"my all-time / long-term top classical & contemporary classical artists"`
- `"my top classical / chamber / contemporary classical artists of the last 6 months"`
- `"every classical & contemporary album in my saved/liked library"` (the WHOLE library, not just recent saves)
- `"classical, contemporary-classical and jazz-with-classical-crossover artists across my playlists"`

**One question per call — never merge them to save a round-trip.** The
connector answers a single intent; a combined prompt ("both all-time and the
last 6 months") comes back as a generic Spotify-curated playlist with no
personal data, which reads exactly like an unauthorized connector. The
2026-08-16 season run logged `MISSING_SPOTIFY` and ranked on Discogs alone
because of this; the same four prompts sent one at a time returned the real
library. If a prompt still answers with a `creator: "Spotify"` playlist and no
`library_status` fields, that one phrasing missed — rephrase it rather than
concluding Spotify is unavailable.

Discogs and Spotify point in different directions and both matter: Petr's
vinyl is Czech romantic repertoire, his current listening is contemporary
post-classical and experimental (Cage, Ligeti Quartet, Hildur Guðnadóttir,
Sakamoto/alva noto). A candidate matching the Spotify side is a *fresh
interest* signal — boost it, don't treat the collection as the only truth.

Merge artist + album names into `$SPOTIFY_TASTE`, de-duplicated. Where
the connector distinguishes horizon, tag each entry `long_term` vs
`recent` so step 7 can treat a years-long favourite as a steady signal
and a one-off recent play as a lighter freshness nudge. If every query
returns nothing, set `MISSING_SPOTIFY=1`.

#### 4b. Discogs (unless `MISSING_DISCOGS`)

**If the caller already handed you a Discogs taste map, use it and skip
this fetch.** The `kulturni-prehled` aggregator (and the cloud routine)
gets the collection server-side from `GET /v1/digest/context` → `discogs`
(`{artists[], releases[]}`) and passes it in as `$DISCOGS_TASTE`. Only
fall back to the direct `api.discogs.com` pagination below when running
**standalone** with no caller-supplied map — the cloud environment can't
reach `api.discogs.com` at all, and neither can the claudebox's sandboxed
runs (they get the map from the digest context too).

```bash
ARTISTS=""
PAGE=1
while :; do
  RESP=$(DISCOGS_USER_AGENT='kp-skill/1.0' discogs-api -q per_page=100 -q "page=$PAGE" \
    "/users/$DISCOGS_USERNAME/collection/folders/0/releases") || { MISSING_DISCOGS=1; break; }
  COUNT=$(printf '%s' "$RESP" | jq '.releases | length')
  [ "$COUNT" -eq 0 ] && break
  PAGE_ARTISTS=$(printf '%s' "$RESP" | jq -r '.releases[].basic_information.artists[].name' \
    | sed 's/[ ]*([0-9]\+)$//')      # strip "(2)" disambiguators
  ARTISTS=$(printf '%s\n%s' "$ARTISTS" "$PAGE_ARTISTS")
  NEXT=$(printf '%s' "$RESP" | jq -r '.pagination.urls.next // empty')
  [ -z "$NEXT" ] && break
  PAGE=$((PAGE + 1))
  sleep 1                            # 60 req/min cap for authed users
done
DISCOGS_TASTE=$(echo "$ARTISTS" | sort -u | sed '/^$/d')
```

### 5. Gather candidate events

#### 5a. Run ensemble scrapers (static, fast)

The four ensemble scrapers read the programme themselves, off each venue's
own detail page (`ensembles/lib/detail.py`) — one fetch per production URL,
shared by every evening of a run. So their candidates arrive with `program`,
`soloists`, `conductor` and `price_czk` already filled and cost step 5d
nothing.

**Every page they read comes through the shared cache**
(`skills/lib/kp_fetch.py`). A season's programme is published once and then
sits, so listings and detail pages are re-checked about monthly, with a
per-host daily budget and a cooldown on refusal — fok.cz banned this
network outright when every run re-read all of it (2026-09, 2026-10). A
normal week therefore costs the venues almost no requests, and a scraper
returns in seconds. Two knobs, set by the commands below and nowhere else:

- **weekly** — `KP_FETCH_FRESH_URLS=$DIGEST_DIR/fresh-urls.txt`: the
  aggregator lists the detail pages of the concerts the ticket watchdog
  follows (selected, sold out), and only those are re-checked every few
  days, so a released ticket still shows up within the week;
- **season** — `KP_FETCH_REFRESH=listing`: the season run re-checks every
  listing (a 304 for an unchanged page), so a freshly published season is
  seen in full. Budget and cooldown still apply.

A page the cache cannot supply (host cooling down, budget spent) is not an
error: the production keeps the listing only and a later run fills it. The
scraper's stderr says so (`KP_FETCH cooldown|budget|stale …` and a
`WARN: <site> detail pages unavailable …` summary) — mention it in the run
log, never retry around it.

A page the parser could not read prints `MISSING_PROGRAM=<url>` on the
scraper's stderr (kept in `/tmp/kp-klasika-<ensemble>.err`); a page whose
venue has not published a programme yet prints `PROGRAM_UNPUBLISHED=<url>`
and carries a `program_note` instead. Only the first kind is worth a
WebFetch in step 5d — re-reading the second would buy nothing.

`INCOMPLETE=<url> read N of M pages` means that the listing was cut short: the
site changed its markup or a page is missing. The candidates that came are
right, the rest of the season is not there; say so in the run log.


```bash
# weekly: the watchdog's detail pages are re-checked every few days
FETCH_ENV="KP_FETCH_FRESH_URLS=/tmp/kp-digest-CW$(date +%V)/fresh-urls.txt"
# season: re-check every listing instead
#   FETCH_ENV="KP_FETCH_REFRESH=listing"
CANDIDATES='[]'
for E in $ENSEMBLE_SCRAPERS; do
  SCRAPER="$SKILL_DIR/ensembles/$E.sh"
  if [ ! -x "$SCRAPER" ]; then
    echo "WARN: scraper '$E' missing"; continue
  fi
  OUT=$(env "$FETCH_ENV" "$SCRAPER" 2>/tmp/kp-klasika-$E.err)
  if [ -z "$OUT" ] || ! printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then
    echo "WARN: '$E' returned nothing parseable — likely HTML changed"
    continue
  fi
  CANDIDATES=$(jq -n --argjson a "$CANDIDATES" --argjson b "$OUT" '$a + $b')
done
```

#### 5b. WebFetch festival URLs (dynamic)

For each URL in `$WEBFETCH_URLS`, use the **WebFetch** tool with this
extraction prompt:

> "List every upcoming classical / contemporary classical / jazz event
> on this page in the next 6 months from today, as a JSON array. Each
> item: `title`, `starts_at` (ISO 8601), `venue`, `url` (absolute,
> deduplicated), `price_czk` if mentioned. Skip events already past.
> Skip duplicates. Output JSON only."

For best precision, substitute literal dates `between {NOW.date()} and
{HORIZON.date()}` into the prompt (the page-rendered model can then
filter exactly, instead of guessing today's date from the page).

Append the LLM's JSON to `$CANDIDATES`. On WebFetch failure: log
`WARN: WebFetch <url> failed` and continue.

#### 5b2. Prague-only filter (before enrichment)

Ensemble scrapers emit tour dates too (PKF plays Murten, Köln, Hradec
Králové…) and mostly without a `venue` field — so filter by evidence,
not vibes: drop candidates whose title/description names a non-Prague
city, and treat "Kolín" with extreme suspicion (Kölner Philharmonie has
burned us). When the venue only becomes clear from the detail page in
step 5d, drop the candidate there — a tour date must never reach the
output JSON.

#### 5c. Filter to the mode's window

```bash
NOW=$(python3 -c "from datetime import datetime,timezone; print(datetime.now(timezone.utc).astimezone().isoformat(timespec='seconds'))")
# weekly: rolling 180 days
HORIZON=$(python3 -c "from datetime import datetime,timezone,timedelta; print((datetime.now(timezone.utc).astimezone()+timedelta(days=180)).isoformat(timespec='seconds'))")
# season: the fixed season window instead (from `season=YYYY-YY` arg)
#   WINDOW_FROM=<YYYY>-09-01T00:00:00+02:00   WINDOW_TO=<YYYY+1>-06-30T23:59:59+02:00
#   (lower bound: max(NOW, season start) — never emit past events)
CANDIDATES=$(printf '%s' "$CANDIDATES" | jq --arg now "$NOW" --arg h "$HORIZON" \
  '[.[] | select(.starts_at >= $now and .starts_at <= $h)]')
```

Weekly's rolling 180 days brings autumn festivals (Dvořákova Praha —
September, Struny podzimu / Prague Sounds — November) into scope, plus
the next season's first-half subscriptions for ČF / PKF / FOK / SOČR.
Season mode covers the whole Sep–Jun window in one pass.

#### 5d. Enrich top candidates with program detail (composers + works)

Petr ranks by composer + work, not conductor. The scraper / festival `title`
is almost always a marketing string ("LSO • Pappano") that hides the actual
program. Before ranking, fetch each candidate's detail page via WebFetch and
extract the program into `{composer, work}` pairs.

**Check the backend pool first — enrichment is paid once per event ever.**
Fetch the season pool keys and skip WebFetch for candidates whose
`dedup_key` already carries `enriched_at`; merge the stored `program` /
`detail` / `price_czk` / `tickets_available` instead:

```bash
SEASON_UUID=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  "$KP_API_BASE/v1/season/plans/current" | jq -r '.id // empty')
[ -n "$SEASON_UUID" ] && POOL=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  "$KP_API_BASE/v1/season/plans/$SEASON_UUID/pool?limit=1000")
# dedup_key recipe: sha256("<lane>|<normalized_title>|<YYYY-MM-DD>")[:64] —
# canonical definition in skills/kulturni-sezona/SKILL.md.
```

No active season (404) → skip the check and enrich normally.

**Count productions, never rows, and never let one source take the lot.**
Both halves of that sentence were learned the hard way in 2026-09, when FOK
sat at 43 of 66 productions with no programme and SOČR at 21 of 33, eight
runs into the season:

* A subscription concert played on three evenings is three pool rows behind
  **one** detail URL. Charging the cap per row spent a quarter of every
  run's budget re-reading pages it had already read that same run. Group
  the survivors by detail URL first, spend one WebFetch per group, and
  merge the result onto every evening of it.
* The pre-rank is deterministic, so whichever source it favours wins again
  every single run while the others never come up — and because
  `enriched_at` is paid once ever, the losers stay empty for good. Fill the
  budget **round-robin across `source_name`** (one production from each
  source in turn, best-ranked first within a source) so a source with 111
  productions cannot starve one with 33. Runs before this rule gave the
  whole 55-call budget to Česká filharmonie twice in a row.

Cap fresh WebFetch enrichment at 50 productions (weekly) / 60 (season),
pre-ranking within each source by date proximity + composer-in-title hits.
Skip anything the ensemble scrapers already filled (step 5a) and anything
the pool already carries — in practice the cap now falls on the festival
and `objev` sources, which is what it was for.

If any production is still without a programme when the budget runs out,
say so in the run log (`UNENRICHED=<n> productions`, worst source first) —
a silent shortfall is how the last one lasted eight runs.

For each surviving candidate, call WebFetch with this prompt:

> "Extract the concert program as JSON: `{program: [{composer, work}],
> soloists: [], conductor: '...' or null, price_czk: '...' or null,
> tickets_available: true|false|null}`.
> List every composer + work that will be performed. For `tickets_available`:
> `true` if a 'Koupit lístek' / 'Buy ticket' / cart button is present,
> `false` if the page says 'Vyprodáno' / 'Sold out' / 'Nedostupné' or
> equivalent, `null` if you can't tell. For `price_czk` give a range
> like '500–1 500' if multiple price categories, single number otherwise.
> Output JSON only."

Merge the returned `program` / `soloists` / `conductor` / `price_czk` /
`tickets_available` back onto the candidate. If WebFetch fails or the
prompt returns no program, set `program: []` and log
`MISSING_PROGRAM=<url>` — that candidate ranks lower because the LLM
can't justify it via composer overlap.

**Don't drop sold-out candidates.** Petr sometimes catches released seats
via a watchdog (hlídací pes na sreality of cultural tickets). Keep them
in the pool with `tickets_available: false`; the ranking step adds a flag
to `why_cs` so the email surfaces it.

### 6. Exclude already-booked

Use UTC `Z` for the API datetime parameters and `--data-urlencode` — the
KP backend strict-parses ISO8601, and the `+` in `+02:00` is silently turned
into a space by curl's URL handling, which makes the validator reject it.

```bash
NOW_UTC=$(python3 -c "from datetime import datetime,timezone; print(datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")
HORIZON_PLUS=$(python3 -c "from datetime import datetime,timezone,timedelta; print((datetime.now(timezone.utc)+timedelta(days=180)).strftime('%Y-%m-%dT%H:%M:%SZ'))")
YEAR_START=$(python3 -c "from datetime import datetime,timezone; print(datetime(datetime.now().year, 1, 1).strftime('%Y-%m-%dT%H:%M:%SZ'))")
LAST_YEAR_START=$(python3 -c "from datetime import datetime,timezone; print(datetime(datetime.now().year-1, 1, 1).strftime('%Y-%m-%dT%H:%M:%SZ'))")

# Current year events — hard veto on same work
THIS_YEAR_EVENTS=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  --data-urlencode "starts_from=$YEAR_START" \
  --data-urlencode "starts_to=$HORIZON_PLUS" \
  --data-urlencode "category=concert" \
  --data-urlencode "limit=500" \
  -G "$KP_API_BASE/v1/events")

# Last year events — flag if repeating, don't veto
LAST_YEAR_EVENTS=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  --data-urlencode "starts_from=$LAST_YEAR_START" \
  --data-urlencode "starts_to=$YEAR_START" \
  --data-urlencode "category=concert" \
  --data-urlencode "limit=500" \
  -G "$KP_API_BASE/v1/events")
```

#### History dedup rules (critical)

- **Same calendar year**: HARD VETO. If a candidate's `program[].work`
  matches a work from any event Petr attended this year, drop it
  entirely. "Same work" = same composition (e.g. "Mahler 5") regardless
  of orchestra/conductor. Fuzzy-match on composer + title fragment.
- **Previous year**: FLAG but don't veto. If a candidate repeats a work
  from last year, keep it but prepend to `why_cs`:
  "↩ Byl jsi na tom loni ({date}) — stojí za to znovu protože {reason}."
  Only recommend if genuinely exceptional (different world-class
  ensemble, once-in-a-decade soloist).
- **2+ years ago**: No flag, treat as fresh.

### 7. Rank candidates (LLM step — you, the skill runner, ARE the LLM)

#### 7a. Year dramaturgy check

Before ranking, classify this year's attended concerts by era:
- Baroque/early (pre-1750)
- Classical (1750–1820)
- Romantic (1820–1910)
- 20th century (1910–1970)
- Contemporary (1970+)

If one era overwhelmingly dominates (e.g. 8/10 concerts are Romantic),
note it and give a soft boost to one strong candidate from an
underrepresented era. Mention it naturally in `why_cs`:
"Letos samý romantismus — tenhle Reich/Bach/Xenakis by byl osvěžující
změna." This is a gentle nudge, not a forced quota.

#### 7b. Scoring

Reason over:

- `$PREFS` — vetoes, weights, favourite ensembles, soloists
- `$SPOTIFY_TASTE` — fresh listening (artists/albums from last 12 months)
- `$DISCOGS_TASTE` — taste map: which composers + works Petr owns on
  vinyl. Treat as a qualitative profile ("Petr likes Mahler, Dvořák,
  Janáček, Stravinsky, Glass…"), NOT as a numeric scoring metric.
- `$CANDIDATES` — every upcoming event, enriched by step 5d with `program`
- `$THIS_YEAR_EVENTS` / `$LAST_YEAR_EVENTS` — history dedup (step 6)

Pick **8–12** ranked candidates in weekly mode; **30–60 with no
trimming** in season mode (the SPA and the scenario generator want the
full above-threshold field, not a shortlist). Per item:

- **Composer + work match with Discogs is the PRIMARY signal.** Check
  whether the composers in `program[]` appear in Petr's Discogs
  collection at all. A concert featuring composers Petr collects is
  strongly preferred over one with no collection overlap. If a specific
  *work* matches a record in the collection (e.g. Petr owns Mahler 5 on
  vinyl and the concert plays Mahler 5), that's an even stronger signal.
  Do NOT use raw occurrence counts as numbers — the presence in the
  collection is what matters, not "15×".
- Ensemble and conductor are SECONDARY (tiebreakers: favourite ensemble
  like ČF vs. an unknown touring orchestra).
- Apply genre weights from preferences (symfonická 1.0, komorní 1.0,
  vokální 0.9, soudobá 0.9, baroko 0.8, jazz s klasikou 0.7, world 0.4).
- Apply venue/ensemble bias from preferences as a small boost for
  favourite ensembles.
- **Spotify freshness bonus.** If `$SPOTIFY_TASTE` is available and a
  candidate's composer/artist appears in recent listening, boost slightly —
  it means Petr is actively in the mood for that music right now.
- **Price deflator.** Read the thresholds from preferences.md `## Price
  awareness`. Compute an **effective midpoint** of the `price_czk` range
  with a VIP-aware clamp (Pražské jaro at Obecní dům, Forum Karlín big
  nights and similar venues sell 4 000–8 000 Kč box / sponsor seats that
  skew the midpoint up past parter reality):

  ```python
  # price_czk parsed into (lower, upper) ints
  if lower > 0 and upper / lower > 5:
      effective_upper = lower * 4          # VIP-skewed → ignore the top tier
  else:
      effective_upper = upper
  midpoint = (lower + effective_upper) / 2
  ```

  Then subtract the configured penalty (default: 0 below 1 000 Kč, –0.05
  between 1 000–2 000, –0.15 between 2 000–3 000, exclude > 3 000 Kč
  entirely). Surface the clamp visibly in run logs (e.g.
  `PRICE_CLAMP=Rotterdam 900–8000 → 900–3600 mid 2250`) so it's auditable.
- **Sold-out handling.** Keep `tickets_available: false` candidates in
  the pool. Don't deflate their score for it — the watchdog might catch
  released seats. Instead, prepend "⚠ Lístky momentálně vyprodány — můžeš
  zkusit hlídacího psa. " to `why_cs`.
- Mark 1–2 items `season_event: true` if they're genuinely once-a-season
  (Vienna Phil visiting, last tour of a soloist Petr follows, world premiere
  by a composer in collection).
- Write a Czech `why_cs` that **leads with composer + work**, then names
  the specific connection to Petr's taste (e.g. "Mahlerovu 5. máš ve
  sbírce — tady ji hraje LSO pod Pappanem"). Don't cite raw Discogs
  counts. Conductor goes last, if at all.

### 8. Write output JSON

```bash
# weekly:
WEEK=$(date +%V)
DIGEST_DIR=/tmp/kp-digest-CW${WEEK}
# season: DIGEST_DIR=/tmp/kp-season-<season>
mkdir -p "$DIGEST_DIR"
# Construct the output object inline from the ranked list you just produced.
# Use jq to build it cleanly; never write the file via echo if it could be
# parsed as a heredoc misuse.
cat > "$DIGEST_DIR/klasika.json" <<EOF
{
  "lane": "klasika",
  "label": "Vážná hudba",
  "generated_at": "$(date -Iseconds)",
  "missing_sources": [$MISSING_SOURCES_JSON],
  "items": $RANKED_ITEMS_JSON
}
EOF
```

Validate before exiting:

```bash
jq -e '.items | length >= 0' "$DIGEST_DIR/klasika.json" >/dev/null \
  || { echo "ERROR: klasika.json is malformed"; exit 1; }
```

### 9. Report back

Print a short Czech summary to stdout (the aggregator ignores it; it's
for when Petr runs the skill standalone):

> Klasika: {{count}} kandidátů ($DIGEST_DIR/klasika.json).
> Zdroje: {{sources_used}}. Chybělo: {{missing_sources}}.

## When to use this skill

- Indirectly: every Monday via the `/kulturni-prehled` aggregator
  (registered with `/schedule`).
- Directly: `/klasika-expert` whenever Petr wants a klasika-only
  snapshot in chat without spamming his inbox.

## When NOT to use this skill

- Don't run more than once per day — Discogs rate-limits authed users
  to 60 req/min, and the venue scrapers + WebFetch hit external sites
  politely.
- Don't try to send email from this skill — that's the aggregator's
  exclusive responsibility.
