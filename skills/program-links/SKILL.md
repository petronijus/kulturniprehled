---
name: program-links
description: Resolves where to listen to every piece in the Kulturní Přehled season pool — searches Spotify (Web API, refresh token from 1Password) for the works named in candidates' programmes and pushes the links to the KP API, so the planner's ▶ buttons play a real recording instead of a search. Sends no email, changes no plan. Local-only — needs `op` and a season:write PAT. Trigger phrases - "dohledej odkazy na skladby", "program links", "spotify odkazy do planneru", "resolve programme links".
---

## Task

Every candidate in the season pool carries a `program` — the works it
plays. The planner renders one ▶ per piece; without a resolved link that
▶ is only a Spotify search. This skill turns the searches into real
recordings, once per piece for the whole season.

Two properties make it cheap to re-run: the API stores links **per piece**
(folded `author|work`), not per candidate — Dvořák's Ninth is resolved once
even when four orchestras play it — and the upsert is **additive per
service**, so a run that only finds Spotify never drops an existing YouTube
link.

**Never invent a URL.** Every link must come from a Spotify API response
(or a search result you actually opened). A plausible-looking
`open.spotify.com/album/<made up>` is worse than no link — the ▶ silently
leads nowhere and nobody notices for months.

### Prerequisites

- Spotify through `spotify-api` (ai-config `scripts/spotify-api`, linked
  into `~/.local/bin`) and, in `bin/`, `skills/lib/spotify_web.py`: both
  read the 1Password item `Spotify API key` (vault Agents; the same item
  `/kulturni-prehled-ingest` uses for playlists) on the desktop and the
  MacBook, and go through credproxy on the claudebox, which has no
  1Password and holds no Spotify credential. No token ever reaches this
  shell.
- A KP token with `season:write`: `skills/lib/kp-token.sh` finds the
  unrestricted PAT on the desktop and the scoped `kp-token` on the
  claudebox.
- Not in the cloud routine, nor in the claudebox's sandboxed season run
  (no Spotify there); an interactive session on the claudebox can run it.

### 1. Read what needs resolving

```bash
KP_API_BASE=${KP_API_BASE:-https://kulturniprehled.example.com}
KP_TOKEN="$(~/Documents/Dev/kulturniprehled/skills/lib/kp-token.sh)" || exit 1
AUTH="Authorization: Bearer $KP_TOKEN"
UA="kp-skill/1.0"                     # Cloudflare blocks the default UA

SEASON_UUID=$(curl -sS -A "$UA" -H "$AUTH" "$KP_API_BASE/v1/season/plans/current" | jq -r .id)

# The pool, paged (limit is capped at 1000).
curl -sS -A "$UA" -H "$AUTH" \
  "$KP_API_BASE/v1/season/plans/$SEASON_UUID/pool?limit=1000&offset=0" > /tmp/kp-pool.json

# Already-resolved pieces.
curl -sS -A "$UA" -H "$AUTH" "$KP_API_BASE/v1/season/program-links" > /tmp/kp-links.json
```

### 2. Fold the programmes into distinct pieces

The key **must** match the server's (`kp_api/domain/program_key.py`) or the
planner looks up links stored under a different key. Same recipe, inline:

```python
import json, re, unicodedata

NON_ALNUM = re.compile(r"[^a-z0-9]+")

def fold(text):
    decomposed = unicodedata.normalize("NFKD", (text or "").lower())
    stripped = "".join(c for c in decomposed if not unicodedata.combining(c))
    return NON_ALNUM.sub(" ", stripped).strip()

def key(author, work):
    k = f"{fold(author)}|{fold(work)}"
    return None if k == "|" else k

pool = json.load(open("/tmp/kp-pool.json"))["items"]
have = {i["key"]: i for i in json.load(open("/tmp/kp-links.json"))["items"]}

pieces = {}
for candidate in pool:
    for entry in candidate.get("program") or []:
        author = entry.get("composer") or entry.get("author") or entry.get("director")
        work = entry.get("work") or entry.get("play") or entry.get("film")
        k = key(author, work)
        # Fully resolved = the movements are known. A row with only an album
        # is worth one more try (a second pass often finds the track list),
        # so it stays in the work list.
        if k is None or (k in have and have[k].get("spotify_track_uris")):
            continue
        # Keep the richest spelling seen and the lane, which decides where
        # to look: klasika/elektronika → Spotify, divadlo/film → YouTube.
        pieces.setdefault(k, {"author": author, "work": work, "lanes": set()})
        pieces[k]["lanes"].add(candidate["lane"])
```

Report the count before searching (`N pieces to resolve, M already
linked`). A season's first run is typically 150–400 pieces; later runs are
a handful.

### 3. Spotify access

```bash
spotify-api GET /v1/me | jq -r .id >/dev/null || { echo "spotify-api failed"; exit 1; }
```

