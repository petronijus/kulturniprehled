---
name: kulturni-prehled-ingest
description: Processes downloaded cultural-event tickets — registers the event with cover/venue images and price in the Kulturní Přehled backend, builds a Spotify concert playlist (concerts only), then mirrors the event into the shared Google Calendar and uploads tickets to Google Drive. Both phones get a "new event" notification automatically on their next sync.
---

## Task

The user has just downloaded ticket(s) for a concert, theatre play or cinema
screening. Run the steps below — parallelize where the order does not
matter — and report a short Czech summary at the end.

The Kulturní Přehled backend is the source of truth for the shared agenda;
the Google steps remain for now to keep historical workflows alive.

### 1. Find the tickets

Run `ls -lt ~/Downloads/ | head -20`. From the most recent files pick the
one(s) that look like cultural-event tickets — typically PDFs with names
suggesting a ticket (e.g. `vstupenky`, `ticket`, `eTicket`, `listek`, a
festival name, etc.). One event can have multiple ticket files, and **one
file can hold several tickets** — box offices (Národní divadlo, Rudolfinum,
GoOut) put every ticket of an order on its own page of a single PDF.

Count the pages of every ticket file before reading them:

```bash
PDF_PAGES=~/Documents/Dev/kulturniprehled/skills/ticket-parser/bin/pdf_pages.py
TICKET_PDFS=(~/Downloads/vstupenky-1.pdf ~/Downloads/vstupenky-2.pdf)  # the files picked above
python3 "$PDF_PAGES" "${TICKET_PDFS[@]}" \
  || { echo "cannot count the pages of a ticket PDF"; exit 1; }
```

It prints `<pages>\t<path>` per file and fails loudly on a PDF it cannot
read — then stop and ask, don't guess the count.

**Filename gotcha.** Some browsers save tickets with brackets in the name
(`[object Object]_5330.pdf`). `curl` interprets `[...]` as a glob range and
will refuse to upload — `cp` each affected file to
`~/.workspace-mcp/attachments/<clean>.pdf` and feed the copy into steps 7 and
9 instead of the original. That directory is also the only place the Drive
tool will read from (step 9), so one copy covers both.

### 2. Extract metadata from the tickets

Read each PDF and extract:

- **Title** — performer / play / film name
- **Category** — one of `concert`, `theatre`, `cinema`, `other`
  (classical/rock/jazz → `concert`, divadlo → `theatre`, kino →
  `cinema`, otherwise `other`)
- **Date and time (start)**, including timezone
- **Venue full address** as a single string (`street + house number +
  ZIP + city`) — this also drives the "Mapa" button on the mobile
  detail screen, which opens mapy.cz with that address pre-filled, so
  there's no separate map URL field to populate.
- **The tickets, one entry per ticket — not per file.** Read every page
  of every file; for each ticket note its seat (sector, row, seat number)
  and its price. These are `TICKETS` below: the seats all go into the
  event notes and the calendar, and every ticket gets its own cost row in
  step 8.

  **Reconcile with the page count from step 1** before going on: the
  number of tickets must equal the total number of pages. A page that is
  not a ticket (terms and conditions, an advert, a parking voucher) is
  the only acceptable difference, and the report in step 11 names it
  ("2 stránky, 1 lístek — druhá stránka jsou obchodní podmínky"). Two
  tickets on one page are the other way round: say so too. A count that
  does not reconcile is a misread — read the file again. The 2026-10-31
  opera went in with one seat and one price because only the first page
  of a two-ticket PDF was read.
- **Ticket price** in Kč — read from the PDF (e.g. `1690 Kč`). Convert
  to cents (`1690 * 100 = 169000`) for step 8. If the ticket shows the
  total only (festival packs), divide evenly by ticket count.

  **Foreign currency.** If the PDF only quotes a non-CZK price (e.g.
  Elbphilharmonie Hamburg tickets in EUR), convert at the **current
  ČNB daily fixing** before writing the cost row. Don't store the
  foreign amount as if it were Kč — it'd lie to the Stats screen.

  ```bash
  # ČNB daily fixing JSON. EUR row's `rate` is per 1 EUR (amount=1).
  # If the currency you need has amount=100 (e.g. JPY), divide rate/100.
  RATE=$(curl -fsS 'https://api.cnb.cz/cnbapi/exrates/daily?lang=EN' \
    | jq -r '.rates[] | select(.currencyCode=="EUR") | .rate / .amount')
  PRICE_EUR=98               # from the PDF
  PRICE_CZK=$(python3 -c "print(round($PRICE_EUR * $RATE))")
  PRICE_CENTS=$(( PRICE_CZK * 100 ))
  ```

  Mention the original amount + the rate in the cost-row `note`
  ("`2× 98 EUR @ CNB 24.325 CZK/EUR`") so the conversion stays
  auditable later.

