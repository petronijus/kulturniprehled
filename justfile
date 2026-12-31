# Kulturní Přehled task runner — https://just.systems. `just` lists the recipes.
# The fast lane (`just check`) is what the pre-push hook runs; the Claude Code
# Stop hook runs its affected part (`just check-affected`); `just ci` is the
# full gate before a change counts as done.
# There is no hosted CI: these recipes are the CI, run on the Linux desktop
# (everything except iOS) or the MacBook (all lanes).

set shell := ["bash", "-euo", "pipefail", "-c"]

mobile := "apps/mobile"
api := "apps/api"
web := "apps/api/web"

# One ruff for every Python file: the version locked in apps/api/uv.lock.
ruff := "uv run --quiet --frozen --project apps/api ruff"

# List the recipes
default:
    @just --list --unsorted

# ── setup ────────────────────────────────────────────────────────────────

# One-time setup of a clone on a new machine (idempotent)
setup: doctor
    lefthook install
    cd {{mobile}} && flutter pub get
    cd {{api}} && uv sync --frozen
    cd {{web}} && npm ci

# Check this machine against the pinned toolchain
doctor:
    tools/dev/doctor.sh

# ── fast lane (~1 min, no device, no app build) ──────────────────────────

# Formatting, static analysis, the docs check and every unit test that needs no build
check: fmt-check lint lint-docs test-dart test-api test-web test-scripts

# The Stop hook's lane, tools/dev/check-affected.sh; pre-push still runs the whole `just check`.

# The fast lane narrowed to the units changed since the last tree that passed it (the Stop hook's check)
check-affected:
    tools/dev/check-affected.sh

# Format every source file in place
fmt: _web-deps
    tools/dev/format.sh --all

# Fail if any source file is not formatted
fmt-check: _web-deps
    tools/dev/format.sh --check --all

# Static analysis on every layer
lint: lint-dart lint-py lint-web lint-shell

# Dart analyzer, infos and warnings fatal
lint-dart:
    cd {{mobile}} && flutter analyze --fatal-infos --fatal-warnings

# ruff on all Python (apps/api/pyproject.toml, else ruff.toml) and mypy --strict on the API
lint-py:
    {{ruff}} check --quiet .
    cd {{api}} && uv run --quiet --frozen mypy src/kp_api

# Biome and tsc on the season-planner SPA
lint-web: _web-deps
    cd {{web}} && npm run --silent check

# shellcheck on every tracked shell script
lint-shell:
    git ls-files -z '*.sh' | xargs -0 shellcheck

# Docs name only recipes, files, headings and imports that exist
lint-docs:
    tools/dev/docs-check.py

# The docs agent goes through every change since its last review (the pre-push hook asks for it)
docs-review:
    tools/dev/docs-review.py run

# Dart widget and unit tests
test-dart:
    cd {{mobile}} && flutter test

# Agenda scroll benchmark on an Android device or emulator (profile build);
# frame timings land in apps/mobile/build/agenda_*.json. Use a physical phone
# for absolute numbers — an emulator only compares before/after. Android only:
# an iOS profile build shares the TestFlight app's bundle id and would
# replace it.
perf-agenda device:
    @adb devices | awk 'NR > 1 && $2 == "device" { print $1 }' | grep -qxF '{{device}}' \
        || { echo "perf-agenda: '{{device}}' is not a connected Android device (adb devices)" >&2; exit 1; }
    cd {{mobile}} && flutter drive --profile --no-dds -d {{device}} \
        --driver=test_driver/perf_driver.dart \
        --target=integration_test/agenda_scroll_perf_test.dart

# API tests against real Postgres and MinIO (testcontainers)
test-api: _docker
    cd {{api}} && uv run --quiet --frozen pytest -q

# Vitest on the planner's domain logic
test-web: _web-deps
    cd {{web}} && npm run --silent test

# Stdlib tests of the skill, claudebox and dev-tool scripts (they run without pytest there)
test-scripts:
    cd skills/kulturni-sezona/bin && python3 test_kp_validate.py
    python3 skills/lib/test_kp_fetch.py
    python3 skills/lib/test_kp_token.py
    python3 skills/lib/test_spotify_web.py
    python3 skills/klasika-expert/ensembles/lib/test_prague_time.py
    python3 skills/klasika-expert/ensembles/lib/test_ceska_filharmonie.py
    python3 skills/ticket-parser/bin/test_pdf_pages.py
    python3 tools/dev/test_pii_scan.py
    python3 scripts/test_play.py
    python3 infra/claudebox/test_seat_watch.py
    python3 infra/claudebox/test_session_settings.py
    bash infra/claudebox/test_lib.sh
    bash infra/ios/test_release_from_vm.sh

# ── full gate ────────────────────────────────────────────────────────────

# Everything: the fast lane plus every build (iOS only on macOS, skipped loudly elsewhere)
ci: check build-android build-web build-api
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ "$(uname)" == Darwin ]]; then
      just build-ios
    else
      echo "ci: iOS lane (build-ios) SKIPPED on $(uname) — run it on the MacBook or the MacOS VM." >&2
    fi

