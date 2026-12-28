#!/bin/bash
# Managed by Ansible (role node-power). Samples power sensors into a node_exporter textfile:
#  - RAPL energy counters (Intel/AMD): /sys/class/powercap/*/energy_uj is root-only since the
#    PLATYPUS fix (CVE-2020-8694); a 30 s root sample exposes no usable side channel, unlike
#    making the files world-readable for node_exporter. Counter → rate() in PromQL = watts.
#  - Raspberry Pi 5 / CM5 PMIC: vcgencmd pmic_read_adc rail currents × voltages, summed.
set -euo pipefail
out="$1/power.prom"; tmp="$out.$$"
{
  rapl=0
  for z in /sys/class/powercap/intel-rapl:*; do
    [ -r "$z/energy_uj" ] || continue
    if [ $rapl = 0 ]; then
      echo "# HELP node_power_rapl_joules_total RAPL energy counter per zone (root timer, role node-power)"
      echo "# TYPE node_power_rapl_joules_total counter"
      rapl=1
    fi
    printf 'node_power_rapl_joules_total{zone="%s",id="%s"} %s\n' \
      "$(cat "$z/name")" "${z##*/}" "$(awk -v e="$(cat "$z/energy_uj")" 'BEGIN{printf "%.6f", e/1e6}')"
  done
  if command -v vcgencmd >/dev/null 2>&1 && adc=$(vcgencmd pmic_read_adc 2>/dev/null) && [ -n "$adc" ]; then
    echo "# HELP node_power_pmic_watts Sum of PMIC rail power (current x voltage), Pi 5/CM5"
    echo "# TYPE node_power_pmic_watts gauge"
    awk '
      /current\(/ { split($1,a,"_A"); sub(/.*=/,"",$2); sub(/A$/,"",$2); i[a[1]]=$2 }
      /volt\(/    { split($1,a,"_V"); sub(/.*=/,"",$2); sub(/V$/,"",$2); v[a[1]]=$2 }
      END { w=0; for (r in i) if (r in v) w+=i[r]*v[r]; printf "node_power_pmic_watts %.4f\n", w }' <<<"$adc"
  fi
} > "$tmp"
mv "$tmp" "$out"
