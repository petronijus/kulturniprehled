# API reference

The canonical reference is the OpenAPI document exposed at
`GET /openapi.json` (and a Swagger UI at `GET /docs`).

This file collects out-of-band notes that do not fit cleanly into
OpenAPI: authentication flow, sync semantics, ticket signed-URL flow,
and the operational quirks worth knowing before integrating against
the API.

## Endpoints, by area

| Path prefix          | What                                                    | Source |
|----------------------|---------------------------------------------------------|--------|
| `/healthz`           | Liveness probe; returns `{"status":"ok",…}`            | `api/v1/healthz.py` |
| `/v1/auth/*`         | Google OAuth callback, refresh, logout, list PATs      | `api/v1/auth.py` |
| `/v1/events/*`       | Event CRUD + listings (agenda, calendar window), manual event notification | `api/v1/events.py` |
| `/v1/watchlist/*`    | Watchlist items + reordering                           | `api/v1/watchlist.py` |
| `/v1/tickets/*`      | Ticket CRUD + signed download URL                      | `api/v1/tickets.py` |
| `/v1/costs/*`        | Per-event cost rows                                    | `api/v1/costs.py` |
| `/v1/stats/*`        | Year-in-review aggregates                              | `api/v1/stats.py` |
| `/v1/sync/*`         | Change-log pull + outbox apply                         | `api/v1/sync.py` |
| `/v1/season/*`       | Season planner: plans, candidate pool (bulk upsert + plan state), scenarios (upsert/apply), novelty cursor, shared-calendar view, programme media links | `api/v1/season.py` |
| `/app`               | Season-planner SPA (static bundle, history-API fallback, relaxed CSP). **Home-only + login-less**: with `WEB_PUBLIC=false` (default) Cloudflare-proxied requests get 404 — reachable only via LAN / Tailscale | `web.py` + `web/dist` |

