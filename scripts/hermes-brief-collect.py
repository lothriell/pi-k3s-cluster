#!/usr/bin/env python3
"""hermes-brief-collect.py — facts for the Hermes brief (odin phase 5, 2026-12-23).

Runs on the macmini (fleet controller) at 08:30 and 20:30 via the LaunchDaemon from
playbook 43. Collects what we already produce, with no LLM involved:
  release-watcher digest, alerts-digest.sh (alerts 7d, Wazuh, fleet OS updates),
  Trivy criticals per image (+ new in 24 h), Helm releases whose running image is OLDER than
  the chart's appVersion (the Loki 3.6.11 trap), game-server players (patch windows),
  owner's known-issues notes (pipeline/hermes-brief-known-issues.md, with expiry dates),
  and what changed since the previous collection.
Then: redact private IPs, refuse to ship anything that looks like a secret, cap the size
(Hermes's local model reads it as a cron pre-run data block), and copy it to odin's
read-only inbox /Users/hermes/.hermes/inbox/brief-YYYYMMDD-HH.md (keeps 14 days).

Usage: scripts/hermes-brief-collect.py [--dry-run]   (--dry-run prints, ships nothing)
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
STATE = Path.home() / "Library/Application Support/hermes-brief"
MAX_CHARS = 7000           # Hermes cron context budget is ~8k; leave room for the header
SECTION_LINES = 40
PF_PORT = 19090
DRY = "--dry-run" in sys.argv
os.environ["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"


def main_yml(key):
    m = re.search(rf"^{key}:\s*\"?([^\s\"#]+)", (REPO / "ansible/inventory/group_vars/all/main.yml").read_text(), re.M)
    return m.group(1) if m else ""


def run(cmd, timeout=120, env=None):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        return r.stdout
    except Exception as e:  # each section degrades to a one-line note
        return f"(failed: {e.__class__.__name__})"


def prom(q):
    url = f"http://127.0.0.1:{PF_PORT}/api/v1/query?query=" + urllib.parse.quote(q)
    with urllib.request.urlopen(url, timeout=20) as r:
        return json.load(r)["data"]["result"]


def clip(text, n=SECTION_LINES):
    lines = [l.rstrip() for l in text.strip().splitlines() if l.strip()]
    return "\n".join(lines[:n] + ([f"  … {len(lines) - n} more lines"] if len(lines) > n else []))


def ver(s):
    return tuple(int(x) for x in re.findall(r"\d+", s.split("-")[0])[:4])


def section_release():
    pods = run(["kubectl", "-n", "monitoring", "get", "pods", "--sort-by=.metadata.creationTimestamp", "-o", "name"]).split()
    pods = [p for p in pods if "release-watcher" in p]
    if not pods:
        return "(no release-watcher run pod)"
    out = run(["kubectl", "-n", "monitoring", "logs", pods[-1]])
    return clip("\n".join(l for l in out.splitlines() if not l.startswith("digest sent")))


def section_alerts():
    env = dict(os.environ, PROM_URL=f"http://127.0.0.1:{PF_PORT}",
               WAZUH_SSH=f"ansible@{run(['ssh', '-G', 'wazuh']).split('hostname ')[1].split()[0]}")
    return clip(run([str(REPO / "scripts/alerts-digest.sh")], timeout=300, env=env), 60)


def section_trivy():
    by = "namespace,image_repository,image_tag"
    now = prom(f'sum by ({by})(trivy_image_vulnerabilities{{severity="Critical"}}) > 0')
    new = prom(f'sum by ({by})(trivy_image_vulnerabilities{{severity="Critical"}}) - '
               f'sum by ({by})(trivy_image_vulnerabilities{{severity="Critical"}} offset 24h) > 0')
    total = sum(float(r["value"][1]) for r in now)
    rows = sorted(now, key=lambda r: -float(r["value"][1]))
    lines = [f"total critical: {int(total)} in {len(rows)} images"]
    lines += [f"  {int(float(r['value'][1])):>3}  {r['metric'].get('namespace')}  "
              f"{r['metric'].get('image_repository')}:{r['metric'].get('image_tag')}" for r in rows[:12]]
    lines.append("new in the last 24 h: " + (", ".join(
        f"{r['metric'].get('image_repository')}:{r['metric'].get('image_tag')} +{int(float(r['value'][1]))}"
        for r in new) or "none"))
    return "\n".join(lines)


def section_chart_images():
    out = []
    for r in json.loads(run(["helm", "list", "-A", "-o", "json"]) or "[]"):
        app = r["app_version"].lstrip("v")
        manifest = run(["helm", "get", "manifest", r["name"], "-n", r["namespace"]])
        for img in sorted(set(re.findall(r'image:\s*"?([^\s"]+)', manifest))):
            name, _, tag = img.rpartition(":")
            if not name or "@" in tag or not ver(tag) or not ver(app):
                continue
            # the chart's own product: image path contains the chart name, same major version
            # (skips sidecars like prometheus-config-reloader v0.x under prometheus v3), and older
            chart_name = r["chart"].rsplit("-", 1)[0]
            base = name.rsplit("/", 1)[-1]
            same = 2 if ver(app)[0] == 0 else 1   # 0.x: the minor is the "major"
            if chart_name in name and ver(tag)[:same] == ver(app)[:same] and ver(tag) < ver(app):
                out.append(f"  {r['namespace']}/{r['name']}: runs {base}:{tag}, chart {r['chart']} ships app {r['app_version']}")
    return "\n".join(out) or "  none (every chart's main image is at or above its appVersion)"


def section_known():
    """Owner's notes (pipeline/hermes-brief-known-issues.md): tracked issues Hermes shouldn't rank
    as new. Expired notes are kept but marked, so a forgotten note asks for a re-check."""
    f = REPO / "pipeline/hermes-brief-known-issues.md"
    if not f.exists():
        return "  (no notes file)"
    today = time.strftime("%Y-%m-%d")
    out = []
    for line in f.read_text().splitlines():
        m = re.match(r"-\s*\[until (\d{4}-\d{2}-\d{2})\]\s*(.+)", line.strip())
        if m:
            out.append(f"  - {m.group(2)}" + ("" if m.group(1) >= today else f"  [EXPIRED {m.group(1)}: re-check, still true?]"))
    return "\n".join(out) or "  none"


def section_players():
    rows = prom("amp_instance_active_users")
    busy = [f"{r['metric'].get('instance_name') or r['metric'].get('instance')}: {int(float(r['value'][1]))}"
            for r in rows if float(r["value"][1]) > 0]
    return "players online now: " + (", ".join(busy) if busy else "none (game VMs can be patched)")


def sanitize(text):
    text = re.sub(r"\b(?:10|100|127)\.\d{1,3}\.\d{1,3}\.\d{1,3}\b|\b192\.168\.\d{1,3}\.\d{1,3}\b|"
                  r"\b172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b", "<ip>", text)
    bad = [p for p in (r"(?i)\b(password|passwd|secret|api[_-]?key|token|bearer)\b\s*[:=]\s*\S{6,}",
                       r"\b(ghp|gho|glpat|xox[bp])[-_][A-Za-z0-9]{10,}", r"-----BEGIN [A-Z ]*PRIVATE KEY",
                       r"\b[A-Za-z0-9+/=_-]{48,}\b") if re.search(p, text)]
    return text, bad


def main():
    STATE.mkdir(parents=True, exist_ok=True)
    pf = subprocess.Popen(["kubectl", "-n", "monitoring", "port-forward", "svc/prometheus-server", f"{PF_PORT}:80"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(20):
            try:
                prom("vector(1)")
                break
            except Exception:
                time.sleep(1)
        parts = [f"# Homelab brief data — {time.strftime('%Y-%m-%d %H:%M %Z')}"]
        for title, fn in (("Release digest (latest release-watcher run)", section_release),
                          ("Alerts, Wazuh, fleet OS updates", section_alerts),
                          ("Trivy critical CVEs by image", section_trivy),
                          ("Helm releases running an image older than the chart ships", section_chart_images),
                          ("Game servers (patch windows for ubuntu-g-01/g-02/gm-01)", section_players),
                          ("Known issues (owner's notes: already tracked, mention only if worse or EXPIRED)", section_known)):
            try:
                body = fn()
            except Exception as e:
                body = f"(section failed: {e.__class__.__name__})"
            parts.append(f"## {title}\n{body}")
    finally:
        pf.terminate()
    text = "\n\n".join(parts)

    prev = STATE / "last.md"
    if prev.exists():
        old = set(prev.read_text().splitlines())
        changed = [l for l in text.splitlines() if l not in old and l.strip() and not l.startswith("#")]
        text += "\n\n## Changed since the previous collection\n" + (clip("\n".join(changed), 25) or "  nothing")

    text, bad = sanitize(text)
    if bad:
        sys.exit(f"refusing to ship: secret-like pattern(s) {bad}")
    if len(text) > MAX_CHARS:
        text = text[:MAX_CHARS - 60] + "\n\n[… cut at the size cap]"
    if DRY:
        print(text)
        print(f"\n--- {len(text)} chars", file=sys.stderr)
        return
    prev.write_text(text)

    # Tailnet, not LAN: macOS Local Network privacy blocks LAN connections of this launchd job (2026-12-28).
    odin = f"ansible@{main_yml('tailscale_odin')}"
    name = time.strftime("brief-%Y%m%d-%H.md")
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
        f.write(text)
    ssh = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ProxyJump=none"]
    # 3 tries, 1 min apart: worst case ~8 min, still well before the brief (09:00 / 21:00)
    for attempt in range(1, 4):
        try:
            subprocess.run(["scp", "-q", *ssh, f.name, f"{odin}:/tmp/{name}"], check=True, timeout=60)
            subprocess.run(["ssh", *ssh, odin,
                            f"sudo install -o root -g wheel -m 0644 /tmp/{name} /Users/hermes/.hermes/inbox/{name} && "
                            f"rm -f /tmp/{name} && sudo find /Users/hermes/.hermes/inbox -name 'brief-*.md' -mtime +14 -delete"],
                           check=True, timeout=60)
            break
        except subprocess.SubprocessError as e:
            print(f"copy attempt {attempt}/3 failed: {e.__class__.__name__}", file=sys.stderr, flush=True)
            if attempt == 3:
                raise
            time.sleep(60)
    os.unlink(f.name)
    print(f"shipped {name} ({len(text)} chars)")


if __name__ == "__main__":
    main()