`spotify-api` says why it failed (unreadable 1Password item, revoked refresh
token, a call credproxy does not allow). There is no token to hold or pass:
the helper and `bin/` fetch it themselves on the desktop, and on the
claudebox the proxy attaches it.

### 4. Search — you are the curator

For each piece (klasika / elektronika lanes):

```bash
spotify-api -q "q=Antonín Dvořák Symfonie č. 9" -q type=album -q limit=5 GET /v1/search
```

Czech titles are the scrape's language, Spotify's catalogue mostly is not.
A run over the 2026/27 pool (546 pieces) showed exactly where the misses
come from — search these forms, in this order, and stop at the first query
whose hits actually score:

1. **`author work` verbatim** — enough for anything already catalogued in
   Czech (Janáček, Smetana operas, Rybova Česká mše vánoční).
2. **the international title** — "Symfonie č. 9 → Symphony No. 9",
   "Prodaná nevěsta → The Bartered Bride", "Faunovo odpoledne → Prélude à
   l'après-midi d'un faune", "Vůl na střeše → Le bœuf sur le toit".
3. **the title without its catalogue number or key** — the programme writes
   "Kouzelná flétna, KV 620", the catalogue writes "Die Zauberflöte, K.
   620"; searching for "KV 620" finds nothing, so drop it from the query
   and keep it for scoring.

**Transliterate the composer too.** This one cost a whole pass: Spotify has
never heard of "Dmitrij Šostakovič", so his Tenth came back empty while the
recording sat there under Shostakovich. Same for Čajkovskij → Tchaikovsky,
Musorgskij → Mussorgsky, Prokofjev → Prokofiev, Rachmaninov →
Rachmaninoff, Kramář → Krommer.

Three things to strip before searching, all of which the fold-to-ASCII step
turns into ordinary words (the punctuation is gone by then, so match them
as words, not as "everything after the dash"):

- excerpt markers — "Rusalka — výběr" is a recording of Rusalka;
- instrumentation — "Fratres pro housle a klavír" is catalogued as
  "Fratres";
- staging notes — "(scénická verze Matěje Formana)", "(komorní provedení)".

