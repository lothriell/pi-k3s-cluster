#!/bin/bash
# known-hosts-watch.sh — tripwire for hostless lines in ~/.ssh/known_hosts (macOS).
#
# Something on the Air appends lines with an EMPTY host field (" ssh-ed25519 <the Air's own host key>")
# — 7 of them between 2026-10-29 and 11-27 — which makes podman's Go ssh client refuse the whole file
# ("knownhosts: missing key type pattern") so `podman build` can't reach its VM. OpenSSH always writes a
# host, so the writer is probably a Go program (knownhosts.Line with an empty address list). Not found
# by static search (pipeline/todo.md, 2026-12-03).
#
# Run by launchd (~/Library/LaunchAgents/com.homielab.known-hosts-watch.plist, WatchPaths on the file).
# On every change: if hostless lines exist, log WHO was around (lsof on the file, processes started in
# the last 3 min, anything ssh/keyscan/podman/go-ish) to ~/Library/Logs/known-hosts-watch.log, then
# strip ONLY those lines (atomic rewrite, mode kept). Quiet when the file is clean, so its own rewrite
# re-triggering the agent is a no-op.
#
# Install:   make known-hosts-watch-install   (fills __REPO__/__HOME__ in scripts/launchd/com.homielab.known-hosts-watch.plist)
# Remove:    launchctl unload -w ~/Library/LaunchAgents/com.homielab.known-hosts-watch.plist && rm ~/Library/LaunchAgents/com.homielab.known-hosts-watch.plist
set -u
KH="$HOME/.ssh/known_hosts"
LOG="$HOME/Library/Logs/known-hosts-watch.log"
GREP=/usr/bin/grep   # the interactive grep is a ugrep alias; launchd has no aliases, but be explicit

[ -f "$KH" ] || exit 0
n=$($GREP -c '^[[:space:]]' "$KH")
[ "$n" -gt 0 ] || exit 0

{
  echo "===== $(date '+%F %T %Z') — $n hostless line(s) in $KH"
  $GREP -n '^[[:space:]]' "$KH" | cut -c1-90
  echo "-- last 6 lines of the file (context: what was appended with them)"
  tail -n 6 "$KH" | cut -c1-90 | sed 's/^/   /'
  echo "-- lsof on the file (writer still holding it?)"
  /usr/sbin/lsof "$KH" 2>/dev/null || echo "   (none)"
  echo "-- processes started in the last 180 s"
  ps -axo pid=,ppid=,etime=,user=,command= | awk '{
      split($3, t, "[-:]"); n = length(t)
      s = t[n] + (n > 1 ? t[n-1] * 60 : 0) + (n > 2 ? t[n-2] * 3600 : 0) + (n > 3 ? t[n-3] * 86400 : 0)
      if (s <= 180) print "   " substr($0, 1, 220) }'
  echo "-- ssh / keyscan / podman / tailscale / ansible / go-ish processes"
  ps -axo pid=,ppid=,etime=,user=,command= | $GREP -iE 'ssh|keyscan|podman|gvproxy|tailscale|ansible|/go/|rclone|gh |terraform|kubectl' \
    | $GREP -v "$GREP" | cut -c1-220 | sed 's/^/   /'
} >> "$LOG" 2>&1

tmp=$(mktemp "$HOME/.ssh/.known_hosts.watch.XXXXXX") || exit 1
if $GREP -v '^[[:space:]]' "$KH" > "$tmp"; then
  chmod "$(stat -f %Lp "$KH")" "$tmp" && mv -f "$tmp" "$KH" \
    && echo "-- stripped $n line(s); $(wc -l < "$KH" | tr -d ' ') lines remain" >> "$LOG"
else
  rm -f "$tmp"; echo "-- strip FAILED, file left as is" >> "$LOG"
fi
