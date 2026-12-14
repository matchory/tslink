#!/usr/bin/env bash
# End-to-end test against a headscale control server on this host: builds
# tslink from source, installs it as the plugin "tslink", and checks tailnet
# reachability, ACLs, DNS upstreams, plugin restarts and ephemeral nodes.
# Needs Docker, sudo, curl and jq; no Tailscale account. It replaces the
# host's plugin "tslink" and runs a tailscaled of its own on the host, so run
# it on a disposable machine such as CI, without another tailscaled.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PLUGIN=tslink
DATA=/var/lib/docker-plugins/tailscale
HEADSCALE_IMAGE=docker.io/headscale/headscale:0.29.4@sha256:8833f828b414c0907b7e5c71da76473216fe17cce0818a166b536ec552c0903f
ALPINE=alpine:3.24@sha256:294b683cb724975bec92580e1e685676bd4b50bda910ddb8c51d4cabeaec77e6
PYTHON=python:3.13-alpine@sha256:2d9aefe2fef018a7eb2c13064c89c71929800fd2e5dccdbf52ea5da5bb8d929a
# The upgrade test starts from v0.3.4, which mounted the data directory from
# the host, and upgrades to this build, pushed to a registry on this host
PREVIOUS_AMD64=ghcr.io/matchory/tslink:v0.3.4-amd64@sha256:ffdcdd93334a41999e6e5f5bad999f8f90ecfd9ff8a9c86d25cae2de53316645
PREVIOUS_ARM64=ghcr.io/matchory/tslink:v0.3.4-arm64@sha256:70a963fbe7d7c7b75d25ab6d35410924952876f873a1195a9ab7577ada46aa97
REGISTRY_IMAGE=docker.io/library/registry:3@sha256:ddf754342cfc8acc51a56d5d0ab6af06826461864460636d8bd5c546dab2a7b8
UPGRADE=127.0.0.1:5000/tslink:e2e
MARK=tslink-e2e
# A name only the test's DNS server knows, and its address
PROBE_NAME=probe.tslink.test
PROBE_IP=192.0.2.53
# The containers' tailscaleds reach headscale through tslink's NAT to the
# host, so it must listen on an address other than loopback
HOST_IP=${HOST_IP:-$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')}
URL=http://$HOST_IP:8080
CONTAINERS=(e2e-server e2e-unready e2e-client e2e-outsider e2e-ephemeral e2e-late e2e-dns e2e-resolver e2e-sink e2e-raw e2e-hostsvc e2e-custombr e2e-upgrade e2e-registry)
NETWORKS=(e2e-alice e2e-bob e2e-ephemeral e2e-nocontrol e2e-custombr e2e-upgrade)
WORK=$(mktemp -d)

log() { printf '\n=== %s\n' "$*"; }
fail() {
	echo "FAIL: $*" >&2
	exit 1
}
hs() { docker exec e2e-headscale headscale "$@"; }
# The host's own tailscaled, from the bundled binaries, on an interface of its
# own name: tslink keeps containers from the tailnet through any tailscale*
host_ts() { sudo "$WORK/plugin/rootfs/usr/local/bin/tailscale" --socket="$WORK/host-ts/sock" "$@"; }

# retry SECONDS CMD...: runs CMD every 2 seconds until it succeeds
retry() {
	local deadline=$((SECONDS + $1))
	shift
	until "$@"; do
		[ "$SECONDS" -lt "$deadline" ] || return 1
		sleep 2
	done
}

# tailnet_ip CONTAINER: the container's Tailscale IPv4 address, if it has one
tailnet_ip() {
	docker exec "$1" ip -4 -o addr show dev tailscale0 2>/dev/null |
		awk '{split($4, a, "/"); print a[1]}'
}
has_ip() { [ -n "$(tailnet_ip "$1")" ]; }
wait_ip() {
	retry 180 has_ip "$1" || fail "$1 got no tailnet IP"
	tailnet_ip "$1"
}

# reaches CONTAINER IP: whether CONTAINER gets the server's answer from IP:8080
reaches() {
	local out
	out=$(docker exec "$1" sh -c "timeout 15 nc -w 5 $2 8080 </dev/null" 2>/dev/null || true)
	[ "$out" = "$MARK" ]
}

nodes_named() { hs nodes list -o json | jq --arg n "$1" '[(. // [])[] | select(.given_name == $n)] | length'; }
node_gone() { [ "$(nodes_named "$1")" = 0 ]; }
# state_gone HOSTNAME: whether tslink deleted the hostname's state directory
state_gone() { ! sudo test -e "$DATA/by-hostname/$1"; }

# resolves CONTAINER [SERVER]: whether CONTAINER resolves $PROBE_NAME to $PROBE_IP
resolves() {
	docker exec "$1" nslookup -type=a "$PROBE_NAME" ${2:+"$2"} 2>/dev/null | grep -qF "$PROBE_IP"
}

dump_logs() {
	log "Diagnostics"
	docker ps -a || true
	hs nodes list || true
	echo "--- headscale"
	docker logs --tail 200 e2e-headscale 2>&1 || true
	echo "--- dnsmasq"
	docker logs --tail 50 e2e-dns 2>&1 || true
	echo "--- $DATA/plugin.log"
	sudo tail -n 300 "$DATA/plugin.log" || true
	sudo sh -c "for f in $DATA/by-hostname/*/tailscaled.log; do echo \"--- \$f\"; tail -n 60 \"\$f\"; done; cat $DATA/status/*.json" || true
}

# blind_restart (below) moves Docker's socket to REAL_SOCK, so the plugin
# cannot reach Docker; see_docker puts it back, if it was moved
DOCKER_SOCK=$(readlink -f /var/run/docker.sock)
REAL_SOCK=$DOCKER_SOCK.e2e
see_docker() {
	[ -e "$REAL_SOCK" ] || return 0
	sudo rm -f "$DOCKER_SOCK"
	sudo mv "$REAL_SOCK" "$DOCKER_SOCK"
	unset DOCKER_HOST
}

cleanup() {
	local status=$?
	see_docker
	[ "$status" -eq 0 ] || dump_logs
	docker rm -f "${CONTAINERS[@]}" e2e-headscale >/dev/null 2>&1 || true
	docker network rm "${NETWORKS[@]}" >/dev/null 2>&1 || true
	docker plugin disable -f "$PLUGIN" >/dev/null 2>&1 || true
	docker plugin rm -f "$PLUGIN" >/dev/null 2>&1 || true
	docker plugin rm -f "$UPGRADE" >/dev/null 2>&1 || true
	if [ -n "${HOST_TS_PID:-}" ]; then
		sudo kill "$HOST_TS_PID" 2>/dev/null || true
		while sudo kill -0 "$HOST_TS_PID" 2>/dev/null; do sleep 1; done
	fi
	if [ -n "${veth_hold_pid:-}" ]; then
		sudo kill "$veth_hold_pid" 2>/dev/null || true
		while sudo kill -0 "$veth_hold_pid" 2>/dev/null; do sleep 1; done
	fi
	if [ -n "${canary_pid:-}" ]; then
		sudo kill "$canary_pid" 2>/dev/null || true
		while sudo kill -0 "$canary_pid" 2>/dev/null; do sleep 1; done
	fi
	sudo rm -f "$DATA/e2e-canary" "$DATA/status/e2ecanary000.json" || true
	# The isolation outlives the plugin, so a restart never opens a window
	for ipt in iptables ip6tables; do
		for c in FORWARD:TSLINK-ISOLATE-FWD INPUT:TSLINK-ISOLATE-IN FORWARD:TSLINK-VETH-FWD; do
			sudo "$ipt" -t mangle -D "${c%%:*}" -j "${c#*:}" 2>/dev/null || true
			# -X deletes only an empty chain
			sudo "$ipt" -t mangle -F "${c#*:}" 2>/dev/null || true
			sudo "$ipt" -t mangle -X "${c#*:}" 2>/dev/null || true
		done
	done
	if [ -n "${DNS_IFACE:-}" ]; then
		# shellcheck disable=SC2086 # one argument per domain
		sudo resolvectl domain "$DNS_IFACE" ${DNS_DOMAINS:-""} || true
	fi
	sudo rm -rf "$WORK"
	exit "$status"
}

if docker plugin inspect "$PLUGIN" >/dev/null 2>&1; then
	echo "A plugin named $PLUGIN is installed; remove it first: docker plugin rm -f $PLUGIN" >&2
	exit 1
fi
if pgrep -x tailscaled >/dev/null; then
	echo "A tailscaled is running; stop it first: the test runs one of its own" >&2
	exit 1
fi
trap cleanup EXIT

log "Building the plugin"
docker build --build-arg TSLINK_VERSION="$("$ROOT/scripts/version.sh")" \
	-t tslink:rootfs -f "$ROOT/docker/Dockerfile" "$ROOT"
mkdir -p "$WORK/plugin/rootfs"
cp "$ROOT/docker/config.json" "$WORK/plugin/"
id=$(docker create tslink:rootfs)
docker export "$id" | sudo tar -x -C "$WORK/plugin/rootfs"
docker rm "$id" >/dev/null
# The plugin creates its data directory, checked if there is none yet
fresh_data=$(sudo test -e "$DATA" || echo yes)
# The CLI packs the rootfs, which is root's like in the image
sudo docker plugin create "$PLUGIN" "$WORK/plugin"

log "The plugin binary does not start outside a plugin"
# mangle_rules: the host's mangle table, without counters and comments
mangle_rules() { sudo iptables-save -t mangle | sed -e '/^#/d' -e 's/\[[0-9]*:[0-9]*\]//'; }
mangle_before=$(mangle_rules)
# A plugin instance on the host would serve until stopped
rc=0
# shellcheck disable=SC2024 # the log is ours
sudo timeout 30 "$WORK/plugin/rootfs/tslink" >"$WORK/host-run.log" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "tslink on the host: exit status $rc, want 2: $(cat "$WORK/host-run.log")"
[ "$(mangle_rules)" = "$mangle_before" ] || fail "tslink on the host changed the mangle table"
rc=0
docker run --rm --entrypoint /tslink tslink:rootfs >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "tslink in a container: exit status $rc, want 2"
# Docker creates /var/run/docker/netns with the first container
docker run --rm "$ALPINE" true
# Every node of the plugin logs in to headscale, started below
docker plugin set "$PLUGIN" TSLINK_LOGIN_SERVER="$URL"
docker plugin enable "$PLUGIN"

log "The plugin sees its data directory, and not the host's /var/lib"
if [ -n "$fresh_data" ]; then
	sudo test -d "$DATA" || fail "the plugin did not create $DATA"
fi
# plugin_mounts: the mount points of the plugin's process
plugin_mounts() { sudo awk '{print $5}' "/proc/$(pgrep -xn tslink)/mountinfo"; }
# no_host_var_lib: whether the plugin has its data directory and no longer
# sees the host's /var/lib
no_host_var_lib() {
	local mounts
	mounts=$(plugin_mounts)
	grep -qx /data <<<"$mounts" || fail "the plugin has no mount at /data: $mounts"
	! grep -qE '^/host/var/lib(/|$)' <<<"$mounts"
}
no_host_var_lib || fail "the plugin still sees the host's /var/lib: $(plugin_mounts)"
# Without shared.source, the host's /var/lib, it has no shared mount
if plugin_mounts | grep -qx /shared; then
	fail "the plugin keeps the default shared mount, the host's /var/lib"
fi

log "Starting headscale at $URL"
docker run -d --name e2e-headscale --network host \
	--tmpfs /var/lib/headscale --tmpfs /var/run/headscale \
	-v "$HERE/headscale:/etc/headscale:ro" \
	-e HEADSCALE_SERVER_URL="$URL" \
	"$HEADSCALE_IMAGE" serve
retry 60 curl -fsS -o /dev/null "$URL/health" || fail "headscale did not come up"

alice=$(hs users create alice -o json | jq -r .id)
bob=$(hs users create bob -o json | jq -r .id)
host=$(hs users create host -o json | jq -r .id)
# key USER [FLAGS]: a new pre-auth key for USER, also recorded in $WORK/keys,
# which the credential scan looks for
key() {
	hs preauthkeys create --user "$1" --reusable --expiration 1h "${@:2}" | tail -n 1 |
		tee -a "$WORK/keys"
}

log "Starting the host's own tailscaled"
# Like a cluster node's: on the tailnet, and granted access to alice's
# containers, so a container using the host's tailscaled would get through
mkdir -p "$WORK/host-ts"
# shellcheck disable=SC2024 # the log is ours, the daemon root's
sudo "$WORK/plugin/rootfs/usr/local/bin/tailscaled" --state="$WORK/host-ts/state" \
	--socket="$WORK/host-ts/sock" --tun=tailscale-e2e --port=0 >"$WORK/host-ts/log" 2>&1 &
HOST_TS_PID=$!
retry 30 sudo test -S "$WORK/host-ts/sock" || fail "host tailscaled did not start"
key "$host" | host_ts up --login-server="$URL" --auth-key=file:/dev/stdin --hostname=e2e-host
network() {
	# A plain "tslink" does not resolve: the driver is registered under the
	# plugin's full name
	docker network create --driver "$PLUGIN:latest" --opt tslink.authkey="$2" "${@:3}" "$1" >/dev/null
}
network e2e-alice "$(key "$alice")"
network e2e-bob "$(key "$bob")"
# headscale's keys do not say whether they are ephemeral: the option does
network e2e-ephemeral "$(key "$alice" --ephemeral)" --opt tslink.ephemeral=true

# The server answers every connection on port 8080 with $MARK. It serves a
# readiness endpoint on 9002, and port 80 on its node, so being ready takes
# serve config
docker run -d --name e2e-server --network e2e-alice \
	--label tslink.health=9002 --label tslink.serve.80=tcp:8080 "$ALPINE" sh -c \
	"printf '#!/bin/sh\necho $MARK\n' >/reply && chmod +x /reply && exec nc -lk -p 8080 -e /reply"
docker run -d --name e2e-client --network e2e-alice "$ALPINE" sleep 3600
docker run -d --name e2e-outsider --network e2e-bob "$ALPINE" sleep 3600

log "Two containers reach each other over the tailnet"
server_ip=$(wait_ip e2e-server)
client_ip=$(wait_ip e2e-client)
echo "server $server_ip, client $client_ip"
retry 120 reaches e2e-client "$server_ip" || fail "client cannot reach the server"

log "The readiness endpoint tells a container whether its node serves"
# ready_answer CONTAINER: the raw answer of the readiness endpoint on 9002
ready_answer() {
	docker exec "$1" sh -c "printf 'GET /ready HTTP/1.0\r\n\r\n' | nc -w 5 127.0.0.1 9002" 2>/dev/null
}
is_ready() { ready_answer "$1" | grep -q '"state":"ready"'; }
retry 60 is_ready e2e-server || fail "the server is not ready: $(ready_answer e2e-server)"
ready_answer e2e-server | head -n 1 | grep -q ' 200 ' || fail "ready without 200: $(ready_answer e2e-server)"
# Opt-in: without tslink.health, nothing listens
if [ -n "$(ready_answer e2e-client)" ]; then
	fail "a container without tslink.health has a readiness endpoint"
fi
# A node that cannot log in is not ready, and says why: the control server
# is the plugin's, which refuses the key
docker network create --driver "$PLUGIN:latest" \
	--opt tslink.authkey=tskey-auth-unused e2e-nocontrol >/dev/null
echo tskey-auth-unused >>"$WORK/keys"
docker run -d --name e2e-unready --network e2e-nocontrol --label tslink.health=9002 "$ALPINE" sleep 3600
unready() { ready_answer e2e-unready | grep -qE '"state":"(starting|logged-out)"'; }
retry 60 unready || fail "an unready node does not say so: $(ready_answer e2e-unready)"
ready_answer e2e-unready | head -n 1 | grep -q ' 503 ' || fail "unready without 503: $(ready_answer e2e-unready)"
docker rm -f e2e-unready >/dev/null
docker network rm e2e-nocontrol >/dev/null

log "A persistent network's state is not marked ephemeral"
sudo test -s "$DATA/by-hostname/e2e-server/tailscaled.state" || fail "server has no state"
if sudo test -e "$DATA/by-hostname/e2e-server/ephemeral"; then
	fail "server's state is marked ephemeral"
fi

log "The ACL refuses a container it does not grant"
outsider_ip=$(wait_ip e2e-outsider)
echo "outsider $outsider_ip"
# The host's tailscaled may reach the server, but the outsider's sockets cannot
# use it (checked below): a refusal is the ACL's
if retry 30 reaches e2e-outsider "$server_ip"; then
	fail "outsider reached the server"
fi

log "Stopping a container logs its ephemeral node out and deletes its state"
docker run -d --name e2e-ephemeral --network e2e-ephemeral "$ALPINE" sleep 3600
wait_ip e2e-ephemeral
[ "$(nodes_named e2e-ephemeral)" = 1 ] || fail "ephemeral node not in headscale"
sudo test -e "$DATA/by-hostname/e2e-ephemeral/ephemeral" || fail "ephemeral node's state is not marked"
docker stop -t 1 e2e-ephemeral >/dev/null
# Well under headscale's node.ephemeral.inactivity_timeout (70s): only
# tslink's logout removes the node this soon
retry 20 node_gone e2e-ephemeral || fail "ephemeral node not logged out within 20s"
retry 20 state_gone e2e-ephemeral || fail "ephemeral node's state not deleted"

log "Tailscale's resolver forwards to the container's other DNS servers"
# On the host's network, like headscale, so tailscaled reaches it through
# tslink's NAT to the host. Docker asks the container's first DNS server,
# 100.100.100.100, and accepts its answer, so the name resolves only if the
# container's tailscaled forwards to the second.
docker run -d --name e2e-dns --network host "$ALPINE" sh -c \
	"apk add --no-cache dnsmasq >/dev/null && exec dnsmasq --keep-in-foreground --log-facility=- --log-queries \
	--no-resolv --no-hosts --bind-interfaces --listen-address=$HOST_IP --address=/$PROBE_NAME/$PROBE_IP"
retry 60 resolves e2e-dns "$HOST_IP" || fail "dnsmasq does not answer"
# A change of the host's DNS: systemd-resolved then replaces the file the
# plugin's resolv.conf is a bind mount of, and tailscaled's must still go over it
if systemctl is-active --quiet systemd-resolved; then
	DNS_IFACE=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}')
	DNS_DOMAINS=$(resolvectl domain "$DNS_IFACE" | sed 's/^[^:]*:[[:space:]]*//')
	# shellcheck disable=SC2086 # one argument per domain
	sudo resolvectl domain "$DNS_IFACE" $DNS_DOMAINS e2e.invalid
