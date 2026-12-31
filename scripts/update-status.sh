#!/usr/bin/env bash
# update-status.sh — fleet OS update status: pending packages, security count, reboot needed.
#
#   scripts/update-status.sh            (also section 5 of scripts/alerts-digest.sh / `make update-status`)
#
# Read-only and quick (one parallel ansible ad-hoc, 8 s connect timeout):
#   * Debian/Ubuntu/Raspberry Pi OS/Proxmox: simulated `apt-get -s dist-upgrade` from the host's EXISTING
#     package lists — no `apt-get update` (that's a write and slow); the lists' age is printed instead so
#     stale data is visible. Security = origin contains "-security". Ubuntu phased updates that apt
#     defers on this host are not counted as pending, only shown as "N phased" (2026-12-02: gm-01's
#     openssl at 20 % phasing showed as 2 pending after a full round).
#   * Arch/CachyOS/Omarchy: sync a throw-away copy of the sync DBs (`pacman -Sy --dbpath <tmp>`) so the
#     real DB is never touched (no partial-upgrade risk), then `pacman -Qu` against it. Omarchy hosts
#     report against their pinned stable mirror, which is what `omarchy update` would install.
#     The temp dir must be 755: pacman downloads as user alpm (DownloadUser). With mktemp's 700 the
#     sync failed silently and every Arch host showed 0 updates (fixed 2026-12-29). A failed sync
#     now shows as "probe failed".
#   * Reboot needed: /var/run/reboot-required, OR the newest installed kernel ≠ the running one
#     (Raspberry Pi OS and Arch never set the flag for kernels).
# Hosts that are offline (desktops, laptops) show as unreachable — expected, not an error.
#
# Added 2026-11-29: "check for updates" was asked by hand several times in one session.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PROBE='
if command -v apt-get >/dev/null 2>&1; then
  sim=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep -E "^Inst [^ ]+ \\[")
  up=$(printf "%s" "$sim" | grep -c "^Inst")
  sec=$(printf "%s" "$sim" | grep -c -- "-security")
  ph=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | sed -n "/deferred due to phasing/,/^[^ ]/p" | grep "^ " | wc -w)
  lists=$(find /var/lib/apt/lists -maxdepth 1 -name "*Release" -printf "%T@\n" 2>/dev/null | sort -n | tail -1)
  age=$(( ( $(date +%s) - ${lists%.*} ) / 3600 ))
  if [ -d /boot/firmware ] && ls /boot/firmware/kernel*.img >/dev/null 2>&1; then
    newest=$(ls -1 /lib/modules | grep -- "$(uname -r | sed "s/^[0-9.]*+//")" | sort -V | tail -1)
  else
    newest=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed "s/.*vmlinuz-//" | sort -V | tail -1)
  fi
  rb=no; [ -f /var/run/reboot-required ] && rb=yes
  [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ] && rb="yes(kernel $newest)"
  echo "UPD apt $up $sec ${age}h $ph $rb"
elif command -v pacman >/dev/null 2>&1; then
  D=$(mktemp -d); chmod 755 "$D"; ln -s /var/lib/pacman/local "$D/local"
  pacman -Sy --dbpath "$D" --logfile /dev/null >/dev/null 2>&1 || { rm -rf "$D"; exit 1; }
  up=$(pacman -Qu --dbpath "$D" 2>/dev/null | wc -l); rm -rf "$D"
  rb=no; [ -d "/usr/lib/modules/$(uname -r)" ] || rb="yes(kernel)"
  echo "UPD pacman $up - 0h 0 $rb"
fi'

OUT=$(ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_LOAD_CALLBACK_PLUGINS=0 \
      ansible 'all:!macos_nodes' -b -f 30 -T 8 -o -m shell -a "$PROBE" 2>/dev/null)

OUT="$OUT" python3 - <<'PYEOF'
import os, re
ok, todo, down = [], [], []
for line in os.environ["OUT"].splitlines():
    host = line.split(" | ")[0].strip()
    if not host or host.startswith("["): continue
    m = re.search(r"UPD (\S+) (\d+) (\S+) (\S+) (\d+) (.+?)(?:\\n|$)", line)
    if not m:
        if "UNREACHABLE" in line: down.append(host)
        elif "FAILED" in line: todo.append(f"  {host:16} probe failed")
        continue
    pm, up, sec, age, ph, rb = m.groups(); up = int(up); ph = int(ph)
    rb = rb.strip()
    if up == 0 and rb == "no":
        ok.append(host + (f"({ph} phased)" if ph else "")); continue
    bits = []
    if up: bits.append(f"{up} pkgs" + (f" ({sec} security)" if pm == "apt" else ""))
    if ph: bits.append(f"{ph} phased (deferred by apt)")
    if rb != "no": bits.append("REBOOT " + rb[3:].strip("()") if rb.startswith("yes(") else "REBOOT")
    stale = pm == "apt" and int(age[:-1]) > 48
    todo.append(f"  {host:16} {' · '.join(bits)}" + (f"  [apt lists {age} old]" if stale else ""))
for t in sorted(set(todo)): print(t)
if ok: print(f"  up to date ({len(ok)}): {' '.join(sorted(ok))}")
if down: print(f"  unreachable ({len(down)}): {' '.join(sorted(down))}")
if not (ok or todo or down): print("  (ansible returned nothing)")
PYEOF
