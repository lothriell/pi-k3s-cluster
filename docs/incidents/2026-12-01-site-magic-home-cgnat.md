# Incident — Site Magic tunnel down: HOME UCG got a non-public (CGNAT) WAN address from the carrier

**Status:** Resolved
**Severity:** High
**Opened:** 2026-12-01 05:11 CET (04:11Z)
**Resolved:** 2026-12-01 ~14:21 CET (link back 12:30, last volume rebuilt 14:21)
**Discovered by:** RemoteSiteLinkDown page; session 2026-12-01
**Resolved by:** user (the ISP, static IP); session 2026-12-01
**Impact:** k3s-x86-1/2 NotReady, AMP monitoring blind, Wazuh unreachable from home; 16 of 17 Longhorn
volumes degraded. Home-side services kept answering.

## Symptom

- 05:11 CET: home WAN blip (public eve probes down 05:10–05:14, both cloudflared pods restarted 05:12), then
  11 alerts at once, all of them this outage. RemoteSiteLinkDown firing 05:13–12:30 CET.
- Both sites kept internet; nothing crossed the tunnel in either direction. pve-1 and its 8 VMs never restarted.
- Site Manager → SD-WAN (user screenshot): "must include at least one gateway with a public IP";
  HOME UCG WAN in 100.64.0.0/10, REMOTE UCG RFC1918 as always.

## Root cause

Per the user's call with the ISP: the home line drew from a **pool of public addresses**; when the pool is
exhausted the carrier assigns a **non-public** one. After the 05:11 reconnect HOME UCG got a CGNAT address, so
neither Site Magic gateway was public. Same symptom as 2026-11-10, which the carrier then attributed to a
bridge → router firmware flip; whether that outage was really pool exhaustion too is not known.

Misread during diagnosis: the egress address seen from inside (api.ipify.org) was taken as a hint that the
UCG's WAN was public. Behind CGNAT that is the carrier's NAT address and proves nothing; only the WAN IP shown on
the UCG / SD-WAN page decides it.

## Fix

User called the ISP and **purchased a static public IP**. The home egress address changed and the tunnel
re-peered; x86-1/2 scraped again from 12:31 CET, 7/7 Ready. Down ~7 h 20 min (2026-11-10: ~27 h).
No cluster changes; no on-demand backups taken (the 03:00 nightly set had completed before the drop).

## Verification

- 12:31–12:33 CET: ping both directions OK, 7/7 nodes Ready, 0 alerts firing, Wazuh 15 of 18 agents Active
  (loki/freyr/hel offline, powered off), 10 Longhorn rebuilds in progress.

## Next steps

- [x] (2026-12-01 14:21 CET) All 17 Longhorn volumes healthy, 33 replicas running; all rebuilt without intervention
  (16/17 by 13:58, DefectDojo pg 16 GB last).
- Open, tracked in plan #88: HOME UCG WAN shows the purchased static address (not a pool lease) and the SD-WAN banner is gone (user).
- [x] Archive to `docs/incidents/`, add the index row, reset this file.
