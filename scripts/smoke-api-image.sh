#!/usr/bin/env bash
# Start a built API image against a throwaway Postgres + MinIO stack and check
# that it actually serves requests, before anything ships it.
#
# `docker build` succeeding says nothing about whether the app starts: on
# 2026-12-04 an image that built fine answered every request with a 500
# (a dependency resolved at build time, not from uv.lock). `just ci` and
# scripts/build-push.sh both run this, so a broken image never reaches GHCR.
#
# Usage: scripts/smoke-api-image.sh <image-ref>
#   e.g. scripts/smoke-api-image.sh kulturniprehled-api:ci
#
# Uses infra/docker-compose.yml with .env.example values under its own compose
# project name and free host ports; everything (containers, volumes, network)
# is removed again on exit. Never touches the dev stack.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${1:?usage: smoke-api-image.sh <image-ref>}"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
    echo "✗ image $IMAGE not found locally" >&2
    exit 1
}

free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

PROJECT="kp-smoke-$$"
WORK="$(mktemp -d)"
cleanup() {
    status=$?
    if [[ $status -ne 0 ]]; then
        echo "── api logs ──" >&2
        docker compose -p "$PROJECT" --env-file "$WORK/env" -f infra/docker-compose.yml \
            -f "$WORK/override.yml" logs --no-color --tail 60 api >&2 2>/dev/null || true
    fi
    docker compose -p "$PROJECT" --env-file "$WORK/env" -f infra/docker-compose.yml \
        -f "$WORK/override.yml" down -v --remove-orphans >/dev/null 2>&1 || true
    rm -rf "$WORK"
    exit $status
}
trap cleanup EXIT

API_PORT="$(free_port)"
{
    # Empty template values (`KEY=`) are left out so the app's own defaults
    # apply; an empty string is not a valid boolean or URL to the settings.
    grep -vE '^(POSTGRES_HOST_PORT|MINIO_HOST_PORT|MINIO_CONSOLE_HOST_PORT|API_HOST_PORT)=|^[A-Z0-9_]+=$' .env.example
    echo "POSTGRES_HOST_PORT=$(free_port)"
    echo "MINIO_HOST_PORT=$(free_port)"
    echo "MINIO_CONSOLE_HOST_PORT=$(free_port)"
    echo "API_HOST_PORT=$API_PORT"
} >"$WORK/env"

cat >"$WORK/override.yml" <<EOF
services:
  api:
    image: ${IMAGE}
    pull_policy: never
EOF

echo "→ smoke-testing $IMAGE (compose project $PROJECT)"
docker compose -p "$PROJECT" --env-file "$WORK/env" -f infra/docker-compose.yml \
    -f "$WORK/override.yml" up -d --no-build --wait --wait-timeout 180 api >/dev/null

base="http://127.0.0.1:${API_PORT}"
health="$(curl -fsS "$base/healthz")"
[[ "$health" == *'"status":"ok"'* ]] || {
    echo "✗ /healthz answered: $health" >&2
    exit 1
}
# An authenticated route without credentials must be refused cleanly (401),
# which runs the request through routing, dependencies and error handling.
code="$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/events")"
[[ "$code" == "401" ]] || {
    echo "✗ GET /v1/events without a token answered $code, expected 401" >&2
    exit 1
}
echo "✓ $IMAGE serves requests (/healthz ok, unauthenticated /v1/events → 401)"
