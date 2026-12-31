# -*- coding: utf-8 -*-
"""Live patch-run progress → Prometheus Pushgateway → Grafana "Fleet Patching".

Active only for the patch playbooks (80-upgrade-packages.yml, 81-upgrade-proxmox.yml);
every other playbook ignores it. For each host it tracks a step (apt upgrade, draining
node, rebooting, … — see fleet_patch_steps.json), the coarse state that step rolls up
into (pending → … → done / failed / offline), the task it is on and the phase, and PUTs the
whole picture as one Pushgateway group (job="fleet_patch") — each run replaces the last,
and the final state stays on the dashboard until the next run.

Pushes run on a background thread and are coalesced (at most one per second), so a slow
or dead Pushgateway never slows the playbook; failures only print one warning.

    FLEET_PATCH_PROGRESS=0        disable for a run
    FLEET_PATCH_PROGRESS_URL=...  override https://pushgateway.<local_domain>
"""
from __future__ import annotations

DOCUMENTATION = """
    name: fleet_patch_progress
    type: aggregate
    short_description: push patch-run progress to the Prometheus Pushgateway
    description:
      - Pushes per-host patch state of playbooks 80/81 to the Pushgateway for the Fleet Patching dashboard.
    requirements:
      - enabled in ansible.cfg (callbacks_enabled)
"""

import os
import re
import socket
import ssl
import tempfile
import threading
import time
import urllib.request

from ansible.plugins.callback import CallbackBase

PATCH_PLAYBOOKS = {"80-upgrade-packages.yml", "81-upgrade-proxmox.yml"}
FINAL_RETRY_S = 90  # how long the end-of-run push keeps retrying (DNS/Pushgateway blips)

import json as _json

# Steps (fine-grained, per host) and the coarse states they roll up into live in
# fleet_patch_steps.json next to this file — the dashboard generator reads it too.
_SPEC = _json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet_patch_steps.json")))
STATE_NAMES = _SPEC["states"]
STEP_NAMES = [s["name"] for s in _SPEC["steps"]]
STEP_STATE = [STATE_NAMES.index(s["state"]) for s in _SPEC["steps"]]
S = {n: i for i, n in enumerate(STEP_NAMES)}
PENDING, QUEUED, PREPARING, DONE, FAILED, OFFLINE = (S[n] for n in ("waiting", "queued", "preparing", "done", "failed", "offline"))
DONE_REBOOTED, DONE_REBOOT_PENDING, DONE_POWERED_OFF = S["done · rebooted"], S["done · reboot pending"], S["done · powered off"]
SKIPPED_PRINTING = S["skipped · printing"]
DONE_STEPS = {DONE, DONE_REBOOTED, DONE_REBOOT_PENDING, DONE_POWERED_OFF, SKIPPED_PRINTING}
STICKY = {FAILED, OFFLINE}

# First match wins; matched against the lower-cased task name. Specific phrases first
# (several task names mention "reboot"/"drain"/"longhorn" without being that step).
RULES = [(re.compile(rx), S[step]) for rx, step in [
    (r"skipped — octoprint is printing", "skipped · printing"),
    (r"release_upgrade needs|one window mode", "pre-flight checks"),
    (r"fail \(no reboot\)|^hold tailscale", "PVE release upgrade"),
    (r"resolve cluster service hostname", "verifying"),
    (r"valheim", "warning Valheim players"),
    (r"^reboot pending", "done · reboot pending"),
    (r"power off|powered off", "powering off"),
    (r"reboot-required|detect newest installed kernel|luks root|report kernel status", "checking reboot need"),
    (r"single-replica guard", "single-replica guard"),
    (r"silence", "silencing alerts"),
    (r"uncordon", "uncordoning"),
    (r"drain|cordon", "draining node"),
    (r"shutdown of all running vms|no vms are running", "shutting down VMs"),
    (r"wait for node ready|wait for k3s nodes ready|wait for critical vms|running vms post-reboot|did not come back", "waiting to come back"),
    (r"reboot", "rebooting"),
    (r"pre-flight.*longhorn", "Longhorn pre-flight"),
    (r"longhorn", "Longhorn rebuild"),
    (r"ansible \+ its", "updating Ansible"),
    (r"controller tailnet ip|nopasswd|omarchy desktop", "preparing"),
    (r"tailscale|tailnet", "upgrading Tailscale"),
    (r"wazuh-agent|\baur\b", "Wazuh agent"),
    (r"omarchy update", "omarchy update"),
    (r"\bbrew\b", "brew upgrade"),
    (r"pacman", "pacman -Syu"),
    (r"dist-upgrade detached|wait for the dist-upgrade|switch debian|ceph client repo|upgrade log tail|pveversion reports|must report no fail|current pve major", "PVE release upgrade"),
    (r"\bapt\b|dist-upgrade", "apt upgrade"),
    (r"bridge-selfheal|config snapshot|snapshot host config|/etc/hosts|/etc/network|nic names|udev|lvm|initramfs|stray packages|leftover docker|ppa|systemd-boot|enterprise repo", "host config"),
    (r"pre-flight|abort|backup freshness|r2 backup|replica-placement|onboot|record running vms|pve8to9", "pre-flight checks"),
    (r"verify|assert|report|responds|resolve|wait for|daemon version|compare", "verifying"),
]]


