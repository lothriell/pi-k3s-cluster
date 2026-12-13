#!/usr/bin/env python3
"""Play a FAKE patch run onto the Fleet Patching dashboard (2026-12-06).

Drives the real fleet_patch_progress callback code (same steps, same metric format) through
a scripted run — Macs, Debian/Arch/Omarchy hosts, a failure, an offline desktop, two K3s
nodes through drain → reboot → Longhorn rebuild, then pve-1's host window — so the dashboard
can be checked without patching anything. Touches no machine: it only PUTs to the
Pushgateway (via kubectl port-forward). The last REAL run's metrics are saved first and put
back at the end (Ctrl-C included), unless --keep.

    scripts/fleet-patch-simulate.py              # ~6 min at 12 s per step
    scripts/fleet-patch-simulate.py --tick 15    # slower
    scripts/fleet-patch-simulate.py --keep       # leave the simulated result on the dashboard
"""
import argparse
import os
import re
import subprocess
import sys
import time
import types
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = 19091

# Import the callback without Ansible installed for this interpreter.
for name in ("ansible", "ansible.plugins"):
    sys.modules.setdefault(name, types.ModuleType(name))
_cb = types.ModuleType("ansible.plugins.callback")


class _Base:
    def __init__(self, *a, **k):
        self._display = types.SimpleNamespace(warning=lambda m: print("WARN", m, file=sys.stderr))


_cb.CallbackBase = _Base
sys.modules["ansible.plugins.callback"] = _cb
sys.path.insert(0, os.path.join(ROOT, "ansible", "plugins", "callback"))
import fleet_patch_progress as fpp  # noqa: E402

# (tick, host, step, task shown in the table)
SCRIPT = [
    (0, "macmini", "updating Ansible", "brew upgrade ansible + its dependencies (non-controller Mac)"),
    (0, "k3s-x86-1", "Longhorn pre-flight", "Pre-flight — wait for Longhorn volumes to be fully redundant"),
    (1, "macmini", "brew upgrade", "brew upgrade (formulae only — casks need interactive sudo)"),
    (1, "athena", "apt upgrade", "apt update + upgrade (Debian family)"),
    (1, "ubuntu-g-01", "warning Valheim players", "Warn Valheim players before patching the game host"),
    (1, "cachy-t-01", "pacman -Syu", "pacman -Syu (Arch family)"),
    (1, "arch-t-01", "pacman -Syu", "pacman -Syu"),
    (1, "hel", "omarchy update", "omarchy update -y"),
    (1, "loki", "offline", "Omarchy desktop?"),
    (1, "k3s-x86-1", "apt upgrade", "apt update + upgrade (Debian family)"),
    (2, "macmini", "upgrading Tailscale", "Re-install tailscaled system daemon from brew"),
    (2, "athena", "checking reboot need", "Check reboot-required (Debian)"),
    (2, "ubuntu-g-01", "apt upgrade", "apt update + upgrade (Debian family)"),
    (2, "cachy-t-01", "Wazuh agent", "AUR wazuh-agent (Arch family; capped at the manager version)"),
    (2, "k3s-x86-1", "checking reboot need", "Detect newest installed kernel (Debian)"),
    (3, "macmini", "verifying", "Daemon version now running"),
    (3, "athena", "rebooting", "Reboot Debian if flagged"),
    (3, "ubuntu-g-01", "checking reboot need", "Check reboot-required (Debian)"),
    (3, "cachy-t-01", "rebooting", "Reboot Arch family unconditionally (kernel/module drift risk)"),
    (3, "arch-t-01", "failed", "pacman -Syu"),
    (3, "hel", "checking reboot need", "Detect a LUKS root that needs a typed passphrase (no TPM2 token)"),
    (3, "k3s-x86-1", "single-replica guard", "Longhorn single-replica guard (scale owners to 0, relax drain policy)"),
    (4, "macmini", "done", ""),
    (4, "athena", "done · rebooted", ""),
    (4, "ubuntu-g-01", "done", ""),
    (4, "hel", "done · reboot pending", "Reboot pending (LUKS without TPM2 — needs the passphrase at the console)"),
    (4, "k3s-x86-1", "silencing alerts", "Silence this node's alerts for the reboot"),
    (5, "cachy-t-01", "done · rebooted", ""),
    (5, "k3s-x86-1", "draining node", "Drain node before reboot (clean Longhorn detach)"),
    (6, "k3s-x86-1", "rebooting", "Reboot Debian if flagged"),
    (7, "k3s-x86-1", "waiting to come back", "Wait for node Ready in Kubernetes (new bootID + Ready)"),
    (8, "k3s-x86-1", "uncordoning", "Uncordon node after reboot"),
    (9, "k3s-x86-1", "Longhorn rebuild", "Wait for Longhorn volumes to regain full redundancy"),
    (10, "k3s-x86-1", "done · rebooted", ""),
    (10, "rpi-k3s-1", "Longhorn pre-flight", "Pre-flight — wait for Longhorn volumes to be fully redundant"),
    (11, "rpi-k3s-1", "apt upgrade", "apt update + upgrade"),
    (12, "rpi-k3s-1", "checking reboot need", "Check reboot-required"),
    (13, "rpi-k3s-1", "silencing alerts", "Silence EtcdLeaderChanges + kube-vip restarts across the server reboot"),
    (14, "rpi-k3s-1", "draining node", "Drain node before reboot (clean Longhorn detach)"),
    (15, "rpi-k3s-1", "rebooting", "Reboot if flagged"),
    (16, "rpi-k3s-1", "waiting to come back", "Wait for node Ready in Kubernetes (new bootID + Ready)"),
    (17, "rpi-k3s-1", "uncordoning", "Uncordon node after reboot"),
    (18, "rpi-k3s-1", "Longhorn rebuild", "Wait for Longhorn volumes to regain full redundancy"),
    (19, "rpi-k3s-1", "done · rebooted", ""),
    (19, "pve-1", "host config", "Install bridge-selfheal systemd units"),
    (20, "pve-1", "apt upgrade", "apt update + dist-upgrade (kernel staged, not activated)"),
    (21, "pve-1", "pre-flight checks", "Pre-flight — replica-placement audit"),
    (22, "pve-1", "silencing alerts", "Silence remote-site + pve-hosted node alerts for the window"),
    (23, "pve-1", "warning Valheim players", "Warn Valheim players before the host reboot"),
    (24, "pve-1", "shutting down VMs", "Graceful shutdown of all running VMs"),
    (25, "pve-1", "rebooting", "Reboot Proxmox host (kernel activation)"),
    (26, "pve-1", "waiting to come back", "Wait for critical VMs to autostart"),
    (27, "pve-1", "uncordoning", "Uncordon nodes immediately (unblocks Longhorn IM respawn)"),
    (28, "pve-1", "Longhorn rebuild", "Wait for all Longhorn volumes healthy (salvage + rebuild gate)"),
    (29, "pve-1", "upgrading Tailscale", "Upgrade tailscale (detached)"),
    (30, "pve-1", "done · rebooted", ""),
]
PHASES = {0: "SIMULATION — Phase 0/1 · Macs + non-cluster hosts", 4: "SIMULATION — Phase 2 · K3s agents",
          10: "SIMULATION — Phase 3 · K3s servers", 19: "SIMULATION — Proxmox host window"}


