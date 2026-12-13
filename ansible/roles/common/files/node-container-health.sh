#!/bin/bash
# Writes node_container_running metrics for the node-exporter textfile collector.
# Runs from node-container-health.timer every 60 s on nodes with Docker
# (minisforum-c: ollama, llama-cpp, gpu-exporter, diode stack, orb-agent).
# Why: the diode compose stack sat Exited for 11 days (2026-11-29 → 12-10, stale
# Docker network after a crash-reboot) and orb-agent restart-looped — nothing
# paged. 1 = State.Status "running"; "restarting"/"exited"/"created" = 0, so a
# restart loop counts as down. Alerts: `containers` group in values-prometheus.
# Managed by Ansible (common / common-arch roles).
OUT=/var/lib/node_exporter/textfile/container-health.prom
TMP="$OUT.tmp"
command -v docker >/dev/null 2>&1 || { rm -f "$OUT"; exit 0; }
{
  echo "# HELP node_container_running 1 if the Docker container is running, 0 otherwise"
  echo "# TYPE node_container_running gauge"
  docker ps -aq 2>/dev/null | xargs -r docker inspect \
    -f '{{.Name}} {{.State.Status}} {{.HostConfig.RestartPolicy.Name}} {{.RestartCount}}' 2>/dev/null |
  while read -r name status policy restarts; do
    name=${name#/}
    v=0; [ "$status" = "running" ] && v=1
    echo "node_container_running{name=\"$name\",status=\"$status\",restart_policy=\"${policy:-no}\"} $v"
  done
} > "$TMP" && mv "$TMP" "$OUT"
exit 0
