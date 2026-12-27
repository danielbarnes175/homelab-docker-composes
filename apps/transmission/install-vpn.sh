#!/usr/bin/env bash
# Run from the repository with sudo bash apps/transmission/install-vpn.sh
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
fail() { echo "ERROR: $*" >&2; exit 1; }
(( EUID == 0 )) || fail "Run with sudo."
# The shell's USER would otherwise override Transmission's .env username.
unset USER PASS PEERPORT
compose=(docker compose --env-file .env -f docker-compose.yml)
"${compose[@]}" config --quiet
image=$("${compose[@]}" config --images)
docker image inspect "$image" >/dev/null || docker pull "$image"
wg show us-chi-wg-301 >/dev/null
systemd-analyze verify "$PWD/transmission-vpn.service"
nft -c -f transmission-vpn.nft
network=transmission_vpn
bridge=br-transmission
subnet=10.253.0.0/24
replace_network=false
if docker network inspect "$network" >/dev/null 2>&1; then
    actual=$(docker network inspect -f '{{.Driver}} {{index .Options "com.docker.network.bridge.name"}}' "$network")
    [[ $actual == "bridge $bridge" ]] || fail "Unexpected network configuration."
    others=$(docker network inspect -f '{{range .Containers}}{{println .Name}}{{end}}' "$network" | grep -vx transmission || :)
    [[ -z $others ]] || fail "Other containers are using $network."
    current=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$network")
    case "$current" in
        "$subnet") ;;
        192.168.0.0/20) replace_network=true ;;
        *) fail "Unexpected subnet $current on $network." ;;
    esac
else
    ! ip link show "$bridge" >/dev/null 2>&1 || fail "$bridge already exists."
fi

install -m 0644 transmission-vpn.nft /etc/transmission-vpn.nft
install -m 0644 transmission-vpn.service /etc/systemd/system/transmission-vpn.service
systemctl daemon-reload
systemctl enable transmission-vpn.service
systemctl restart transmission-vpn.service
test -f /run/transmission-vpn/ready
if $replace_network; then
    "${compose[@]}" down --timeout 90
    docker network rm "$network"
fi
docker network inspect "$network" >/dev/null 2>&1 ||
    docker network create --driver bridge --subnet "$subnet" -o com.docker.network.bridge.name="$bridge" "$network"

# Test with a disposable client before replacing the running container.
probe=(docker run --rm --network "$network" --dns 10.64.0.1 --entrypoint curl "$image")
check_exit() {
    local result
    result=$("$@" -4fsS --max-time 15 https://am.i.mullvad.net/json)
    grep -Eq '"mullvad_exit_ip"[[:space:]]*:[[:space:]]*true' <<<"$result" ||
        fail "Mullvad did not confirm a VPN exit."
}
check_exit "${probe[@]}"
# The LAN gateway is routed outside WireGuard. A blocked TCP connection
# must increment our drop counter. No host routing or tunnel changes needed.
drops() {
    nft list chain inet transmission_vpn forward |
        awk '/counter packets .* drop/ {print $(NF-3)}'
}
before=$(drops)
[[ $before =~ ^[0-9]+$ ]] || fail "Cannot read firewall counter."
rc=0
"${probe[@]}" --noproxy '*' --max-time 3 -s -o /dev/null http://192.168.20.1/ || rc=$?
after=$(drops)
[[ $rc == 28 && $after -gt $before ]] || fail "Non-VPN path test failed."
echo "Mullvad and non-VPN block checks passed."

# If any deployment or live check fails, leave Transmission stopped.
trap 'echo "Verification failed. Stopping Transmission." >&2; docker stop -t 90 transmission || true' EXIT
"${compose[@]}" up -d --force-recreate --timeout 90
[[ $(docker inspect -f '{{len .NetworkSettings.Networks}} {{.HostConfig.Dns}}' transmission) == '1 [10.64.0.1]' ]]
addr=$(docker inspect -f '{{.NetworkSettings.Networks.transmission_vpn.IPAddress}}' transmission)
ip -4 route get 1.1.1.1 from "$addr" iif "$bridge" | grep -q 'dev us-chi-wg-301 '
check_exit docker exec transmission curl
for attempt in {1..30}; do
    code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:9091/transmission/rpc || :)
    if [[ $code == 401 || $code == 409 ]]; then
        trap - EXIT
        echo "Transmission is running. VPN route, exit, configured DNS and web endpoint verified."
        exit 0
    fi
    sleep 2
done
fail "Transmission RPC did not respond as expected."