def snapshot(base):
    """The last real run's fleet_patch_* lines, labels as the callback pushed them."""
    text = urllib.request.urlopen(base + "/metrics", timeout=5).read().decode()
    keep = []
    for line in text.splitlines():
        if line.startswith("fleet_patch_") and 'job="fleet_patch"' in line:
            line = re.sub(r',?(instance|job)="[^"]*"', "", line).replace("{,", "{").replace("{}", "")
            keep.append(line)
    # A run pushed before steps existed (2026-12-06) has only the coarse state: derive a
    # step per host so the restored run still fills the "Now on each machine" tiles.
    if keep and not any(l.startswith("fleet_patch_host_step{") for l in keep):
        to_step = {"done": fpp.DONE, "failed": fpp.FAILED, "offline": fpp.OFFLINE, "pending": fpp.PENDING}
        for l in list(keep):
            m = re.match(r'fleet_patch_host_state\{host="([^"]+)"\} (\S+)', l)
            if m:
                state = fpp.STATE_NAMES[int(float(m.group(2)))]
                keep.append(f'fleet_patch_host_step{{host="{m.group(1)}"}} {to_step.get(state, fpp.DONE)}')
    return ("\n".join(keep) + "\n").encode() if keep else b""


def put(url, body):
    req = urllib.request.Request(url, data=body, method="PUT", headers={"Content-Type": "text/plain; version=0.0.4"})
    urllib.request.urlopen(req, timeout=5).read()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tick", type=float, default=12.0, help="seconds per step (Prometheus scrapes every 10 s)")
    ap.add_argument("--keep", action="store_true", help="leave the simulated run on the dashboard")
    args = ap.parse_args()

    pf = subprocess.Popen(["kubectl", "-n", "monitoring", "port-forward", "svc/prometheus-prometheus-pushgateway",
                           f"{PORT}:9091"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    base = f"http://127.0.0.1:{PORT}"
    url = base + "/metrics/job/fleet_patch"
    try:
        for _ in range(30):
            try:
                urllib.request.urlopen(base + "/-/ready", timeout=2)
                break
            except Exception:
                time.sleep(0.5)
        saved = snapshot(base)
        n = saved.count(b"\n")
        print(f"saved the last real run ({n} lines)" if saved else "no previous run to save")

        cb = fpp.CallbackModule()
        cb.active, cb.url, cb.ctx = True, url, None
        cb.playbook, cb.limit, cb.phases_total = "SIMULATION (scripts/fleet-patch-simulate.py)", "", 4
        cb.start = time.time()
        for h in sorted({h for _, h, _, _ in SCRIPT}):
            cb.hosts[h] = cb._new_host()
            cb._set(h, fpp.QUEUED, "")
        last = max(t for t, *_ in SCRIPT)
        for tick in range(last + 1):
            if tick in PHASES:
                cb.phase, cb.phase_no = PHASES[tick], sorted(PHASES).index(tick) + 1
            for t, host, step, task in SCRIPT:
                if t == tick:
                    cb._set(host, fpp.S[step], task)
            cb._push()
            print(f"[{tick:2}/{last}] " + "  ".join(f"{h}={fpp.STEP_NAMES[v['step']]}" for h, v in sorted(cb.hosts.items())), flush=True)
            time.sleep(args.tick)
        cb.status = 2 if any(v["step"] == fpp.FAILED for v in cb.hosts.values()) else 1
        cb.end, cb.phase = time.time(), "SIMULATION finished" + (" with failures" if cb.status == 2 else "")
        cb._push()
        if not args.keep:
            print("holding the final picture for 60 s, then restoring the real run …", flush=True)
            time.sleep(60)
    finally:
        if not args.keep:
            try:
                if saved:
                    put(url, saved)
                    print("restored the last real run")
                else:
                    urllib.request.urlopen(urllib.request.Request(url, method="DELETE"), timeout=5).read()
                    print("removed the simulated run")
            except NameError:
                pass
        pf.terminate()


if __name__ == "__main__":
    main()
