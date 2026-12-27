# Homelab routing

Run `sudo bash network/install.sh` from the repository on tassadar. Keep a LAN console available. This assumes the existing WireGuard profile, Transmission firewall and routing repair timer are installed. It does not copy private keys, restart Docker, restart Tailscale or reboot.

| Traffic | Intended route |
| --- | --- |
| Default internet | Mullvad via us-chi-wg-301 |
| Cloudflared, Crafty, 7 Days | LAN gateway via the existing WireGuard source rules |
| Transmission 10.253.0.0/24 | Mullvad only, with replies to web clients on TCP 9091 allowed |
| 192.168.0.0/16 | Main table, including routed LANs via 192.168.20.1 |
| Tailscale peers | Table 52 at priority 50 |
| Tailscale IPv4 transport marked 0x80000/0xff0000 | Main table at priority 51 |

The routing service runs after WireGuard and before Docker and Tailscale. It pins the IPv4 main-table lookup (excluding the default) and Mullvad fallback to priorities 1000 and 1001. This keeps exceptions 50–95 ahead of wg-quick even when it chooses priorities 48 and 49 on restart. The timer checks these rules every minute. The existing wg-quick-routing-repair timer checks active WireGuard profiles. Docker waits for WireGuard's startup attempt and the Transmission firewall. Ordering alone does not block ordinary apps if WireGuard fails. Transmission retains its separate nftables rules and readiness mount. A direct Cloudflare connector does not change the outbound route of the applications behind it.

At the next Docker start, new automatically allocated networks use /24s from 10.248.0.0/16. Reserve that range and 10.253.0.0/24 outside the LAN and tailnet. Keep the DHCP reservation for 192.168.20.16. The external transmission_vpn network must survive Docker network pruning. To rebuild it run `sudo bash apps/transmission/install-vpn.sh`.

## Verification after installation and again after reboot

Run these from the repository after services settle.

```bash
systemctl --failed
systemctl is-active homelab-routing.timer wg-quick-routing-repair.timer transmission-vpn docker
ip route get 192.168.10.113
ip route get 1.1.1.1
ip route get 1.1.1.1 mark 0x80000
tailscale status
docker exec transmission curl -4fsS --max-time 10 https://am.i.mullvad.net/connected
sudo nft list table inet transmission_vpn
python3 network/check-glance.py
```

Expect enp1s0, us-chi-wg-301 and enp1s0 respectively. Check that Tailscale reports online and receives network maps. The marked route is a proposed fix for coordination timeouts. Check the journal with `journalctl -b -u tailscaled -n 40` if they continue.

The Glance check runs locally, skips public Cloudflare domains and router links, and forces .lan. HTTPS names to local NPM. It accepts authentication challenges and redirects. Verify DNS, login and page loads from a LAN client and a remote tailnet client separately. Do not take down WireGuard to test while relying on remote access.
