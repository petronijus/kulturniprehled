#!/usr/bin/env bash
# Decrypt the production settings (private/config/env.prod.sops) on this machine and install
# them on the Proxmox host, one file per container, each with only what that container needs.
# Ústředna reads them at every deploy (`env_file` in its config/devices.yaml, proxmox.oci):
#
#   /etc/oci-config/kulturniprehled/kulturniprehled.env               the API
#   /etc/oci-config/kulturniprehled-db/kulturniprehled-db.env         PostgreSQL
#   /etc/oci-config/kulturniprehled-minio/kulturniprehled-minio.env   MinIO (tickets)
#   /etc/oci-config/kulturniprehled-caddy/kulturniprehled-caddy.env   HTTPS for the planner
#
#   scripts/secrets-push.sh [--check]    --check compares only and changes nothing
#
# The API's list of settings and their defaults is the `api` service of
# infra/docker-compose.yml, resolved by compose itself, so a new setting is added there once.
# Addresses of the other containers are declared in Ústředna, which wins over these files.
#
# The age key opens every dev repo, so it never goes to the host; the host gets plaintext
# over SSH (root, 0600). The version before stays as .prev. A running container keeps the
# settings it started with until its next deploy. Prints which files changed, never a value.
set -euo pipefail
cd "$(dirname "$0")/.."

CONF="private/config/deploy.conf" # KP_PROXMOX=user@host
# shellcheck source=/dev/null
[ -z "${KP_PROXMOX:-}" ] && [ -f "$CONF" ] && . "$CONF"
PVE="${KP_PROXMOX:?set it to user@host of the Proxmox server, or put it in $CONF}"
ENC="private/config/env.prod.sops"
KEY_ITEM="SOPS age key (dev repos)"
check=0
case "${1:-}" in
  "") ;;
  --check) check=1 ;;
  *) echo "usage: secrets-push.sh [--check]" >&2; exit 2 ;;
esac

for tool in sops op docker python3; do
  command -v "$tool" >/dev/null || { echo "secrets-push: $tool is missing" >&2; exit 1; }
done
[ -f "$ENC" ] || { echo "secrets-push: $ENC missing; clone the private overlay into ./private" >&2; exit 1; }

# --account is required: with two accounts, op "succeeds" with nothing.
key="$(op document get "$KEY_ITEM" --account "${OP_ACCOUNT:-my}" 2>/dev/null | grep '^AGE-SECRET-KEY')" \
  || { echo "secrets-push: cannot read '$KEY_ITEM' from 1Password (op signed in?)" >&2; exit 1; }

tmp="$(mktemp -d)"
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT
umask 077
SOPS_AGE_KEY="$key" sops -d --input-type binary --output-type binary "$ENC" >"$tmp/prod.env"
[ -s "$tmp/prod.env" ] || { echo "secrets-push: nothing decrypted; not touching the host" >&2; exit 1; }

# env -i: a variable exported in this shell would win over the file.
env -i PATH="$PATH" HOME="$HOME" docker compose --env-file "$tmp/prod.env" \
  -f infra/docker-compose.yml -f infra/compose.internal-web.yml config --format json >"$tmp/stack.json"

python3 - "$tmp" <<'PY'
import json, pathlib, sys

tmp = pathlib.Path(sys.argv[1])
services = json.loads((tmp / "stack.json").read_text())["services"]
names = {"api": "", "postgres": "-db", "minio": "-minio", "caddy": "-caddy"}
# Where the other containers are is Ústředna's to say.
elsewhere = {"POSTGRES_HOST", "MINIO_ENDPOINT", "KP_UPSTREAM"}
for service, suffix in names.items():
    env = {k: "" if v is None else str(v) for k, v in services[service]["environment"].items()}
    env = {k: v for k, v in env.items() if k not in elsewhere}
    broken = [k for k, v in env.items() if "\n" in v or v != v.strip() or v[:1] in ("'", '"')]
    if broken:
        sys.exit(f"secrets-push: {service}: {broken} cannot be written as one KEY=VALUE line")
    lines = "".join(f"{k}={v}\n" for k, v in sorted(env.items()))
    (tmp / f"kulturniprehled{suffix}.env").write_text(lines)
PY

changed=0
for name in kulturniprehled kulturniprehled-db kulturniprehled-minio kulturniprehled-caddy; do
  file="/etc/oci-config/$name/$name.env"
  if ssh -o BatchMode=yes "$PVE" "cat $file 2>/dev/null || true" | cmp -s - "$tmp/$name.env"; then
    echo "unchanged $name"
    continue
  fi
  echo "changed   $name"
  changed=1
  [ "$check" = 1 ] && continue
  ssh -o BatchMode=yes "$PVE" "
    set -e
    umask 077
    install -d -m 755 /etc/oci-config/$name
    cat > $file.new
    [ -s $file.new ]
    if [ -f $file ]; then cp -p $file $file.prev; fi
    mv $file.new $file
  " <"$tmp/$name.env"
done
[ "$check" = 0 ] || [ "$changed" = 0 ]
