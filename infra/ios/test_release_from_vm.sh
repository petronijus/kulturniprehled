#!/usr/bin/env bash
# Tests for release-from-vm.sh's VM power management — no network, no VMs.
# Fake `ssh`, `op-cache` and `sleep` on PATH play Proxmox and the macOS VM;
# the fake ssh reads its stdin the way the real one does.
#
#   infra/ios/test_release_from_vm.sh

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/release-from-vm.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass=0
ok() { pass=$((pass + 1)); echo "ok   - $*"; }
fail_test() { echo "FAIL - $*" >&2; exit 1; }

mkdir -p "$T/bin"
cat >"$T/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
# Like the real ssh: whatever is on stdin goes to the remote command.
cat >/dev/null
cmd="${*: -1}"
echo "$cmd" >>"$STATE/ssh.log"
case "$cmd" in
  "qm status 108") echo "status: $(cat "$STATE/mac")" ;;
  "qm start 108") echo running >"$STATE/mac" ;;
  "free -g")
    echo "               total        used        free      shared  buff/cache   available"
    echo "Mem:              62          40           5           1          17          $(cat "$STATE/avail")" ;;
  *"shutdown -h now"*)
    [[ -n "${MAC_IGNORES_SHUTDOWN:-}" ]] || echo stopped >"$STATE/mac"
    exit 255 ;;
  *"grep ^version"*) echo "version: 9.9.9+1" ;;
  "cat /tmp/kp_ios_build_exit") echo 0 ;;
esac
exit 0
FAKE
printf '#!/usr/bin/env bash\necho secret\n' >"$T/bin/op-cache"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/sleep"
chmod +x "$T/bin/"*

# run <macOS VM state> <host GB available> [args...]
run() {
  export STATE="$T/state"
  rm -rf "$STATE"
  mkdir -p "$STATE"
  echo "$1" >"$STATE/mac"
  echo "$2" >"$STATE/avail"
  shift 2
  set +e
  PATH="$T/bin:$PATH" VM_STOP_TIMEOUT=30 bash "$SCRIPT" "$@" >"$STATE/out" 2>&1 </dev/null
  status=$?
  set -e
}
# Only VM 108 may ever be named in a qm command.
only_the_mac() { ! grep -E '^qm ' "$STATE/ssh.log" | grep -vq ' 108$'; }

run stopped 16
[[ $status -eq 0 ]] || fail_test "default: exit $status: $(tail -3 "$STATE/out")"
grep -q "qm start 108" "$STATE/ssh.log" || fail_test "default: macOS not started"
[[ "$(cat "$STATE/mac")" == stopped ]] || fail_test "default: macOS left running"
grep -q "sudo -S" "$STATE/ssh.log" || fail_test "default: macOS not stopped with sudo -S"
only_the_mac || fail_test "default: another VM was touched"
ok "a stopped macOS VM is started, shut down again after, and no other VM is touched"

run running 16
[[ $status -eq 0 && "$(cat "$STATE/mac")" == running ]] || fail_test "already running"
! grep -q "free -g" "$STATE/ssh.log" || fail_test "already running: memory checked anyway"
ok "a macOS VM that was already up stays up"

run stopped 16 --keep-mac
[[ $status -eq 0 && "$(cat "$STATE/mac")" == running ]] || fail_test "--keep-mac"
ok "--keep-mac leaves the macOS VM up"

run running 16 --stop-mac
[[ $status -eq 0 && "$(cat "$STATE/mac")" == stopped ]] || fail_test "--stop-mac"
ok "--stop-mac shuts it down even if it was up"

run stopped 6
[[ $status -ne 0 ]] || fail_test "low memory must fail"
! grep -q "qm start" "$STATE/ssh.log" || fail_test "low memory: a VM was started"
grep -q "6 GB available" "$STATE/out" || fail_test "low memory: no message"
only_the_mac || fail_test "low memory: another VM was touched"
ok "with too little host memory nothing is started or stopped"

run running 16 --no-vm
[[ $status -eq 0 ]] || fail_test "--no-vm: exit $status"
! grep -q "^qm " "$STATE/ssh.log" || fail_test "--no-vm: VM power touched"
ok "--no-vm leaves VM power alone"

MAC_IGNORES_SHUTDOWN=1 run stopped 16
unset MAC_IGNORES_SHUTDOWN
[[ $status -ne 0 ]] || fail_test "a VM that never stops must fail the run"
grep -q "did not stop within" "$STATE/out" || fail_test "stuck VM: no message"
ok "a VM that never stops fails loudly instead of waiting forever"

run stopped 16 --bogus
[[ $status -ne 0 ]] || fail_test "an unknown argument must fail"
ok "an unknown argument fails"

echo "all $pass passed"
