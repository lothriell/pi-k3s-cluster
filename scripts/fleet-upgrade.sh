#!/usr/bin/env bash
# Fleet patch run (playbook 80) with the controller's Ansible refreshed FIRST.
#
# A running ansible-playbook cannot survive brew replacing its own files (2026-12-06:
# cryptography upgrade dragged ansible along as a dependent → "Unknown profile name"
# on every later task). So step 1 happens here, before the playbook starts: upgrade
# ansible + its installed brew dependencies on THIS Mac. The playbook then runs on the
# new version; its Phase 0 does the same for the other Mac, and Phase 5 holds this
# Mac's ansible closure (already current) while upgrading everything else.
#
#   scripts/fleet-upgrade.sh [ansible-playbook args…]     e.g. --limit '!minisforum-c'
#   make fleet-upgrade ARGS="--limit '!minisforum-c'"
#   make on-macmini CMD="make fleet-upgrade"              (long runs: survives Air lid-close)
set -euo pipefail
cd "$(dirname "$0")/.."

if command -v brew >/dev/null 2>&1; then
  echo "== step 1: refresh this controller's Ansible (brew)"
  brew update --quiet
  closure=$( { echo ansible; brew deps --installed ansible; } | sed 's|.*/||' | sort -u)
  outdated=$(brew outdated --formula --quiet | sed 's|.*/||' | sort -u)
  todo=$(comm -12 <(echo "$closure") <(echo "$outdated") || true)
  if [ -n "$todo" ]; then
    echo "   upgrading: $(echo $todo)"
    # shellcheck disable=SC2086
    brew upgrade --formula $todo
  else
    echo "   ansible and its dependencies are current"
  fi
  ansible --version | head -1
fi

echo "== step 2: playbook 80"
exec ansible-playbook ansible/playbooks/80-upgrade-packages.yml "$@"