fi
docker run -d --name e2e-resolver --network e2e-alice --dns 100.100.100.100 --dns "$HOST_IP" "$ALPINE" sleep 3600
wait_ip e2e-resolver
# Asking 100.100.100.100 itself rules out Docker trying the second server
# because the first did not answer
retry 60 resolves e2e-resolver 100.100.100.100 || fail "Tailscale's resolver does not forward to the container's"
resolves e2e-resolver || fail "e2e-resolver cannot resolve $PROBE_NAME"

log "tailscaled does not reach the host's system bus"
# Through it, tailscaled would configure the host's systemd-resolved with the
# control server's DNS settings. It pings resolved as it starts.
if sudo grep -al "resolved-ping=yes" "$DATA"/by-hostname/*/tailscaled.log; then
	fail "tailscaled reached the host's systemd-resolved"
fi

log "A plugin restart keeps the containers' identities"
docker plugin disable -f "$PLUGIN"
docker plugin enable "$PLUGIN"
retry 180 reaches e2e-client "$server_ip" || fail "client cannot reach the server after the restart"
[ "$(tailnet_ip e2e-server)" = "$server_ip" ] || fail "server IP changed: $(tailnet_ip e2e-server)"
[ "$(tailnet_ip e2e-client)" = "$client_ip" ] || fail "client IP changed: $(tailnet_ip e2e-client)"
[ "$(nodes_named e2e-server)" = 1 ] || fail "server registered again"
[ "$(nodes_named e2e-client)" = 1 ] || fail "client registered again"
# Recovery serves the readiness endpoint again, ready since the server was
retry 30 is_ready e2e-server || fail "the server is not ready after the restart: $(ready_answer e2e-server)"

log "A container's tailscaled advertises the host's private address, and the host drops unsolicited packets to its port"
sudo iptables -t mangle -S TSLINK-WG-IN | grep -q -- '--ctstate NEW -j DROP' || fail "TSLINK-WG-IN is missing"
case "$HOST_IP" in
10.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 192.168.*)
	# tailscaled logs its endpoints as it finds them; explicitconf is the type
	# of those from TS_DEBUG_PRETENDPOINT. A Tailscale update that drops the
	# variable fails here.
	retry 60 sudo grep -aq "explicitconf" "$DATA/by-hostname/e2e-server/tailscaled.log" ||
		fail "e2e-server's tailscaled advertises no host endpoint"
	sudo grep -a "endpoints changed" "$DATA/by-hostname/e2e-server/tailscaled.log" | tail -n 1 | grep -q "$HOST_IP:" ||
		fail "e2e-server's tailscaled does not advertise $HOST_IP"
	;;
*) echo "host address $HOST_IP is not private: no host endpoint to check" ;;
esac

log "A network without containers during the restart takes new ones"
docker run -d --name e2e-late --network e2e-ephemeral "$ALPINE" sleep 3600
wait_ip e2e-late
retry 120 reaches e2e-late "$server_ip" || fail "late container cannot reach the server"

log "Containers do not reach the tailnet through the host's tailscaled"
# A UDP sink on the tailnet, which the host may reach
docker run -d --name e2e-sink --network e2e-alice "$PYTHON" python -u -c $'import socket\ns = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)\ns.bind(("", 9999))\nwhile True:\n    d, a = s.recvfrom(2048)\n    print(a[0], d.decode(errors="replace"), flush=True)'
sink_ip=$(wait_ip e2e-sink)
# A tslink container with Docker's default capabilities, CAP_NET_RAW included
docker run -d --name e2e-raw --network e2e-bob -v "$HERE/rawsend.py:/rawsend.py:ro" "$PYTHON" sleep 3600
wait_ip e2e-raw >/dev/null

# A service of the host's own, on its tailnet address only
host_ts_ip=$(host_ts ip -4)
docker run -d --name e2e-hostsvc --network host "$ALPINE" sh -c \
	"printf '#!/bin/sh\necho $MARK\n' >/reply && chmod +x /reply && exec nc -lk -s $host_ts_ip -p 8081 -e /reply"

# A bridge network whose bridge the stack file named: the isolation must not
# depend on interface names
docker network create -o com.docker.network.bridge.name=tslinkcust0 e2e-custombr >/dev/null
# plain_reaches IP PORT [NETWORK]: whether a container on Docker's default
# bridge, or on NETWORK, not on tslink, gets the answer of the service at
# IP:PORT on the tailnet
plain_reaches() {
	[ "$(docker run --rm --network "${3:-bridge}" "$ALPINE" \
		sh -c "timeout 15 nc -w 5 $1 $2 </dev/null" 2>/dev/null)" = "$MARK" ]
}
# raw_send IFACE PAYLOAD: e2e-raw sends PAYLOAD to the sink as a raw frame to
# the gateway of IFACE: "veth" for tslink's, eth0 for docker_gwbridge. The
# sink's tailnet address, or RAW_DST
raw_send() {
	docker exec e2e-raw sh -c '
		if [ "$1" = veth ]; then
			ifc=$(ls /sys/class/net | grep "^veth")
			src=$(ip -4 -o addr show dev "$ifc" | awk "\$4 ~ /^10\\.200\\./ {split(\$4, a, \"/\"); print a[1]}")
			gw=${src%.*}.$((${src##*.} - 1))
		else
			ifc=$1
			src=$(ip -4 -o addr show dev "$ifc" | awk "{split(\$4, a, \"/\"); print a[1]}")
			gw=$(ip route | awk "/^default/ {print \$3}")
		fi
		ping -c 1 -W 1 "$gw" >/dev/null 2>&1
		mac=$(awk -v ip="$gw" "\$1 == ip {print \$4}" /proc/net/arp)
		python3 /rawsend.py "$ifc" "$src" "$mac" "$2" 9999 "$3"' sh "$1" "${RAW_DST:-$sink_ip}" "$2"
}
sink_got() { docker logs e2e-sink 2>&1 | grep -F -- "$1" >/dev/null; }
# raw_arrives IFACE PREFIX: sends until the sink has a payload unique to this
# call (PREFIX plus a per-call suffix, fixed across its own retries), for 30
# seconds; a frame sent by an earlier call cannot satisfy a later one
raw_arrives() {
	local p="$2-$SECONDS-$RANDOM"
	local deadline=$((SECONDS + 30))
	until sink_got "$p"; do
		[ "$SECONDS" -lt "$deadline" ] || return 1
		raw_send "$1" "$p"
		sleep 2
	done
}
set_isolation() {
	docker plugin disable -f "$PLUGIN"
	docker plugin set "$PLUGIN" TSLINK_ISOLATE_HOST_TAILNET="$1"
	docker plugin enable "$PLUGIN"
	retry 180 has_ip e2e-sink || fail "sink lost its tailnet IP after the restart"
}

docker run --rm --network host "$ALPINE" sh -c "timeout 15 nc -w 5 $server_ip 8080 </dev/null" |
	grep -qx "$MARK" || fail "precondition: the host cannot reach the server"

# shellcheck source=../security/lib.sh
. "$HERE/../security/lib.sh"
probe_group "host tailnet isolation" "set_isolation false" "set_isolation true" 60
probe G1 "a container on Docker's bridge reaches the tailnet through the host" \
	plain_reaches "$server_ip" 8080
probe G1 "a container on Docker's bridge reaches the host's tailnet address" \
	plain_reaches "$host_ts_ip" 8081
probe G1 "a container on a custom-named bridge reaches the tailnet through the host" \
	plain_reaches "$server_ip" 8080 e2e-custombr
probe G1 "a container on a custom-named bridge reaches the host's tailnet address" \
	plain_reaches "$host_ts_ip" 8081 e2e-custombr
for ifc in veth eth0; do
	probe G1 "raw frames through $ifc reach the tailnet" raw_arrives "$ifc" "probe-$ifc"
done
run_probes || fail "host tailnet isolation"

log "A plugin start that cannot reach Docker keeps the isolation of custom-named bridges"
# After a host reboot Docker answers the plugin only once its socket is open,
# so the plugin starts with the bridges it saved and those its rules already
# cover. A start without the saved list must not narrow the rules: with the
# Docker socket swapped for a dead one, the plugin never learns the bridges,
# which holds that start open. Only the host's own tailnet address is
# attacked: the tailnet's nodes need the plugin to recover them from Docker.
# The Docker CLI reaches Docker at REAL_SOCK meanwhile (see see_docker).
# blind_restart [forget]: restarts the plugin without its saved bridges and
# with a Docker socket nobody answers on; forget also empties the isolation
# chains, so the plugin finds no bridges in them, as v0.3.3 dropped them
blind_restart() {
	docker plugin disable -f "$PLUGIN"
	sudo rm -f "$DATA/bridges"
	if [ "${1:-}" = forget ]; then
		for ipt in iptables ip6tables; do
			sudo "$ipt" -t mangle -F TSLINK-ISOLATE-FWD
			sudo "$ipt" -t mangle -F TSLINK-ISOLATE-IN
		done
	fi
	if [ ! -e "$REAL_SOCK" ]; then
		sudo mv "$DOCKER_SOCK" "$REAL_SOCK"
		export DOCKER_HOST=unix://$REAL_SOCK
		sudo python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$DOCKER_SOCK"
	fi
	docker plugin enable "$PLUGIN"
}
seeing_restart() {
	docker plugin disable -f "$PLUGIN"
	see_docker
	docker plugin enable "$PLUGIN"
	retry 180 has_ip e2e-sink || fail "sink lost its tailnet IP after the restart"
}
blind_restart
probe_group "isolation across a start without Docker" "blind_restart forget" seeing_restart 60
probe G1 "a container on a custom-named bridge reaches the host's tailnet address while the plugin starts" \
	plain_reaches "$host_ts_ip" 8081 e2e-custombr
run_probes || fail "isolation across a start without Docker"

log "Containers do not reach each other through tslink's veths"
# The host forwards between tslink's veths: without the veth isolation, a
# container reaches another tslink container's veth address, on any network,
# past Docker's network isolation and the tailnet's ACLs. e2e-raw is on
# e2e-bob, the sink on e2e-alice.
sink_veth=$(docker exec e2e-sink sh -c \
	'ip -4 -o addr show | awk "\$2 ~ /^veth/ && \$4 ~ /^10\\.200\\./ {split(\$4, a, \"/\"); print a[1]}"')
echo "sink veth $sink_veth"
# A container on the custom-named bridge network. Not on tslink: it gets no
# tailnet IP to wait for
docker run -d --name e2e-custombr --network e2e-custombr "$PYTHON" sleep 3600 >/dev/null
# plain_send PAYLOAD [CONTAINER]: CONTAINER (e2e-raw) sends PAYLOAD to the
# sink's veth address with an ordinary socket, which leaves through its
# Docker gateway
plain_send() {
	docker exec "${2:-e2e-raw}" python3 -c 'import socket, sys
socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(sys.argv[2].encode(), (sys.argv[1], 9999))' \
		"$sink_veth" "$1"
}
# plain_arrives PREFIX [CONTAINER]: sends with plain_send from CONTAINER
# until the sink has a payload unique to this call, for 30 seconds
plain_arrives() {
	local p="$1-$SECONDS-$RANDOM"
	local deadline=$((SECONDS + 30))
	until sink_got "$p"; do
		[ "$SECONDS" -lt "$deadline" ] || return 1
		plain_send "$p" "${2:-}"
		sleep 2
	done
}
veth_raw_arrives() { RAW_DST=$sink_veth raw_arrives "$@"; }
# veth_isolation_off keeps the jump into the isolation out until
# veth_isolation_restored: the watchdog restores it every minute, which would
# block the control run if it came in its middle
veth_hold_pid=""
veth_isolation_off() {
	sudo sh -c 'while :; do
		iptables -t mangle -D FORWARD -j TSLINK-VETH-FWD 2>/dev/null
		sleep 0.5
	done' &
	veth_hold_pid=$!
}
stop_veth_hold() {
	[ -n "$veth_hold_pid" ] || return 0
	sudo kill "$veth_hold_pid" 2>/dev/null || true
	while sudo kill -0 "$veth_hold_pid" 2>/dev/null; do sleep 1; done
	veth_hold_pid=""
}
# The watchdog puts the isolation back
veth_isolation_restored() {
	stop_veth_hold
	retry 150 sudo iptables -t mangle -C FORWARD -j TSLINK-VETH-FWD ||
		fail "the watchdog did not restore the veth isolation"
}

# Co-located nodes keep their direct path: tailscaled's WireGuard port passes
client_ts() {
	sudo "$WORK/plugin/rootfs/usr/local/bin/tailscale" \
		--socket="$DATA/by-hostname/e2e-client/tailscaled.sock" "$@"
}
# grep without -q reads to the end: under pipefail, ping cut off by grep -q
# exiting at the first match would fail the check
direct() { client_ts ping --c=10 "$server_ip" 2>&1 | grep -E 'via [0-9.]+:41641 ' >/dev/null; }
retry 60 direct || fail "client and server are not directly connected: $(client_ts ping --c=3 "$server_ip" 2>&1)"

probe_group "veth isolation" veth_isolation_off veth_isolation_restored 60
probe G2 "an ordinary socket reaches another container's veth" plain_arrives veth-plain
probe G2 "a container behind a custom-named bridge reaches another container's veth" \
	plain_arrives veth-custombr e2e-custombr
for ifc in veth eth0; do
	probe G2 "raw frames through $ifc reach another container's veth" \
		veth_raw_arrives "$ifc" "veth-raw-$ifc"
done
run_probes || fail "veth isolation"
# run_probes checks the first attack again once the isolation is back; the
# raw frames too
for ifc in veth eth0; do
	if veth_raw_arrives "$ifc" "veth-restored-raw-$ifc"; then
		fail "raw frames through $ifc reached another container's veth after the restore"
	fi
done

log "A container cannot store Taildrop files on the host"
# The sink's node is untagged, so its own container may send it files. They
# would land in its state directory on the host: tailscaled must refuse them.
api=$(sudo grep -ao "peerapi: serving on http://$sink_ip:[0-9]*" "$DATA/by-hostname/e2e-sink/tailscaled.log" |
	tail -n 1 | sed 's/.*on //')
[ -n "$api" ] || fail "no peerapi address for the sink in its tailscaled.log"
# peer_status METHOD PATH: the HTTP status of the sink's own peerapi
peer_status() {
	docker exec e2e-sink python3 -c 'import sys, urllib.request, urllib.error
req = urllib.request.Request(sys.argv[1] + sys.argv[3], data=b"tslink-e2e-taildrop" if sys.argv[2] == "PUT" else None, method=sys.argv[2])
try:
    print(urllib.request.urlopen(req, timeout=10).status)
except urllib.error.HTTPError as e:
    print(e.code)' "$api" "$1" "$2"
}
# The peerapi answers the container, so a refusal below is Taildrop's
[ "$(peer_status GET /)" = 200 ] || fail "precondition: the sink's container cannot reach its peerapi"
put=$(peer_status PUT /v0/put/e2e-taildrop.txt)
case $put in 2*) fail "Taildrop accepted a file from the container ($put)" ;; esac
if sudo grep -rqs tslink-e2e-taildrop "$DATA"; then
	fail "a Taildrop file reached the host: $(sudo grep -rls tslink-e2e-taildrop "$DATA")"
fi

log "The preflight checks this host"
# preflight: tslink diag --preflight against the real plugin, as README shows
preflight() {
	docker run --rm --network host --cap-add NET_ADMIN \
		-v /var/run/docker.sock:/var/run/docker.sock -v "$DATA:/data" \
		--entrypoint /tslink tslink:rootfs diag --preflight 2>&1 || true
}
# preflight_says PROPERTY STATUS
preflight_says() { preflight | grep -qE "^$1 +$2 "; }
out=$(preflight)
echo "$out"
for p in E1 E2 E4 E5; do
	grep -qE "^$p +ok " <<<"$out" || fail "preflight: $p is not ok"
done
# A plugin created from a directory is not pinned by digest
grep -qE '^E6 +violated ' <<<"$out" || fail "preflight: E6 does not report the local build"
# Without the jump into the isolation, E5 is violated until the watchdog
# puts it back. Removed again on each try: the watchdog may restore it before
# the preflight looks.
input_jump_off_violates_e5() {
	sudo iptables -t mangle -D INPUT -j TSLINK-ISOLATE-IN 2>/dev/null || true
	preflight_says E5 violated
}
retry 10 input_jump_off_violates_e5 ||
	fail "preflight: E5 ok without the jump into TSLINK-ISOLATE-IN"
retry 150 preflight_says E5 ok || fail "preflight: E5 not ok after the watchdog restored the isolation"

log "Auth keys stay out of logs, state, processes, diagnostics and containers"
# creds_in_*: whether an auth key the test created appears where tslink must
# keep it out. Network options and plugin settings, which Docker API holders
# can read anyway, are not searched, nor is headscale, which issued the keys.
# Each scan reads its producer to EOF instead of grep -q, and runs in a
# subshell without pipefail: under it, a producer that fails, from grep -q's
# SIGPIPE, a process that exited or a find that could not read one file,
# turns a found match into a failing pipeline.
creds_in_data() { sudo grep -rqsF -f "$WORK/keys" "$DATA"; } # logs, status, state
# tailscaled.state is a JSON map of base64 values, which creds_in_data never
# matches: creds_in_state searches each value decoded.
creds_in_state() (
	set +o pipefail
	local f
	for f in $(sudo find "$DATA" -name tailscaled.state -type f); do
		sudo jq -r '.[] | @base64d' "$f" 2>/dev/null | grep -F -f "$WORK/keys" >/dev/null &&
			return 0
	done
	return 1
)
creds_in_processes() (
	set +o pipefail
	local pid
	for pid in $(pgrep -x tailscaled) $(pgrep -x tslink); do
		sudo cat "/proc/$pid/cmdline" "/proc/$pid/environ" 2>/dev/null | tr '\0' '\n' |
			grep -F -f "$WORK/keys" >/dev/null && return 0
	done
	return 1
)
creds_in_diag() (
	set +o pipefail
	docker run --rm -v "$DATA:/data:ro" --entrypoint /tslink tslink:rootfs diag 2>&1 |
		grep -F -f "$WORK/keys" >/dev/null
)
creds_in_containers() (
	set +o pipefail
	local c
	for c in $(docker ps --format '{{.Names}}' --filter name=^e2e- | grep -vx e2e-headscale); do
		docker exec "$c" sh -c 'tr "\0" "\n" </proc/1/environ
			find /etc /root /tmp /var /home /opt /srv -xdev -type f -size -2048k \
				-exec cat {} + 2>/dev/null' | grep -F -f "$WORK/keys" >/dev/null && return 0
	done
	return 1
)
# canary_key is the first key in $WORK/keys, planted in all five places so
# each probe above has its own thing to find; canary_pid is a process named
# and run as tailscaled would be, with the key in its environment, not a real
# tailscaled.
canary_key=""
canary_pid=""
plant_canaries() {
	canary_key=$(head -n 1 "$WORK/keys")
	echo "$canary_key" | sudo tee "$DATA/e2e-canary" >/dev/null
	sudo mkdir -p "$DATA/e2e-canary-state"
	printf '{"e2e-canary":"%s"}' "$(printf %s "$canary_key" | base64 -w0)" |
		sudo tee "$DATA/e2e-canary-state/tailscaled.state" >/dev/null
	sudo mkdir -p "$DATA/status"
	printf '{"endpoint":"e2ecanary000","hostname":"e2e-canary","state":"failed",' \
		>"$WORK/canary.json"
	printf '"attempts":1,"updated":"2026-01-01T00:00:00Z","error":"%s"}' "$canary_key" \
		>>"$WORK/canary.json"
	sudo cp "$WORK/canary.json" "$DATA/status/e2ecanary000.json"
	mkdir -p "$WORK/canary"
	# A copy of bash, not of sleep: uutils' sleep, as Ubuntu 26.04 ships it, is
	# a multicall binary that refuses to run under any other name.
	cp "$(command -v bash)" "$WORK/canary/tailscaled"
	sudo env TSLINK_E2E_CANARY="$canary_key" "$WORK/canary/tailscaled" \
		-c 'for _ in $(seq 600); do sleep 1; done' &
	canary_pid=$!
	printf '%s' "$canary_key" | docker exec -i e2e-client sh -c 'cat >/tmp/e2e-canary'
}
unplant_canaries() {
	sudo rm -rf "$DATA/e2e-canary" "$DATA/e2e-canary-state" "$DATA/status/e2ecanary000.json"
	docker exec e2e-client rm -f /tmp/e2e-canary
	sudo kill "$canary_pid" 2>/dev/null || true
	while sudo kill -0 "$canary_pid" 2>/dev/null; do sleep 1; done
}
probe_group "credentials" plant_canaries unplant_canaries 10
probe G5 "an auth key appears in the plugin's data directory" creds_in_data
probe G5 "an auth key appears in a base64-decoded value of a tailscaled.state" creds_in_state
probe G5 "an auth key appears in a process's command line or environment" creds_in_processes
probe G5 "an auth key appears in tslink diag output" creds_in_diag
probe G5 "an auth key appears in a container" creds_in_containers
run_probes || fail "credentials"

log "An upgrade from the previous release keeps the nodes"
# The documented upgrade, from a release whose config.json mounted the data
# directory from the host. docker plugin upgrade replaces the mounts but
# keeps the environment of the install, and resets shared.source.
case $(uname -m) in
x86_64) previous=$PREVIOUS_AMD64 ;;
aarch64 | arm64) previous=$PREVIOUS_ARM64 ;;
*) fail "no previous release for $(uname -m)" ;;
esac
docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1 || true
docker network rm "${NETWORKS[@]}" >/dev/null 2>&1 || true
docker plugin disable -f "$PLUGIN"
docker plugin rm -f "$PLUGIN"
# This build, from a registry: docker plugin upgrade cannot read a directory
docker run -d --name e2e-registry -p 127.0.0.1:5000:5000 "$REGISTRY_IMAGE" >/dev/null
retry 30 curl -fsS -o /dev/null http://127.0.0.1:5000/v2/ || fail "the registry did not come up"
sudo docker plugin create "$UPGRADE" "$WORK/plugin"
docker plugin push "$UPGRADE"
docker plugin rm -f "$UPGRADE"

docker plugin install --alias "$PLUGIN" --grant-all-permissions "$previous"
# v0.3.4 takes the control server only as a network option, which this build
# refuses: the upgrade sets the plugin setting and recreates the network
# One key for both networks: a network with another key starts its nodes anew
upgrade_key=$(key "$alice")
network e2e-upgrade "$upgrade_key" --opt tslink.loginserver="$URL"
docker run -d --name e2e-upgrade --network e2e-upgrade "$ALPINE" sleep 3600
upgrade_ip=$(wait_ip e2e-upgrade)
# node_id NAME: the headscale ID of the node named NAME
node_id() { hs nodes list -o json | jq -r --arg n "$1" '[(. // [])[] | select(.given_name == $n)][0].id'; }
upgrade_id=$(node_id e2e-upgrade)
echo "e2e-upgrade: node $upgrade_id, $upgrade_ip"

mkdir -p "$WORK/shared"
docker plugin disable -f "$PLUGIN"
docker plugin upgrade --grant-all-permissions --skip-remote-check "$PLUGIN" "$UPGRADE"
docker plugin set "$PLUGIN" shared.source="$WORK/shared" TSLINK_LOGIN_SERVER="$URL"
docker plugin enable "$PLUGIN"
docker rm -f e2e-upgrade >/dev/null
docker network rm e2e-upgrade >/dev/null
network e2e-upgrade "$upgrade_key"
docker run -d --name e2e-upgrade --network e2e-upgrade "$ALPINE" sleep 3600
retry 180 has_ip e2e-upgrade || fail "e2e-upgrade got no tailnet IP after the upgrade"
[ "$(tailnet_ip e2e-upgrade)" = "$upgrade_ip" ] || fail "e2e-upgrade's IP changed: $(tailnet_ip e2e-upgrade)"
[ "$(node_id e2e-upgrade)" = "$upgrade_id" ] || fail "e2e-upgrade's node changed: $(node_id e2e-upgrade)"
[ "$(nodes_named e2e-upgrade)" = 1 ] || fail "e2e-upgrade registered again"
docker plugin inspect -f '{{json .Settings.Env}}' "$PLUGIN" | jq -e 'any(. == "TS_DATA_DIR=/data")' >/dev/null ||
	fail "the upgrade changed TS_DATA_DIR: $(docker plugin inspect -f '{{json .Settings.Env}}' "$PLUGIN")"
no_host_var_lib || fail "the upgraded plugin still sees the host's /var/lib: $(plugin_mounts)"
plugin_mounts | grep -qx /shared || fail "the upgraded plugin has no shared mount: $(plugin_mounts)"

log "All end-to-end tests passed"
