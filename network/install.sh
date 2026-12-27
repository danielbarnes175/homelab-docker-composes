#!/bin/bash
# Run locally as root. Do not restart Docker, Tailscale or WireGuard here.
set -euo pipefail
cd "$(dirname "$0")"
(( EUID == 0 )) || { echo 'Run with sudo.' >&2; exit 1; }
if [[ -e /etc/docker/daemon.json ]] && ! cmp -s docker-pools.json /etc/docker/daemon.json; then
    echo 'Existing daemon.json differs. Merge the address pool manually before installing.' >&2
    exit 1
fi
dockerd --validate --config-file "$PWD/docker-pools.json"
install -m 755 homelab-routing /usr/local/sbin/
systemd-analyze verify "$PWD"/homelab-routing.{timer,service}
install -m 644 homelab-routing.{service,timer} /etc/systemd/system/
install -Dm644 wireguard-routing.conf /etc/systemd/system/wg-quick@us-chi-wg-301.service.d/homelab-routing.conf
install -Dm644 docker-routing.conf /etc/systemd/system/docker.service.d/homelab-routing.conf
install -Dm644 docker-pools.json /etc/docker/daemon.json
systemctl daemon-reload
systemctl enable docker tailscaled wg-quick@us-chi-wg-301 transmission-vpn wg-quick-routing-repair.timer
# Replace the old non-idempotent IPv4 peer rule service without deleting its live route.
systemctl disable tailscale-route-fix.service
systemctl enable --now homelab-routing.service homelab-routing.timer
systemctl start wg-quick-routing-repair.timer
systemctl start wg-quick-routing-repair.service
ip -4 route get 192.168.10.113 | grep "dev enp1s0"
ip -4 route get 1.1.1.1 mark 0x80000 | grep 'dev enp1s0'
ip -4 route get 1.1.1.1 | grep 'dev us-chi-wg-301'
