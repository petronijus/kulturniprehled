# Kulturní Přehled

Self-hosted cultural-event tracker for two users (Petr + Běla), with mobile
apps for Android and iOS and a Claude Code skill that ingests purchased
tickets and creates events automatically.

Status (2026-12-31): app version 1.4.2; the author's instance runs on Proxmox
as OCI containers. Changes are in [`CHANGELOG.md`](CHANGELOG.md).

## Features

- Shared agenda of concerts, theatre, cinema and other cultural events —
  chronological list, monthly calendar, dedicated past-events view, and a
  per-event detail screen with cover art, venue photos, ticket PDFs, costs
  and notes.
- Shared watchlist (todo-style) of films, theatre and concerts to catch
  later, with 2-level nesting (e.g. "Godard" → individual films),
  drag-to-reorder, and 10-second polling so both devices stay in sync.
- CZK cost tracking and year-in-review statistics — total spend, visits by
  category, top venues, monthly distribution.
- LLM-powered ticket ingestion: drop a ticket file into Claude on the
  desktop and the event, metadata, transport details and the ticket itself
  appear on both phones — offline.
- Ticket codes (QR, barcodes and the like) and seats in the event detail,
  full screen at full brightness for the venue scanner.
- **Offline-first mobile**: after each sync the app proactively pre-caches
  every upcoming event's cover image and ticket PDF onto the device, then
  garbage-collects past events. The agenda, detail screen, ticket viewer
  and calendar all read from disk first and fall back to the network only
  on cache misses. Tickets stay readable at venues without signal.
- **Background sync**: a 30-minute WorkManager (Android) / BGTaskScheduler
  (iOS) task pulls server changes and re-primes the cache while the app is
  closed, so the first launch on event day is already up-to-date. No FCM /
  APNs dependency — simpler ops, no push tokens to manage.
- Ticket ingestion also puts the event into a shared Google Calendar and the
  ticket files onto Google Drive.
- Offline edit queue: writes go into an outbox table and reconcile with
  the server when the network returns; version conflicts surface a
  "keep yours / use server" dialog.
- Local notifications: a Monday digest of the week, a reminder on the day of
  the event and "leave in 10 minutes" when a departure time is set.
- Event notifications on both phones when an event is added or its venue
  or programme changes, plus a "send a notification" button on the event
  detail; the server decides, each phone shows them on its next sync.
- Season planner, a web app at `/app` reachable only from home: candidate
  concerts, scenarios, plan conflicts, the household calendar and a Spotify
  player for programmes.
- Seat watch: an e-mail when seats come free in a sold-out hall.
- Claude Code skills that scrape Prague programmes, plan a season and e-mail
  newly announced events every week.
- Optional self-hosted GlitchTip / Sentry error reporting.

## Stack

- **Backend** — Python 3.12, FastAPI, SQLAlchemy 2.1 async, PostgreSQL 16,
  Alembic, MinIO (S3-compatible).
- **Mobile** — Flutter 3.47.5 (Android primary, iOS feature parity), drift
  (SQLite), Riverpod, go_router, Material 3, pdfrx, workmanager
  (federated), sensors_plus, flutter_local_notifications.
- **Season planner** — React + Vite, served by the API.
- **LLM** — Claude Code skills read tickets and rank programmes; the API
  itself calls no model.
- **Public access** — Cloudflare Tunnel, two subdomains
  (`kulturniprehled.example.com` for the API,
  `kulturniprehled-tickets.example.com` for MinIO signed URLs).
- **Auth** — Google OAuth2 (PKCE on mobile) + JWT (15 min) + refresh-token
  rotation with reuse detection. Personal access tokens for headless
  clients (the Claude skill).
- **Mobile release** — Google Play internal testing for Android, TestFlight
  Internal Testing (group `Družina`)
  for iOS.

## Docs

