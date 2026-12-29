# Changelog

All notable changes to Kulturní Přehled. Format follows
[Keep a Changelog](https://keepachangelog.com/), versioning follows
[SemVer](https://semver.org/). The mobile app version (`apps/mobile/pubspec.yaml`)
drives the `vX.Y.Z` tags; per-release detail is on the
[GitHub Releases](../../releases) page.

## [Unreleased]

### Changed
- **Production runs on Proxmox without Docker.** API, PostgreSQL, MinIO and
  Caddy are OCI containers rolled out by Ústředna; `just deploy` builds,
  installs the settings and deploys. The Compose files stay for development
  and self-hosting. Caddy's image now carries its Caddyfile and takes the
  API's address from `KP_UPSTREAM`.

### Fixed
- **A claudebox run checks its sandbox before it starts.** With the sandbox
  broken by an Ubuntu profile, the run of 26 December ended without a digest
  and without an alert.
- **The Česká filharmonie listing is read whole again.** Its cards got one
  more class, so every page fetched since December looked empty and the
  scraper stopped there without a word. A card is now known by `event` alone,
  and a listing that ends before its last page is reported (`INCOMPLETE=`).
- **The pages of one listing are fetched together** (ČF, FOK, SOČR). Each was
  cached on its own clock, and concerts that moved between two of them were
  in neither.

### Added
- **`events:ingest` PAT scope.** A token scoped to `events:read
  events:ingest` can run the whole ticket-ingest flow (create and update
  the event, upload images and tickets, add costs, notify) and nothing
  else, so a headless Claude session on the claudebox can add a bought
  ticket without an unrestricted token. The ticket-parser skill falls back
  to `~/.config/kulturni-prehled/kp-ingest-token` when 1Password is not
  available, and `scripts/mint-pat.sh` takes `--scope` and
  `--expires-days`.

### Fixed
- **The planner's certificate renews again.** Caddy waited for a DNS record
  the home router had cached as missing, so every renewal failed and the
  certificate expired in November; it now waits a fixed time.
- **API image holds the tested dependencies.** The image installed with
  `pip install -e .`, which ignored `uv.lock` and took the newest releases
  at build time; FastAPI 0.165.1 then failed every request with a 500. It
  now runs `uv sync --frozen`, and `just ci` / `scripts/build-push.sh`
  start the built image against a throwaway stack before it can ship.
- **API starts without `MINIO_PUBLIC_USE_SSL`.** docker-compose passes it
  as an empty string when `.env` leaves it out; that now means "not set"
  instead of stopping the API on an invalid boolean.

### Changed
- **One code per ticket.** When a ticket carries both a QR code and a
  barcode, only the QR code is shown (server-side; no app update needed).

## [1.4.2] - 2026-11-22

### Added
- **Seat above the ticket code.** The event detail and the full-screen
  view show each ticket's seat ("Přízemí vpravo · Řada 10 · Místo 19") above
  its code, read from the ticket itself; the full-screen counter now sits
  right under the code.

## [1.4.1] - 2026-11-22

### Fixed
- **Full-screen ticket codes.** Tapping the second ticket's code opened
  the first one, and the bottom bar and logo covered the code; it now opens
  on the tapped ticket and fills the screen.

## [1.4.0] - 2026-11-22

Tickets show their QR and barcodes right in the event detail.

### Added
- **Ticket codes.** The API decodes the QR, Aztec, PDF417, DataMatrix and
  barcodes in uploaded tickets; the event detail shows them in a swipeable
  carousel, and a tap opens one full screen at full brightness. Tickets
  uploaded earlier are scanned by the API's hourly sweep, first on start.

## [1.3.2] - 2026-11-01

Page transitions are back.

### Fixed
- **Transitions between screens are back.** Since 1.2.0 every screen
  appeared instantly: the cover and the date no longer flew from the agenda
  card into the event detail. A router update stopped recognising the app as
  a Material app and silently turned all transitions off; every screen now
  asks for its transition explicitly, and the date flies along an arc again.
- **Ticket import (skill): start times in winter.** An event imported from a
  ticket after the switch to winter time was stored an hour early, because
  the summer UTC offset was copied onto it. The skill now takes the time as
  printed on the ticket and computes the offset for that date.
- **Ticket import (skill): several tickets in one PDF.** When a box office
  put two tickets on two pages of one PDF, only the first seat and one price
  were recorded. The skill now counts the pages of every ticket file and
  records a seat and a cost for each ticket.

## [1.3.1] - 2026-10-31

The agenda scrolls smoothly again.

### Changed
- **Smoother agenda scrolling.** The agenda stuttered while scrolling, worst
  on 120 Hz phones. On a Pixel 9 Pro Fold the slowest frames went from
  41 ms to 9 ms, and frames over the 8.3 ms budget from 65 to 6 per run. Looks and animations are
  unchanged, including the parallax, the tilt and the letter-by-letter title
  reveal.
- The app no longer redraws the agenda while the phone lies still; tilt
  noise from the sensor is ignored.

### Fixed
- The giant month label no longer jumps a few pixels on the first scroll.
- While a title revealed itself, a letter reaching into the next one (the
  hook of an "f") was briefly cut off; faint letter fragments could also
  show before the reveal started.

### Added
- `just perf-agenda <device>`: a profile-mode scroll benchmark for the
  agenda on an Android phone or emulator.
- `just release-android "notes"` builds the Play bundle and releases it to
  the internal testing track through the Play Developer API
  (`scripts/play.py`, a service account limited to testing tracks);
  `just play-tracks` shows what each track serves. The Play Console upload
  stays as the manual fallback.

## [1.3.0] - 2026-10-26

Both phones hear about it when an event is added or changes.

### Added
- **Event notifications decided by the server** — both phones are notified
  when an event is added or its venue or programme changes (bursts within
  two minutes become one notification), and the event detail has a button
  to send one by hand with an optional message.

### Fixed
- Re-planning reminders no longer clears notifications already on screen.
- An edit the server rejects outright no longer blocks every later edit in
  the offline queue: it is dropped and reported, the rest go through.

## [1.2.0] - 2026-09-30

The season planner arrives, and the Android app moves to Google Play.

### Added
- **Season planner** — a web app served by the API at `/app`, reachable only
  from the home network: a season calendar, a candidate pool with filters by
  area, ensemble and venue, scenario previews, plan conflicts (two events a
  week, two days between them, no work twice, blocked days), the shared
  household calendar and public holidays in the grid, and a player that plays
  a concert's programme piece by piece on Spotify.
- **Seat watch** — watch a sold-out hall from the planner and get an e-mail
  when seats next to each other come free.
- **Season skills** — domain experts (classical, electronic) that scrape
  Prague programmes, a season orchestrator with a constraint validator, a
  weekly novelty watcher that e-mails only newly announced events, and
  programme links to recordings. The weekly and season runs moved to a home
  server.
- Ensemble and festival logos in the planner and the weekly e-mail.

### Changed
- **Android ships through Google Play internal testing** instead of a
  sideloaded APK. Uninstall the old app once and install from the Play
  testers' link.
- The planner's interface is in English, and public holidays carry English
  names.
- Every dependency is on its latest release, among them Riverpod 3,
  go_router 18, google_sign_in 7, flutter_local_notifications 22, Vite 8,
  TypeScript 7, SQLAlchemy 2.1 and FastAPI 0.142.
- On Android, the first start after the update asks you to sign in again: the
  new secure storage cannot read the tokens the old version kept.
- iOS now needs iOS 15 or later.

### Fixed
- Scrapers that read only the first page of an ensemble's listing, dated
  every PKF concert with the next one's date, or kept only the first evening
  of a multi-night run.
- A pool update no longer wipes the programme and scores gathered earlier; a
  concert whose web address changed stays the same concert.
- A bought concert no longer collides with itself in the plan.
- The programme player plays what was picked, and Spotify's player is no
  longer blocked by the planner's content policy.
- Deploying no longer starts a second API container next to the running one.

## [1.1.0]

Current public baseline. Self-hosted cultural-event tracker for two users, with
Flutter apps (Android + iOS) and a Python/FastAPI backend.

### Features
- Shared agenda of cultural events (concerts, theatre, cinema): chronological
  list, monthly calendar, past-events view, per-event detail with cover art,
  venue photos, ticket PDFs, costs and notes.
- Shared, 2-level-nested watchlist with drag-to-reorder and 10-second polling.
- Year-in-review statistics (spend, visits by category, top venues, monthly).
- LLM-powered ticket ingestion via a Claude Code skill (`skills/ticket-parser`).
- Google OAuth login with an email allowlist; independent REST API key for the
  ingestion skill / automation.

Earlier tags (v0.0.1 – v1.0.x) tracked the pre-1.0 build-out; see the Releases
page for their notes.