# Debug APK (Gradle, AGP, every plugin's Android code)
build-android:
    cd {{mobile}} && flutter build apk --debug

# Unsigned iOS device build (CocoaPods, every plugin's iOS code)
build-ios: _macos
    cd {{mobile}} && flutter build ios --debug --no-codesign

# Production bundle of the planner SPA (tsc + vite)
build-web: _web-deps
    cd {{web}} && npm run --silent build

# Signed release bundle for Google Play (upload key and OAuth client ID from 1Password)
build-aab:
    #!/usr/bin/env bash
    set -euo pipefail
    # The real API host stays out of this public repo: the environment or the
    # private overlay supplies it.
    if [[ -z "${KP_API_BASE:-}" ]]; then
      conf=private/config/mobile-release.conf
      [[ -f "$conf" ]] || { echo "build-aab: set KP_API_BASE or clone the private overlay ($conf is missing)" >&2; exit 1; }
      # shellcheck source=/dev/null
      source "$conf"
    fi
    account="${OP_ACCOUNT:-my}"
    key="op://Personal/Kulturni Prehled Android upload key"
    dir="$(mktemp -d "${TMPDIR:-/tmp}/kp-upload.XXXXXX")"
    trap 'rm -rf "$dir"' EXIT
    op read --account "$account" --out-file "$dir/upload.jks" "$key/keystore file" >/dev/null
    export KP_UPLOAD_KEYSTORE="$dir/upload.jks"
    KP_UPLOAD_STORE_PASSWORD="$(op read --account "$account" "$key/store password")"
    KP_UPLOAD_KEY_PASSWORD="$(op read --account "$account" "$key/key password")"
    KP_UPLOAD_KEY_ALIAS="$(op read --account "$account" "$key/key alias")"
    export KP_UPLOAD_STORE_PASSWORD KP_UPLOAD_KEY_PASSWORD KP_UPLOAD_KEY_ALIAS
    client_id="$(op read --account "$account" "op://API/Kulturni prehled google Web OAuth client/client ID")"
    cd {{mobile}}
    flutter build appbundle --release \
      --dart-define=KP_API_BASE="$KP_API_BASE" \
      --dart-define=KP_GOOGLE_OAUTH_SERVER_CLIENT_ID="$client_id"
    aab=build/app/outputs/bundle/release/app-release.aab
    signer="$(keytool -printcert -jarfile "$aab" | sed -n 's/^Owner: //p' | head -1)"
    [[ "$signer" == "CN=Kulturni Prehled upload, O=Bastla, C=CZ" ]] || { echo "build-aab: unexpected signer: $signer" >&2; exit 1; }
    echo "signed by: $signer"
    echo "upload:    {{mobile}}/$aab"

# Build the Play bundle and release it to a testing track (default internal): just release-android "notes"
release-android notes="" track="internal": build-aab
    scripts/play.py upload {{mobile}}/build/app/outputs/bundle/release/app-release.aab --track {{track}} --notes {{quote(notes)}}

# What each Play testing track serves now (read-only)
play-tracks:
    scripts/play.py tracks

# Deploy to production: the API and planner, or `just deploy caddy`
deploy what="api":
    scripts/deploy.sh {{what}}

# The API image exactly as scripts/build-push.sh builds it, tagged locally only
# and then started against a throwaway Postgres + MinIO to prove it serves requests
build-api: _docker
    docker build --quiet -t kulturniprehled-api:ci -f {{api}}/Dockerfile {{api}}
    scripts/smoke-api-image.sh kulturniprehled-api:ci

# ── everyday ─────────────────────────────────────────────────────────────

# Run the app on a device or simulator (flutter run arguments pass through)
run *args:
    cd {{mobile}} && flutter run {{args}}

# Start the dev stack (Postgres, MinIO, API) from infra/docker-compose.yml
dev-up: _env
    docker compose --env-file .env -f infra/docker-compose.yml up -d

# Stop the dev stack (volumes are kept)
dev-down:
    docker compose --env-file .env -f infra/docker-compose.yml down

# Materialise .env from the private overlay (SOPS + age key from 1Password)
secrets-decrypt:
    scripts/secrets-decrypt.sh

# Delete build output (Flutter, the SPA bundle)
clean:
    cd {{mobile}} && flutter clean
    rm -rf {{web}}/dist

# ── guards (private; fail with the fix) ──────────────────────────────────

_docker:
    @docker info >/dev/null 2>&1 || { echo "Docker is not running: start it (Linux: sudo systemctl start docker; macOS: the Docker app)" >&2; exit 1; }

_web-deps:
    @[[ -x {{web}}/node_modules/.bin/biome ]] || { echo "{{web}}/node_modules is missing: run \`just setup\` (or \`cd {{web}} && npm ci\`)" >&2; exit 1; }

_env:
    @[[ -f .env ]] || { echo ".env is missing: run \`just secrets-decrypt\` (needs the private overlay and 1Password)" >&2; exit 1; }

_macos:
    @[[ "$(uname)" == Darwin ]] || { echo "this recipe needs macOS and Xcode" >&2; exit 1; }
