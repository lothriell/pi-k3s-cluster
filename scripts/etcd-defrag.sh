#!/usr/bin/env bash
# etcd-defrag.sh — defragment the K3s embedded etcd, one member at a time (2026-12-07).
#
#   scripts/etcd-defrag.sh            status only (pulls the image on each server, prints size / in-use)
#   scripts/etcd-defrag.sh --defrag   defrag followers first, the leader last, with health gates
#
# K3s ships no etcdctl, so each step runs a one-off pod (official registry.k8s.io/etcd image,
# tag = the cluster's etcd version) pinned to the server node, hostNetwork, with K3s's etcd
# client certs mounted read-only, talking to that node's member on 127.0.0.1:2379.
#
# Why careful: defrag rewrites the whole bbolt file and blocks that member while it runs. On
# the Pi eMMC that I/O is the same kind that has made k3s lose its leader lease and exit
# (docs: etcd snapshot lease-suicide). Gates after each member: all members healthy, k3s on
# that node not restarted, all nodes Ready; any failure stops the run before the next member.
# Etcd alerts are silenced for the run (scripts/maint-silence.sh, tag etcd-defrag).
#
# 2026-12-07 run: followers rpi-k3s-1 (10.5 s) and rpi-k3s-3 (8.1 s) clean; the LEADER (rpi-k3s-2)
# stalled long enough that its k3s lost the cloud-controller lease and exited ("leaderelection
# lost"), systemd restarted it 5 s later, leadership moved to rpi-k3s-1, defrag itself completed
# (all members 497-506 → ~278 MB). Next time: `etcdctl move-leader <other member id>` before the
# last member, so the member being defragged is never the leader.
#
# When: after a write storm leaves lots of free pages (in-use % = etcd_mvcc_db_total_size_in_use
# / etcd_mvcc_db_total_size well below ~70 %). First use: 2026-12-07 after the K3s v1.37.3
# gateway-api-crd retry loop doubled the DB (240 → 500 MB, 34–46 % free).
set -uo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-status}"
NS=kube-system
SERVERS=(rpi-k3s-1 rpi-k3s-2 rpi-k3s-3)
log() { echo "[$(date '+%H:%M:%S')] $*"; }

prom() {  # instant query → "instance value" lines
  kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
    wget -qO- "http://localhost:9090/api/v1/query?query=$1" |
    python3 -c 'import json,sys; [print(r["metric"].get("instance"), r["value"][1]) for r in json.load(sys.stdin)["data"]["result"]]'
}

VERSION="$(kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
  wget -qO- 'http://localhost:9090/api/v1/query?query=etcd_server_version' |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["result"][0]["metric"]["server_version"])')"
IMAGE="registry.k8s.io/etcd:v${VERSION}"

run_pod() {  # run_pod NODE NAME ETCDCTL_ARGS... → prints logs, returns pod exit status
  local node=$1 name=$2; shift 2
  local args; args="$(printf '"%s",' "$@")"; args="[${args%,}]"
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $NS, labels: {app: etcd-defrag}}
spec:
  nodeName: $node
  hostNetwork: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: etcdctl
      image: $IMAGE
      command: ["etcdctl", "--endpoints=https://127.0.0.1:2379",
                "--cacert=/tls/server-ca.crt", "--cert=/tls/server-client.crt", "--key=/tls/server-client.key",
                "--command-timeout=120s"]
      args: $args
      volumeMounts: [{name: tls, mountPath: /tls, readOnly: true}]
  volumes: [{name: tls, hostPath: {path: /var/lib/rancher/k3s/server/tls/etcd, type: Directory}}]
EOF
  local phase=""
  for _ in $(seq 1 90); do
    phase="$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null)"
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    sleep 2
  done
  kubectl -n "$NS" logs "$name" 2>&1 | sed 's/^/    /'
  kubectl -n "$NS" delete pod "$name" --ignore-not-found >/dev/null 2>&1
  [[ "$phase" == Succeeded ]]
}

k3s_start() { ansible "$1" -b -m shell -a "systemctl show k3s -p ActiveEnterTimestampMonotonic --value" 2>/dev/null | tail -1; }

healthy() {  # all members healthy + all nodes Ready
  local ok=0
  run_pod rpi-k3s-1 etcd-defrag-health endpoint health --cluster || ok=1
  local notready; notready="$(kubectl get nodes --no-headers | awk '$2!="Ready"' | wc -l | tr -d ' ')"
  [[ "$notready" == 0 ]] || { log "NOT READY nodes: $notready"; ok=1; }
  return $ok
}

log "etcd $VERSION · image $IMAGE"
for n in "${SERVERS[@]}"; do
  log "status $n"
  run_pod "$n" "etcd-defrag-status-$n" endpoint status -w table || { log "status failed on $n — stopping"; exit 1; }
done
[[ "$MODE" == "--defrag" ]] || exit 0

LEADER="$(prom etcd_server_is_leader | awk '$2=="1"{print $1}')"
ORDER=()
for n in "${SERVERS[@]}"; do [[ "$n" != "$LEADER" ]] && ORDER+=("$n"); done
ORDER+=("$LEADER")
log "leader $LEADER · order: ${ORDER[*]}"

SIL="$(scripts/maint-silence.sh add etcd-defrag 45m 'alertname=~"Etcd.*"' || true)"
trap 'scripts/maint-silence.sh expire etcd-defrag >/dev/null 2>&1' EXIT
healthy || { log "cluster not healthy before start — stopping"; exit 1; }

for n in "${ORDER[@]}"; do
  before="$(k3s_start "$n")"
  log "DEFRAG $n (k3s start marker $before)"
  t0=$(date +%s)
  if ! run_pod "$n" "etcd-defrag-$n" defrag; then log "defrag FAILED on $n — stopping"; exit 1; fi
  log "defrag $n took $(( $(date +%s) - t0 ))s; settling 30s"
  sleep 30
  after="$(k3s_start "$n")"
  [[ "$before" == "$after" ]] || { log "k3s RESTARTED on $n during defrag — stopping"; exit 1; }
  healthy || { log "cluster unhealthy after $n — stopping"; exit 1; }
  run_pod "$n" "etcd-defrag-status-$n" endpoint status -w table
done
log "all members defragmented"