def _esc(value) -> str:
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")[:200]


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "aggregate"
    CALLBACK_NAME = "fleet_patch_progress"
    CALLBACK_NEEDS_ENABLED = True

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.active = False
        self.lock = threading.Lock()
        self.wake = threading.Event()
        self.stop = False
        self.dirty = False
        self.warned = False
        self.final_ok = None  # result of the end-of-run push (None = not attempted)
        self.hosts: dict[str, dict] = {}
        self.prev: dict[str, int] = {}
        self.play_hosts: list[str] = []
        self.phase = ""
        self.phase_no = 0
        self.phases_total = 0
        self.play_names: list[str] = []
        self.start = time.time()
        self.end = 0.0
        self.status = 0  # 0 running, 1 success, 2 failed
        self.playbook = ""
        self.limit = ""
        self.url = ""
        self.ctx = None
        self.thread = None

    # ------------------------------------------------------------------ setup
    def v2_playbook_on_start(self, playbook):
        name = os.path.basename(getattr(playbook, "_file_name", "") or "")
        if name not in PATCH_PLAYBOOKS or os.environ.get("FLEET_PATCH_PROGRESS", "1") == "0":
            return
        try:
            plays = playbook.get_plays()
            vm = plays[0].get_variable_manager()
            inventory = vm._inventory
            self.playbook = name
            self.play_names = [p.get_name() for p in plays]
            self.phases_total = len(plays)
            for p in plays:
                for h in inventory.get_hosts(p.hosts):
                    self.hosts.setdefault(h.name, self._new_host())
            self.limit = ",".join(inventory._subset or []) if getattr(inventory, "_subset", None) else ""
            self._resolve_target(vm, inventory)
        except Exception as e:  # never break the playbook
            self._display.warning(f"fleet_patch_progress: disabled ({e})")
            return
        if not self.url:
            return
        self.active = True
        self.thread = threading.Thread(target=self._pusher, name="fleet-patch-push", daemon=True)
        self.thread.start()
        self._touch()

    def _resolve_target(self, vm, inventory):
        url = os.environ.get("FLEET_PATCH_PROGRESS_URL", "")
        hv = {}
        hosts = inventory.get_hosts("all")
        if hosts:
            hv = vm.get_vars(host=hosts[0])
        if not url:
            domain = str(hv.get("local_domain", "") or "")
            if not domain:
                self._display.warning("fleet_patch_progress: no local_domain, progress not pushed")
                return
            url = f"https://pushgateway.{domain}"
        self.url = url.rstrip("/") + "/metrics/job/fleet_patch"
        ca = str(hv.get("homielab_ca_cert", "") or "")
        if ca.strip():
            fd, path = tempfile.mkstemp(prefix="homielab-ca-", suffix=".crt")
            with os.fdopen(fd, "w") as f:
                f.write(ca)
            self.ctx = ssl.create_default_context(cafile=path)
            os.unlink(path)
        else:
            self.ctx = ssl.create_default_context()

    @staticmethod
    def _new_host():
        return {"step": PENDING, "task": "", "since": time.time(), "step_since": time.time(), "changed": 0,
                "rebooted": False, "powered_off": False}

    # ------------------------------------------------------------------ state
    def _set(self, host, step, task=None):
        h = self.hosts.setdefault(host, self._new_host())
        if h["step"] in STICKY and step not in STICKY:
            return
        now = time.time()
        if STEP_STATE[h["step"]] != STEP_STATE[step]:
            h["since"] = now
        if h["step"] != step:
            h["step"] = step
            h["step_since"] = now
        if task is not None:
            h["task"] = task
        self._touch()

    @staticmethod
    def _done_step(h):
        if h["step"] in (DONE_REBOOT_PENDING, SKIPPED_PRINTING):
            return h["step"]
        if h["powered_off"]:
            return DONE_POWERED_OFF
        return DONE_REBOOTED if h["rebooted"] else DONE

    def _touch(self):
        self.dirty = True
        self.wake.set()

    @staticmethod
    def _classify(task_name):
        n = (task_name or "").lower()
        for rx, step in RULES:
            if rx.search(n):
                return step
        return None

    def v2_playbook_on_play_start(self, play):
        if not self.active:
            return
        with self.lock:
            # Hosts of the previous play / serial batch that came through are done.
            for name in self.play_hosts:
                h = self.hosts.get(name)
                if h and h["step"] not in STICKY | {PENDING, QUEUED} | DONE_STEPS:
                    self._set(name, self._done_step(h), "")
            name = play.get_name()
            self.phase = name
            if name in self.play_names:
                self.phase_no = self.play_names.index(name) + 1
            try:
                self.play_hosts = [h.name for h in play.get_variable_manager()._inventory.get_hosts(play.hosts)]
            except Exception:
                self.play_hosts = []
            for name in self.play_hosts:
                if self.hosts.get(name, {}).get("step", PENDING) in {PENDING} | DONE_STEPS:
                    self._set(name, QUEUED, "")

    def v2_runner_on_start(self, host, task):
        if not self.active:
            return
        with self.lock:
            name = host.get_name()
            cur = self.hosts.get(name, self._new_host())["step"]
            self.prev[name] = cur
            step = self._classify(task.get_name())
            if step is None:
                step = PREPARING if cur in {PENDING, QUEUED} | DONE_STEPS else cur
            self._set(name, step, task.get_name())

    def _host(self, result):
        return result._host.get_name()

    def v2_runner_on_ok(self, result):
        if not self.active:
            return
        with self.lock:
            if result._result.get("changed"):
                h = self.hosts.setdefault(self._host(result), self._new_host())
                h["changed"] += 1
                tn = (result._task.get_name() or "").lower()
                if tn.startswith("reboot") and h["step"] == S["rebooting"]:
                    h["rebooted"] = True
                elif h["step"] == S["powering off"] and tn.startswith("power off"):
                    h["powered_off"] = True
                self._touch()

    def v2_runner_on_skipped(self, result):
        if not self.active:
            return
        with self.lock:
            name = self._host(result)
            if name in self.prev:
                self._set(name, self.prev[name])

    def v2_runner_on_failed(self, result, ignore_errors=False):
        if not self.active or ignore_errors:
            return
        with self.lock:
            self._set(self._host(result), FAILED, result._task.get_name())

    def v2_runner_on_unreachable(self, result):
        if not self.active:
            return
        with self.lock:
            self._set(self._host(result), OFFLINE, result._task.get_name())

    def v2_playbook_on_stats(self, stats):
        if not self.active:
            return
        with self.lock:
            for name, h in self.hosts.items():
                if h["step"] not in STICKY | {PENDING}:
                    self._set(name, self._done_step(h), "")
            failed = any(h["step"] == FAILED for h in self.hosts.values())
            failed = failed or any(stats.summarize(n).get("failures") for n in self.hosts)
            self.status = 2 if failed else 1
            self.end = time.time()
            self.phase = "finished" if not failed else "finished with failures"
            self._touch()
        self.stop = True
        self.wake.set()
        if self.thread:
            # The final push retries for up to FINAL_RETRY_S (see _pusher).
            self.thread.join(timeout=FINAL_RETRY_S + 15)
        # Report from the main thread — a warning emitted by the pusher thread can
        # be lost, and a failed final push leaves the dashboard frozen mid-run.
        if self.final_ok is False:
            self._display.warning(
                f"fleet_patch_progress: final push to {self.url} failed after {FINAL_RETRY_S}s of retries — "
                "Fleet Patching dashboard still shows the last pushed state")

    # ------------------------------------------------------------------ push
    def _render(self) -> bytes:
        with self.lock:
            hosts = {k: dict(v) for k, v in self.hosts.items()}
            lines = [
                "# TYPE fleet_patch_run_info gauge",
                f'fleet_patch_run_info{{playbook="{_esc(self.playbook)}",controller="{_esc(socket.gethostname().split(".")[0])}",limit="{_esc(self.limit)}"}} 1',
                "# TYPE fleet_patch_run_start_timestamp_seconds gauge",
                f"fleet_patch_run_start_timestamp_seconds {self.start:.0f}",
                "# TYPE fleet_patch_run_end_timestamp_seconds gauge",
                f"fleet_patch_run_end_timestamp_seconds {self.end:.0f}",
                "# TYPE fleet_patch_run_status gauge",
                f"fleet_patch_run_status {self.status}",
                "# TYPE fleet_patch_phase_info gauge",
                f'fleet_patch_phase_info{{phase="{_esc(self.phase)}"}} 1',
                "# TYPE fleet_patch_phase_number gauge",
                f"fleet_patch_phase_number {self.phase_no}",
                "# TYPE fleet_patch_phases_total gauge",
                f"fleet_patch_phases_total {self.phases_total}",
            ]
        counts = {s: 0 for s in STATE_NAMES}
        for h in hosts.values():
            counts[STATE_NAMES[STEP_STATE[h["step"]]]] += 1
        lines.append("# TYPE fleet_patch_hosts gauge")
        lines += [f'fleet_patch_hosts{{state="{s}"}} {n}' for s, n in counts.items()]
        lines.append("# TYPE fleet_patch_host_state gauge")
        lines += [f'fleet_patch_host_state{{host="{_esc(n)}"}} {STEP_STATE[h["step"]]}' for n, h in sorted(hosts.items())]
        lines.append("# TYPE fleet_patch_host_step gauge")
        lines += [f'fleet_patch_host_step{{host="{_esc(n)}"}} {h["step"]}' for n, h in sorted(hosts.items())]
        lines.append("# TYPE fleet_patch_host_step_since_timestamp_seconds gauge")
        lines += [f'fleet_patch_host_step_since_timestamp_seconds{{host="{_esc(n)}"}} {h["step_since"]:.0f}' for n, h in sorted(hosts.items())]
        lines.append("# TYPE fleet_patch_host_state_since_timestamp_seconds gauge")
        lines += [f'fleet_patch_host_state_since_timestamp_seconds{{host="{_esc(n)}"}} {h["since"]:.0f}' for n, h in sorted(hosts.items())]
        lines.append("# TYPE fleet_patch_host_changed_tasks gauge")
        lines += [f'fleet_patch_host_changed_tasks{{host="{_esc(n)}"}} {h["changed"]}' for n, h in sorted(hosts.items())]
        lines.append("# TYPE fleet_patch_host_task_info gauge")
        lines += [f'fleet_patch_host_task_info{{host="{_esc(n)}",task="{_esc(h["task"] or "-")}"}} 1' for n, h in sorted(hosts.items())]
        return ("\n".join(lines) + "\n").encode()

    def _push(self, quiet=False) -> bool:
        req = urllib.request.Request(self.url, data=self._render(), method="PUT",
                                     headers={"Content-Type": "text/plain; version=0.0.4"})
        try:
            urllib.request.urlopen(req, timeout=5, context=self.ctx).read()
            return True
        except Exception as e:
            if not self.warned and not quiet:
                self.warned = True
                self._display.warning(f"fleet_patch_progress: push to {self.url} failed ({e}); continuing without it")
            return False

    def _pusher(self):
        last = 0.0
        while True:
            self.wake.wait(timeout=30)
            self.wake.clear()
            if self.stop:
                # The end-of-run state MUST land, or the dashboard stays frozen on the
                # last pushed step. Retry: the Pushgateway hostname resolves through
                # Pi-hole on athena, so a run that reboots athena ends while its DNS
                # is still coming up (2026-12-10: stuck on "rebooting").
                deadline = time.time() + FINAL_RETRY_S
                while not (ok := self._push(quiet=True)) and time.time() < deadline:
                    time.sleep(5)
                self.final_ok = ok
                return
            wait = 1.0 - (time.time() - last)
            if wait > 0:
                time.sleep(wait)
            # Changes push within a second; long quiet waits (Longhorn rebuilds) still
            # heartbeat every 30 s so the dashboard's "last update" proves the run is alive.
            if self.dirty or time.time() - last > 25:
                self.dirty = False
                self._push()
                last = time.time()