| Doc | For |
|---|---|
| [`docs/development.md`](docs/development.md) | toolchain, setup per OS, checks, git hooks, troubleshooting |
| [`docs/release.md`](docs/release.md) | Play internal testing, backend deploy, TestFlight, iOS sideload |
| [`docs/architecture.md`](docs/architecture.md) | system architecture, notifications without push |
| [`docs/sync.md`](docs/sync.md) | sync protocol, outbox, invariants |
| [`docs/api.md`](docs/api.md) | REST API (also `/openapi.json`) |
| [`infra/deploy/README.md`](infra/deploy/README.md) | production on Proxmox, Compose host scripts, HTTPS for the planner |
| [`docs/deployment.md`](docs/deployment.md) | single-host Compose setup, Cloudflare Tunnel |
| [`infra/claudebox/README.md`](infra/claudebox/README.md) | scheduled headless runs, seat watcher |
| [`CHANGELOG.md`](CHANGELOG.md) | shipped changes |
| [`docs/SELF-HOSTING.md`](docs/SELF-HOSTING.md) | running your own instance |
| [`AGENTS.md`](AGENTS.md) | rules for coding agents (Claude Code, Cursor, Codex) |

## Repository layout

```
apps/api/            FastAPI service
apps/mobile/         Flutter app
apps/api/web/        season-planner SPA (React + Vite), served at /app
packages/            OpenAPI notes (no snapshot: the API serves /openapi.json)
skills/              Claude Code skills: ticket ingest, domain experts, season planner
scripts/             image build, deploy, secrets, PAT minting, Play release
tools/dev/           formatter, doctor, commit-msg check, PII scan, docs check and review, affected lane
assets-source/       master design assets — user-authored, repo of truth
  brand/             logo + launcher + notification icon masters; the
                     downstream PNG/AppIcon variants are regenerated from
                     these only when the masters change
infra/
  docker-compose.yml    dev stack (Postgres + MinIO + API)
  compose.prod.yml      prod overlay (cloudflared, hardened ports)
  compose.glitchtip.yml optional error-reporting overlay
  compose.internal-web.yml  optional HTTPS front for the planner
  caddy/                that front's image and Caddyfile
  cloudflared/          tunnel config example
  claudebox/            scheduled Claude runs and the seat watcher
  deploy/               setup-vm.sh + upgrade.sh + README
  backup/               pg_dump, mc_mirror, restore-test, cron.example
  ios/                  iOS signing and TestFlight release scripts
docs/                architecture, sync, API, release, deployment, development
private/             private overlay (gitignored; its own repo)
```

## Quick start (development)

Prerequisites: the pinned toolchain in
[`docs/development.md`](docs/development.md) — `just doctor` checks it.

```bash
just setup     # checks the toolchain, installs git hooks, fetches dependencies
just check     # fast lane: formatting, analyzers, docs, every unit test (~1 min)
just ci        # full gate: + the APK, the SPA bundle, the API image, iOS on macOS
```

Then the dev stack:

```bash
cp .env.example .env
# Edit .env — at minimum:
#   GOOGLE_OAUTH_CLIENT_ID + SECRET (mine: 1Password "google petr-apps OAuth client")
#   ALLOWED_EMAILS                 (Petr + Běla)

docker compose --env-file .env -f infra/docker-compose.yml up -d
curl http://localhost:18000/healthz   # → {"status":"ok",...}
```

The dev stack publishes Postgres on `15432`, MinIO API on `19000`
(console `19001`) and the API on `18000` so it can co-exist with a system
Postgres/MinIO.