A programme line naming several works ("Adiós Nonino / Fuga y misterio /
Tres minutos") is **several pieces**: resolve each on its own and
concatenate their tracks in programme order. Link it only when most parts
resolved — a ▶ that plays one third of the line is worse than none.

**`bin/resolve.py` + `bin/tracks.py` do the mechanical half.** `resolve.py`
walks the piece list, tries the query forms below in order and scores every
hit; `tracks.py` turns each accepted album into its movement list. Both reach
Spotify through `skills/lib/spotify_web.py` (1Password on the desktop,
credproxy on the claudebox) and write JSON next to the pool. They exist
so a 280-piece pass is one run rather than 280 tool calls — but they only
ever *propose*: read the sample they print and drop what is wrong before
pushing. Four gates earned their place there the hard way (2026-09-13):

- **the kind of piece must agree.** "Klavírní koncert č. 5" matched
  "Symphony No. 5" on the digit alone until `kind_of` existed.
- **the composer's SURNAME must appear on the record** — the last real token,
  not the longest, or "Georg Friedrich Händel" is looked up as "Friedrich"
  and "Pavel Trojan st." matches "Smetana: Má Vlast" on the "st".
- **a placeholder is not a piece.** "výběr z díla", "písně", "program
  upřesní festival", "live set" — resolving one produces a ▶ that plays
  something nobody asked for.
- **do not compare a Czech title against an English album title token by
  token.** That rule looked reasonable and threw away 38 correct matches
  (Chopin's Mazurky op. 33, Ligeti's Second Quartet, Pták Ohnivák) before it
  was reverted.

Pick with the same priority the ingest skill uses for playlists:

1. a recording by the performers the candidate lists (check `detail` —
   conductor/soloist), which is the closest thing to the concert;
2. else a canonical, well-regarded recording (a named conductor/orchestra,
   a complete recording rather than a single movement);
3. else the top hit — but only if it plausibly *is* the work. A compilation
   called "Classical Relaxation" containing one movement is a miss, not a
   third-best answer: leave the piece unresolved instead.

Two gates that caught real mistakes in the 2026/27 run, worth applying by
hand as well:

- **the album has to be about this work or this composer.** "West Side
  Story" on *100 Best Film Classics* and "Prodaná nevěsta" on *Famous
  Opera Choruses* are single movements lifted out of context.
- **a number in the title must survive.** If the piece says "č. 9" or
  "op. 93", those digits appear in the recording's title or it is a
  different piece. Arrangements announce themselves too ("Don Giovanni
  (Arranged for Wind Ensemble)") — not the work.

Take the album URL from `external_urls.spotify` in the response (never
build it by hand) and set `match_label` to `"<artist> — <album>"` so a
wrong pick is visible in the planner tooltip without opening it.

### 4b. Work `unsure.json` — this is the step that was missing

`resolve.py` writes every piece it could not place to `$SEASON_DIR/unsure.json`
with a reason. **Until 2026-09 nothing ever read that file**, so a piece the
`TITLE` table did not happen to cover was simply lost: "Tři kusy ve starém
stylu" stayed unresolved for a whole season although searching "Górecki Three
Pieces in the Old Style" returns it as the first hit. The table is two dozen
hand-written entries against a whole season's repertoire — it will never cover
the repertoire, and **you** are the part of this skill that knows what the
catalogue calls a piece.

So: read `unsure.json`, and for every entry whose `why` is "no plausible
album", write down the title the catalogue actually uses. Skip the
placeholders — "program upřesní festival" has no catalogue title.

```bash
cat > "$SEASON_DIR/retry_titles.json" <<'JSON'
[{"author": "Henryk Mikołaj Górecki", "work": "Tři kusy ve starém stylu",
  "title": "Three Pieces in the Old Style"},
 {"author": "Leonard Bernstein", "work": "Symfonie č. 2 „Věk úzkosti“",
  "title": "Symphony No. 2 The Age of Anxiety"}]
JSON
KP_SEASON_DIR="$SEASON_DIR" bin/resolve.py --retry
```

It searches again with your title, merges what passes into `resolved.json`
and leaves the rest in `unsure.json`. The scoring gates are unchanged, so a
title you got wrong still has to survive the composer, kind and number checks
— a confident guess is not a recording. Report how many the retry recovered;
a pass that recovers nothing means the titles were wrong, not that the
pieces are unfindable.

**A work is its movements.** The planner plays the programme in place, one
piece after another, so a symphony must arrive as the track list of that
symphony — not as "the album", which would run on into whatever else the
record holds. After picking the album, list its tracks and keep the ones
belonging to the work, in order:

```bash
spotify-api -q limit=50 GET "/v1/albums/$ALBUM_ID/tracks" \
  | jq -r '.items[] | "\(.track_number)\t\(.uri)\t\(.name)"'
```

Movement titles name the work ("Symphony No. 5 in C-sharp Minor: I.
Trauermarsch") or are bare tempo markings under a disc that holds one work
only. Keep the contiguous run that belongs to the piece and push it as
`spotify_track_uris` in playing order. Two rules that save re-runs:

- a single-movement piece is a one-element list, not a missing one;
- when you cannot tell which tracks belong to the work (a compilation, an
  opera in 40 tracks with no work prefix), push `spotify_url` **without**
  `spotify_track_uris`. The planner then plays the album and says so —
  honest, and re-resolvable later.

For divadlo / film pieces Spotify is the wrong catalogue: skip it and, if
you can find one cheaply, use WebSearch for a YouTube trailer or a
production video, taking the URL from the result. Never guess a video id.

### 5. Push

```bash
# items: [{author, work, spotify_url?, spotify_track_uris?, youtube_url?, match_label?}]
# ≤500 per call; malformed track URIs are dropped, the rest of the item stands
curl -sS -A "$UA" -X PUT -H "$AUTH" -H 'Content-Type: application/json' \
  -d "{\"items\": $CHUNK}" "$KP_API_BASE/v1/season/program-links"
```

The response counts `created` / `updated` / `unchanged` / `skipped`.
`skipped` > 0 means entries arrived with no identity or no link at all —
those are bugs in step 2/4, worth naming in the report.

### 6. Report (Czech)

- how many pieces were resolved this run, how many the season now covers;
- the pieces you deliberately left unresolved and why (no catalogue entry,
  only dubious compilations), and the ones that got an album but no
  movement list — those are the ones worth a second pass;
- anything that looked like a scrape problem — a "programme" that is really
  a marketing sentence tends to surface here first.

## Notes

- **Re-runnable anytime.** Identical pushes report `unchanged`; new pieces
  appear as the weekly `/kulturni-prehled` watcher tops the pool up.
- **Expect roughly half.** The 2026/27 pool resolved 286 of 553 pieces
  (73 % of concerts got at least one playable piece) across three passes.
  What stays unresolved is mostly honest: world premieres and contemporary
  Czech works that are not recorded, "program bude upřesněn" placeholders,
  and staged versions. Chasing the rest means translating title by title —
  worth doing for a concert actually in the plan, not for the whole pool.
- **Non-fatal per piece.** A search that fails or returns nothing leaves
  that piece without a link; the planner still offers a Spotify search. One
  bad piece never aborts the run.
- **Plan-neutral.** This skill never touches `plan_status`, candidates or
  scenarios — only the piece→link map.
- Run it after `/kulturni-sezona` (the season scrape fills the pool) and
  occasionally after a few weekly runs have added novelties.
