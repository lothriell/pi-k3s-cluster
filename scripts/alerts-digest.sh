#!/usr/bin/env bash
# alerts-digest.sh — "what has been paging while nobody was looking?"
#
# Three views, all read-only, each degrades to a one-line note if its source is
# unreachable (so the SessionStart hook never blocks):
#   1. Prometheus: alerts firing RIGHT NOW (Watchdog excluded)
#   2. Prometheus ALERTS history: everything that fired in the last WINDOW —
#      firing-minutes, distinct days (>=2 = RECURRING), last seen
#   3. Wazuh: rule level >= WAZUH_MIN_LEVEL alerts in the last WINDOW, grouped by
#      agent + rule, with count and last-seen (via `ssh wazuh` + the indexer admin
#      client cert — no password involved)
#
# Usage: scripts/alerts-digest.sh [--hook]     (--hook = prefix for the SessionStart banner)
# Env:   WINDOW=7d  WAZUH_MIN_LEVEL=10  PROM_URL=https://prometheus.<local_domain>  WAZUH_SSH=wazuh
#
# Added 2026-09-10 after a recurring DefectDojo uwsgi OOM (Wazuh rule 5108, every
# other day for two weeks, ContainerOOMKilled firing each time) went unnoticed
# because the session bootstrap only surfaced the release-watcher digest.

set -uo pipefail
WINDOW="${WINDOW:-7d}"
WAZUH_MIN_LEVEL="${WAZUH_MIN_LEVEL:-10}"
LOCAL_DOMAIN="${LOCAL_DOMAIN:-$(grep -E '^local_domain:' "$(dirname "$0")/../ansible/inventory/group_vars/all/main.yml" 2>/dev/null | awk '{print $2}' | tr -d '"')}"
PROM_URL="${PROM_URL:-https://prometheus.${LOCAL_DOMAIN:-example.local}}"
WAZUH_SSH="${WAZUH_SSH:-wazuh}"   # ssh target for the Wazuh VM (hermes-brief-collect on the macmini uses ansible@<ip>)
HOOK=""; [[ "${1:-}" == "--hook" ]] && HOOK=1
WSEC=$(python3 -c "import re,sys; n,u=re.match(r'(\d+)([smhdw])','$WINDOW').groups(); print(int(n)*{'s':1,'m':60,'h':3600,'d':86400,'w':604800}[u])")

[[ -n "$HOOK" ]] && echo "Alerts digest (last $WINDOW) — report anything non-empty to the user in the bootstrap summary:"

