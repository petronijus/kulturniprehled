---
name: ios-release-vm
description: Build and release Kulturní Přehled iOS to TestFlight via the Proxmox macOS VM (server-mac). Handles VM power management, code signing, IPA build, and App Store Connect upload. Run from any machine with SSH + 1Password CLI.
---

## Task

Build the iOS IPA on the Proxmox macOS VM and upload to App Store Connect
for TestFlight distribution. The Družina internal testing group auto-
distributes to Běla — no manual App Store Connect clicks needed.

**No VM swap (since 2026-12-04).** The macOS VM is 8 GB and runs next to
the other guests; the Windows VM is not involved and no other VM is ever
touched. Start 108 only when the host has **≥ 10 GB available**; with less,
stop and tell the user — freeing memory is their call. Leave 108 as found:
shut it down at the end if this run started it.

### 0. Pre-flight

Confirm the version in `apps/mobile/pubspec.yaml` is bumped and pushed
to `origin/main`. If not, bump it now (increment the `+N` build number
at minimum) and push.

### 1. VM power management

```bash
ssh root@192.0.2.100 'qm status 108; free -g | head -2'
```

- If macOS VM (108) is already running → skip to step 2 (and leave it
  running at the end).
- Otherwise check `available` in `free -g` (≥ 10 GB), then start it:

```bash
ssh root@192.0.2.100 'qm start 108'
# Ignore kvm CPU feature warnings — normal for Hackintosh VM.
# VM boots with OpenCore 1.0.7, 5s timeout, auto-login.
# Wait ~90-120s for SSH:
# ssh petronijus@192.0.2.154 'echo ok'
```

### 2. Pull latest code on VM

```bash
ssh petronijus@192.0.2.154 'bash -lc "
  cd ~/Documents/Dev/kulturniprehled && \
  git checkout main && git pull --ff-only && \
  grep ^version: apps/mobile/pubspec.yaml
"'
```

If there are local changes blocking pull, stash them:
`git stash && git pull --ff-only`.

### 3. Unlock keychain

```bash
MAC_PW=$(op-cache "sudo server-mac" password)
ssh petronijus@192.0.2.154 "
  security unlock-keychain -p '$MAC_PW' ~/Library/Keychains/login.keychain-db && \
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
    -k '$MAC_PW' ~/Library/Keychains/login.keychain-db >/dev/null 2>&1
"
```

### 4. Build IPA (via GUI session)

**Critical:** `codesign` from SSH fails with `errSecInternalComponent` on
macOS 26 VMs. The build MUST run in the GUI/Aqua session via `osascript`.

```bash
GOOG_CLIENT_ID=$(op-cache "Kulturni prehled google Web OAuth client" "client ID")
```

Write a build script to the VM and launch it via osascript:

```bash
ssh petronijus@192.0.2.154 "cat > /tmp/kp_ios_build.sh << 'SCRIPT'
#!/bin/bash
export PATH=\"/usr/local/share/flutter/bin:/usr/local/bin:\$PATH\"
export HOME=/Users/petronijus
security unlock-keychain -p \"$MAC_PW\" ~/Library/Keychains/login.keychain-db
cd ~/Documents/Dev/kulturniprehled/apps/mobile
flutter build ipa --release \
  --export-options-plist=ios/ExportOptions.plist \
  --dart-define=KP_API_BASE=https://kulturniprehled.example.com \
  --dart-define=KP_GOOGLE_OAUTH_SERVER_CLIENT_ID=$GOOG_CLIENT_ID \
  > /tmp/kp_ios_build.log 2>&1
echo \"\$?\" > /tmp/kp_ios_build_exit
SCRIPT
chmod +x /tmp/kp_ios_build.sh"

ssh petronijus@192.0.2.154 "rm -f /tmp/kp_ios_build_exit && \
  osascript -e 'do shell script \"/tmp/kp_ios_build.sh &\"'"
```

Poll for completion (takes 3-5 minutes):

```bash
# Check: ssh petronijus@192.0.2.154 'cat /tmp/kp_ios_build_exit 2>/dev/null'
# When file exists: 0 = success, anything else = failure
# On failure: ssh petronijus@192.0.2.154 'tail -30 /tmp/kp_ios_build.log'
```

Unset secrets after build: `unset MAC_PW GOOG_CLIENT_ID`.

### 5. Upload to App Store Connect

```bash
ALTOOL_PW=$(op-cache "Kulturni prehled Apple ID app-specific password" credential)

ssh petronijus@192.0.2.154 "bash -lc '
  cd ~/Documents/Dev/kulturniprehled/apps/mobile && \
  xcrun altool --upload-app \
    -f \"build/ios/ipa/Kulturni Prehled.ipa\" \
    -t ios \
    -u petronijus@example.com \
    -p \"$ALTOOL_PW\"
'"
unset ALTOOL_PW
```

Expect `UPLOAD SUCCEEDED`. ASC processes the build in ~5-15 min, then
Družina auto-distributes to TestFlight.

### 6. Shut the VM down again (if this run started it)

```bash
# SSH sudo shutdown is the ONLY reliable way to stop this VM — `qm shutdown 108`
# (ACPI) always times out, macOS has no guest agent. NOPASSWD sudo works;
# the op-cache pipe is a belt-and-braces fallback (sudo -S reads stdin).
op-cache "sudo server-mac" password | \
  ssh petronijus@192.0.2.154 'sudo -S -p "" shutdown -h now' 2>/dev/null || true

# Verify it actually stopped; hard-stop as fallback (fine for a release VM).
for i in $(seq 1 18); do
  ssh root@192.0.2.100 'qm status 108' | grep -q stopped && break
  sleep 5
done
ssh root@192.0.2.100 'qm status 108 | grep -q stopped || qm stop 108'
```

Skip this when 108 was already running before the release or the user
wants it kept up. Never start or stop any other VM.

### 7. Report

Tell the user (in Czech):
- Version uploaded
- That Běla gets it automatically via TestFlight Družina group
- Smoke test reminder: TestFlight → Kulturní Přehled → Update

## Reference

- VM: `192.0.2.154` (macOS 26.5, OpenCore 1.0.7, Flutter 3.47.5 since 2026-09-29)
- Proxmox: `root@192.0.2.100` (VM 108 = macOS, 8 GB; no other VM is touched)
- Signing: manual, `Apple Distribution: Petr Parkan Janda (YOURTEAMID)`,
  profile `KP Distribution`
- Shell script version: `infra/ios/release-from-vm.sh` — starts 108 after
  the memory check and shuts it down again if it started it; `--keep-mac`
  leaves it up, `--stop-mac` stops it even if it was up, `--no-vm` skips VM
  power management; tested by `infra/ios/test_release_from_vm.sh`
