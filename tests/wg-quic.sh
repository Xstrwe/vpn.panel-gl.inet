#!/bin/sh
# WireGuard starts quic-udp only when the saved profile asks for it.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
INIT=$ROOT/files/etc/init.d/wireguard-client
QUIC_INIT=$ROOT/files/etc/init.d/wg-quic
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap ' [ -f "$TMP/child" ] && kill "$(cat "$TMP/child")" 2>/dev/null; [ -f "$TMP/sup" ] && kill "$(cat "$TMP/sup")" 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
exit 0
EOF
cat > "$TMP/bin/wg" <<EOF
#!/bin/sh
echo "wg \$*" >> "$TMP/calls.log"
cat > "$TMP/setconf.txt"
exit 0
EOF
cat > "$TMP/bin/nslookup" <<'EOF'
#!/bin/sh
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: %s\nAddress: 203.0.113.77\n' "$1"
EOF
cat > "$TMP/quic-udp.c" <<EOF
#include <arpa/inet.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;

static void on_term(int sig) {
	(void)sig;
	stopping = 1;
}

int main(int argc, char **argv) {
	FILE *log, *in, *ready;
	char buf[4096], ready_path[512];
	struct sockaddr_in addr;
	int fd;
	const char *flag;

	if (argc != 2) return 2;
	log = fopen("$TMP/quic.log", "a");
	if (log) {
		fprintf(log, "quic-udp %s\n", argv[1]);
		fclose(log);
	}
	in = fopen(argv[1], "r");
	if (!in) return 3;
	if (!fgets(buf, sizeof buf, in) || !strstr(buf, "\"secret\":\"quic-secret\"")) {
		fclose(in);
		return 3;
	}
	fclose(in);
	fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd < 0) return 4;
	memset(&addr, 0, sizeof addr);
	addr.sin_family = AF_INET;
	addr.sin_port = htons(39281);
	addr.sin_addr.s_addr = htonl(0x7f000001);
	if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) return 4;
	snprintf(ready_path, sizeof ready_path, "%s.ready", argv[1]);
	flag = getenv("FAKE_QUIC_READY");
	if (!flag || strcmp(flag, "1") == 0) {
		ready = fopen(ready_path, "w");
		if (ready) {
			fputs("ready\n", ready);
			fclose(ready);
		}
	}
	signal(SIGTERM, on_term);
	while (!stopping && access(argv[1], F_OK) == 0) usleep(100000);
	sleep(2);
	unlink(ready_path);
	close(fd);
	return 1;
}
EOF
gcc -o "$TMP/bin/quic-udp" "$TMP/quic-udp.c" || exit 1
# Host stand-in for procd: start quic-udp and respawn it after the session drops.
cat > "$TMP/bin/wg-quic" <<EOF
#!/bin/sh
echo "wg-quic \$*" >> "$TMP/quic.log"
case "\$1" in
  start)
    [ -s "$TMP/quic.json" ] || exit 1
    (
      while [ -f "$TMP/quic.json" ]; do
        "$TMP/bin/quic-udp" "$TMP/quic.json" &
        echo \$! > "$TMP/child"
        wait \$!
        [ -f "$TMP/quic.json" ] || break
        sleep 3
      done
    ) &
    echo \$! > "$TMP/sup"
    ;;
  stop)
    if [ -f "$TMP/sup" ]; then kill "\$(cat "$TMP/sup")" 2>/dev/null; fi
    if [ -f "$TMP/child" ]; then kill "\$(cat "$TMP/child")" 2>/dev/null; fi
    ;;
  disable|enable) echo "wg-quic \$1" >> "$TMP/enable.log" ;;
esac
exit 0
EOF
chmod 755 "$TMP/bin/ip" "$TMP/bin/wg" "$TMP/bin/nslookup" "$TMP/bin/wg-quic" "$TMP/bin/quic-udp" "$QUIC_INIT"

cat > "$TMP/wg.json" <<'EOF'
{"protocol":"wireguard","settings":{"secretKey":"SECRETKEY","address":["10.0.0.2/32"],"mtu":1380,"peers":[{"publicKey":"PUBKEY","endpoint":"vpn.example:51820","allowedIPs":["0.0.0.0/0"]}]}}
EOF
cp "$TMP/wg.json" "$TMP/wg.json.orig"

run_wg() {
	env PATH="$TMP/bin:$PATH" \
		AURORA_WG_JSON="$TMP/wg.json" \
		AURORA_WG_CONF="$TMP/wg.conf" \
		AURORA_WG_CACHE="$TMP/wg.resolved" \
		AURORA_WG_SERVER_IP="$TMP/wg.server_ip" \
		AURORA_QUIC_UDP="$TMP/bin/quic-udp" \
		AURORA_QUIC_SETTINGS="$TMP/quic.json" \
		AURORA_WG_QUIC_INIT="$TMP/bin/wg-quic" \
		AURORA_QUIC_WAIT="${AURORA_QUIC_WAIT:-3}" \
		AURORA_QUIC_STOP_WAIT="${AURORA_QUIC_STOP_WAIT:-8}" \
		sh -c ". '$INIT'; $1"
}