MinIO comes from a private GHCR mirror of Chainguard's build (upstream's
Docker Hub images are gone), so run `docker login ghcr.io` once per
machine; see [`docs/development.md`](docs/development.md#minio-image).

## Skill setup (desktop ingestion)

```bash
./scripts/mint-pat.sh petr@example.com 'desktop-skill'
# script pipes the JWT straight into 1Password — never to stdout
```

The skill itself lives in `skills/ticket-parser/`; symlink it into Claude
Code's skills directory once:

```bash
ln -sfn $(pwd)/skills/ticket-parser ~/.claude/skills/kulturni-prehled-ingest
```

## Testing

`just check` runs every analyzer, the docs check and every unit test;
`just test-api`, `just test-dart`, `just test-web` and `just test-scripts`
run one layer (the API tests start Postgres and MinIO with testcontainers,
so Docker must be running). There is no hosted CI: `just ci` is the gate,
and the pre-push hook asks for a docs review (`just docs-review`), then runs
`just check`. Details in
[`docs/development.md`](docs/development.md#checks).

## Production deployment

See [`infra/deploy/README.md`](./infra/deploy/README.md). Petr's own instance
runs on Proxmox without Docker and deploys with `just deploy`. To self-host on
one Docker host, TL;DR:

```bash
sh infra/deploy/setup-vm.sh        # one-shot bootstrap
# fill /opt/kp/.env, including CLOUDFLARE_TUNNEL_TOKEN for the cloudflared container
docker compose --env-file /opt/kp/.env \
               -f /opt/kp/infra/docker-compose.yml \
               -f /opt/kp/infra/compose.prod.yml \
               up -d
# Wire infra/backup/cron.example into /etc/cron.d/kp
```

For routine releases: `ssh deploy@kp-vm /opt/kp/infra/deploy/upgrade.sh`.

## Mobile release

- **Android** — a bundle signed with the Play upload key, built and released
  to the Google Play internal testing track by the Play Developer API in one
  step (`just release-android "notes"`); testers update from the Play Store. Procedure in [`docs/release.md`](docs/release.md).
- **iOS** — TestFlight Internal Testing (group `Družina`,
  auto-distribute on). Two release paths:
  - Local Mac with Xcode + App Store Connect API key
    (`infra/ios/release-local.sh`) — recipe in
    [`docs/release.md`](docs/release.md).
  - Headless from any SSH-capable workstation via the Proxmox MacOS VM
    + Apple ID app-specific password — the `ios-release-vm` skill.

## Milestones

- **M0** Repo bootstrap.
- **M1** Backend foundation — Google OAuth + JWT refresh rotation + events CRUD.
- **M2** Sync API + `change_log` + outbox apply with idempotency.
- **M3** Tickets + MinIO signed-URL flow.
- **M4** Claude skill extension + Personal Access Tokens.
- **M5** Flutter foundation — auth, agenda, offline-first sync.
- **M6** Monthly calendar, ticket viewer, outbox + conflict UI.
- **M7** Costs + year-in-review stats + PDF viewer.
- **M8** Backups, deploy scripts, error reporting, polish, **v1.0.0 GA**.
- **M9** Watchlist — shared todo list with 2-level nesting, drag reorder,
  10-second sync polling.
- **M10** UI polish round — Material 3 refresh of every screen per Figma
  (agenda, detail, calendar, watchlist, stats), hero animations between
  agenda and detail, parallax cover + device-tilt, bottom nav redesign.
- **M11** Offline-first hardening + iOS TestFlight live —
  proactive image + ticket cache after each sync, past-event GC,
  WorkManager / BGTaskScheduler 30-min background refresh; **first iOS
  TestFlight build delivered to Běla 2026-05-22**.
- **M12** Proactive recommendations — Claude Code skill suite under
  `skills/`: `kulturni-prehled` aggregator (weekly on a home-server timer,
  the only skill that emails) + per-domain expert skills that produce
  ranked candidate JSON. **Phase 1 (2026-05-23)** ships
  `klasika-expert` (5 ensemble scrapers + festival WebFetch + Spotify
  + Discogs) and `elektronika-expert`. `divadlo-expert` and `film-expert`
  are written but disabled until their preferences are filled in.

## License

[AGPL-3.0](./LICENSE) — network copyleft: if you run a modified version as a
network service, you must make the source available to its users.

## Secrets

`.env` is gitignored and kept SOPS-encrypted in the private overlay
(`private/config/env.sops`) so it syncs across machines without plaintext in
git. With the overlay cloned into `./private` and the 1Password CLI signed in,
run `./scripts/secrets-decrypt.sh` to materialize `.env` (the age private key is
fetched from 1Password), or `./scripts/secrets-edit.sh` to change it.
Prereqs: `brew install sops age`.