### 3. Find the program + images (mandatory)

The mobile detail screen always wants three things populated. Treat all
three as required — if a search comes up empty, try one more angle
before giving up.

**Images are downloaded, resized, and re-hosted in our MinIO**
(`event-images` bucket, anonymous-read) — not hot-linked from
external sources. That gives:

- One canonical size + format regardless of the source (no Wikimedia
  thumb roulette, no broken links if a festival rotates posters);
- Festival-specific posters that beat a generic Wikipedia portrait
  (the artist is "Anoushka Shankar" but the visual that belongs on
  the agenda is the *Prague Sounds Anoushka Shankar* poster, not her
  press headshot);
- Predictable load times on the agenda.

The picker order for what to download:

- **`cover_image_url` source**
  1. Organizer event detail page — `<meta property="og:image">`,
     hero banner, large landscape photo of the performer. Right-click
     ↦ copy-image-link or scrape via WebFetch ("list every
     `https://` image URL on this page, especially the main hero").
  2. Artist official site (press / EPK / tour page).
  3. Wikipedia infobox photo (fallback, often less specific).
- **`venue_image_url` source**
  1. Venue's own site — header photo of the building.
  2. Wikipedia / Wikimedia Commons (Rudolfinum, Forum Karlín,
     Lucerna, etc.).
  3. Organizer page hero for festival sites (Letní Letná) without a
     single venue building.
- **Program / line-up** — organizer event page first, then any
  festival schedule. Capture conductor, soloists, work names, opening
  act. If genuinely not published, say so in the notes — do not
  invent.

Avoid image-search result pages, Google Image hotlinks, and JS-loaded
placeholders. The URL must return raw image bytes:

```bash
curl -fsS -A 'Mozilla/5.0' -o /tmp/cover_raw "$SOURCE_URL"
file /tmp/cover_raw   # expect "JPEG image data" or "PNG image data"
```

Then resize with Python Pillow (available on this machine; ImageMagick
isn't, don't shell out to `magick` / `convert`):

```bash
python3 - <<'PY'
from PIL import Image
src = Image.open("/tmp/cover_raw")
src.thumbnail((960, 960))                              # long-edge cap
src.convert("RGB").save(
    "/tmp/cover_960.jpg",
    "JPEG", quality=82, optimize=True, progressive=True,
)
PY
```

Target: long edge 960 px, JPEG quality 82, progressive. Usually
~80-300 KB. Larger source files shrink to fit; smaller files keep
their original dimensions. Then upload via the KP presigned PUT and
PATCH the event with the public URL — see step 6.5 below.

### 4. Journey time from home (Svatovítská 16, Praha)

Look up the public-transport journey time to the venue, then compute the
departure so the user arrives **15 minutes before the start**:

**Don't expect a number back from a map site.** Google Maps and Mapy.cz
render their journey planners in JavaScript, so `WebFetch` returns the page
furniture and `WebSearch` returns links to the planners rather than a time —
this step used to promise a lookup that has never actually worked. Ask
`spojeni.dpp.cz` or `idos.cz` if you can get a concrete connection out of
them; otherwise estimate from the line and stop count (for Prague, ~2 min per
tram stop, ~1.5 min per metro stop, plus the walks at both ends) and say in
the notes that it is an estimate. A departure time that is five minutes
pessimistic is useful; a missing one costs Petr the "leave in 10 min"
notification entirely.

```
departure = concert_start - 15 min - journey_time
```

Round to the nearest 5 minutes. Keep it for the event description and the
email.

### 5. Resolve KP API base + bearer token

```bash
KP_API_BASE="${KP_API_BASE:-https://kulturniprehled.example.com}"
KP_INGEST_TOKEN_FILE=~/.config/kulturni-prehled/kp-ingest-token
KP_TOKEN="$(op item get 'Kulturni Prehled API Token' --fields label=credential --reveal 2>/dev/null)"
if [ -z "$KP_TOKEN" ]; then
  echo "no PAT in 1Password — falling back to .env"
  set -a; . ~/Documents/Dev/kulturniprehled/.env 2>/dev/null; set +a
  KP_TOKEN="${KP_API_TOKEN:-}"
fi
if [ -z "$KP_TOKEN" ] && [ -r "$KP_INGEST_TOKEN_FILE" ]; then
  # The claudebox: no 1Password session, but a scoped events:ingest token.
  echo "no PAT in 1Password or .env — using $KP_INGEST_TOKEN_FILE"
  KP_TOKEN="$(tr -d '[:space:]' < "$KP_INGEST_TOKEN_FILE")"
fi
[ -n "$KP_TOKEN" ] || {
  echo "no Kulturní Přehled token: 1Password item 'Kulturni Prehled API Token' is unreadable" \
    "(op signed in?), KP_API_TOKEN is not set in ~/Documents/Dev/kulturniprehled/.env," \
    "and $KP_INGEST_TOKEN_FILE does not exist. Mint one with scripts/mint-pat.sh" \
    "(on the claudebox: infra/claudebox/README.md, 'Ingest PAT')."
  exit 1
}
```

The three sources, in order:

1. **1Password** — the unrestricted desktop token (MacBook, desktop).
2. **`KP_API_TOKEN` in the repo's `.env`** — the dev stack.
3. **`~/.config/kulturni-prehled/kp-ingest-token`** (0600) — the claudebox,
   where `op` is not signed in. It is scoped to `events:read events:ingest`:
   enough for every API call in this skill, and nothing else (no deletes, no
   ticket downloads, no season planner). A 403 `missing required scope`
   means a call outside that set was added here — extend the scope in
   `apps/api/src/kp_api/domain/scopes.py` deliberately rather than
   falling back to an unrestricted token.

If no source has a token, mint one. On a desktop, straight into
1Password (the script never prints the token):

```bash
~/Documents/Dev/kulturniprehled/scripts/mint-pat.sh petr@example.com 'desktop-skill'
```

On the claudebox, follow `infra/claudebox/README.md` ("Ingest PAT").

**Cloudflare WAF gotcha.** The default `curl` user-agent is sometimes
blocked with a 403 (error code 1010). Pass `-A 'kp-skill/1.0'` (or any
non-curl UA) on every request below.

### 6. Create the event in KP

The cover / venue image URLs are PATCH-ed in step 6.5 after we have
an `EVENT_ID` to upload under, so the POST below only sends the
address + notes; the URL fields stay null for one frame.

**Never write a UTC offset by hand.** Take the start and the departure as
the wall-clock times the ticket and step 4 give, and let the time helper add
the offset the zone has *on that date*. A hand-written offset is how the
2026-10-31 opera landed an hour early: the summer `+02:00` was copied onto a
date after the switch to winter time.

```bash
PRAGUE_TIME=~/Documents/Dev/kulturniprehled/skills/klasika-expert/ensembles/lib/prague_time.py
EVENT_STARTS_AT_ISO=$(python3 "$PRAGUE_TIME" wall-clock "$EVENT_STARTS_LOCAL" "$EVENT_TIMEZONE") \
  || { echo "start time rejected: $EVENT_STARTS_LOCAL ($EVENT_TIMEZONE)"; exit 1; }
EVENT_DEPARTURE_AT_ISO=""
if [ -n "$EVENT_DEPARTURE_LOCAL" ]; then
  EVENT_DEPARTURE_AT_ISO=$(python3 "$PRAGUE_TIME" wall-clock "$EVENT_DEPARTURE_LOCAL" "$EVENT_TIMEZONE") \
    || { echo "departure time rejected: $EVENT_DEPARTURE_LOCAL ($EVENT_TIMEZONE)"; exit 1; }
fi

EVENT_RESPONSE=$(curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n \
    --arg title "$EVENT_TITLE" \
    --arg cat "$EVENT_CATEGORY" \
    --arg start "$EVENT_STARTS_AT_ISO" \
    --arg tz "$EVENT_TIMEZONE" \
    --arg notes "$EVENT_NOTES" \
    --arg venue_address "$EVENT_VENUE_ADDRESS" \
    --arg departure "$EVENT_DEPARTURE_AT_ISO" \
    '{title:$title, category:$cat, starts_at:$start, venue_timezone:$tz,
      source:"skill", notes:$notes,
      venue_address:(if $venue_address=="" then null else $venue_address end),
      departure_at:(if $departure=="" then null else $departure end)}')" \
  "$KP_API_BASE/v1/events")
EVENT_ID=$(printf '%s' "$EVENT_RESPONSE" | jq -r '.id')
[ -n "$EVENT_ID" ] && [ "$EVENT_ID" != "null" ] \
  || { echo "event creation failed: $EVENT_RESPONSE"; exit 1; }
```

Fields:

- `EVENT_TITLE` — performer / play / film name
- `EVENT_CATEGORY` — `concert` / `theatre` / `cinema` / `other`
- `EVENT_STARTS_LOCAL` — the start exactly as the ticket prints it, as a
  wall-clock time without an offset: `2026-06-12 20:00`.
  `EVENT_STARTS_AT_ISO` is derived from it above
  (`2026-06-12T20:00:00+02:00` in summer, `+01:00` in winter).
- `EVENT_TIMEZONE` — IANA tz of the venue, e.g. `Europe/Prague`
- `EVENT_NOTES` — Czech-formatted: program (or "Program zatím
  nezveřejněn"), seat info, departure time + transit hint. **Do not
  include a `Místo:` block** — venue is rendered separately on mobile
  from `venue_address` / `venue_image_url`, repeating it inline is
  redundant.
- `EVENT_VENUE_ADDRESS` — full venue address as a single string,
  e.g. `Rudolfinum, Alšovo nábřeží 12, 110 00 Praha 1`. **Required**
  for the "Mapa" button to work.
- `EVENT_DEPARTURE_LOCAL` — wall-clock time the user needs to leave
  home to arrive 15 min before the show, computed in step 4 from
  journey time (`2026-06-12 19:20`); `EVENT_DEPARTURE_AT_ISO` is
  derived from it above. The mobile app fires a "leave in 10 min"
  local notification 10 minutes before it. Leave empty if the journey
  lookup failed; the notification just gets skipped.

### 6.5. Upload resized cover + venue → PATCH event

For each of the two images (`cover` from step 3, `venue` from step 3):

```bash
# 1. Ask KP for a presigned PUT into the public images bucket.
RESP=$(curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg kind "$KIND" --arg ext jpg \
    '{kind:$kind, extension:$ext}')" \
  "$KP_API_BASE/v1/events/$EVENT_ID/images/upload-url")
PUT_URL=$(printf '%s' "$RESP" | jq -r '.upload_url')
PUBLIC_URL=$(printf '%s' "$RESP" | jq -r '.public_url')

# 2. PUT the resized 960 px JPEG. -A is required (CF WAF) and -g lets
# brackets through in the (presigned) URL.
curl -fsS -g -A 'kp-skill/1.0' --upload-file "$RESIZED_PATH" "$PUT_URL"

# 3. Sanity-check the object is now publicly fetchable.
curl -sSI -A 'kp-skill/1.0' "$PUBLIC_URL" | head -1   # expect 200
```

Once both `COVER_PUBLIC_URL` and `VENUE_PUBLIC_URL` exist, PATCH the
event with both URLs in one shot (version starts at 1 from the POST
above; bump per PATCH):

```bash
curl -fsS -A 'kp-skill/1.0' -X PATCH \
  -H "Authorization: Bearer $KP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --argjson v 1 \
    --arg cover "$COVER_PUBLIC_URL" --arg venue_img "$VENUE_PUBLIC_URL" \
    '{version:$v, cover_image_url:$cover, venue_image_url:$venue_img}')" \
  "$KP_API_BASE/v1/events/$EVENT_ID" \
  | jq '{cover_image_url, venue_image_url, version}'
```

The PATCH response should echo both URLs back — if either field
shows `null`, the backend silently dropped it (see test
`test_create_persists_image_urls_and_venue_address`).

**Notification timing.** The POST in step 6 makes the server queue one
"new event" notification for both phones, due 2 minutes later. Image and
playlist PATCHes do not add notifications, and the phones render the text
and cover from the event as it is when they show it, so do this PATCH
within those 2 minutes and the cover is in the notification. A later
change to `venue_address` or `notes` sends a "Změna" notification of its
own (merged into the first one while it is still pending). Contract:
`docs/sync.md`, section 5.

### 7. Upload each ticket PDF to KP MinIO

For every ticket PDF (use the `/tmp/<clean>.pdf` copy if the original
filename had brackets — see step 1):

```bash
NAME=$(basename "$PDF_PATH")
SIZE=$(stat -c '%s' "$PDF_PATH")
UPLOAD=$(curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n --arg event_id "$EVENT_ID" --arg mime application/pdf \
    --arg name "$NAME" --arg size "$SIZE" \
    '{event_id:$event_id, mime_type:$mime, original_filename:$name,
      size_bytes:($size|tonumber)}')" \
  "$KP_API_BASE/v1/tickets/upload-url")
OBJECT_KEY=$(printf '%s' "$UPLOAD" | jq -r '.object_key')
PUT_URL=$(printf '%s' "$UPLOAD" | jq -r '.upload_url')

curl -fsS -g -A 'kp-skill/1.0' --upload-file "$PDF_PATH" "$PUT_URL"

HASH=$(sha256sum "$PDF_PATH" | awk '{print $1}')
curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n --arg event_id "$EVENT_ID" --arg key "$OBJECT_KEY" \
    --arg mime application/pdf --arg name "$NAME" --arg size "$SIZE" \
    --arg hash "$HASH" \
    '{event_id:$event_id, object_key:$key, mime_type:$mime,
      original_filename:$name, size_bytes:($size|tonumber),
      hash_sha256:$hash}')" \
  "$KP_API_BASE/v1/tickets" >/dev/null
```

If any of these calls fail (non-2xx), abort the whole flow and report
which step failed — do not run the Google-side steps with a partial KP
state.

### 7.5. Check the codes the app will show at the door

The API decodes each uploaded ticket by itself (QR / Aztec / PDF417 /
barcodes, plus the seat printed on the code's page) a few seconds after
step 7, and the phones show those codes in the event detail. Confirm it
found what the tickets carry:

```bash
for _ in $(seq 1 20); do
  CODES=$(curl -fsS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
    "$KP_API_BASE/v1/events/$EVENT_ID/tickets")
  printf '%s' "$CODES" | jq -e 'all(.items[]; .codes != null)' >/dev/null && break
  sleep 3
done
printf '%s' "$CODES" | jq -r '.items[] | .original_filename as $f
  | if .codes == null then "\($f)\tNOT SCANNED"
    elif (.codes | length) == 0 then "\($f)\tNO CODE"
    else (.codes[] | "\($f)\tp\(.page + 1)\t\(.format)\t\(.seat // "no seat")"
      + (if .modules_png_b64 == null then "\tNOT DRAWABLE" else "" end))
    end'
```

Compare it with step 2 and put every mismatch in the report (step 11):

- **One code per ticket.** Each ticket from step 2 should have one code
  (a page with a QR code and a barcode keeps only the QR code). A ticket
  with `NO CODE`, `NOT SCANNED` after a minute, or `NOT DRAWABLE` will
  only open as a PDF at the door — say which one.
- **Seats.** Where a code has a seat, it must be one of the seats read in
  step 2. `no seat` is expected for free seating and for tickets that do
  not label row and seat (Národní divadlo prints "Přízemí vlevo 6 11");
  a seat that differs from step 2 is a parsing bug in
  `apps/api/src/kp_api/domain/ticket_seat.py` — report it, do not fix it
  here.

A failure here does not undo anything: the event and tickets are in KP
and the PDFs still open in the app. Continue with step 8.

### 8. Record the ticket price as a cost (feeds Stats)

For every ticket post a `cost` row so the price lands in the Stats
screen (PODLE KATEGORIE + roční útrata). One POST per **ticket** in
`TICKETS` from step 2 — not per file uploaded in step 7: a two-ticket PDF
is one upload and two cost rows. That keeps the totals honest and lets the
price travel with the ticket if you ever delete just one.

```bash
TODAY=$(date -I)            # ISO date, e.g. 2026-05-18
PRICE_CENTS=169000          # 1690 Kč → 169000; from step 2

curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n --argjson cents "$PRICE_CENTS" --arg paid_at "$TODAY" \
    '{amount_cents:$cents, kind:"ticket", split:"shared",
      paid_at:$paid_at}')" \
  "$KP_API_BASE/v1/events/$EVENT_ID/costs" >/dev/null
```

`split: "shared"` halves the spend between Petr + Běla in the per-user
Stats view; switch to `"mine"` for solo trips. `kind: "ticket"` is what
the PODLE KATEGORIE breakdown rolls up under "Vstupné" / similar.

If the price is free (e.g. free pre-festival event), skip this step
entirely — don't post a zero cost; it just clutters the Stats list.

### 8.5. Build / update the Spotify playlist (concerts only)

Skip unless `EVENT_CATEGORY == concert`. **Non-fatal**: if any Spotify
call fails (missing 1Password item, expired refresh token, search misses),
log `WARN: spotify step failed — <reason>`, set `PLAYLIST_URL=""` and
continue with step 9 — never abort the ingest over the playlist.

#### a. Access token

```bash
SP_CLIENT_ID=$(op item get 'Spotify API key' --fields 'label=client ID' --reveal)
SP_CLIENT_SECRET=$(op item get 'Spotify API key' --fields 'label=client secret' --reveal)
SP_REFRESH=$(op item get 'Spotify API key' --fields label=refresh_token --reveal)
SP_TOKEN=$(curl -sS -X POST https://accounts.spotify.com/api/token \
  -u "$SP_CLIENT_ID:$SP_CLIENT_SECRET" \
  -d grant_type=refresh_token -d refresh_token="$SP_REFRESH" | jq -r .access_token)
[ -n "$SP_TOKEN" ] && [ "$SP_TOKEN" != "null" ] || { echo "WARN: spotify auth failed"; SP_TOKEN=""; }
```

#### b. Pick the tracks (LLM step — you, the skill runner, ARE the curator)

Two modes:

- **Program known** (the `{composer, work}` / line-up list from step 3):
  for each work, in program order, find the **complete recording — all
  movements**. Recording priority:
  1. the concert's own performers / conductor (closest to the live sound),
  2. else a canonical, well-regarded recording,
  3. else the top search hit.
- **Program unknown**: the headline performer's **latest album in full**
  (for a classical soloist/ensemble: their most recent release).

Search via the Web API (NOT the claude.ai Spotify MCP — that one cannot
target playlists):

```bash
# find the album carrying the work (URL-encode the query)
curl -sS -H "Authorization: Bearer $SP_TOKEN" \
  -G 'https://api.spotify.com/v1/search' \
  --data-urlencode "q=Mahler Symphony No. 5 Bychkov Czech Philharmonic" \
  --data-urlencode 'type=album' --data-urlencode 'limit=5'
# then list its tracks and keep the ones belonging to the work
curl -sS -H "Authorization: Bearer $SP_TOKEN" \
  "https://api.spotify.com/v1/albums/$ALBUM_ID/tracks?limit=50"
```

For the latest-album fallback: search `type=artist`, take the best name
match, then `GET /v1/artists/$ARTIST_ID/albums?include_groups=album&limit=1`
(results are newest-first) and add every track of that album.

Collect the chosen track URIs (`spotify:track:...`) into `$TRACK_URIS_JSON`
(a JSON array, program order). If it ends up empty, treat as failure (warn +
skip the rest of 8.5).

#### c. Create or update the playlist (idempotent)

The KP event remembers its playlist. Re-running the same concert must
UPDATE, never duplicate:

```bash
EVENT_DATE_ISO=${EVENT_STARTS_AT_ISO%%T*}            # 2026-06-12
VENUE_SHORT=${EVENT_VENUE_ADDRESS%%,*}               # "Rudolfinum" from "Rudolfinum, Alšovo nábřeží 12, …"
PROGRAM_ONELINE="<one line: composers + works from step 3, or the artist/tour name>"

EXISTING_URL=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  "$KP_API_BASE/v1/events/$EVENT_ID" | jq -r '.spotify_playlist_url // empty')

PL_NAME="KP • ${EVENT_DATE_ISO} • ${EVENT_TITLE} — ${VENUE_SHORT}"   # e.g. KP • 2026-06-12 • Sokolov — Rudolfinum
PL_DESC=$(printf '%s | %s | kulturniprehled' "$PROGRAM_ONELINE" "$VENUE_SHORT" | cut -c1-300)

if [ -n "$EXISTING_URL" ]; then
  PL_ID=${EXISTING_URL##*/}; PL_ID=${PL_ID%%\?*}
else
  SP_USER=$(curl -sS -H "Authorization: Bearer $SP_TOKEN" https://api.spotify.com/v1/me | jq -r .id)
  PL_ID=$(curl -sS -X POST -H "Authorization: Bearer $SP_TOKEN" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg n "$PL_NAME" --arg d "$PL_DESC" '{name:$n, description:$d, public:true}')" \
    "https://api.spotify.com/v1/users/$SP_USER/playlists" | jq -r .id)
fi
PLAYLIST_URL="https://open.spotify.com/playlist/$PL_ID"

# Always (re)assert name/desc/public — the create endpoint sometimes
# ignores `public:true`, and re-runs refresh a stale name/description.
curl -sS -X PUT -H "Authorization: Bearer $SP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg n "$PL_NAME" --arg d "$PL_DESC" '{name:$n, description:$d, public:true}')" \
  "https://api.spotify.com/v1/playlists/$PL_ID"

# Replace the full track list. PUT replaces with the first 100; each
# additional 100-URI chunk is appended via POST (classical full-work
# programs can exceed 100 tracks).
curl -sS -X PUT -H "Authorization: Bearer $SP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --argjson u "$TRACK_URIS_JSON" '{uris:($u[:100])}')" \
  "https://api.spotify.com/v1/playlists/$PL_ID/tracks"
TOTAL=$(jq -n --argjson u "$TRACK_URIS_JSON" '$u | length')
OFFSET=100
while [ "$OFFSET" -lt "$TOTAL" ]; do
  curl -sS -X POST -H "Authorization: Bearer $SP_TOKEN" -H 'Content-Type: application/json' \
    -d "$(jq -n --argjson u "$TRACK_URIS_JSON" --argjson o "$OFFSET" '{uris:($u[$o:$o+100])}')" \
    "https://api.spotify.com/v1/playlists/$PL_ID/tracks"
  OFFSET=$((OFFSET + 100))
done
```

#### d. Cover image

Reuse the event cover from step 3 (`/tmp/cover_960.jpg`), shrink to fit
Spotify's 256 KB base64 cap:

```bash
python3 - <<'PY'
from PIL import Image
src = Image.open("/tmp/cover_960.jpg")
src.thumbnail((600, 600))
src.convert("RGB").save("/tmp/pl_cover.jpg", "JPEG", quality=80, optimize=True)
PY
base64 < /tmp/pl_cover.jpg | tr -d '\n' | curl -sS -X PUT \
  -H "Authorization: Bearer $SP_TOKEN" -H 'Content-Type: image/jpeg' \
  --data-binary @- "https://api.spotify.com/v1/playlists/$PL_ID/images"
```

#### e. PATCH the event with the playlist URL

```bash
VERSION=$(curl -sS -A 'kp-skill/1.0' -H "Authorization: Bearer $KP_TOKEN" \
  "$KP_API_BASE/v1/events/$EVENT_ID" | jq -r .version)
curl -fsS -A 'kp-skill/1.0' -X PATCH \
  -H "Authorization: Bearer $KP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --argjson v "$VERSION" --arg url "$PLAYLIST_URL" \
    '{version:$v, spotify_playlist_url:$url}')" \
  "$KP_API_BASE/v1/events/$EVENT_ID" | jq '{spotify_playlist_url, version}'
```

### 9. Mirror to Google Drive

For each ticket file use `mcp__google-workspace__create_drive_file`:

- `user_google_email`: `petronijus@example.com`
- `file_name`: human-readable, e.g.
  `Anoushka Shankar — Rudolfinum 22.11.2026 — místo 19.pdf`
- `mime_type`: `application/pdf`
- `fileUrl`: `file://$HOME/.workspace-mcp/attachments/<name>.pdf`

**The path is not free.** The Drive tool refuses anything outside
`~/.workspace-mcp/attachments` ("path is outside permitted directories"), so
`~/Downloads/...` and the `/tmp/<clean>.pdf` copy this skill used to send are
both rejected. Stage the file first — and stage it there rather than in
`/tmp`, so the same copy serves the bracket-filename workaround in step 1 and
this upload:

```bash
mkdir -p ~/.workspace-mcp/attachments
cp "$PDF_PATH" ~/.workspace-mcp/attachments/"$CLEAN_NAME".pdf
```

### 10. Create the calendar event

Use `mcp__google-workspace__manage_event` with `action: "create"`. There is
**no** `create_event` tool — the one call the skill documented by name was the
one name the server does not register, and it fails with "No such tool
available" every run:

- `user_google_email`: `petronijus@example.com`
- `calendar_id`: the shared household calendar — read it at run time, it is
  deliberately not in this file:

  ```bash
  CALENDAR_ID=$(op item get 'Kulturni prehled shared calendar' \
    --fields label=calendar_id --reveal)
  ```

  This repo is public and a Google calendar ID cannot be rotated: once it is
  out, it is out for good, and the day someone ticks "make available to
  public" on the calendar it becomes a readable ICS feed for anyone who read
  this file. It grants nothing on its own — the calendar is private — but it
  is the one identifier here that is both personal and permanent.
- `summary`: emoji + performer + venue, e.g.
  `🎹 Grigorij Sokolov — Rudolfinum`
  (`🎹` for classical, `🎸` for rock/jazz, `🎭` for theatre, `🎬` for
  cinema)
- `start_time` / `end_time`: from the ticket (estimate end as start +
  2.5 h for concerts, + 1 h 45 m for theatre, + 2 h for cinema)
- `timezone`: `Europe/Prague`
- `location`: full venue address
- `attendees`: `["bela@example.com"]`
- `attachments`: Drive file IDs of all uploaded tickets from step 9
- `use_default_reminders`: `false` (no reminders)
- `description`:

```
[Festival / organizer name if available]

Místa: [sector, row, seat numbers for all tickets]

🚌 Odjezd ze Svatovítské 16: [departure time] (MHD, ~[N] min,
   příjezd 15 min před začátkem)

🎧 Playlist: $PLAYLIST_URL

Program: [from website, or note that it hasn't been announced yet]

Vstupenky v KP: $KP_API_BASE/v1/events/$EVENT_ID
```

Omit the `🎧 Playlist:` line when `PLAYLIST_URL` is empty — non-concert events and Spotify failures.

### 11. Report back

Reply to the user in Czech:

- "Hotovo. V Kulturním přehledu jsi {EVENT_TITLE} na {DATETIME} v
  {VENUE}. Lístky ({N} ks, {TOTAL_PRICE_CZK}) jsou nahraný v KP i na
  Drivu, kalendář hotový. Playlist na přípravu: {PLAYLIST_URL}. Běla dostane notifikaci v appce automaticky
  (při příští synchronizaci, obvykle do 30 min)." (Omit the "Playlist na přípravu:" sentence when `PLAYLIST_URL` is empty.)
- `{N}` is the number of tickets from step 2, not of files. Add the
  page reconciliation when pages and tickets differ.
- Say whether the app shows a code (and the seat) for every ticket,
  from step 7.5: "U vchodu ukáže appka kód u všech {N} lístků (se
  sedadlem)." — or name each ticket that has no code, no seat or a seat
  that differs from the ticket.
- Include the KP event id and the Drive links.

There is no e-mail to Běla: the server queues the notification when the
event is created and each phone shows it on its next sync (app open,
else the 30-minute background job). If the user asks to tell Běla
something more about the event, send a manual notification instead of an
e-mail (the message is optional, at most 500 characters):

```bash
curl -fsS -A 'kp-skill/1.0' \
  -H "Authorization: Bearer $KP_TOKEN" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg m "$MESSAGE" '{message:$m}')" \
  "$KP_API_BASE/v1/events/$EVENT_ID/notifications" | jq '{id, kind, deliver_after}'
```

### Notes

- personal email account: `petronijus@example.com`
- Běla: `bela@example.com` — **always with háček: Běla / Bělo**
- Calendar: Kocourek&Prdelcicka
- KP API base: dev `http://localhost:18000`, prod
  `https://kulturniprehled.example.com`
- **Parsing JSON responses — never `echo "$VAR" | jq`.** The dev
  MacBook's shell is `zsh`, whose builtin `echo` interprets backslash
  escapes, so a perfectly valid response with an escaped newline in
  `notes` (`"...ročník\n\nSezení..."`) gets turned into raw control
  characters before `jq` sees it → `jq: parse error: Invalid string:
  control characters... must be escaped`. The API is fine; `echo` is
  the culprit. Use `printf '%s' "$VAR" | jq ...` (portable across bash
  + zsh), or pipe `curl ... | jq` directly with no intermediate
  variable. Same applies to `python3 -c 'json.load(...)'`.
- MCP namespace for the Google Workspace tools is **per-machine** —
  it depends on what the connected MCP server registered itself as.
  Seen in the wild: `mcp__google-workspace__*` and
  `mcp__workspace-mcp__*`. Don't hardcode one; use whichever Drive /
  Calendar tool is actually exposed in the current session.
- If the user passes arguments (specific file name, different guest),
  use those instead of defaults.
- KP API errors: surface the HTTP body to the user — most failures
  (401, 422, 409) point at a fixable misconfiguration in the .env or
  1Password.
- Rate-limit (per IP, slowapi): 10/min on `/v1/auth/google`, 30/min on
  `/v1/auth/refresh`, 120/min on everything else. The skill stays well
  under the limit; if you see a 429, you're either looped or another
  process is hammering the API.
- Spotify Web API credentials live in 1Password item
  `Spotify API key` (fields `client ID`, `client secret`,
  `refresh_token`); scopes `playlist-modify-public ugc-image-upload`.
  One-time setup in README.md. The claude.ai Spotify MCP is NOT a
  substitute — it cannot add tracks to an existing playlist.