port_busy() {
	awk 'FNR > 1 { n = split($2, a, ":"); if (toupper(a[n]) == "9971") found = 1 } END { exit found ? 0 : 1 }' \
		/proc/net/udp /proc/net/udp6 2>/dev/null
}

# The packaged procd script respawns forever, logs stderr, and is not a boot service.
if grep -q 'USE_PROCD=1' "$QUIC_INIT" \
   && grep -q 'procd_set_param command "$QUIC_BIN" "$QUIC_SETTINGS"' "$QUIC_INIT" \
   && grep -q 'procd_set_param respawn 3600 3 0' "$QUIC_INIT" \
   && grep -q 'procd_set_param stderr 1' "$QUIC_INIT" \
   && ! grep -q '^START=' "$QUIC_INIT" \
   && grep -q 'etc/init.d/wg-quic' "$ROOT/build.sh" \
   && grep -q '/etc/init.d/wg-quic disable' "$ROOT/control/postinst" \
   && ! grep -q 'wg-quic enable' "$ROOT/control/postinst" "$ROOT/files/etc/panel/vpn.sh" "$ROOT/files/etc/init.d/wireguard-client"; then
	ok "wg-quic is a procd service with unlimited respawn, and nothing enables it at boot"
else
	bad "wg-quic packaging or procd settings"
fi

# Absent QUIC comments keep the plain endpoint and MTU.
printf '[Peer]\nEndpoint = vpn.example:51820\n' > "$TMP/wg.conf"
: > "$TMP/calls.log"
if run_wg start >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 203.0.113.77:51820' "$TMP/setconf.txt" \
   && grep -qx 'ip link set dev wg-aurora mtu 1380 up' "$TMP/calls.log" \
   && ! grep -q 'wg-quic start' "$TMP/quic.log" 2>/dev/null && [ ! -e "$TMP/quic.json" ]; then
	ok "a profile without QUIC comments still uses the resolved WireGuard endpoint"
else
	bad "absent quic: $(tr '\n' ';' < "$TMP/calls.log") $(cat "$TMP/setconf.txt" 2>/dev/null)"
fi
run_wg stop >/dev/null 2>&1

# Present and valid: local endpoint, capped MTU, settings mode 600, secret not on argv.
cat > "$TMP/wg.conf" <<'EOF'
[Peer]
Endpoint = vpn.example:51820
# Andromeda-QUIC-Port = 443
# Andromeda-QUIC-SNI = vpn.example
# Andromeda-QUIC-Secret = quic-secret
EOF
echo 203.0.113.77 > "$TMP/wg.server_ip"
cp "$TMP/wg.conf" "$TMP/wg.conf.orig"
: > "$TMP/calls.log"
: > "$TMP/quic.log"
_umask_before=$(umask)
if run_wg start >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 127.0.0.1:39281' "$TMP/setconf.txt" \
   && grep -qx 'ip link set dev wg-aurora mtu 1280 up' "$TMP/calls.log" \
   && [ "$(stat -c %a "$TMP/quic.json")" = 600 ] \
   && grep -q '"server":"203.0.113.77:443"' "$TMP/quic.json" \
   && grep -q '"wireguard_port":51820' "$TMP/quic.json" \
   && grep -q '"local_port":39281' "$TMP/quic.json" \
   && grep -q "quic-udp $TMP/quic.json" "$TMP/quic.log" \
   && grep -qx 'wg-quic start' "$TMP/quic.log" \
   && ! grep -q 'quic-secret' "$TMP/quic.log" \
   && cmp -s "$TMP/wg.json" "$TMP/wg.json.orig" \
   && cmp -s "$TMP/wg.conf" "$TMP/wg.conf.orig" \
   && [ "$(cat "$TMP/wg.server_ip")" = 203.0.113.77 ] \
   && port_busy; then
	ok "QUIC comments start quic-udp and point the peer at the local port without rewriting the saved profile"
else
	bad "present quic: $(tr '\n' ';' < "$TMP/calls.log") $(cat "$TMP/setconf.txt" 2>/dev/null) $(cat "$TMP/quic.log" 2>/dev/null)"
fi

