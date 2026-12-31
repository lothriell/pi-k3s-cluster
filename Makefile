# =============================================================================
# Raspberry Pi CM5 K3s Cluster - Makefile
# =============================================================================
#
# This Makefile orchestrates the provisioning and management of a K3s
# Kubernetes cluster running on Raspberry Pi Compute Module 5 nodes.
#
# Usage:
#   make              - Show this help message
#   make all          - Full cluster build from scratch
#   make status       - Quick health check
#   make nuke         - Tear everything down (destructive!)
#
# Prerequisites:
#   - Ansible, kubectl, helm installed locally
#   - SSH access to all Pi nodes
#   - Inventory configured in ansible/inventory/
#
# =============================================================================

.DEFAULT_GOAL := help

# Node addresses (adjust to match your network)
# These should match the hostnames/IPs in ansible/inventory/hosts.yml
PI_1 := rpi-k3s-1
PI_2 := rpi-k3s-2
PI_3 := rpi-k3s-3
PI_4 := rpi-k3s-4
X86_1 := k3s-x86-1
X86_2 := k3s-x86-2

# Helm chart pins for charts installed straight from the Makefile (2026-11-29, DR-5 pre-drill:
# unpinned = a rebuild silently takes whatever is newest). Bump deliberately after a render-diff.
LONGHORN_CHART_VERSION := 1.13.1
METALLB_CHART_VERSION := 0.16.2
TRIVY_OPERATOR_CHART_VERSION := 0.39.0
PI_USER := ansible

# Ansible flags
ANSIBLE_PLAYBOOK := ansible-playbook
ANSIBLE_DIR := ansible/playbooks

# Helm repos (added idempotently in targets that need them)
HELM := helm
KUBECTL := kubectl

# =============================================================================
# Core Targets
# =============================================================================

.PHONY: help
help: ## Show all available targets with descriptions
	@echo ""
	@echo "  Raspberry Pi CM5 K3s Cluster"
	@echo "  ============================="
	@echo ""
	@grep -E '^[a-zA-Z0-9_-]+:.*##' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*##"}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo ""

.PHONY: all
all: prepare k3s cert-manager post-install metallb pihole tailscale longhorn backup restore-volumes monitoring forgejo argocd cloudflare trivy-operator headlamp network-policies pihole-monitor backup-relabel ## Full cluster build (prepare -> ... -> pihole-monitor -> backup-relabel)

# =============================================================================
# Provisioning Stages
# =============================================================================

.PHONY: flash
flash: ## Flash a CM5 node: make flash NODE=rpi-k3s-1 [IMAGE=path/to/image]
	@scripts/flash-node.sh $(NODE) $(IMAGE)

.PHONY: bootstrap
bootstrap: ## Create 'ansible' service account on all Linux cluster nodes (run once, uses your personal account)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-bootstrap-user.yml --ask-become-pass

.PHONY: bootstrap-macos
bootstrap-macos: ## Create 'ansible' service account on macOS hosts (macmini, etc.) — run once
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-bootstrap-macos-user.yml --ask-become-pass

.PHONY: mac-bundle
mac-bundle: ## Setup bundle for a new personal Mac, built from this Mac's config — HOST=<name>
	@scripts/mac-bootstrap/make-bundle.sh "$(HOST)"

.PHONY: bootstrap-manual-node
bootstrap-manual-node: ## Create 'ansible' service account on a standalone Ubuntu node (Wazuh etc.) — pass HOSTS=security_stack
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-bootstrap-user.yml --ask-become-pass -e "target_hosts=$(HOSTS)"