# --- 1. firing now ------------------------------------------------------------
# Rows covered by an ACTIVE Alertmanager silence are tagged "[silenced: <comment>]", not hidden.
echo "== Firing now (Prometheus, Watchdog excluded) =="
SIL_NOW=$(kubectl -n monitoring exec prometheus-alertmanager-0 -c alertmanager -- \
      wget -qO- --timeout=10 http://localhost:9093/api/v2/silences 2>/dev/null || echo '[]')
if OUT=$(curl -sk --max-time 20 "$PROM_URL/api/v1/alerts" 2>/dev/null) && [[ -n "$OUT" ]]; then
  OUT="$OUT" SIL_NOW="$SIL_NOW" python3 - <<'EOF'
import os, json, re
al = [a for a in json.loads(os.environ["OUT"])["data"]["alerts"] if a["state"] == "firing" and a["labels"]["alertname"] != "Watchdog"]
try: sil = [s for s in json.loads(os.environ["SIL_NOW"]) if s.get("status", {}).get("state") == "active"]
except ValueError: sil = []
def hit(m, l):
    v = l.get(m["name"], "")
    ok = re.fullmatch(m["value"], v) is not None if m.get("isRegex") else v == m["value"]
    return ok if m.get("isEqual", True) else not ok
if not al: print("  none")
for a in sorted(al, key=lambda a: a["labels"]["alertname"]):
    l = a["labels"]; where = l.get("namespace", "") + "/" + l.get("pod", l.get("instance", ""))
    tag = next((f"  [silenced: {s.get('comment', 'silenced')}]" for s in sil if all(hit(m, l) for m in s["matchers"])), "")
    print(f"  {l.get('severity', '?'):8} {l['alertname']:36} {where:45} since {a['activeAt'][:16]}Z{tag}")
EOF
else
  echo "  (Prometheus unreachable at $PROM_URL)"
fi

# --- 2. fired in window (query_range at 5-min steps, computed client-side) --------
echo "== Fired in the last $WINDOW (firing-minutes · distinct days [>=2 = RECURRING] · last seen) =="
NOW=$(date +%s)
# Alertmanager silences (active + expired, kept 120h by default) — rows whose firing samples
# fall inside a matching silence are TAGGED "[silenced: <comment>]", never hidden (e.g. the
# k3s-upgrade.sh maintenance silence). Degrades to no tags if Alertmanager is unreachable.
SIL=$(kubectl -n monitoring exec prometheus-alertmanager-0 -c alertmanager -- \
      wget -qO- --timeout=10 http://localhost:9093/api/v2/silences 2>/dev/null || echo '[]')
if OUT=$(curl -sk --max-time 30 "$PROM_URL/api/v1/query_range" \
      --data-urlencode 'query=max by (alertname,namespace,severity) (ALERTS{alertstate="firing",alertname!="Watchdog"})' \
      --data-urlencode "start=$((NOW - WSEC))" --data-urlencode "end=$NOW" --data-urlencode "step=300" 2>/dev/null) && [[ -n "$OUT" ]]; then
  OUT="$OUT" SIL="$SIL" python3 - <<'EOF'
import os, json, datetime, re
res = json.loads(os.environ["OUT"])["data"]["result"]
try: sil = json.loads(os.environ.get("SIL") or "[]")
except ValueError: sil = []
def ts_of(x): return datetime.datetime.fromisoformat(x.replace("Z", "+00:00")).timestamp()
def m_ok(m, l):  # one Alertmanager matcher vs the row's labels (alertname/namespace/severity)
    v = l.get(m["name"], "")
    hit = re.fullmatch(m["value"], v) is not None if m.get("isRegex") else v == m["value"]
    return hit if m.get("isEqual", True) else not hit
def silenced_by(t, l):
    for s in sil:
        # only silences whose every matcher names a label this row has (rows carry no instance)
        if all(m["name"] in l for m in s["matchers"]) and ts_of(s["startsAt"]) <= t <= ts_of(s["endsAt"]) \
           and all(m_ok(m, l) for m in s["matchers"]):
            return s.get("comment", "silenced")
    return None
if not res: print("  none")
rows = []
for r in res:
    ts = [t for t, _ in r["values"]]
    days = {datetime.datetime.utcfromtimestamp(t).date() for t in ts}
    hits = [c for c in (silenced_by(t, r["metric"]) for t in ts) if c]
    tag = ""
    if hits:
        tag = f"[silenced: {hits[-1]}]" if len(hits) == len(ts) else f"[partly silenced {len(hits) * 5} min: {hits[-1]}]"
    rows.append((len(days), len(ts) * 5, max(ts), r["metric"], tag))
for nd, mins, last, l, tag in sorted(rows, key=lambda x: (-x[0], -x[1])):
    flag = "RECURRING" if nd >= 2 else ""
    last_s = datetime.datetime.utcfromtimestamp(last).strftime("%m-%d %H:%MZ")
    print(f"  {l.get('severity', '?'):8} {l['alertname']:36} {l.get('namespace', ''):14} {mins:6d} min · {nd} day(s) · last {last_s} {flag} {tag}".rstrip())
EOF
else
  echo "  (Prometheus unreachable)"
fi

# --- 3. Wazuh high-level alerts ----------------------------------------------
echo "== Wazuh alerts level >= $WAZUH_MIN_LEVEL in the last $WINDOW (count · last seen · level · agent · rule) =="
WQ='{"size":0,"query":{"bool":{"filter":[{"range":{"rule.level":{"gte":'"$WAZUH_MIN_LEVEL"'}}},{"range":{"timestamp":{"gte":"now-'"$WINDOW"'"}}}]}},"aggs":{"by":{"multi_terms":{"terms":[{"field":"agent.name"},{"field":"rule.id"}],"size":30,"order":{"_count":"desc"}},"aggs":{"last":{"max":{"field":"timestamp"}},"desc":{"terms":{"field":"rule.description","size":1}},"lvl":{"max":{"field":"rule.level"}},"days":{"cardinality":{"script":{"source":"doc[\"timestamp\"].value.toLocalDate().toString()"}}}}}}}'
if OUT=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$WAZUH_SSH" "sudo curl -sk --max-time 20 --cert /etc/wazuh-indexer/certs/admin.pem --key /etc/wazuh-indexer/certs/admin-key.pem -H 'Content-Type: application/json' 'https://127.0.0.1:9200/wazuh-alerts-*/_search' -d '$WQ'" 2>/dev/null) && [[ -n "$OUT" ]]; then
  OUT="$OUT" python3 - <<'EOF'
import os, json, datetime
d = json.loads(os.environ["OUT"])
b = d.get("aggregations", {}).get("by", {}).get("buckets", [])
if not b: print("  none" if "aggregations" in d else "  (query error: %s)" % str(d.get("error", d))[:160])
for x in b:
    agent, rid = x["key"]
    last = datetime.datetime.utcfromtimestamp(x["last"]["value"] / 1000).strftime("%m-%d %H:%MZ")
    desc = (x["desc"]["buckets"][0]["key"] if x["desc"]["buckets"] else "?")[:70]
    nd = x["days"]["value"]; flag = "RECURRING" if nd >= 2 else ""
    print(f"  {x['doc_count']:5d} · last {last} · {nd} day(s) · L{int(x['lvl']['value']):<2} {agent:14} #{rid:<6} {desc} {flag}")
EOF
else
  echo "  (Wazuh unreachable via ssh)"
fi

# --- 4. Wazuh fleet health: versions + disconnected agents -------------------------
# Added 2026-11-29: an OS round took 8 agents to 4.14.11 while the manager sat on 4.14.9
# (agent newer than manager = unsupported) and the AUR agent on minisforum-c had drifted to
# 4.14.4 — none of it visible here. Read-only: agent_control + apt policy on the Wazuh VM.
echo "== Wazuh fleet (manager vs agents; agent > manager = UNSUPPORTED) =="
if OUT=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$WAZUH_SSH" 'sudo sh -c '\''
  /var/ossec/bin/wazuh-control info | sed -n "s/^WAZUH_VERSION=\"v\(.*\)\"/MGR \1/p"
  apt-cache policy wazuh-manager 2>/dev/null | sed -n "s/^ *Candidate: \([0-9.]*\).*/CAND \1/p"
  for id in $(/var/ossec/bin/agent_control -l | sed -n "s/^ *ID: \([0-9]*\),.*/\1/p" | grep -v "^000$"); do
    /var/ossec/bin/agent_control -i $id | awk -F": +" "/Agent Name/{n=\$2} /Status/{s=\$2} /Client version/{v=\$2} END{sub(/^Wazuh v/,\"\",v); print \"AGT\", n, s, v}"
  done'\''' 2>/dev/null) && [[ -n "$OUT" ]]; then
  OUT="$OUT" python3 - <<'PYEOF'
import os
mgr = cand = None; agents = []
for line in os.environ["OUT"].splitlines():
    p = line.split()
    if not p: continue
    if p[0] == "MGR": mgr = p[1]
    elif p[0] == "CAND": cand = p[1]
    elif p[0] == "AGT" and len(p) >= 3: agents.append((p[1], p[2], p[3] if len(p) > 3 else "?"))
v = lambda s: tuple(int(x) for x in s.split(".") if x.isdigit()) if s and s != "?" else ()
up = f" — UPDATE AVAILABLE: {cand}" if cand and mgr and v(cand) > v(mgr) else ""
active = sum(1 for a in agents if a[1].startswith("Active"))
print(f"  manager {mgr or '?'}{up} · agents {active}/{len(agents)} Active")
by = {}
for n, s, ver in agents: by.setdefault(ver, []).append(n)
for ver in sorted(by, key=v, reverse=True):
    tag = "UNSUPPORTED (newer than manager)" if mgr and v(ver) > v(mgr) else ("" if ver == mgr else "behind manager")
    print(f"  {ver:9} {len(by[ver]):2}  {' '.join(sorted(by[ver]))}  {tag}".rstrip())
down = [f"{n} ({s})" for n, s, _ in agents if not s.startswith("Active")]
if down: print("  not active: " + ", ".join(down))
PYEOF
else
  echo "  (Wazuh unreachable via ssh)"
fi

# --- 5. Fleet OS update status ------------------------------------------------------
# Added 2026-11-29 (asked "check for updates" by hand repeatedly). Read-only; see the script header.
echo "== Fleet OS updates (pending pkgs · security · reboot needed; offline desktops = unreachable) =="
"$(dirname "$0")/update-status.sh" 2>/dev/null || echo "  (update-status failed — run make update-status)"