`POST /v1/events/{id}/notifications` with `{"message": "…"}` (optional,
≤ 500 characters) asks both phones to show a notification about the event;
it answers `201` with the notification, or `404` when the event is gone
(also when it was deleted while the request ran). Creating an event and changing its
`venue_address` or `notes` produce one on their own, through REST and the
outbox alike. Like the rest of `/v1/events/*` it needs an unscoped
credential. Coalescing, delivery and the sync payload:
[sync.md](./sync.md#5-event-notifications).

`GET /v1/season/calendar?from=&to=` is the one place the shared household
calendar (Kocourek&Prdelčička) is read and classified. The API fetches its
secret iCal address (`CALENDAR_ICS_URL`, cached for
`CALENDAR_CACHE_TTL_SECONDS`), expands recurrence over the window and
answers with `blocked_days` + `conflicts` — the exact shape
`skills/kulturni-sezona/bin/kp_validate.py` consumes as `blocked.json` —
plus `entries`, one per day an event occupies, which the planner grid
renders. Classification canon: all-day spans block every covered date
(DTEND exclusive); a title matching
`(dovolen|holiday|pryč|away|cottage|šumperák|chalup)` blocks every day it
spans; every other timed event becomes a conflict window. An unconfigured
or unreachable feed answers `200` with `available: false` (a stale cached
feed is preferred over an empty one), so no consumer ever hard-fails on
the calendar. The window is capped at 400 days.

The pool ingest enforces a **venue veto** (`SEASON_VENUE_VETO`, comma
separated): a candidate whose `venue` or `source_name` contains a vetoed term
is refused on arrival (`vetoed` in the response), and pool rows already stored
at such a venue are soft-deleted on every ingest (`purged`). The veto is
therefore retroactive — adding a venue to it cleans the pool up on the next
scrape, and `PUT …/pool` with `{"items": []}` applies it immediately without
running one. The experts veto the same venues while scraping
(`skills/*/preferences.md`); this is the backstop that holds regardless of
which expert or run produced the candidate.

`GET /v1/season/holidays?from=&to=` marks Czech public holidays in the
planner grid, from the public feed in `HOLIDAYS_ICS_URL` (defaulted, not a
secret, cached for a day). It reuses the same fetch/expand pipeline and
reduces it to one titled day per date. Deliberately a separate endpoint
from `/calendar`: the household feed is a secret and the holiday feed is
not, and one being unreachable must not blank the other. Holidays are a
visual mark only — they never block a day and never enter `conflicts`.

`GET|PUT /v1/season/program-links` is the piece→recording map behind the
planner's ▶ buttons. A row is keyed by the **folded piece identity**
(`author|work` lowercased, diacritics stripped, everything else collapsed
to single spaces — `kp_api/domain/program_key.py`, mirrored in the SPA's
`domain/programKey.ts`, both tested against the same fixtures). Keying by
piece rather than by candidate is deliberate: a season's orchestras play
the same works, so each is resolved once, and a pool upsert — which
rewrites a candidate's `program` wholesale — cannot wipe the links.

A row carries `spotify_track_uris` — the work's movements in playing order
— because the planner plays a programme in place (Spotify's embed player,
the only third-party origin in the SPA's CSP) and a symphony is several
tracks; `spotify_url` remains the human link to the record it came from. A
piece resolved to a record but not to its tracks still plays: the panel
loads the album and labels it as such.

The upsert is additive per service: an item carrying only `spotify_url`
leaves a stored `youtube_url` alone, so the resolver (`/program-links`
skill, which searches Spotify with Petr's own refresh token — the API holds
no Spotify credentials) can run in several passes. Malformed track URIs are
dropped from an item rather than failing it. Items with no identity
or no link are counted as `skipped` rather than failing the batch. A piece
with no stored link is not broken in the planner: the ▶ falls back to a
Spotify search for `author work`.

Season endpoints are gated by the `season:read` / `season:write` PAT
scopes (interactive JWTs and unscoped PATs pass everywhere). With
`WEB_TRUSTED_LAN=true`, a request with no Authorization header that did
not come through the Cloudflare Tunnel is authenticated as the workspace
owner restricted to exactly these two scopes — that is how the login-less
planner talks to the API; every other endpoint still requires a token. Key
invariants: pool upsert is idempotent by `(season_id, dedup_key)` with a
server-side content hash (identical re-push bumps nothing) and never
touches the user-owned plan fields (`plan_status`, `plan_status_at`,
`note`, `first_seen_at`); exactly one season per workspace is `active`;
`novelty_ack_at` is a monotonic cursor for the weekly novelty routine.
The season tables are web-only — they do not participate in `/v1/sync`.

An update to an existing pool row is a **merge**, not a replacement. A field
the item leaves out keeps its stored value, so a scraper can push bare
listing rows for keys the season run already enriched. The enrichment
fields (`program`, `detail`, `enriched_at`, `score`, `why_cs`,
`source_type`, `source_name`) go further: null keeps them too, because null
from a scrape means "not looked up". Ingest can replace enrichment, never
clear it. A scraped fact (`price_czk`, `venue`, `ends_at`,
`tickets_available`, …) sent as null is cleared — the venue stopped listing
it. The content hash covers the merged state with datetimes compared as
instants, so re-sending the same concert in another UTC offset is
`unchanged`. (Until 2026-09-27 an update replaced every scraped field, and a
weekly push of bare rows wiped score and blurb on hundreds of rows.
Migration `0018` rehashed the stored rows into the merged-state form, so the
change did not count the whole pool as `updated`.)

A `dedup_key` hashes the event's canonical URL, so a venue that rewrites
its slugs hands the ingest a new key for a concert nobody moved. The upsert
therefore falls back on the CMS id inside the URL plus the local date
(`domain/candidate_identity.py`): a matching row is **rekeyed** in place,
keeping its decision, its note and its `first_seen_at`, and any fork an
earlier rewrite already created is **merged** into it — scenario membership
rewritten to the survivor, the duplicate soft-deleted. Both counts come
back in the `PUT …/pool` result. Two sources publishing one concert under
two unrelated URLs is deliberately left alone; the expert skills merge that
case, and a server-side title rule would collapse genuinely distinct events.

`/v1/season/watches` is the seat watcher. A sold-out concert leaks seats
back one cancellation at a time, so POST a watch (`hall_url` = the ticketing
system's own hall link, `min_adjacent` = how many seats side by side) and a
single timer on the claudebox works through every open watch — creating the
row IS scheduling the checking, there is no per-concert cron. The runner
GETs `?due=true`, reads each hall and POSTs `…/checked` with how many seats
were free and, when it found a run of neighbours, which ones. A hit flips
the watch to `found` and takes it out of the due list: seats are worth one
notification to act on within the twenty-minute hold, not a repeat every ten
minutes. The hall link carries its own session, so it eventually expires —
that check reports `content_expired` and the planner asks for a fresh link
rather than the watch dying quietly. Reading only: nothing in KP puts a seat
in a basket.

`DELETE /v1/season/candidates/{id}?version=N` retires one pool row (soft
delete, version-checked like the PATCH). It is for what a scrape will never
take back — an evening that has already happened, a cross-source twin — and
it does not blacklist anything: a later scrape that still lists the event
creates it again.

Full request/response schemas live in OpenAPI — fetch
`https://kulturniprehled.example.com/openapi.json` for prod, or
`http://localhost:18000/openapi.json` against the dev compose stack.

## Authentication

Two credential types, both presented as `Authorization: Bearer <token>`.

### Mobile + web — Google OAuth → JWT

```
[mobile]  POST /v1/auth/google
          Body: { id_token: "<google id_token>" }
   →      { access_token, refresh_token, expires_in: 900 }

[mobile]  POST /v1/auth/refresh
          Body: { refresh_token }
   →      { access_token, refresh_token, expires_in: 900 }
```

- `id_token` must be issued by the Google OAuth client whose ID is
  configured via `GOOGLE_OAUTH_CLIENT_ID`. The server validates the
  signature, audience and `email_verified` itself — it does not call
  Google's tokeninfo endpoint.
- The user's email must appear in `ALLOWED_EMAILS` (env var, comma-
  separated). Everything else is rejected with `401`.
- `access_token` lifetime is 15 minutes. `refresh_token` is a single-use
  opaque value stored hashed in `auth_refresh_tokens`. Each call to
  `/v1/auth/refresh` rotates it; the old token is marked `revoked` and
  reuse is detected (re-use → all refresh tokens for that user are
  burned and the user must re-auth).

### Headless — Personal Access Token (PAT)

For the Claude skill and any other long-running headless integration.
PATs are minted **server-side via the CLI**, not by any HTTP endpoint
— the API never returns one to a network caller:

```bash
./scripts/mint-pat.sh petr@example.com 'desktop-skill'
# wrapper around `docker compose exec api python -m kp_api.cli mint-pat …`
# Writes the token straight into 1Password (item
# "Kulturni Prehled API Token", field "credential"); it never lands
# on stdout, shell history, or another process's argv.
```

A PAT is unrestricted (it acts as the full user) unless it is minted with
one or more `--scope` flags; a scoped PAT is default-denied and reaches only
the endpoints that declare one of its scopes. The scopes, and what a leak of
each can do, are documented in `apps/api/src/kp_api/domain/scopes.py`. The
ticket-ingest token used on the claudebox, for example:

```bash
./scripts/mint-pat.sh petr@example.com 'claudebox-ingest' \
  --to-file ~/kp-ingest-token --scope events:read --scope events:ingest
```

| Scope | Reaches |
|---|---|
| `events:read` | `GET /v1/events` |
| `events:ingest` | the ticket-parser skill's calls: `GET`/`POST /v1/events`, `GET`/`PATCH /v1/events/{id}`, `POST /v1/events/{id}/images/upload-url`, `POST /v1/tickets/upload-url`, `POST /v1/tickets`, `GET /v1/events/{id}/tickets`, `POST /v1/events/{id}/costs`, `POST /v1/events/{id}/notifications` |
| `season:read` / `season:write` | the season-planner surface (`/v1/season/...`) |
| `digest:read` / `digest:send` / `feedback:sign` | `GET /v1/digest/context` / `POST /v1/digest/send` / `POST /v1/feedback/sign` (the weekly digest routine) |

PATs do not expire unless minted with `--expires-days N`. Revoke by
deleting the matching row from `auth_personal_tokens` (or rotating to a
fresh token and removing the old `1Password` value).

## Sync

See [sync.md](./sync.md) for the full algorithm. Quick reference of the
two endpoints:

```
GET  /v1/sync?since=<seq>&limit=<n>
     →    { changes: [ … ], next_seq, has_more, server_time }
POST /v1/sync/apply
     Body: { operations: [ { op_id, entity, op, entity_id, base_version, payload }, … ] }
     →    { results: [ { op_id, status, entity_id, version, seq, current_version, error } ] }
```

- `entity` and `op` are free strings (≤ 40 and ≤ 20 characters); an
  unknown pair comes back as an `invalid` result for that op only, never
  as a `422` for the whole batch. `server_time` on the pull is the
  database clock, taken before the page is read.

- `op_id` is the **idempotency key**. Retries on the same `op_id` are
  no-ops that return the original result.
- `base_version` is the row version the client observed when it built
  the op. If the server has moved on, the result is `conflict` with the
  server's `current_version`, and the client surfaces a "use mine / use
  server" choice.
- Soft delete only. `op="delete"` updates `deleted_at = now()`; the row
  still exists in the database for 90 days for clients that missed it.

## Ticket signed-URL flow

Tickets live in MinIO. The API never proxies binary content — it hands
out short-lived signed URLs and the client (or the offline cache pre-
warmer) downloads directly from MinIO.

```
GET /v1/tickets/{id}/url
→ { url: "https://kulturniprehled-tickets.example.com/...?X-Amz-Signature=...",
    expires_at: "2026-05-22T15:00:00Z" }
```

- The signed URL hostname is `MINIO_PUBLIC_ENDPOINT` (env var on the
  API container). SigV4 signs the request host, so the API uses a
  dedicated MinIO client bound to the public hostname for URL generation
  and a separate internal client for ops (bucket bootstrap, deletes).
- URLs are valid for 1 hour. The offline cache downloads them within
  seconds of issue so expiry is not a practical concern.
- Uploads go through `POST /v1/tickets` (multipart), which streams the
  payload server-side to MinIO. The Claude skill is the only writer
  today.
- After an upload the API decodes the QR / barcodes in the file in a
  background task (`kp_api/ticket_scan.py`) and stores them in the ticket's
  `codes` field (`null` = not scanned or scan failed, `[]` = none found;
  entries `{format, text, content_type, page, modules_png_b64, modules_width, modules_height, seat}`). The ticket
  appears twice in sync: once on upload, again with `codes` (payload:
  [sync.md](./sync.md)). A sweep the API starts with itself and repeats
  hourly scans every ticket whose `codes` is still `null` — a scan that
  failed on storage or the database is retried and logged as
  `ticket_scan_failed` each time (a corrupt PDF or image is logged once as
  `ticket_unreadable` and stored as `[]`), and the tickets
  uploaded before migration 0020 are filled in on the first start. By hand:
  `docker compose exec api python -m kp_api.cli scan-ticket-codes [--rescan]`
  (`--rescan` also redoes tickets that already have codes; exits 1 when a
  scan failed).

## Operational notes

- **Migrations** run on every API container start (`docker-entrypoint.sh`
  → `alembic upgrade head`). There is no separate migration step in
  the deploy flow.
- **The API is async-only.** Any new handler must use
  `AsyncSession` and never call sync DB methods from the request
  path. mypy strict enforces this at type level.
- **No webhooks consumed today** — reserved for a future scraper that
  ingests "what's on this week" feeds from venues.
- **Performance budgets**: any endpoint whose p95 grows past 200 ms gets
  treated as a bug. Eager-load via `selectinload`/`joinedload`; N+1
  queries are explicitly forbidden.