.PHONY: bootstrap-desktop
bootstrap-desktop: ## Step 1 for a new Linux desktop: create 'ansible' account (asks your sudo password) — HOST=<name>
	@test -n "$(HOST)" || { echo "usage: make bootstrap-desktop HOST=<name>"; exit 1; }
	ANSIBLE_PRIVATE_KEY_FILE=$$HOME/.ssh/id_ed25519 $(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-bootstrap-user.yml -e target_hosts=desktops --limit $(HOST) --ask-become-pass -u $$USER

.PHONY: desktop-onboard
desktop-onboard: ## Step 2 for a new Linux desktop: shell, CA trust, Wazuh agent + os-release fix, sshd hardening — HOST=<name>
	@test -n "$(HOST)" || { echo "usage: make desktop-onboard HOST=<name>"; exit 1; }
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-setup-shell.yml -e target_hosts=desktops --limit $(HOST)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/16-trust-homielab-ca.yml --limit localhost,$(HOST)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/13-deploy-wazuh-agent.yml -e target_hosts=desktops --limit $(HOST)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/26-desktop-wazuh-os-release.yml --limit $(HOST)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/25-harden-desktop-ssh.yml --limit $(HOST)

.PHONY: harden-server-ssh
harden-server-ssh: ## sshd key-only baseline (role ssh-hardening) on every non-desktop Linux host — optional HOST=<name>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/32-harden-server-ssh.yml $(if $(HOST),--limit $(HOST),)

.PHONY: harden-macos-ssh
harden-macos-ssh: ## sshd key-only baseline (role ssh-hardening) on the Macs, one at a time, undoes itself if a check fails — optional HOST=<name>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/48-harden-macos-ssh.yml $(if $(HOST),--limit $(HOST),)

.PHONY: amp-update
amp-update: ## CubeCoders AMP update on the game servers — controller first, then targets (playbook 33) — optional HOST=<name>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/33-amp-update.yml $(if $(HOST),--limit $(HOST),)

.PHONY: amp-watchdog
amp-watchdog: ## Timer that restarts a crashed AMP ADS panel on the game servers (playbook 42) — optional HOST=<name>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/42-amp-ads-watchdog.yml $(if $(HOST),--limit $(HOST),)

.PHONY: host-monitoring
host-monitoring: ## Standalone-host node-exporter (+ SMART on physical) for inventory group host_monitoring (playbook 36, task #87.1); then 04 --tags prometheus
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/36-host-monitoring.yml

.PHONY: gpu-exporter
gpu-exporter: ## NVIDIA GPU exporter container next to Ollama on gpu_servers (playbook 09 --tags gpu-exporter, task #87.1); then 04 --tags prometheus
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/09-deploy-ollama.yml --tags gpu-exporter

.PHONY: pve-monitoring
pve-monitoring: ## Proxmox host exporters — node-exporter + SMART collector + prometheus-pve-exporter (playbook 35, task #87.1)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/35-pve-monitoring.yml

.PHONY: pve-templates
pve-templates: ## Proxmox cloud-init VM templates (Debian 13, Ubuntu 26.04) with the fleet SSH keys; existing ones are left alone (playbook 46)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/46-pve-templates.yml $(ARGS)

.PHONY: pve-vzdump
pve-vzdump: ## Proxmox vzdump of the stateful VMs (wazuh, g-01) to a thin LV on the boot SSD, job defined but off (playbook 34) — ARGS="-e run_now=true" backs up now
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/34-pve-vzdump.yml $(ARGS)

.PHONY: personal-nopasswd
personal-nopasswd: ## Personal user passwordless sudo on every Linux host except opted-out ones (loki) — optional HOST=<name>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/31-personal-user-nopasswd.yml $(if $(HOST),--limit $(HOST),)

.PHONY: desktop-tpm-unlock
desktop-tpm-unlock: ## Omarchy desktop: LUKS root unlocks from the TPM2 at boot (systemd initramfs); prints the one-time enroll command — HOST=<name>
	@test -n "$(HOST)" || { echo "usage: make desktop-tpm-unlock HOST=<name>"; exit 1; }
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/30-desktop-tpm-unlock.yml --limit $(HOST)

.PHONY: update-status
update-status: ## Fleet OS update status: pending packages, security count, reboot needed (read-only; also digest §5)
	@scripts/update-status.sh

.PHONY: desktop-lid-fix
desktop-lid-fix: ## Omarchy laptop: lid-close suspends on the Hyprland switch EVENT, logind ignores lid state (missed lid-open = suspend loop, loki 11-29) — HOST=<name>
	@test -n "$(HOST)" || { echo "usage: make desktop-lid-fix HOST=<name>"; exit 1; }
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/38-desktop-lid-switch.yml --limit $(HOST)

.PHONY: shell
shell: ## Setup zsh + oh-my-posh + eza on all Linux nodes (for personal user)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-setup-shell.yml

.PHONY: shell-macos
shell-macos: ## Setup zsh + oh-my-posh + eza + ghostty config on macOS nodes
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-setup-shell-macos.yml

.PHONY: prepare
prepare: ## Prepare nodes (packages, config, networking)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/01-prepare-nodes.yml

.PHONY: k3s
k3s: ## Install K3s on server and agents
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/02-install-k3s.yml

.PHONY: k3s-upgrade
k3s-upgrade: ## Serial, health-gated in-place K3s upgrade of all 7 nodes: make k3s-upgrade K3S_TARGET=v1.36.4+k3s1 [CHECK=1]
	@test -n "$(K3S_TARGET)" || { echo "usage: make k3s-upgrade K3S_TARGET=v1.36.x+k3s1 [CHECK=1]"; exit 2; }
	./scripts/k3s-upgrade.sh $(K3S_TARGET) $(if $(CHECK),--check,)

.PHONY: post-install
post-install: ## Post-install tasks (kubeconfig, labels, etc.)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/03-post-install.yml

coredns: ## Re-apply CoreDNS placement (2 replicas, zone=home) + local-domain zone (playbook 03 --tags coredns,ingress)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/03-post-install.yml --tags coredns,ingress

# =============================================================================
# Service Deployments
# =============================================================================

.PHONY: metallb
metallb: ## Deploy MetalLB load balancer via Helm
	$(HELM) repo add metallb https://metallb.github.io/metallb 2>/dev/null || true
	$(HELM) repo update
	$(HELM) upgrade --install metallb metallb/metallb \
		--version $(METALLB_CHART_VERSION) \
		-n metallb-system \
		--create-namespace \
		--wait
	@METALLB_RANGE=$$(grep '^metallb_ip_range:' ansible/inventory/group_vars/all/main.yml | sed 's/metallb_ip_range: *//' | tr -d '"'); \
		if [ -z "$$METALLB_RANGE" ]; then echo "ERROR: metallb_ip_range not found in group_vars/all/main.yml" >&2; exit 1; fi; \
		sed "s|{{ metallb_ip_range }}|$$METALLB_RANGE|g" k8s/metallb/metallb-config.yml.j2 > /tmp/metallb-config.yml
	$(KUBECTL) apply -f /tmp/metallb-config.yml

.PHONY: cert-manager
cert-manager: ## Deploy cert-manager + internal-CA ClusterIssuer chain (seeds CA from vault.yml if available)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/17-deploy-cert-manager.yml

.PHONY: trust-ca-export
trust-ca-export: ## Export the homielab root CA cert to /tmp/homielab-ca.crt for client trust
	@$(KUBECTL) -n cert-manager get secret homielab-ca-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/homielab-ca.crt
	@echo "Root CA exported to /tmp/homielab-ca.crt"
	@echo "Trust steps for Mac / Windows / iPad: see docs/internal-ca-trust.md"
	@$(KUBECTL) -n cert-manager get secret homielab-ca-tls -o jsonpath='{.data.ca\.crt}' | base64 -d \
	  | openssl x509 -noout -subject -issuer -dates 2>/dev/null || true

.PHONY: trust-ca-push
trust-ca-push: ## Push the homielab root CA to macOS (profile), Linux desktops (system trust, headless) and Windows/WSL (CurrentUser store) via Ansible
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/16-trust-homielab-ca.yml

.PHONY: ca-backup
ca-backup: ## Capture the live homielab CA cert+key into vault.yml so a rebuild can restore the same root
	@scripts/ca-backup.sh

.PHONY: monitoring
monitoring: ## Deploy monitoring stack (Prometheus, Grafana, etc.)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/04-deploy-monitoring.yml

.PHONY: forgejo
forgejo: ## Deploy Forgejo git server (personal repos, Windows sync)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/06-deploy-forgejo.yml

.PHONY: argocd
argocd: ## Deploy ArgoCD for GitOps continuous deployment
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/07-deploy-argocd.yml

.PHONY: cloudflare
cloudflare: ## Deploy Cloudflare tunnel for external access
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/06-deploy-cloudflare.yml

.PHONY: pihole-monitor
pihole-monitor: ## Deploy Pi-hole DNS monitor on athena (ntfy + Promtail + alert rules)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/10-deploy-pihole-monitor.yml

.PHONY: watchdog
watchdog: ## Deploy external monitoring dead-man's-switch on athena (pages if Prometheus/Alertmanager dies)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/15-deploy-monitoring-watchdog.yml

.PHONY: ssh-aliases
ssh-aliases: ## Distribute fleet ssh aliases (~/.ssh/config managed block) to all managed hosts
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/00-setup-ssh-aliases.yml

.PHONY: harden-wsl
harden-wsl: ## Harden WSL nodes: key-only sshd + boot-enable + Tailscale MTU workaround (thorwsl)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/19-harden-wsl-node.yml

harden-desktop-ssh: ## Desktop sshd key-only + ufw enabled, 22 scoped to home subnets/tailnet (HOST=<name> or all desktops)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/25-harden-desktop-ssh.yml $(if $(HOST),--limit $(HOST),)

.PHONY: tailscale-monitor
tailscale-monitor: ## Deploy tailnet peer-offline monitor on athena (pages if always-on nodes drop off Tailscale)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/18-deploy-tailscale-monitor.yml

.PHONY: trivy-operator
trivy-operator: ## Install Trivy Operator (Helm) into trivy-system ns and scrape CVEs/configs
	$(HELM) repo add aqua https://aquasecurity.github.io/helm-charts/ 2>/dev/null || true
	$(HELM) repo update aqua
	$(HELM) upgrade --install trivy-operator aqua/trivy-operator \
		--version $(TRIVY_OPERATOR_CHART_VERSION) \
		-n trivy-system \
		--create-namespace \
		-f k8s/trivy/values-trivy-operator.yml \
		--wait --timeout 5m

.PHONY: headlamp
headlamp: ## Deploy Headlamp Kubernetes web UI dashboard
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/14-deploy-headlamp.yml

.PHONY: vaultwarden
vaultwarden: ## Deploy Vaultwarden (self-hosted Bitwarden) LAN-only at vault.<local_domain>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/20-deploy-vaultwarden.yml

.PHONY: authentik
authentik: ## Deploy Authentik (LAN-only OIDC for Grafana + ArgoCD) at authentik.<local_domain>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/15-deploy-authentik.yml

.PHONY: defectdojo
defectdojo: ## Deploy DefectDojo (vulnerability management) at defectdojo.<local_domain>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/21-deploy-defectdojo.yml

.PHONY: diode
diode: ## Deploy the diode server + orb-agent on the GPU node (NetBox Discovery; pairs with `make netbox`). CHECK=1 for --check
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/27-deploy-diode.yml $(if $(CHECK),--check,)

.PHONY: control-keys
control-keys: ## Authorize extra controller keys (control_pubkeys, e.g. macmini) for ansible fleet-wide + personal user on gpu_servers
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/28-authorize-control-keys.yml

.PHONY: fleet-upgrade
fleet-upgrade: ## Patch the whole fleet (playbook 80), refreshing this controller's Ansible FIRST; ARGS="--limit …" passes through. Long runs: make on-macmini CMD="make fleet-upgrade"
	@scripts/fleet-upgrade.sh $(ARGS)

.PHONY: mac-upgrade
mac-upgrade: ## Upgrade the Macs (macmini + Air): brew formulae + tailscaled system daemon refresh (playbook 80, macOS phases only)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/80-upgrade-packages.yml --limit macos_nodes

.PHONY: on-macmini
on-macmini: ## Run a long job on the macmini in tmux (survives Air lid-close): make on-macmini CMD="ansible-playbook ansible/playbooks/80-upgrade-packages.yml"
	@scripts/on-macmini.sh $(if $(NAME),-n $(NAME),) -- $(CMD)

.PHONY: netbox
netbox: ## Deploy NetBox (IPAM/DCIM eval) at netbox.<local_domain>
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/24-deploy-netbox.yml

.PHONY: wazuh-dojo-export
wazuh-dojo-export: ## Deploy daily Wazuh→DefectDojo vulnerability export (timer on the Wazuh VM)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/22-deploy-wazuh-dojo-export.yml

.PHONY: tailscale-versions
tailscale-versions: ## Audit the RUNNING tailscaled version on every host (+ this Mac) vs latest stable — Mac daemons lag brew (see script header)
	@scripts/tailscale-versions.sh

.PHONY: open-webui
open-webui: ## Deploy Open WebUI (chat UI for Ollama) + SearXNG web search — plain manifests; PVC only if absent (restore-volumes creates it on a rebuild); ingress = open-webui-local from playbook 03
	kubectl apply -f k8s/open-webui/open-webui.yml
	@kubectl -n open-webui get pvc open-webui-data >/dev/null 2>&1 && echo "pvc open-webui-data exists — left as is" || kubectl apply -f k8s/open-webui/pvc.yml
	@kubectl -n open-webui get secret searxng-secret >/dev/null 2>&1 && echo "secret searxng-secret exists — left as is" || kubectl -n open-webui create secret generic searxng-secret --from-literal=secret="$$(openssl rand -hex 32)"
	kubectl apply -f k8s/open-webui/searxng.yml -f k8s/network-policies/open-webui.yml

.PHONY: node-power
node-power: ## Power sensors (RAPL, Pi PMIC) → node_exporter textfile on physical Linux hosts (playbook 45)
	ansible-playbook ansible/playbooks/45-node-power.yml

.PHONY: grafana-mcp
grafana-mcp: ## Grafana MCP server for Open WebUI (read-only; needs vault grafana_mcp_token = Viewer service-account token)
	ansible-playbook ansible/playbooks/41-deploy-grafana-mcp.yml

.PHONY: services
services: authentik vaultwarden netbox defectdojo backup-mirror open-webui grafana-mcp backup-relabel ## Post-`all` service tier (everything live that is NOT in the base chain), ends with backup-relabel so restored PVCs enrol

.PHONY: rebuild
rebuild: all services ## Full DR rebuild = base chain (`all`) + service tier (`services`); the runbook's scenario-2 one-liner

.PHONY: zap-dast zap-dast-run
zap-dast: ## Deploy weekly OWASP ZAP baseline DAST of the public eve URL → DefectDojo (CronJob in trivy-system)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/21-deploy-defectdojo.yml --tags zap-dast

zap-dast-run: ## Same as zap-dast, then run one scan immediately and wait for the Dojo import
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/21-deploy-defectdojo.yml --tags zap-dast -e run_now=true

.PHONY: pihole
pihole: ## Pi-hole LAN DNS on K3s (one pod per home node, own address pihole_ip; needs vault pihole_admin_password; playbook 47)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/47-deploy-pihole.yml

.PHONY: network-policies
network-policies: ## Apply all namespace NetworkPolicies (requires target namespaces to exist)
	$(KUBECTL) apply -f k8s/network-policies/

.PHONY: wazuh-indexer wazuh-indexer-check
wazuh-indexer: ## Wazuh VM indexer tuning: 2g heap, 1-shard template, monthly alert indices, ISM retention (re-run after Wazuh upgrades)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/29-tune-wazuh-indexer.yml

wazuh-indexer-check: ## Report Wazuh indexer tuning drift (check mode, changes nothing)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/29-tune-wazuh-indexer.yml --check --diff

.PHONY: wazuh-rules wazuh-rules-check
wazuh-rules: ## Wazuh manager local rule overrides (feed-noise kernel CVEs → level 3; validates + rolls back)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/37-wazuh-local-rules.yml

wazuh-rules-check: ## Show Wazuh local-rule drift (check mode, changes nothing)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/37-wazuh-local-rules.yml --check --diff

.PHONY: wazuh-agent
wazuh-agent: ## Install Wazuh agent on target hosts (HOSTS=sff_nodes by default)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/13-deploy-wazuh-agent.yml $(if $(HOSTS),-e "target_hosts=$(HOSTS)",)

.PHONY: backup
backup: ## Configure etcd + Longhorn backups (local snapshots + R2 offsite)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/11-configure-backups.yml

.PHONY: backup-mirror backup-mirror-run
backup-mirror: ## DR-2: configure the R2 → Backblaze B2 mirror (CronJob + Longhorn BackupTarget b2); needs b2_* in vault/main
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/23-configure-backup-mirror.yml

backup-mirror-run: ## DR-2: same as backup-mirror, then start a one-off sync job immediately
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/23-configure-backup-mirror.yml -e run_now=true

.PHONY: claude-backup-install
claude-backup-install: ## DR-2: install the daily launchd job that backs up ~/.claude to B2 on THIS Mac (needs rclone remote b2-claude)
	@sed -e "s|__REPO__|$(CURDIR)|g" -e "s|__HOME__|$$HOME|g" scripts/launchd/com.homielab.claude-backup.plist > $$HOME/Library/LaunchAgents/com.homielab.claude-backup.plist
	@launchctl unload $$HOME/Library/LaunchAgents/com.homielab.claude-backup.plist 2>/dev/null || true
	@launchctl load -w $$HOME/Library/LaunchAgents/com.homielab.claude-backup.plist
	@echo "installed; first run fires now (RunAtLoad) — tail -f ~/Library/Logs/claude-backup.log"

.PHONY: remove-lxd
remove-lxd: ## Remove the unused LXD snap + lxd-installer (CVE-2025-54289) from game_servers, or HOSTS=<pattern>; refuses hosts with LXD instances (playbook 39)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/39-remove-unused-lxd.yml $(if $(HOSTS),-e lxd_remove_hosts=$(HOSTS),)

.PHONY: known-hosts-watch-install
known-hosts-watch-install: ## Install the launchd tripwire on THIS Mac: logs who writes hostless ~/.ssh/known_hosts lines, then strips them (breaks podman)
	@sed -e "s|__REPO__|$(CURDIR)|g" -e "s|__HOME__|$$HOME|g" scripts/launchd/com.homielab.known-hosts-watch.plist > $$HOME/Library/LaunchAgents/com.homielab.known-hosts-watch.plist
	@launchctl unload $$HOME/Library/LaunchAgents/com.homielab.known-hosts-watch.plist 2>/dev/null || true
	@launchctl load -w $$HOME/Library/LaunchAgents/com.homielab.known-hosts-watch.plist
	@echo "installed; findings → ~/Library/Logs/known-hosts-watch.log (quiet while the file is clean)"

.PHONY: backup-relabel
tasks: ## Regenerate pipeline/tasks.md (session task board) from pipeline/todo.md + docs/improvement-plan.md
	@python3 scripts/pipeline-tasks.py

tasks-check: ## Fail if pipeline/tasks.md is stale vs its sources (run in /wrapup before commit)
	@python3 scripts/pipeline-tasks.py --check

backup-relabel: ## Re-apply backup labels after services come up (called at end of `make all`; also run after any one-off `make vaultwarden`/`make forgejo`/etc.)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/11-configure-backups.yml --tags longhorn

.PHONY: restore-volumes
restore-volumes: ## Restore stateful PVCs from R2 backups (runs after longhorn+backup on rebuild)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/12-restore-volumes.yml

.PHONY: restore-volumes-dry-run
restore-volumes-dry-run: ## Print which PVCs would be restored from R2 (safe, read-only)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/12-restore-volumes.yml --tags "preflight,discover,resolve"

.PHONY: longhorn
longhorn: ## Deploy Longhorn distributed storage
	$(HELM) repo add longhorn https://charts.longhorn.io 2>/dev/null || true
	$(HELM) repo update longhorn
	$(HELM) upgrade --install longhorn longhorn/longhorn \
		--version $(LONGHORN_CHART_VERSION) \
		-n longhorn-system \
		--create-namespace \
		-f k8s/longhorn/values-longhorn.yml \
		--wait --timeout 5m
	$(KUBECTL) patch storageclass local-path -p '{"metadata": {"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'
	@$(MAKE) --no-print-directory longhorn-etcd-guard

.PHONY: longhorn-engine-upgrade
longhorn-engine-upgrade: ## Live-upgrade all Longhorn volume engines to the default engine image (serial, health-gated; run after `make longhorn`; DRY=1 to preview)
	@./scripts/longhorn-engine-upgrade.sh $(if $(DRY),--dry-run,)

.PHONY: longhorn-etcd-guard
longhorn-etcd-guard: ## Block Longhorn replica scheduling on etcd nodes (task #64: backup I/O on control-plane eMMC stalls etcd, drops kube-vip leases)
	@for n in rpi-k3s-1 rpi-k3s-2 rpi-k3s-3; do \
		found=0; \
		for i in $$(seq 1 60); do \
			$(KUBECTL) -n longhorn-system get nodes.longhorn.io $$n >/dev/null 2>&1 && { found=1; break; }; \
			sleep 5; \
		done; \
		if [ $$found -eq 1 ]; then \
			$(KUBECTL) -n longhorn-system patch nodes.longhorn.io $$n --type merge -p '{"spec":{"allowScheduling":false}}'; \
		else \
			echo "WARNING: nodes.longhorn.io/$$n never appeared — etcd guard NOT applied to it" >&2; \
		fi; \
	done
	@echo "Longhorn scheduling state:"
	@$(KUBECTL) -n longhorn-system get nodes.longhorn.io -o custom-columns=NODE:.metadata.name,ALLOW_SCHEDULING:.spec.allowScheduling

.PHONY: tailscale
tailscale: ## Deploy Tailscale for secure remote access (subnet router on server node)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/08-deploy-tailscale.yml

# =============================================================================
# Cluster Operations
# =============================================================================

.PHONY: status
status: ## Show cluster node and pod status (+ Longhorn disk-leak scan)
	@echo "--- Nodes ---"
	$(KUBECTL) get nodes -o wide
	@echo ""
	@echo "--- All Pods ---"
	$(KUBECTL) get pods -A
	@echo ""
	@$(MAKE) --no-print-directory disk-leak-check
	@echo ""
	@$(MAKE) --no-print-directory alerts

.PHONY: alerts
hermes-brief-collector: ## Hermes brief collector LaunchDaemon on the macmini (08:30/20:30 → odin inbox → 09:00/21:00 Telegram brief; playbook 43)
	ansible-playbook ansible/playbooks/43-hermes-brief-collector.yml

alerts: ## Alerts digest: firing now + fired last 7d (RECURRING flagged) + Wazuh level>=10 (WINDOW=7d WAZUH_MIN_LEVEL=10)
	@./scripts/alerts-digest.sh

.PHONY: disk-leak-check
disk-leak-check: ## Scan all nodes for wedged Longhorn replicas holding deleted files (df>>du phantom disk)
	@echo "--- Longhorn disk-leak scan (df + wedged-replica detector) ---"
	@ansible k3s_cluster -b -m script -a 'scripts/check-longhorn-disk-leak.sh 2' 2>/dev/null \
	  | grep -hoE '((rpi-k3s-[0-9]|k3s-x86-[0-9]|minisforum-c) +df:[^"\]*)|(WARN [^"\]*)' \
	  | sort -u \
	  || true
	@echo "(WARN lines = a process holding >2 GiB of DELETED longhorn data; see memory feedback_longhorn_phantom_disk_orphan_replica for remediation)"

.PHONY: nuke
nuke: ## Destroy the entire cluster (DANGEROUS)
	@scripts/nuke-cluster.sh

.PHONY: ping
ping: ## Test Ansible connectivity to all nodes
	ansible all -m ping

# =============================================================================
# SSH Convenience Targets
# =============================================================================

.PHONY: ssh-1
ssh-1: ## SSH into rpi-k3s-1 (HA server, cluster-init)
	ssh $(PI_USER)@$(PI_1)

.PHONY: ssh-2
ssh-2: ## SSH into rpi-k3s-2 (HA server, joining)
	ssh $(PI_USER)@$(PI_2)

.PHONY: ssh-3
ssh-3: ## SSH into rpi-k3s-3 (HA server, joining)
	ssh $(PI_USER)@$(PI_3)

.PHONY: ssh-4
ssh-4: ## SSH into rpi-k3s-4 (agent)
	ssh $(PI_USER)@$(PI_4)

.PHONY: ssh-x86-1
ssh-x86-1: ## SSH into k3s-x86-1 (Proxmox VM agent, remote site)
	ssh $(PI_USER)@$(X86_1)

.PHONY: ssh-x86-2
ssh-x86-2: ## SSH into k3s-x86-2 (Proxmox VM agent, remote site)
	ssh $(PI_USER)@$(X86_2)

.PHONY: valheim-rcon
valheim-rcon: ## Valheim in-game broadcasts: BepInEx + ValheimRcon on the AMP instance (playbook 40); RESTART=1 restarts it (kicks players — gate with scripts/when-games-empty.sh)
	$(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/40-valheim-rcon.yml --tags install $(if $(RESTART),-e valheim_restart=true,)

.PHONY: valheim-say
valheim-say: ## Centre-screen message to everyone on the Valheim server: make valheim-say MSG="Server restarts in 5 minutes" (CMD=say for chat)
	VALHEIM_MSG="$(MSG)" $(ANSIBLE_PLAYBOOK) $(ANSIBLE_DIR)/40-valheim-rcon.yml --tags say $(if $(CMD),-e valheim_cmd=$(CMD),)