# umask 077 used while writing settings must not leak into the caller.
_leaked=$(
	umask 022
	env PATH="$TMP/bin:$PATH" \
		AURORA_WG_JSON="$TMP/wg.json" AURORA_WG_CONF="$TMP/wg.conf" \
		AURORA_WG_CACHE="$TMP/wg.resolved" AURORA_WG_SERVER_IP="$TMP/wg.server_ip" \
		AURORA_QUIC_UDP="$TMP/bin/quic-udp" AURORA_QUIC_SETTINGS="$TMP/quic.json" \
		AURORA_WG_QUIC_INIT="$TMP/bin/wg-quic" AURORA_QUIC_WAIT=3 \
		sh -c ". '$INIT'; start >/dev/null; umask"
)
if [ "$_leaked" = 0022 ]; then
	ok "writing the QUIC settings does not change the caller umask"
else
	bad "umask leaked: $_leaked (before $_umask_before)"
fi

# Restart the present session for the remaining checks.
: > "$TMP/quic.log"
run_wg start >/dev/null 2>&1

# A dropped quic-udp process is started again. The secret stays off the command line.
_child=$(cat "$TMP/child" 2>/dev/null)
kill "$_child" 2>/dev/null
sleep 6
_starts=$(grep -c "^quic-udp $TMP/quic.json$" "$TMP/quic.log" 2>/dev/null || echo 0)
if [ "$_starts" -ge 2 ] && [ -f "$TMP/quic.json.ready" ] && ! grep -q 'quic-secret' "$TMP/quic.log"; then
	ok "wg-quic restarts quic-udp after the session drops"
else
	bad "supervisor restart: starts=$_starts log=$(tr '\n' ';' < "$TMP/quic.log")"
fi

# Stop waits until the process is gone and the local port is free, then removes files.
_child=$(cat "$TMP/child" 2>/dev/null)
_t0=$(date +%s)
run_wg stop >/dev/null 2>&1
_t1=$(date +%s)
if [ ! -e "$TMP/quic.json" ] && [ ! -e "$TMP/quic.json.ready" ] \
   && ! kill -0 "$_child" 2>/dev/null && ! port_busy \
   && [ $((_t1 - _t0)) -ge 2 ]; then
	ok "stopping WireGuard waits for quic-udp and port 39281 before removing temporary files"
else
	bad "cleanup child=$_child elapsed=$((_t1-_t0)) port=$(port_busy && echo busy || echo free) files=$(ls "$TMP"/quic.json "$TMP"/quic.json.ready 2>/dev/null)"
fi

# A leftover readiness file must not satisfy the next start.
echo stale > "$TMP/quic.json.ready"
msg=$(FAKE_QUIC_READY=0 AURORA_QUIC_WAIT=1 run_wg start 2>&1) || rc=$?
if [ "${rc:-0}" != 0 ] && printf '%s' "$msg" | grep -q 'quic-udp did not become ready' \
   && [ ! -e "$TMP/quic.json.ready" ]; then
	ok "a stale readiness file does not satisfy the next QUIC start"
else
	bad "stale ready: rc=${rc:-0} msg=$msg"
fi
rc=0

# Incomplete comments fail startup and do not fall back to plain WireGuard.
printf '# Andromeda-QUIC-Port = 443\n' > "$TMP/wg.conf"
: > "$TMP/calls.log"
rm -f "$TMP/quic.log" "$TMP/setconf.txt"
msg=$(run_wg start 2>&1) || rc=$?
if [ "${rc:-0}" != 0 ] && printf '%s' "$msg" | grep -q 'Andromeda-QUIC-SNI is missing or invalid' \
   && [ ! -e "$TMP/setconf.txt" ] && ! grep -q 'wg-quic start' "$TMP/quic.log" 2>/dev/null \
   && grep -qx 'ip link del wg-aurora' "$TMP/calls.log"; then
	ok "incomplete QUIC comments fail startup instead of using plain WireGuard"
else
	bad "incomplete: rc=${rc:-0} msg=$msg"
fi

# Ready timeout cleans up and reports the failure.
cat > "$TMP/wg.conf" <<'EOF'
# Andromeda-QUIC-Port = 443
# Andromeda-QUIC-SNI = vpn.example
# Andromeda-QUIC-Secret = quic-secret
EOF
: > "$TMP/calls.log"
rm -f "$TMP/setconf.txt"
msg=$(FAKE_QUIC_READY=0 AURORA_QUIC_WAIT=1 run_wg start 2>&1) || rc=$?
if [ "${rc:-0}" != 0 ] && printf '%s' "$msg" | grep -q 'quic-udp did not become ready' \
   && [ ! -e "$TMP/setconf.txt" ] && [ ! -e "$TMP/quic.json" ] && [ ! -e "$TMP/quic.json.ready" ] \
   && ! port_busy; then
	ok "a QUIC ready timeout cleans up and does not apply the WireGuard config"
else
	bad "timeout: rc=${rc:-0} msg=$msg setconf=$(cat "$TMP/setconf.txt" 2>/dev/null)"
fi

if [ "$fail" -eq 0 ]; then echo "All WireGuard QUIC tests passed."; else echo "$fail WireGuard QUIC test(s) failed." >&2; exit 1; fi
