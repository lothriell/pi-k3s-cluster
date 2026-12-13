#!/usr/bin/env bash
# when-games-empty.sh — wait until no players are online on any AMP game instance, then run a command.
#
#   scripts/when-games-empty.sh [-c CHECKS] [-i INTERVAL_S] [-t TIMEOUT_S] -- COMMAND...
#
# Polls Prometheus' sum(amp_instance_active_users) (amp-exporter) through kubectl exec, so it needs
# only kubectl. Runs COMMAND once the sum has been 0 for CHECKS consecutive polls (default 2 × 120 s,
# so a player relogging doesn't count as empty). Gives up after TIMEOUT_S (default 12 h) with exit 3
# WITHOUT running COMMAND. An unreadable metric counts as "not empty".
#
# Typical (long, so on the macmini — the Air sleeps):
#   scripts/on-macmini.sh -n g01-update -- scripts/when-games-empty.sh -- \
#     ansible-playbook ansible/playbooks/80-upgrade-packages.yml --limit ubuntu-g-01
#
# Added 2026-11-29: ubuntu-g-01's apt round (libsystemd0 → needrestart may bounce docker = the
# Valheim server) and the pve-1 reboot window both had to wait for 3 players to log off.
set -uo pipefail
checks=2; interval=120; timeout=43200
while getopts "c:i:t:" o; do
  case "$o" in c) checks=$OPTARG ;; i) interval=$OPTARG ;; t) timeout=$OPTARG ;; *) exit 2 ;; esac
done
shift $((OPTIND - 1)); [[ "${1:-}" == "--" ]] && shift
(( $# )) || { echo "usage: $0 [-c CHECKS] [-i INTERVAL_S] [-t TIMEOUT_S] -- COMMAND..." >&2; exit 2; }

players() {
  kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
    wget -qO- 'http://localhost:9090/api/v1/query?query=sum(amp_instance_active_users)' 2>/dev/null |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(int(float(r[0]["value"][1])) if r else -1)' 2>/dev/null ||
    echo -1
}

start=$(date +%s); streak=0
while :; do
  n=$(players)
  if [[ "$n" == "0" ]]; then streak=$((streak + 1)); else streak=0; fi
  echo "$(date +%T) players=$n empty_streak=$streak/$checks"
  (( streak >= checks )) && break
  if (( $(date +%s) - start > timeout )); then
    echo "$(date +%T) gave up after ${timeout}s — NOT running: $*"; exit 3
  fi
  sleep "$interval"
done
echo "$(date +%T) games empty → running: $*"
exec "$@"
