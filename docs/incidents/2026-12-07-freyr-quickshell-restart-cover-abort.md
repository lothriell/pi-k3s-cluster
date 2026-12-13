# Incident: quickshell SIGABRT during remote `omarchy update` (restart cover)

- **Host:** freyr (Omarchy, Arch)
- **Date:** Mon 2026-12-07, crashes at 15:41:05 and 15:42:43 CET
- **Severity:** Low. Cosmetic only, no data loss, desktop shell recovered by itself
- **Status:** Resolved (workaround in playbook 80, 2026-12-07) — upstream bug, fix not merged yet
- **Audience:** the Claude/agent that maintains the Ansible scripts that update this machine

## TL;DR

Our Ansible job runs `omarchy update` over Tailscale SSH (`ansible` user → `sudo -u <personal_user>`).
The update restarts the Omarchy shell twice via `/usr/bin/omarchy-restart-shell`.
That script starts a small helper, `quickshell -n -p /usr/share/omarchy/shell/restart-cover.qml`,
**using the caller's environment**. The SSH/Ansible environment has no `WAYLAND_DISPLAY`,
so Qt cannot find a display, calls `qFatal` and the helper aborts (SIGABRT). Each restart
produces 2 core-dump entries (the cover and quickshell's crash-reporter child) and a
"Process crashed" desktop notification. 2 restarts per update → 4 crash entries per run.

The real shell is unaffected because it is respawned through `hyprctl dispatch`.

## Evidence

`coredumpctl list`:

```
Mon 2026-12-07 15:41:05 CET   66854 1000 1000 SIGABRT none  /usr/bin/quickshell
Mon 2026-12-07 15:41:05 CET   66856 1000 1000 SIGABRT none  /usr/bin/quickshell
Mon 2026-12-07 15:42:43 CET  104657 1000 1000 SIGABRT none  /usr/bin/quickshell
Mon 2026-12-07 15:42:43 CET  104659 1000 1000 SIGABRT none  /usr/bin/quickshell
```

- Command line: `quickshell -n -p /usr/share/omarchy/shell/restart-cover.qml`
  (the paired PID's command line is just `/usr/bin/quickshell`, the crash-reporter child).
- Control group: `/user.slice/user-1001.slice/session-c47.scope`, owner UID 1001 (`ansible`).
- Session c47 was opened at 15:36:34 by tailscaled SSH (`ssh-user "ansible"`, Ansible `sudo -H -S -n -u root`, `BECOME-SUCCESS`).
- No core was stored: "Resource limits disable core dumping" (the SSH session has `ulimit -c 0`).
- Each crash happens right before `omarchy-shell: Exiting due to IPC request`, which is
  the start of `omarchy-restart-shell`.
- The update upgraded omarchy 4.5.0-3 → 4.6.0-1, quickshell → 0.3.2.r7.g2b4501a-15,
  qt6-base/declarative/wayland → 6.12.1, hyprland → 0.57.2-12. The bug is in
  `omarchy-restart-shell`, not in these package versions.
- No OOM and no other resource problem.

Reproduced by hand without a display:

```
$ env -u WAYLAND_DISPLAY -u DISPLAY quickshell -n -p /usr/share/omarchy/shell/restart-cover.qml
WARN qt.qpa.xcb: could not connect to display
FATAL: This application failed to start because no Qt platform plugin could be initialized.
→ exit 134 (SIGABRT, core dumped)
```

## Root cause

In `/usr/bin/omarchy-restart-shell`, the part that supports running "outside the session
(e.g. over ssh)" works out `HYPRLAND_INSTANCE_SIGNATURE` from `$XDG_RUNTIME_DIR/hypr`, but
never sets `WAYLAND_DISPLAY`. The comment above the cover launch says the cover "quits at once where it
has no display to cover". In practice Qt aborts.

## Upstream status (checked 2026-12-07)

- Issue **omacom/omarchy#21721** (open) describes exactly this, including the SSH trigger.
  Nothing new to add there, so don't comment just to say "me too".
- PR **#21743** (open, not merged) finds the session's Wayland socket, or skips the cover when
  there is none. The issue thread reports it tested OK. This is the preferred fix.
- PR **#21050** (open, not merged) skips the cover when no Wayland socket exists.

When either PR ships in an omarchy package, this stops on its own.

## Requested change in the Ansible scripts

Give the task that runs `omarchy update` (or anything that runs `omarchy restart shell` /
`omarchy-restart-shell`) the desktop session's Wayland display.

On this host the socket is `wayland-1` (`/run/user/1000/wayland-1`, matching
`hyprctl instances -j` → `wl_socket: "wayland-1"`). Don't hard-code it if the playbook targets
other machines. Find it at run time instead, for example:

```yaml
- name: Find the user's Wayland socket
  become: true
  become_user: "{{ personal_user }}"
  ansible.builtin.shell: |
    set -o pipefail
    sig=$(ls -t /run/user/1000/hypr | head -n1)
    HYPRLAND_INSTANCE_SIGNATURE=$sig hyprctl instances -j | jq -r '.[0].wl_socket'
  args: { executable: /bin/bash }
  register: wl_socket
  changed_when: false
  failed_when: false

- name: Run omarchy update
  become: true
  become_user: "{{ personal_user }}"
  environment:
    XDG_RUNTIME_DIR: /run/user/1000
    WAYLAND_DISPLAY: "{{ wl_socket.stdout | default('wayland-1', true) }}"
  ansible.builtin.command: omarchy update   # keep the existing invocation/flags
```

Notes:
- `XDG_RUNTIME_DIR` must be the user's runtime dir, or neither the socket nor `hypr/` is found.
- If no desktop session is running (nobody logged in), leave `WAYLAND_DISPLAY` unset. Then the
  bug still produces crash entries, but nobody is there to see the notifications.
- Don't fix this by editing `/usr/bin/omarchy-restart-shell` on the host. The next omarchy
  package update overwrites it.
- Don't mute `/usr/bin/quickshell` with `omarchy-crash-mute`. That would also hide crashes of
  the real desktop shell.

## How to check the fix

After the next Ansible update run:

```bash
coredumpctl list /usr/bin/quickshell --since today   # expect no new SIGABRT entries for the run
journalctl --since "<run start>" | grep -E 'systemd-coredump.*quickshell'
```

The restart cover should show a brief screen freeze, then a fade, instead of the bar just flickering.

## Cleanup / follow-up

- Nothing to restore on the host. The diagnosis made no system changes.
- Once a fix for #21721 ships in the `omarchy` package, the `WAYLAND_DISPLAY` workaround is
  harmless but can be removed.

## Resolution (2026-12-07, kubernetes repo)

Written on freyr by a local agent session (`~/Work/`), picked up from the controller. Claims verified on
the host: 4 `SIGABRT` quickshell entries at 15:41:05 / 15:42:43 (the 16:20 one is the manual repro from a
terminal), and `/usr/bin/omarchy-restart-shell` sets `HYPRLAND_INSTANCE_SIGNATURE` but never `WAYLAND_DISPLAY`.

Fix: `ansible/playbooks/80-upgrade-packages.yml`, task "omarchy update -y" — the shell detects the
desktop user's live socket (`/run/user/$uid/wayland-N`) and passes `WAYLAND_DISPLAY` only when one exists
(`${wl:+WAYLAND_DISPLAY=$wl}`); no session → unset, as the incident asks. Done inline in the existing
`setsid … env …` command rather than as separate tasks, so the gum/tty and cwd workarounds stay intact.
The detection line was tested on freyr (→ `wayland-1`), playbook syntax-check OK. Not exercised by a real
update yet — verify with `coredumpctl list /usr/bin/quickshell --since today` after the next Omarchy run.
Remove the env once omacom/omarchy#21721 is fixed in the `omarchy` package.
