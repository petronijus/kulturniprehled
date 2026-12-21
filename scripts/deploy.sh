#!/usr/bin/env bash
# Deploy to production in one go: scripts/deploy.sh [api|caddy] (or `just deploy`).
#
# Build locally and push to GHCR, install the settings on the Proxmox host, then have
# Ústředna roll the image out to its OCI container (declared in Ústředna's
# config/devices.yaml): a new container beside the running one, which stays stopped as the
# rollback. The API migrates the database when it starts. Nothing is built on a server.
# PostgreSQL and MinIO are not deployed from here (infra/deploy/README.md).
set -euo pipefail
cd "$(dirname "$0")/.."

USTREDNA="${USTREDNA_REPO:-$HOME/Documents/Dev/ustredna}"
what="${1:-api}"
[[ -x "$USTREDNA/scripts/oci-deploy.sh" ]] || {
  echo "deploy: no ustredna checkout at $USTREDNA (set USTREDNA_REPO): it rolls the image out" >&2
  exit 1
}
case "$what" in
  api)
    name=kulturniprehled
    echo "→ build + push"
    scripts/build-push.sh
    ;;
  caddy)
    name=kulturniprehled-caddy
    image="$(sed -n 's/^    image: \(.*kulturniprehled-caddy:.*\)/\1/p' infra/compose.internal-web.yml)"
    echo "→ build + push $image"
    docker build --platform linux/amd64 -t "$image" infra/caddy
    docker run --rm -e KP_INTERNAL_HOSTNAME=planner.example.org -e KP_UPSTREAM=api:8000 \
      -e CLOUDFLARE_DNS_API_TOKEN="$(printf '%040d' 0)" \
      "$image" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
    docker push "$image"
    ;;
  *) echo "usage: deploy.sh [api|caddy]" >&2; exit 2 ;;
esac

echo "→ settings"
scripts/secrets-push.sh

echo "→ roll out"
"$USTREDNA/scripts/oci-deploy.sh" "$name"
echo "deployed: $name"
