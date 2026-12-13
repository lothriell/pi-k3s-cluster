#!/usr/bin/env python3
# Generates k8s/monitoring/dashboards/fleet-patching.json (state codes/colours must match
# ansible/plugins/callback/fleet_patch_progress.py). Usage: scripts/gen-fleet-patching-dashboard.py OUT.json
import json, os, sys

DS = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
NODES = 'job=~"node-exporter|fleet-node|pve-node"'

# state code → (text, colour); must match ansible/plugins/callback/fleet_patch_progress.py
STATES = [
    ("pending", "#3d4451"), ("queued", "#6e7c91"), ("checking", "#8ab8ff"),
    ("warning players", "#b877d9"), ("updating", "#3274d9"), ("draining", "#fade2a"),
    ("rebooting", "#ff9830"), ("storage sync", "#ca95e5"), ("verifying", "#96d98d"),
    ("done", "#37872d"), ("failed", "#e02f44"), ("offline", "#646464"),
]
# Per-host steps: shared with the callback (code = index).
SPEC = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ansible", "plugins", "callback", "fleet_patch_steps.json")))
assert [s for s, _ in STATES] == SPEC["states"], "STATES out of sync with fleet_patch_steps.json"
STEP_MAP = [{"type": "value", "options": {str(i): {"text": s["name"], "color": s["color"], "index": i}
                                          for i, s in enumerate(SPEC["steps"])}}]
STATE_MAP = [{"type": "value", "options": {str(i): {"text": t.upper() if t in ("done", "failed") else t, "color": c, "index": i}
                                           for i, (t, c) in enumerate(STATES)}}]

pid = 0
def panel(type_, title, x, y, w, h, targets, **kw):
    global pid
    pid += 1
    p = {"id": pid, "type": type_, "title": title, "datasource": DS,
         "gridPos": {"x": x, "y": y, "w": w, "h": h},
         "targets": [dict({"datasource": DS, "refId": chr(65 + i)}, **t) for i, t in enumerate(targets)]}
    p.update(kw)
    return p

