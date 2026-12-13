#!/bin/bash
# node-exporter textfile collector: kernel ATA errors per SATA port, counted over the CURRENT boot
# (counters reset at reboot — Prometheus increase() handles that). Managed by role pve-monitoring.
#
# Why: SMART only shows the coarse UDMA_CRC_Error_Count; pve-1's sdb logged 60-84 "failed command" +
# link hard-resets per boot for 3 boots (2026-12) while CRC moved 4 and nothing alerted.
set -uo pipefail
out=/var/lib/prometheus/node-exporter/ata_errors.prom
tmp=$(mktemp "${out}.XXXX")

declare -A dev
for b in /sys/block/sd*; do
  [ -e "$b" ] || continue
  port=$(readlink -f "$b" | grep -oE 'ata[0-9]+' | head -1)
  [ -n "$port" ] && dev[$port]=$(basename "$b")
done

log=$(journalctl -k -b --no-pager -o cat 2>/dev/null)
{
  echo "# HELP node_ata_failed_commands_total Kernel 'failed command' lines per ATA port since boot."
  echo "# TYPE node_ata_failed_commands_total counter"
  echo "# HELP node_ata_link_resets_total Kernel 'hard resetting link' lines per ATA port since boot."
  echo "# TYPE node_ata_link_resets_total counter"
  for port in $(printf '%s\n' "${!dev[@]}" | sort -V); do
    f=$(grep -cE "^${port}(\.[0-9]+)?: failed command" <<<"$log")
    r=$(grep -cE "^${port}: hard resetting link" <<<"$log")
    echo "node_ata_failed_commands_total{port=\"${port}\",device=\"${dev[$port]}\"} ${f}"
    echo "node_ata_link_resets_total{port=\"${port}\",device=\"${dev[$port]}\"} ${r}"
  done
} >"$tmp" && chmod 0644 "$tmp" && mv "$tmp" "$out"