def stat(title, x, y, w, h, expr, unit="none", mappings=None, thresholds=None, color_mode="background",
         text_mode="value", fields="", desc="", instant=True, fmt="time_series", graph="none", color=None):
    d = {"unit": unit, "mappings": mappings or [],
         "thresholds": {"mode": "absolute", "steps": thresholds or [{"color": "#5794f2", "value": None}]},
         "color": color or {"mode": "thresholds"}}
    return panel("stat", title, x, y, w, h, [{"expr": expr, "instant": instant, "format": fmt, "legendFormat": "__auto"}],
                 description=desc,
                 fieldConfig={"defaults": d, "overrides": []},
                 options={"colorMode": color_mode, "graphMode": graph, "justifyMode": "center", "textMode": text_mode,
                          "wideLayout": True, "showPercentChange": False,
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": fields, "values": False}})

def row(title, y, collapsed=False):
    global pid
    pid += 1
    return {"id": pid, "type": "row", "title": title, "collapsed": collapsed, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}

panels = []
y = 0
panels.append(row("Current run", y)); y += 1

panels.append(stat("Run", 0, y, 4, 5, "max(fleet_patch_run_status)",
    mappings=[{"type": "value", "options": {"0": {"text": "RUNNING", "color": "#3274d9", "index": 0},
                                            "1": {"text": "SUCCESS", "color": "#37872d", "index": 1},
                                            "2": {"text": "FAILED", "color": "#e02f44", "index": 2}}},
              {"type": "special", "options": {"match": "null", "result": {"text": "NO RUN YET", "color": "#3d4451", "index": 3}}}],
    desc="Status of the latest patch run (playbook 80 / 81). Stays on the last result until the next run."))
panels.append(stat("Phase", 4, y, 7, 5, "max by (phase) (fleet_patch_phase_info)", fmt="table",
    fields="/^phase$/", color_mode="none", desc="Play the run is in (or finished)."))
panels.append(stat("Elapsed", 11, y, 3, 5,
    "((max(fleet_patch_run_end_timestamp_seconds) > 0) or on() vector(time())) - on() max(fleet_patch_run_start_timestamp_seconds)",
    unit="dtdurations", color_mode="none"))
g = panel("gauge", "Progress", 14, y, 3, 5,
    [{"expr": "100 * sum(fleet_patch_hosts{state=~\"done|offline\"}) / sum(fleet_patch_hosts)", "instant": True}],
    description="Hosts finished (done, or offline and skipped) out of all hosts in the run.",
    fieldConfig={"defaults": {"unit": "percent", "min": 0, "max": 100, "decimals": 0,
                              "color": {"mode": "continuous-BlYlRd" if False else "continuous-GrYlRd"},
                              "thresholds": {"mode": "absolute", "steps": [{"color": "#3274d9", "value": None}, {"color": "#37872d", "value": 100}]}},
                 "overrides": []},
    options={"showThresholdMarkers": False, "showThresholdLabels": False, "sizing": "auto",
             "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}})
g["fieldConfig"]["defaults"]["color"] = {"mode": "thresholds"}
panels.append(g)
panels.append(stat("Last update", 17, y, 3, 5, "time() - max(push_time_seconds{job=\"fleet_patch\"})",
    unit="s", color_mode="value",
    thresholds=[{"color": "#37872d", "value": None}, {"color": "#fade2a", "value": 120}, {"color": "#8e8e8e", "value": 900}],
    desc="Seconds since the run last reported. A running run heartbeats every 30 s — if this grows while Run says RUNNING, the playbook died (Ctrl-C, controller asleep)."))
pie = panel("piechart", "Hosts by state", 20, y, 4, 5,
    [{"expr": "fleet_patch_hosts > 0", "instant": True, "legendFormat": "{{state}}"}],
    fieldConfig={"defaults": {"color": {"mode": "palette-classic"}, "unit": "none"},
                 "overrides": [{"matcher": {"id": "byName", "options": t},
                                "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]} for t, c in STATES]},
    options={"pieType": "donut", "displayLabels": ["value"], "legend": {"displayMode": "list", "placement": "right", "showLegend": True},
             "tooltip": {"mode": "single"}, "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}})
panels.append(pie)
y += 5

now = stat("Now on each machine", 0, y, 24, 6, "max by (host) (fleet_patch_host_step)",
    mappings=STEP_MAP, thresholds=[{"color": "#3d4451", "value": None}], color_mode="background", text_mode="value_and_name",
    desc="What the patch run is doing on each machine right now — the step its current task belongs to "
         "(steps: ansible/plugins/callback/fleet_patch_steps.json). After the run: done / done · rebooted / "
         "done · reboot pending (LUKS passphrase) / failed / offline. Hover a machine in the table for the exact task.")
now["targets"][0]["legendFormat"] = "{{host}}"
now["fieldConfig"]["defaults"]["noValue"] = "no run yet"
now["options"]["justifyMode"] = "center"
now["options"]["orientation"] = "auto"
now["options"]["text"] = {"titleSize": 13, "valueSize": 17}
panels.append(now)
y += 6

tl = panel("state-timeline", "Patch timeline", 0, y, 24, 12,
    # Pushgateway holds the last run's final values forever and Prometheus re-scrapes them every
    # 10 s, so a bare query paints a "done" bar for days. Only draw while a run is going
    # (status 0) and for 15 min after it ends.
    [{"expr": "fleet_patch_host_state and on() (fleet_patch_run_status == 0 or (time() - fleet_patch_run_end_timestamp_seconds) < 900)",
      "legendFormat": "{{host}}", "interval": "15s"}],
    description="One row per machine: what the patch run was doing to it over time, drawn while a run is going and for 15 min after it ends. Hover for the state; the table below names the task.",
    # Fixed colour, NOT thresholds: with mergeValues + thresholds mode the state-timeline
    # turns values into threshold ranges and ignores the mappings (bars read "-∞+").
    fieldConfig={"defaults": {"mappings": STATE_MAP, "color": {"mode": "fixed", "fixedColor": "#3d4451"},
                              "custom": {"fillOpacity": 85, "lineWidth": 0}}, "overrides": []},
    options={"mergeValues": True, "showValue": "auto", "alignValue": "center", "rowHeight": 0.85,
             "legend": {"showLegend": False}, "tooltip": {"mode": "single"}})
panels.append(tl)
y += 12

# Machines table
tbl = panel("table", "Machines", 0, y, 16, 12, [
    {"expr": "max by (host) (fleet_patch_host_step)", "instant": True, "format": "table"},
    {"expr": "max by (host, task) (fleet_patch_host_task_info)", "instant": True, "format": "table"},
    {"expr": f'max by (host, release) (label_replace(node_uname_info{{{NODES}}}, "host", "$1", "instance", "(.*)"))', "instant": True, "format": "table"},
    {"expr": f'max by (host) (label_replace(time() - node_boot_time_seconds{{{NODES}}}, "host", "$1", "instance", "(.*)"))', "instant": True, "format": "table"},
    {"expr": "time() - max by (host) (fleet_patch_host_step_since_timestamp_seconds)", "instant": True, "format": "table"},
    {"expr": "max by (host) (fleet_patch_host_changed_tasks)", "instant": True, "format": "table"},
    {"expr": 'max by (host) (label_replace(max by (node) (kube_node_status_condition{condition="Ready",status="true"}) + 2 * max by (node) (kube_node_spec_unschedulable), "host", "$1", "node", "(.*)"))', "instant": True, "format": "table"},
], description="Every machine Prometheus sees plus every host in the patch run. Kernel and uptime come from node-exporter, so a fresh reboot shows as a small uptime.")
tbl["transformations"] = [
    {"id": "joinByField", "options": {"byField": "host", "mode": "outer"}},
    {"id": "filterFieldsByName", "options": {"include": {"names": ["host", "Value #A", "task", "Value #E", "release", "Value #D", "Value #G", "Value #F"]}}},
    {"id": "organize", "options": {
        "indexByName": {"host": 0, "Value #A": 1, "Value #E": 2, "task": 3, "release": 4, "Value #D": 5, "Value #G": 6, "Value #F": 7},
        "renameByName": {"host": "Machine", "Value #A": "Step", "task": "Current task", "Value #E": "In step",
                         "release": "Kernel", "Value #D": "Uptime", "Value #G": "K8s node", "Value #F": "Changes"}}},
    {"id": "sortBy", "options": {"sort": [{"field": "Machine"}]}},
]
def ov(name, props):
    return {"matcher": {"id": "byName", "options": name}, "properties": props}
tbl["fieldConfig"] = {"defaults": {"custom": {"align": "left", "cellOptions": {"type": "auto"}, "filterable": False}},
    "overrides": [
        ov("Step", [{"id": "mappings", "value": STEP_MAP}, {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                     {"id": "custom.width", "value": 170}, {"id": "noValue", "value": "not in run"},
                     {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "#2c3235", "value": None}]}}]),
        ov("In step", [{"id": "unit", "value": "dtdurations"}, {"id": "custom.width", "value": 110}]),
        ov("Uptime", [{"id": "unit", "value": "dtdurations"}, {"id": "custom.width", "value": 130},
                      {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "#ff9830", "value": None}, {"color": "#d8d9da", "value": 3600}]}}]),
        ov("K8s node", [{"id": "mappings", "value": [{"type": "value", "options": {
                            "0": {"text": "NotReady", "color": "#e02f44", "index": 0}, "1": {"text": "Ready", "color": "#37872d", "index": 1},
                            "2": {"text": "NotReady · cordoned", "color": "#e02f44", "index": 2}, "3": {"text": "Ready · cordoned", "color": "#fade2a", "index": 3}}}]},
                        {"id": "custom.cellOptions", "value": {"type": "color-text"}}, {"id": "noValue", "value": "—"}, {"id": "custom.width", "value": 150}]),
        ov("Changes", [{"id": "custom.width", "value": 80}, {"id": "custom.align", "value": "right"}]),
        ov("Kernel", [{"id": "custom.width", "value": 170}]),
        ov("Machine", [{"id": "custom.width", "value": 130}]),
    ]}
tbl["options"] = {"showHeader": True, "cellHeight": "sm", "footer": {"show": False}}
panels.append(tbl)

panels.append(stat("Longhorn volumes healthy", 16, y, 4, 4,
    'count(max by (volume) (longhorn_volume_robustness) == 1) or vector(0)',
    thresholds=[{"color": "#37872d", "value": None}], color_mode="background", graph="area", instant=False,
    desc="Volumes with all replicas healthy. Between nodes, the playbook waits until this is all of them."))
panels.append(stat("Degraded", 20, y, 4, 4,
    'count(max by (volume) (longhorn_volume_robustness) == 2) or vector(0)',
    thresholds=[{"color": "#37872d", "value": None}, {"color": "#ff9830", "value": 1}], color_mode="background", graph="area", instant=False))
panels.append(panel("bargauge", "Replica rebuilds", 16, y + 4, 8, 8,
    [{"expr": "max by (pvc_namespace, pvc) (longhorn_engine_rebuild_progress)", "instant": True, "legendFormat": "{{pvc_namespace}}/{{pvc}}"}],
    description="Replicas being rebuilt after a node came back. Empty = nothing rebuilding.",
    fieldConfig={"defaults": {"unit": "percent", "min": 0, "max": 100, "color": {"mode": "continuous-BlPu"},
                              "thresholds": {"mode": "absolute", "steps": [{"color": "#5794f2", "value": None}]}}, "overrides": []},
    options={"displayMode": "gradient", "orientation": "horizontal", "showUnfilled": True, "valueMode": "color", "namePlacement": "top",
             "sizing": "auto", "minVizHeight": 14, "maxVizHeight": 22,
             "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}))
y += 12

panels.append(row("Machines over time", y)); y += 1
panels.append(panel("state-timeline", "Reachability (node-exporter up)", 0, y, 12, 10,
    [{"expr": f'max by (instance) (up{{{NODES}}})', "legendFormat": "{{instance}}"}],
    description="Gaps are reboots (or a host that went offline).",
    fieldConfig={"defaults": {"mappings": [{"type": "value", "options": {"0": {"text": "down", "color": "#e02f44", "index": 0},
                                                                         "1": {"text": "up", "color": "#37872d", "index": 1}}}],
                              "color": {"mode": "fixed", "fixedColor": "#646464"},
                              "custom": {"fillOpacity": 80, "lineWidth": 0}}, "overrides": []},
    options={"mergeValues": True, "showValue": "never", "rowHeight": 0.8, "legend": {"showLegend": False}, "tooltip": {"mode": "single"}}))
panels.append(panel("state-timeline", "K3s nodes (Ready / cordoned)", 12, y, 12, 10,
    [{"expr": 'max by (node) (kube_node_status_condition{condition="Ready",status="true"}) + 2 * max by (node) (kube_node_spec_unschedulable)', "legendFormat": "{{node}}"}],
    description="Drain = cordoned (yellow); reboot = NotReady (red).",
    fieldConfig={"defaults": {"mappings": [{"type": "value", "options": {
                    "0": {"text": "NotReady", "color": "#e02f44", "index": 0}, "1": {"text": "Ready", "color": "#37872d", "index": 1},
                    "2": {"text": "NotReady · cordoned", "color": "#c4162a", "index": 2}, "3": {"text": "cordoned", "color": "#fade2a", "index": 3}}}],
                              "color": {"mode": "fixed", "fixedColor": "#646464"},
                              "custom": {"fillOpacity": 80, "lineWidth": 0}}, "overrides": []},
    options={"mergeValues": True, "showValue": "auto", "rowHeight": 0.8, "legend": {"showLegend": False}, "tooltip": {"mode": "single"}}))
y += 10
panels.append(panel("state-timeline", "Kernel per machine", 0, y, 24, 9,
    [{"expr": f'max by (instance, release) (node_uname_info{{{NODES}}})', "legendFormat": "{{instance}} {{release}}"}],
    description="A new segment = the machine came back on a different kernel.",
    fieldConfig={"defaults": {"color": {"mode": "palette-classic"}, "custom": {"fillOpacity": 70, "lineWidth": 0},
                              "mappings": [{"type": "value", "options": {"1": {"text": " "}}}]}, "overrides": []},
    options={"mergeValues": True, "showValue": "never", "rowHeight": 0.8, "legend": {"showLegend": False}, "tooltip": {"mode": "single"}}))

dash = {
    "annotations": {"list": [{
        "name": "Reboots", "enable": True, "iconColor": "#ff9830", "datasource": DS,
        "expr": f'changes(node_boot_time_seconds{{{NODES}}}[2m]) > 0', "step": "60s",
        "titleFormat": "reboot", "textFormat": "{{instance}}", "useValueForTime": False}]},
    "description": "Live progress of the patch playbooks (80/81) via the fleet_patch_progress Ansible callback → Pushgateway, plus machine state from node-exporter / kube-state-metrics / Longhorn.",
    "editable": True, "graphTooltip": 1, "links": [], "liveNow": False, "refresh": "10s", "schemaVersion": 39,
    "tags": ["fleet", "patching", "upgrades"], "templating": {"list": []},
    "time": {"from": "now-3h", "to": "now"}, "timepicker": {"refresh_intervals": ["5s", "10s", "30s", "1m", "5m"]},
    "timezone": "browser", "title": "Fleet Patching", "uid": "fleet-patching", "version": 1, "weekStart": "",
    "panels": panels,
}
json.dump(dash, open(sys.argv[1], "w"), indent=2, ensure_ascii=False)
print("panels", len(panels))
