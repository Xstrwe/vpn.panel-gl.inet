#!/bin/sh
# vpn.sh save <linkfile> | hy2save <linkfile> | naivesave <fieldsfile|linkfile> | naive-show | wgsave <conffile>
#         | ocsave <fieldsfile> | oc-show
#         | sockssave <json> | httpsave <json>
#         | store vless|hy2|naive|wg|oc|socks|http <file> | proto vless|hy2|naive|wg|oc|socks|http
#         | mode ru|all | on | off | status | restart | restart-svc xray|naive|hysteria|wireguard|openconnect | recover | egress
#         | health | probe 204|youtube|ip|speed
#         | install xray|hy2|naive|wg|oc | install-status [xray|hy2|naive|wg|oc]
#         | autoset <proto> <0|1> <1h|6h|24h>
#         | src <proto> <infile> <outfile> <0|1> | update <proto>
#         | mergecfg socks|http <base.json> <settings.json> <out.json>
D=${VLESS_PANEL_DIR:-/etc/xray}
HYD=${VLESS_HYSTERIA_DIR:-/etc/hysteria}
NAD=${VLESS_NAIVE_DIR:-/etc/naive}
XRAY_BIN=${VLESS_XRAY_BIN:-/usr/bin/xray}
HYSTERIA_BIN=${VLESS_HYSTERIA_BIN:-/usr/bin/hysteria}
NAIVE_BIN=${VLESS_NAIVE_BIN:-/usr/bin/naive}
WG_BIN=${VLESS_WG_BIN:-/usr/bin/wg}
WGIF=wg-aurora
OCD=${VLESS_OC_DIR:-/etc/openconnect}
OC_BIN=${VLESS_OC_BIN:-/usr/sbin/openconnect}
OCIF=oc-aurora
AURORA_SPLIT=${VLESS_AURORA_SPLIT:-/usr/libexec/vpn-panel/aurora-split.sh}
# per-protocol split configs and server addresses (read by aurora-split.sh)
export AURORA_HY_SPLIT=$HYD/split.conf AURORA_HY_SERVER_IP=$HYD/server_ip
export AURORA_NV_SPLIT=$NAD/split.conf AURORA_NV_SERVER_IP=$NAD/server_ip
export AURORA_WG_SPLIT=$D/wg.split.conf AURORA_WG_SERVER_IP=$D/wg.server_ip
export AURORA_OC_SPLIT=$OCD/split.conf AURORA_OC_SERVER_IP=$OCD/server_ip
AU_LIB=${VLESS_AU_LIB:-/usr/libexec/vpn-panel/autoupdate-lib.sh}
INITD=${VLESS_INITD:-/etc/init.d}
STABLE_SECS=${VLESS_AU_STABLE_SECS:-3}
EGRESS_CACHE=${VLESS_AU_EGRESS_CACHE:-/tmp/aurora-egress.cache}
# Xray start attempts: seconds to wait for one attempt, pause between attempts,
# and the total budget (uhttpd gives a script 90 s).
XSTART_WAIT=${VLESS_AU_XSTART_WAIT:-8}
XRETRY_PAUSE=${VLESS_AU_XRETRY_PAUSE:-3}
XRESTART_MAX=${VLESS_AU_XRESTART_MAX:-75}
RECOVER_LOCK=${VLESS_AU_RECOVER_LOCK:-/tmp/aurora-recover.lock}
err(){ echo "ERROR: $*"; exit 1; }
PROTO=$(cat $D/proto 2>/dev/null || echo vless)
# shellcheck disable=SC1090
[ -f "$AU_LIB" ] && . "$AU_LIB"
svc(){ [ -x "$INITD/$1" ] || return 0; if [ "$2" = 1 ]; then "$INITD/$1" enable >/dev/null 2>&1; "$INITD/$1" restart >/dev/null 2>&1; else "$INITD/$1" stop >/dev/null 2>&1; "$INITD/$1" disable >/dev/null 2>&1; fi; }
# WireGuard is a kernel interface (init script wireguard-client), not an Xray outbound.
wg_inst(){ # wireguard-tools and the kernel module are present
  [ -x "$WG_BIN" ] || return 1
  [ -d "${VLESS_WG_SYSMOD:-/sys/module/wireguard}" ] || ls "${VLESS_WG_KO:-/lib/modules/$(uname -r)}"/wireguard.ko >/dev/null 2>&1
}
wg_up(){ ip link show "$WGIF" >/dev/null 2>&1; }
# OpenConnect is a tun interface (init script openconnect-client); it counts as up once the server gave it an address.
oc_inst(){ [ -x "$OC_BIN" ]; }
oc_up(){ ip -4 addr show dev "$OCIF" 2>/dev/null | grep -q 'inet '; }
xports_busy(){ # 0 if any of tcp 10808/12346 or udp 12345 is still bound
  [ -n "${VLESS_AU_PORTS_BUSY:-}" ] && return 0
  netstat -lnt 2>/dev/null | grep -qE ':(10808|12346) ' && return 0
  netstat -lnu 2>/dev/null | grep -qE ':12345 ' && return 0
  return 1
}
xports_up(){ # 0 when both tcp 10808 and 12346 listen
  _n=$(netstat -lnt 2>/dev/null)
  echo "$_n" | grep -q ':10808 ' && echo "$_n" | grep -q ':12346 '
}
xstop(){
  $INITD/xray-client stop >>/tmp/xray-restart.err 2>&1
  # wait up to 10s for xray to exit, then kill it
  _xw=10
  i=0; while [ $i -lt $_xw ] && pidof xray >/dev/null; do sleep 1; i=$((i+1)); done
  pidof xray >/dev/null && { killall -9 xray >/dev/null 2>&1; sleep 1; }
  # wait until the listen ports are released (a second instance would fail to bind)
  i=0; while [ $i -lt $_xw ] && xports_busy; do sleep 1; i=$((i+1)); done
}
# Stop and start Xray. Under load the new process can fail to bind 12346 for up
# to about a minute after the old one died (connections left over from it), so a
# start is retried with a clean stop in between until XRESTART_MAX seconds pass.
# Transparent mode is switched off while Xray is not listening (otherwise the LAN
# would be redirected to a closed port) and back on as soon as it is.
xrestart(){
  if [ -n "${VLESS_AU_XRESTART:-}" ]; then sh "$VLESS_AU_XRESTART"; return $?; fi
  : > /tmp/xray-restart.err
  t0=$(date +%s)
  while :; do
    xstop
    $INITD/xray-client start >>/tmp/xray-restart.err 2>&1
    i=0; down=0
    while [ $i -lt $XSTART_WAIT ]; do
      if pidof xray >/dev/null && xports_up; then au_tproxy; return 0; fi
      sleep 1; i=$((i+1))
      if [ $i -ge 3 ] && [ $down = 0 ]; then down=1; $D/tproxy.sh down >/dev/null 2>&1; fi
    done
    [ $(( $(date +%s) - t0 )) -ge "$XRESTART_MAX" ] && break
    sleep "$XRETRY_PAUSE"
  done
  # Leave the crash loop; the LAN stays direct until Xray is back (see recover).
  $INITD/xray-client stop >>/tmp/xray-restart.err 2>&1
  $D/tproxy.sh down >/dev/null 2>&1
  return 1
}
au_tproxy(){
  [ -f $D/tproxy.disabled ] && return 0
  # Xray only steers traffic while it is the active protocol (proto file, not the stale $PROTO)
  case "$(cat $D/proto 2>/dev/null)" in hy2|naive|wg|oc) $D/tproxy.sh down >/dev/null 2>&1; return 0;; esac
  if [ -n "${VLESS_AU_TPROXY:-}" ]; then sh "$VLESS_AU_TPROXY" up; return $?; fi
  $D/tproxy.sh up
}
au_probe(){
  if [ -n "${VLESS_AU_PROBE:-}" ]; then sh "$VLESS_AU_PROBE"; return $?; fi
  nat_probe_once "$PROTO"
}
au_fetch(){
  case "$1" in http://*|https://*) ;; *) err "auto-update link must start with http:// or https://";; esac
  if [ -n "${VLESS_AU_CURL:-}" ]; then
    sh "$VLESS_AU_CURL" "$1" "$2" || err "could not download the update"
  else
    curl -fL --max-time 25 --max-filesize 1048576 -A 'vpn-panel-gl-inet-autoupdate/1.5.0a1' -o "$2" "$1" || err "could not download the update"
  fi
  [ -s "$2" ] || err "empty auto-update response"
  sz=$(wc -c < "$2" | tr -d ' ')
  [ "$sz" -le 1048576 ] || err "auto-update response is too large"
}
# ---------------------------------------------------------------------------
# Native protocols: Hysteria, Naive, WireGuard and OpenConnect. Each is its own service with
# its own config files and its own steering rules (aurora-split.sh); Xray is not
# involved. The only code shared between protocols is the switcher below, which
# decides which protocol is active and stops the others.
# ---------------------------------------------------------------------------
is_native(){ case "$1" in hy2|naive|wg|oc) return 0;; esac; return 1; }
nat_set(){ # sets NSVC (init script), NSP (split id), NCFG (config), NNAME
  case "$1" in
    hy2) NSVC=hysteria-client; NSP=hy; NCFG=$HYD/client.yaml; NSPLIT=$HYD/split.conf; NNAME=Hysteria;;
    naive) NSVC=naive-client; NSP=nv; NCFG=$NAD/config.json; NSPLIT=$NAD/split.conf; NNAME=Naive;;
    wg) NSVC=wireguard-client; NSP=wg; NCFG=$D/wg.json; NSPLIT=$D/wg.split.conf; NNAME=WireGuard;;
    oc) NSVC=openconnect-client; NSP=oc; NCFG=$OCD/config.json; NSPLIT=$OCD/split.conf; NNAME=OpenConnect;;
  esac
}
nat_running(){
  case "$1" in
    hy2) pidof hysteria >/dev/null 2>&1;;
    naive) pidof naive >/dev/null 2>&1;;
    wg) wg_up;;
    oc) oc_up;;
    *) pidof xray >/dev/null 2>&1;;
  esac
}
nat_inst(){
  case "$1" in
    hy2) [ -x "$HYSTERIA_BIN" ];;
    naive) [ -x "$NAIVE_BIN" ];;
    wg) wg_inst;;
    oc) oc_inst;;
  esac
}
# One connectivity check through the protocol's own local entry (never through another protocol).
nat_probe_once(){
  _pt=12
  case "$1" in
    hy2) _c=$(curl -s -o /dev/null -m "$_pt" -w '%{http_code}' --socks5-hostname 127.0.0.1:10818 https://www.google.com/generate_204 2>/dev/null);;
    naive) _c=$(curl -s -o /dev/null -m "$_pt" -w '%{http_code}' --socks5-hostname 127.0.0.1:10828 https://www.google.com/generate_204 2>/dev/null);;
    wg) _c=$(curl -4 -s -o /dev/null -m "$_pt" -w '%{http_code}' --interface "$WGIF" https://www.google.com/generate_204 2>/dev/null);;
    oc) _c=$(curl -4 -s -o /dev/null -m "$_pt" -w '%{http_code}' --interface "$OCIF" https://www.google.com/generate_204 2>/dev/null);;
    *) _c=$(curl -s -o /dev/null -m "$_pt" -w '%{http_code}' --socks5-hostname 127.0.0.1:10808 https://www.google.com/generate_204 2>/dev/null);;
  esac
  [ "$_c" = 204 ]
}
nat_probe(){
  if [ -n "${VLESS_AU_PROBE:-}" ]; then sh "$VLESS_AU_PROBE"; return $?; fi
  _n=0
  while [ $_n -lt "${VLESS_AU_PROBE_TRIES:-4}" ]; do
    nat_probe_once "$1" && return 0
    _n=$((_n+1)); sleep "${VLESS_AU_PROBE_PAUSE:-2}"
  done
  return 1
}
# DNS through the router (dnsmasq -> the protocol's own DNS path) must still answer once steering is on.
nat_dns_check(){
  if [ -n "${VLESS_AU_DNSCHECK:-}" ]; then sh "$VLESS_AU_DNSCHECK"; return $?; fi
  _n=0
  while [ $_n -lt 4 ]; do
    killall -HUP dnsmasq >/dev/null 2>&1 || true
    nslookup www.google.com 127.0.0.1 2>/dev/null | awk '/^Name:/{n=1} n&&/^Address/{f=1} END{exit !f}' && return 0
    _n=$((_n+1)); sleep 2
  done
  return 1
}
nat_reason(){
  case "$1" in
    wg) wg_reason;;
    oc) oc_reason;;
    *) nat_set "$1"; tr '\n' ' ' < "/tmp/aurora-restart-$NSVC.err" 2>/dev/null | sed 's/  */ /g; s/ $//';;
  esac
}
# Start (or restart) only this protocol's service. $2 = 1 also enables it at boot.
nat_start(){
  case "$1" in
    hy2) restart_init hysteria-client hysteria "$2";;
    naive) restart_init naive-client naive "$2";;
    wg) WGEN=$2; wg_restart;;
    oc) OCEN=$2; oc_restart;;
  esac
}
nat_drop_other_steer(){ # $1 protocol that is becoming active; sets _removed
  _removed=""
  if nft list table inet xray >/dev/null 2>&1; then
    $D/tproxy.sh down >/dev/null 2>&1 || true
    _removed="$_removed xray"
  fi
  for _q in hy2 naive wg oc; do
    [ "$_q" = "$1" ] && continue
    nat_set "$_q"
    case "$_q" in
      hy2) nft list table inet aurora_hy >/dev/null 2>&1 || continue;;
      naive) nft list table inet aurora_nv >/dev/null 2>&1 || continue;;
      wg) nft list table inet aurora_wg >/dev/null 2>&1 || continue;;
      oc) nft list table inet aurora_oc >/dev/null 2>&1 || continue;;
    esac
    nat_steer "$_q" down || true
    _removed="$_removed $_q"
  done
}
nat_restore_steer(){ # $1 space-separated protocols whose steering was removed
  [ "${CARDINAL_COORD:-0}" = 1 ] && return 0
  for _r in $1; do
    case "$_r" in
      xray) [ -f "$D/tproxy.disabled" ] || au_tproxy;;
      hy2|naive|wg|oc) nat_steer "$_r" up || true;;
    esac
  done
}
nat_steer(){ # $1 proto, $2 up|down
  nat_set "$1"
  if [ "$2" = up ]; then
    [ -f "$D/tproxy.disabled" ] && return 0
  fi
  if [ -n "${VLESS_AU_STEER:-}" ]; then sh "$VLESS_AU_STEER" "$NSP" "$2"; return $?; fi
  "$AURORA_SPLIT" "$NSP" "$2"
}
# Stop only this protocol: steering, service, boot flag.
nat_stop(){
  nat_steer "$1" down
  nat_set "$1"
  svc "$NSVC" 0
  [ "$1" = wg ] && { ip rule del oif "$WGIF" lookup 871 2>/dev/null; true; }
  [ "$1" = oc ] && { ip rule del oif "$OCIF" lookup 881 2>/dev/null; true; }
  true
}
xray_enable(){ [ -x "$INITD/xray-client" ] && "$INITD/xray-client" enable >/dev/null 2>&1; true; }
xray_stop(){
  $D/tproxy.sh down 2>/dev/null
  svc xray-client 0
}
xray_rollback(){ # restore Xray's previous state after a failed start ($1 = previous protocol)
  if [ "${CARDINAL_COORD:-0}" = 1 ]; then
    # The previous protocol is already released. Do not restart Xray or tproxy.
    xray_stop
    err "Xray did not start"
  fi
  cp $D/config.prev.json $D/config.json 2>/dev/null
  echo "$1" > $D/proto; echo "$MODE" > $D/mode
  if is_native "$1"; then xray_stop; else xrestart; au_tproxy; fi
  err "Xray did not start, config rolled back"
}
# After protocol $1 became active: stop every other protocol's service.
stop_others(){
  [ -n "$SAVE_ONLY" ] && return 0
  case "$1" in vless|socks|http) ;; *) xray_stop;; esac
  for _q in hy2 naive wg oc; do [ "$_q" = "$1" ] || { nat_stop "$_q"; }; done
}
# Files that belong to one native protocol (for a rollback that cannot touch the others).
nat_files(){
  case "$1" in
    hy2) echo "$HYD/client.yaml $HYD/client.yaml.prev $D/hy2.txt $HYD/server_ip";;
    naive) echo "$NAD/config.json $NAD/config.json.prev $D/naive.txt $NAD/server_ip";;
    wg) echo "$D/wg.json $D/wg.conf $D/wg.resolved $D/wg.server_ip";;
    oc) echo "$OCD/config.json $OCD/server_ip";;
  esac
}
nat_bak(){ mkdir -p "$2"; for f in $(nat_files "$1"); do [ -e "$f" ] && cp -a "$f" "$2/$(echo "$f" | tr / _)"; done; true; }
nat_rst(){ for f in $(nat_files "$1"); do b="$2/$(echo "$f" | tr / _)"; if [ -e "$b" ]; then cp -a "$b" "$f"; else rm -f "$f"; fi; done; true; }
# The transparent listeners of the protocol's own client must exist before any traffic is steered to them.
nat_listening(){
  [ -n "${VLESS_AU_NOLISTENCHECK:-}" ] && return 0
  case "$1" in
    hy2) netstat -lnt 2>/dev/null | grep -q ':12356 ' && netstat -lnu 2>/dev/null | grep -q ':12355 ';;
    naive) netstat -lnt 2>/dev/null | grep -q ':12366 ';;
    *) return 0;;
  esac
}
# Bring protocol $1 up as the active one (its service, a connectivity check, its steering), then stop the others.
nat_activate(){
  nat_set "$1"
  NERR=""
  nat_inst "$1" || { NERR="$NNAME is not installed"; return 1; }
  [ -s "$NCFG" ] || { NERR="no saved $NNAME config"; return 1; }
  if [ -n "$SAVE_ONLY" ]; then
    # The VPN is switched off: keep the saved config and the choice; "Включить" starts the chosen protocol.
    echo "$1" > $D/proto; PROTO=$1
    return 0
  fi
  nat_start "$1" 1 || { NERR="$NNAME did not start: $(nat_reason "$1")"; return 1; }
  _removed=""
  # WireGuard and OpenConnect apply DNS when the tunnel starts. The previous
  # protocol's port-53 redirect would still capture that DNS, so drop the other
  # steering before the connectivity probe. Other protocols keep the earlier order.
  if [ "$1" = wg ] || [ "$1" = oc ]; then
    nat_drop_other_steer "$1"
    nat_set "$1"
  fi
  if ! nat_probe "$1"; then
    { [ "$1" = wg ] || [ "$1" = oc ]; } && nat_restore_steer "$_removed"
    nat_set "$1"
    NERR="$NNAME started but has no connectivity: check the config and the server"
    return 1
  fi
  nat_listening "$1" || {
    { [ "$1" = wg ] || [ "$1" = oc ]; } && nat_restore_steer "$_removed"
    nat_set "$1"
    NERR="$NNAME is running without its transparent listener (old config?): save the link again"
    return 1
  }
  # The previous protocol's DNS redirect can sit ahead of the new one. Drop only
  # those other steering rules, and leave the other services running.
  if [ "$1" != wg ] && [ "$1" != oc ]; then
    nat_drop_other_steer "$1"
    nat_set "$1"
  fi
  if ! nat_steer "$1" up; then
    nat_restore_steer "$_removed"
    nat_set "$1"
    NERR="could not set up the $NNAME steering rules"
    return 1
  fi
  if ! nat_dns_check; then
    nat_steer "$1" down
    nat_restore_steer "$_removed"
    nat_set "$1"
    NERR="DNS does not work through $NNAME"
    return 1
  fi
  echo "$1" > $D/proto; PROTO=$1
  stop_others "$1"
  return 0
}
# Save (optional file $2) and switch to Hysteria/Naive/WireGuard. On any failure the previous
# files and the previous active protocol are restored; the other protocols are never touched.
native_switch(){
  P=$1; F=${2:-}
  nat_set "$P"
  PREVP=$PROTO
  B=/tmp/aurora-nbak-$$
  nat_bak "$P" "$B"
  if [ -n "$F" ]; then
    # err() exits; run the save in a subshell so that this protocol's files can still be rolled back
    ( store_proto "$P" "$F" ) || { nat_rst "$P" "$B"; rm -rf "$B"; exit 1; }
  fi
  if ! nat_activate "$P"; then
    reason=$NERR
    nat_rst "$P" "$B"
    if [ "${CARDINAL_COORD:-0}" = 1 ]; then
      nat_stop "$P"
      rm -rf "$B"
      err "$reason"
    fi
    if [ "$PREVP" = "$P" ]; then
      nat_start "$P" 1 >/dev/null 2>&1 && nat_steer "$P" up >/dev/null 2>&1
    else
      nat_stop "$P"
    fi
    rm -rf "$B"
    err "$reason; the previous setup was restored"
  fi
  rm -rf "$B"
  [ -n "$SAVE_ONLY" ] || cardinal_clear_released
  echo OK
}
# "mode ru|all" of a native protocol lives in its own split.conf; only that file and that service's steering change.
native_mode(){
  nat_set "$1"
  _cf=$("$AURORA_SPLIT" "$NSP" conf) || err "no split config for $NNAME"
  if grep -q '^mode ' "$_cf"; then sed -i "s/^mode .*/mode $2/" "$_cf"; else echo "mode $2" >> "$_cf"; fi
  nat_steer "$1" up || err "could not apply the new split rules"
  echo OK
}
# Re-apply the (already saved) config of the active native protocol: restart only its service.
native_reload(){
  nat_start "$1" 1 && nat_probe "$1" && nat_listening "$1" && nat_steer "$1" up
}
# Boot hook: wait for the active native protocol, check it, then steer. Fail open: no steering if it never works.
steer_boot(){
  is_native "$PROTO" || return 0
  [ -f "$D/tproxy.disabled" ] && return 0
  _n=0
  while [ $_n -lt "${VLESS_AU_BOOT_TRIES:-30}" ]; do
    if nat_running "$PROTO" && nat_listening "$PROTO" && nat_probe_once "$PROTO"; then nat_steer "$PROTO" up; return $?; fi
    _n=$((_n+1)); sleep "${VLESS_AU_BOOT_PAUSE:-3}"
  done
  logger -t aurora "steer-boot: $PROTO did not come up; transparent steering left off" 2>/dev/null || true
  return 1
}
# Steering table of the active protocol ("transparent mode").
steer_present(){
  case "$PROTO" in
    hy2) nft list table inet aurora_hy >/dev/null 2>&1;;
    naive) nft list table inet aurora_nv >/dev/null 2>&1;;
    wg) nft list table inet aurora_wg >/dev/null 2>&1;;
    oc) nft list table inet aurora_oc >/dev/null 2>&1;;
    *) nft list table inet xray >/dev/null 2>&1;;
  esac
}
gen(){ # $1 linkfile $2 mode $3 proto   (Xray family only: vless, socks, http)
  export VLESS_PANEL_DIR="$D"
  P=${3:-$PROTO}
  PREVP=$PROTO
  case "$P" in vless|socks|http) ;; *) err "gen: $P does not use Xray";; esac
  if [ "$P" = socks ] || [ "$P" = http ]; then
    if [ ! -s "$D/$P.json" ]; then
      [ "$P" = socks ] && err "Fill in the SOCKS5 fields first"
      err "Fill in the HTTP fields first"
    fi
    ucode $D/gen.uc --base "$2" > /tmp/vless.json 2>/tmp/vless.err || err "$(cat /tmp/vless.err)"
    merge_proxy_cfg "$P" /tmp/vless.json "$D/$P.json" /tmp/vless.j2
    mv /tmp/vless.j2 /tmp/vless.json
    H=$(jq -r '.address' "$D/$P.json")
    IP=$(resolve_host_ip "$H")
    case "$H" in
      *:*) ;;
      *) [ -n "$IP" ] || err "Could not resolve the server IP" ;;
    esac
    if [ -z "${VLESS_AU_SKIP_XRAY_TEST:-}" ]; then
      XRAY_LOCATION_ASSET=/usr/share/xray xray run -test -c /tmp/vless.json >/tmp/vless.err 2>&1 || err "Xray rejected the config: $(tail -3 /tmp/vless.err)"
    else
      jq -e . /tmp/vless.json >/dev/null 2>&1 || err "config is not JSON"
    fi
    cp $D/config.json $D/config.prev.json 2>/dev/null
    mv /tmp/vless.json $D/config.json
    cardinal_ensure_route || true
    [ -n "$IP" ] && echo "$IP" > $D/server_ip
    echo "$2" > $D/mode
    echo "$P" > $D/proto
    if [ -z "$SAVE_ONLY" ]; then
      xrestart || xray_rollback "$PREVP"
      xray_enable
      au_tproxy
    fi
  stop_others "$P"
  [ -n "$SAVE_ONLY" ] || cardinal_clear_released
  echo OK
  return 0
  fi
  L=$(cat "$1" | tr -d '\r\n ')
  case "$L" in vless://*) ;; *) err "The link must start with vless://";; esac
  H=$(echo "$L" | sed -E 's#^vless://[^@]+@\[?([^]:/?#]+)\]?:.*#\1#')
  if echo "$H" | grep -qE '^[0-9]+(\.[0-9]+){3}$'; then IP=$H
  else IP=$(nslookup "$H" 2>/dev/null | awk '/^Name:/{n=1} n&&/^Address/{print $NF}' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)
  fi
  [ -n "$IP" ] || err "Could not resolve the server IP $H"
  ( umask 077; printf '%s\n' "$L" > /tmp/vless.link )
  chmod 600 /tmp/vless.link
  ucode $D/gen.uc /tmp/vless.link "$IP" "$2" > /tmp/vless.json 2>/tmp/vless.err || err "$(cat /tmp/vless.err)"
  if [ -z "${VLESS_AU_SKIP_XRAY_TEST:-}" ]; then
    XRAY_LOCATION_ASSET=/usr/share/xray xray run -test -c /tmp/vless.json >/tmp/vless.err 2>&1 || err "Xray rejected the config: $(tail -3 /tmp/vless.err)"
  else
    jq -e . /tmp/vless.json >/dev/null 2>&1 || err "config is not JSON"
  fi
  cp $D/config.json $D/config.prev.json 2>/dev/null
  mv /tmp/vless.json $D/config.json; mv /tmp/vless.link $D/link.txt; echo "$IP" > $D/server_ip; echo "$2" > $D/mode; echo "$P" > $D/proto
  cardinal_ensure_route || true
  if [ -z "$SAVE_ONLY" ]; then
    xrestart || xray_rollback "$PREVP"
    xray_enable
    au_tproxy
  fi
  stop_others "$P"
  [ -n "$SAVE_ONLY" ] || cardinal_clear_released
  echo OK
}
store_vless(){
  L=$(cat "$1" | tr -d '\r\n ')
  case "$L" in vless://*) ;; *) err "The link must start with vless://";; esac
  printf '%s\n' "$L" > $D/link.txt
}
# Read the VLESS outbound from config.json. Accepts the flat settings written
# for Xray 26.12.22 and the older settings.vnext form.
vless_show(){
  [ -s "$D/config.json" ] || { echo '{}'; return 0; }
  jq -c '
    def ob: ([.outbounds[]? | select(.protocol=="vless")][0] // {});
    def s: (ob.settings // {});
    def node: (s.vnext[0] // {});
    def user: (node.users[0] // {});
    {
      address: (s.address // node.address // ""),
      port: (s.port // node.port // 0),
      id: (s.id // user.id // ""),
      encryption: (s.encryption // user.encryption // ""),
      flow: (s.flow // user.flow // ""),
      schema: (if (s.vnext|type)=="array" then "vnext" elif (s.address // "") != "" then "flat" else "" end)
    }
  ' "$D/config.json" 2>/dev/null || echo '{}'
}
store_hy2(){
  L=$(cat "$1" | tr -d '\r\n ')
  printf '%s\n' "$L" > /tmp/hy2.link
  ucode $D/hy2.uc /tmp/hy2.link > /tmp/hy2.yaml 2>/tmp/hy2.err || err "$(cat /tmp/hy2.err)"
  mkdir -p $HYD; cp $HYD/client.yaml $HYD/client.yaml.prev 2>/dev/null
  mv /tmp/hy2.yaml $HYD/client.yaml; mv /tmp/hy2.link $D/hy2.txt
  # the server address stays outside the tunnel (steering bypass); keep the old one if DNS fails
  _h=$(awk -F'"' '/^server:/{h=$2; if (h ~ /^\[/) h=""; else sub(/:.*/,"",h); print h; exit}' $HYD/client.yaml)
  _ip=$(resolve_host_ip "$_h")
  if [ -n "$_ip" ]; then
    echo "$_ip" > $HYD/server_ip
    # Connect by address (SNI keeps the host name): the client never needs DNS, which
    # itself goes through the tunnel, to reconnect.
    case "$_h" in *[!0-9.]*)
      awk -v h="$_h" -v ip="$_ip" '
        /^server:/ && !d { sub(h, ip); d=1 }
        /^  sni: ""/ { print "  sni: \"" h "\""; next }
        { print }' $HYD/client.yaml > $HYD/client.yaml.new && mv $HYD/client.yaml.new $HYD/client.yaml;;
    esac
  fi
  return 0
}
# --- Naive: the official Naive (klzgrad) client config.json --------------------------------
# Written keys: "listen" (fixed: socks 127.0.0.1:10828 + redir :12366), "proxy"
# (<scheme>://<user>:<pass>@<host>:<port>, scheme https or quic), "host-resolver-rules"
# (MAP <host> <ip>), plus the optional keys documented in upstream USAGE.txt:
# "insecure-concurrency", "extra-headers", "tunnel-timeout", "idle-timeout".
# Input of store_naive: the card's fields as key=value lines (host, port, user, pass,
# scheme, concurrency, tunnel_timeout, idle_timeout, header= once per header line), or a
# naive+https:// / naive+quic:// link (subscriptions, CLI, upgrade); a link keeps the saved
# optional keys. An empty pass keeps the saved password.
nv_enc(){ # percent-encode for the user/password of the proxy URL: only A-Z a-z 0-9 - . _ ~ stay
  printf '%s' "$1" | LC_ALL=C awk 'BEGIN{for(i=1;i<256;i++)o[sprintf("%c",i)]=i}
    {if(NR>1)r=r "%0A"; n=length($0); for(i=1;i<=n;i++){c=substr($0,i,1); if(c ~ /[A-Za-z0-9._~-]/)r=r c; else r=r sprintf("%%%02X",o[c])}}
    END{printf "%s",r}'
}
nv_dec(){ # percent-decode
  printf '%s' "$1" | LC_ALL=C awk 'BEGIN{for(i=1;i<256;i++)h[sprintf("%02X",i)]=sprintf("%c",i)}
    {if(NR>1)r=r "\n"; s=$0; while((p=index(s,"%"))>0){x=toupper(substr(s,p+1,2)); if(x in h){r=r substr(s,1,p-1) h[x]; s=substr(s,p+3)} else {r=r substr(s,1,p); s=substr(s,p+1)}} r=r s}
    END{printf "%s",r}'
}
nv_clear(){ NV_SCHEME=https; NV_HOST=; NV_PORT=; NV_USER=; NV_PASS=; NV_CONC=; NV_TT=; NV_IT=; NV_HDR=; }
nv_parse_proxy(){ # $1 = https://user:pass@host:port (or quic://)
  _u=$1
  case "$_u" in https://*) NV_SCHEME=https;; quic://*) NV_SCHEME=quic;; *) return 1;; esac
  _u=${_u#*://}; _hp=${_u%%[/?#]*}
  case "$_hp" in
    *@*) _ui=${_hp%@*}; _hp=${_hp##*@}
      case "$_ui" in
        *:*) NV_USER=$(nv_dec "${_ui%%:*}"); NV_PASS=$(nv_dec "${_ui#*:}");;
        *) NV_USER=$(nv_dec "$_ui"); NV_PASS=;;
      esac;;
    *) NV_USER=; NV_PASS=;;
  esac
  NV_HOST=${_hp%:*}; NV_PORT=${_hp##*:}; [ "$NV_PORT" = "$_hp" ] && NV_PORT=443
  [ -n "$NV_HOST" ]
}
nv_load_cfg(){ # the saved config.json -> NV_* (0 when it has a usable proxy)
  nv_clear
  [ -s "$NAD/config.json" ] || return 1
  _p=$(jq -r 'if (.proxy|type)=="string" then .proxy else empty end' "$NAD/config.json" 2>/dev/null)
  NV_CONC=$(jq -r '."insecure-concurrency" // empty' "$NAD/config.json" 2>/dev/null)
  NV_TT=$(jq -r '."tunnel-timeout" // empty' "$NAD/config.json" 2>/dev/null)
  NV_IT=$(jq -r '."idle-timeout" // empty' "$NAD/config.json" 2>/dev/null)
  NV_HDR=$(jq -r '."extra-headers" // empty' "$NAD/config.json" 2>/dev/null | tr -d '\r')
  nv_parse_proxy "$_p"
}
nv_link(){ # $1 naive+https:// or naive+quic:// link -> NV_* server, port and credentials
  _l=$(printf '%s' "$1" | tr -d '\r\n\t ')
  case "$_l" in naive+https://*|naive+quic://*) ;; *) return 1;; esac
  nv_parse_proxy "${_l#naive+}" || return 1
  case "$_l" in *\?*extra-headers=*)
    _h=$(printf '%s' "${_l#*\?}" | sed 's/#.*//' | tr '&' '\n' | sed -n 's/^extra-headers=//p' | head -1)
    NV_HDR=$(nv_dec "$_h" | tr -d '\r');;
  esac
  return 0
}
nv_from_fields(){ # $1 key=value file
  nv_load_cfg || { [ -s "$D/naive.txt" ] && nv_link "$(cat "$D/naive.txt")"; } || true
  _oldpass=$NV_PASS
  _h=; _po=; _us=; _pa=; _sc=; _co=; _tt=; _it=; _hd=
  while IFS= read -r _ln || [ -n "$_ln" ]; do
    _k=${_ln%%=*}; _v=${_ln#*=}
    case "$_k" in
      host) _h=$_v;; port) _po=$_v;; user) _us=$_v;; pass) _pa=$_v;; scheme) _sc=$_v;;
      concurrency) _co=$_v;; tunnel_timeout) _tt=$_v;; idle_timeout) _it=$_v;;
      header) _v=$(printf '%s' "$_v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'); [ -n "$_v" ] && _hd="$_hd${_hd:+
}$_v";;
    esac
  done < "$1"
  NV_HOST=$(printf '%s' "$_h" | tr -d ' \t'); NV_PORT=$(printf '%s' "$_po" | tr -d ' \t')
  NV_USER=$_us; NV_PASS=$_pa; [ -z "$NV_PASS" ] && NV_PASS=$_oldpass
  [ -z "$NV_USER" ] && [ -z "$_pa" ] && NV_PASS=
  NV_SCHEME=${_sc:-https}; NV_CONC=$(printf '%s' "$_co" | tr -d ' \t')
  NV_TT=$(printf '%s' "$_tt" | tr -d ' \t'); NV_IT=$(printf '%s' "$_it" | tr -d ' \t'); NV_HDR=$_hd
}
nv_num(){ # $1 value $2 min $3 max: whole number in range
  case "$1" in ''|*[!0-9]*) return 1;; esac
  [ ${#1} -le 6 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
nv_check(){
  [ -n "$NV_HOST" ] || err "Enter the Naive server"
  [ ${#NV_HOST} -le 253 ] && printf '%s' "$NV_HOST" | grep -qE '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$' \
    || err "The server must be a host name or an IPv4 address (letters, digits, dots and hyphens)"
  [ -n "$NV_PORT" ] || NV_PORT=443
  nv_num "$NV_PORT" 1 65535 || err "The port must be a number from 1 to 65535"
  case "$NV_SCHEME" in https|quic) ;; *) err "The scheme must be https or quic";; esac
  _cc=$(printf '\n\r\t')
  case "$NV_USER$NV_PASS" in *["$_cc"]*) err "The username and the password must be one line";; esac
  [ -n "$NV_USER" ] || [ -z "$NV_PASS" ] || err "Enter the username"
  [ -z "$NV_USER" ] || [ -n "$NV_PASS" ] || err "Enter the password"
  [ -z "$NV_CONC" ] || nv_num "$NV_CONC" 1 16 || err "Concurrency must be a number from 1 to 16"
  [ -z "$NV_TT" ] || nv_num "$NV_TT" 1 86400 || err "Tunnel timeout must be a number of seconds from 1 to 86400"
  [ -z "$NV_IT" ] || nv_num "$NV_IT" 1 86400 || err "Idle timeout must be a number of seconds from 1 to 86400"
  if [ -n "$NV_HDR" ]; then
    printf '%s\n' "$NV_HDR" | grep -vqE "^[!#\$%&'*+.^_\`|~0-9A-Za-z-]+:[[:print:]]*\$" && err "Each extra header must be one line: Name: value"
  fi
  return 0
}
nv_proxy_url(){
  if [ -n "$NV_USER" ]; then printf '%s://%s:%s@%s:%s' "$NV_SCHEME" "$(nv_enc "$NV_USER")" "$(nv_enc "$NV_PASS")" "$NV_HOST" "$NV_PORT"
  else printf '%s://%s:%s' "$NV_SCHEME" "$NV_HOST" "$NV_PORT"; fi
}
nv_write(){
  nv_check
  NH=$NV_HOST
  if echo "$NH" | grep -qE '^[0-9]+(\.[0-9]+){3}$'; then NIP=$NH
  else NIP=$(nslookup "$NH" 2>/dev/null | awk '/^Name:/{n=1} n&&/^Address/{print $NF}' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1); [ -n "$NIP" ] || NIP=$(cat $NAD/server_ip 2>/dev/null); fi
  [ -n "$NIP" ] || err "Could not resolve the Naive server $NH"
  _px=$(nv_proxy_url)
  _hj=$(printf '%s' "$NV_HDR" | awk 'NR>1{printf "\r\n"} {printf "%s",$0}')
  mkdir -p $NAD
  ( umask 077; jq -n --arg p "$_px" --arg r "MAP $NH $NIP" --arg c "$NV_CONC" --arg h "$_hj" --arg t "$NV_TT" --arg i "$NV_IT" \
    '{listen:["socks://127.0.0.1:10828","redir://0.0.0.0:12366"],proxy:$p,"host-resolver-rules":$r}
     | if $c != "" then .["insecure-concurrency"]=($c|tonumber) else . end
     | if $h != "" then .["extra-headers"]=$h else . end
     | if $t != "" then .["tunnel-timeout"]=($t|tonumber) else . end
     | if $i != "" then .["idle-timeout"]=($i|tonumber) else . end' > $NAD/config.json.new ) || { rm -f $NAD/config.json.new; err "jq"; }
  cp $NAD/config.json $NAD/config.json.prev 2>/dev/null
  mv $NAD/config.json.new $NAD/config.json; chmod 600 $NAD/config.json
  echo "$NIP" > $NAD/server_ip
  # the same server as a link (kept for upgrades and for comparing subscription updates)
  if [ -n "${NV_LINK:-}" ]; then printf '%s\n' "$NV_LINK" > $D/naive.txt; else printf 'naive+%s\n' "$_px" > $D/naive.txt; fi
  chmod 600 $D/naive.txt
}
store_naive(){
  _c=$(tr -d '\r\n\t ' < "$1")
  NV_LINK=
  case "$_c" in
    naive+https://*|naive+quic://*)
      nv_load_cfg || true
      nv_link "$_c" || err "Could not read the Naive link"
      NV_LINK=$_c;;
    naive+*|http://*|https://*|quic://*) err "The link must start with naive+https:// or naive+quic://";;
    *=*) nv_from_fields "$1";;
    *) err "Fill in the Naive server, port, username and password";;
  esac
  nv_write
}
# The card's fields as JSON (never the password: only whether one is saved). Taken from
# config.json; before the first save in this version, from the saved naive+https:// link.
naive_show(){
  nv_load_cfg || { nv_clear; [ -s "$D/naive.txt" ] && nv_link "$(cat "$D/naive.txt")"; } || nv_clear
  _hp=0; [ -n "$NV_PASS" ] && _hp=1
  jq -n --arg s "$NV_SCHEME" --arg h "$NV_HOST" --arg p "$NV_PORT" --arg u "$NV_USER" --argjson hp "$_hp" \
    --arg c "$NV_CONC" --arg hd "$NV_HDR" --arg t "$NV_TT" --arg i "$NV_IT" \
    '{scheme:$s,host:$h,port:$p,user:$u,has_pass:($hp==1),concurrency:$c,headers:$hd,tunnel_timeout:$t,idle_timeout:$i}'
}
store_wg(){
  tr -d '\r' < "$1" > /tmp/wg.conf
  awk -F' *= *' '
    /^\[Peer\]/{np++} /^ *#/||NF<2{next}
    {k=tolower($1); gsub(/^ +| +$/,"",k); v=substr($0,index($0,"=")+1); gsub(/^ +| +$/,"",v)}
    k=="privatekey"{pk=v} k=="address"{ad=v} k=="mtu"{mtu=v} k=="dns"{dns=v} k=="listenport"{lp=v}
    k=="publickey"{pub[np]=v} k=="presharedkey"{psk[np]=v} k=="endpoint"{ep[np]=v} k=="allowedips"{al[np]=v} k=="persistentkeepalive"{ka[np]=v}
    function arr(x,  a,n,i,o){n=split(x,a,/ *, */);o="";for(i=1;i<=n;i++)if(a[i]!="")o=o (o?",":"") "\"" a[i] "\"";return "[" o "]"}
    END{ if(pk==""||np<1){print "bad" > "/dev/stderr"; exit 1}
      printf "{\"protocol\":\"wireguard\",\"settings\":{\"secretKey\":\"%s\",\"address\":%s,\"mtu\":%d", pk, arr(ad), (mtu?mtu:1420)
      if(dns!="") printf ",\"dns\":%s", arr(dns)
      if(lp!="") printf ",\"listenPort\":%d", lp
      printf ",\"peers\":["
      for(i=1;i<=np;i++){ printf "%s{\"publicKey\":\"%s\",\"endpoint\":\"%s\",\"allowedIPs\":%s%s%s}", (i>1?",":""), pub[i], ep[i], arr(al[i]?al[i]:"0.0.0.0/0"), (psk[i]?",\"preSharedKey\":\"" psk[i] "\"":""), (ka[i]?",\"persistentKeepalive\":" ka[i]:"") }
      print "]}}" }' /tmp/wg.conf > /tmp/wg.json 2>/dev/null || { rm -f /tmp/wg.conf; err "Does not look like a WireGuard config ([Interface] PrivateKey and [Peer] are required)"; }
  jq -e . /tmp/wg.json >/dev/null 2>&1 || { rm -f /tmp/wg.conf /tmp/wg.json; err "Could not parse the WireGuard config"; }
  umask 077; mv /tmp/wg.json $D/wg.json; mv /tmp/wg.conf $D/wg.conf
  _ep=$(jq -r '.settings.peers[0].endpoint // empty' $D/wg.json)
  _h=${_ep%:*}
  _ip=$(resolve_host_ip "$_h")
  if [ -n "$_ip" ]; then
    echo "$_ip" > $D/wg.server_ip
    # Same "host ip" lines wireguard-client reads from wg.resolved.
    { grep -v "^$_h " $D/wg.resolved 2>/dev/null; echo "$_h $_ip"; } > $D/wg.resolved.tmp && mv $D/wg.resolved.tmp $D/wg.resolved
  fi
  return 0
}
# OpenConnect card: key=value fields (server, port, user, pass, authgroup, protocol, servercert)
# -> $OCD/config.json (0600, read by oc-run.sh). An empty password keeps the saved one.
oc_get(){ jq -r ".$1 // empty | tostring" "$OCD/config.json" 2>/dev/null; }
store_oc(){
  _s=; _po=; _u=; _pa=; _g=; _pr=; _c=
  while IFS= read -r _ln || [ -n "$_ln" ]; do
    _k=${_ln%%=*}; _v=${_ln#*=}
    case "$_k" in
      server) _s=$_v;; port) _po=$_v;; user) _u=$_v;; pass) _pa=$_v;;
      authgroup) _g=$_v;; protocol) _pr=$_v;; servercert) _c=$_v;;
    esac
  done < "$1"
  # a pasted https://host:port/path becomes the server (and the port, unless one is typed)
  _s=$(printf '%s' "$_s" | tr -d ' \t\r'); _po=$(printf '%s' "$_po" | tr -d ' \t\r')
  _s=${_s#https://}; _s=${_s#http://}; _s=${_s%%/*}
  case "$_s" in
    \[*\]:*) _hp=${_s##*]:}; _s=${_s%%]*}; _s=${_s#[}; [ -n "$_po" ] || _po=$_hp;;
    \[*\]) _s=${_s#[}; _s=${_s%]};;
    *:*:*) ;;
    *:*) _hp=${_s##*:}; _s=${_s%:*}; [ -n "$_po" ] || _po=$_hp;;
  esac
  [ -n "$_s" ] || err "Enter the OpenConnect server"
  [ "${#_s}" -le 253 ] && printf '%s' "$_s" | grep -qE '^[A-Za-z0-9.:_-]+$' || err "invalid OpenConnect server"
  [ -n "$_po" ] || _po=443
  case "$_po" in *[!0-9]*) err "enter a port from 1 to 65535";; esac
  [ "$_po" -ge 1 ] && [ "$_po" -le 65535 ] || err "enter a port from 1 to 65535"
  [ -n "$_u" ] || err "Enter the OpenConnect username"
  [ "${#_u}" -le 256 ] && [ "${#_pa}" -le 256 ] || err "login or password is too long"
  [ -n "$_pr" ] || _pr=anyconnect
  case "$_pr" in anyconnect|nc|gp|pulse|f5|fortinet|array) ;; *) err "unknown OpenConnect protocol";; esac
  [ "${#_g}" -le 128 ] || err "the group name is too long"
  _c=$(printf '%s' "$_c" | tr -d ' \t\r')
  [ -z "$_c" ] || printf '%s' "$_c" | grep -qE '^[A-Za-z0-9:=/+_-]{8,200}$' || err "invalid server certificate fingerprint"
  [ -n "$_pa" ] || _pa=$(oc_get pass)
  [ -n "$_pa" ] || err "Enter the OpenConnect password"
  # the server address stays outside the tunnel (steering bypass) and is used to reconnect without DNS
  _ip=$(resolve_host_ip "$_s")
  if [ -z "$_ip" ]; then
    case "$_s" in
      *:*) ;;
      *) [ "$_s" = "$(oc_get server)" ] && _ip=$(cat "$OCD/server_ip" 2>/dev/null)
         [ -n "$_ip" ] || err "Could not resolve the OpenConnect server $_s";;
    esac
  fi
  mkdir -p "$OCD"
  ( umask 077; jq -n --arg s "$_s" --argjson p "$_po" --arg u "$_u" --arg w "$_pa" --arg g "$_g" --arg pr "$_pr" --arg c "$_c" \
      '{server:$s,port:$p,user:$u,pass:$w,authgroup:$g,protocol:$pr,servercert:$c}' > "$OCD/config.json.tmp" ) || err "could not write the OpenConnect settings"
  mv "$OCD/config.json.tmp" "$OCD/config.json"; chmod 600 "$OCD/config.json"
  if [ -n "$_ip" ]; then echo "$_ip" > "$OCD/server_ip"; else rm -f "$OCD/server_ip"; fi
  return 0
}
# The card's fields as JSON (never the password: only whether one is saved).
oc_show(){
  _hp=false; [ -n "$(oc_get pass)" ] && _hp=true
  jq -n --arg s "$(oc_get server)" --arg p "$(oc_get port)" --arg u "$(oc_get user)" --argjson hp "$_hp" \
    --arg g "$(oc_get authgroup)" --arg pr "$(oc_get protocol)" --arg c "$(oc_get servercert)" \
    '{server:$s,port:$p,user:$u,has_pass:$hp,authgroup:$g,protocol:(if $pr=="" then "anyconnect" else $pr end),servercert:$c}'
}
# Resolve a hostname or IPv4 literal to an IPv4 address (for the tproxy bypass set).
# IPv6 literals return empty (the bypass set is IPv4-only).
resolve_host_ip(){
  H=$1
  if echo "$H" | grep -qE '^[0-9]+(\.[0-9]+){3}$'; then
    printf '%s\n' "$H"
    return 0
  fi
  # IPv6 literal (with or without brackets): no IPv4 to add to the bypass set.
  case "$H" in *:*) return 0;; esac
  nslookup "$H" 2>/dev/null | awk '/^Name:/{n=1} n&&/^Address/{print $NF}' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1
}

store_proxy(){
  # proto infile — JSON with address, port, optional user/pass;
  # for http also tls (bool), sni, allowInsecure (bool). Written 0600.
  # An empty pass keeps the saved password; if the other fields are unchanged
  # the existing file is left byte-identical.
  P=$1
  case "$P" in socks|http) ;; *) err "store socks|http";; esac
  [ -s "$2" ] || err "enter an address and a port"
  jq -e . "$2" >/dev/null 2>&1 || err "could not read the settings"
  ADDR=$(jq -r '.address // empty' "$2")
  PORT=$(jq -r '.port // empty' "$2")
  [ -n "$ADDR" ] || err "enter an address"
  printf '%s' "$ADDR" | grep -q '[[:space:]]' && err "invalid address"
  [ "${#ADDR}" -le 253 ] || err "invalid address"
  case "$PORT" in ''|*[!0-9]*) err "enter a port from 1 to 65535";; esac
  [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || err "enter a port from 1 to 65535"
  USER=$(jq -r '.user // empty' "$2")
  PASS=$(jq -r '.pass // empty' "$2")
  [ "${#USER}" -le 256 ] && [ "${#PASS}" -le 256 ] || err "login or password is too long"
  TLS=false; INS=false; SNI=
  if [ "$P" = http ]; then
    TLS=$(jq -r 'if .tls==true or .tls=="1" or .tls==1 then "true" else "false" end' "$2")
    INS=$(jq -r 'if .allowInsecure==true or .allowInsecure=="1" or .allowInsecure==1 then "true" else "false" end' "$2")
    SNI=$(jq -r '.sni // empty' "$2")
    [ "${#SNI}" -le 253 ] || err "invalid SNI"
  fi
  SAVED=$D/$P.json
  if [ -z "$PASS" ] && [ -s "$SAVED" ]; then
    _keep=0
    if [ "$ADDR" = "$(jq -r '.address // empty' "$SAVED")" ] \
       && [ "$PORT" = "$(jq -r '.port // empty' "$SAVED")" ] \
       && [ "$USER" = "$(jq -r '.user // empty' "$SAVED")" ]; then
      if [ "$P" != http ]; then
        _keep=1
      elif [ "$TLS" = "$(jq -r 'if .tls==true or .tls=="1" or .tls==1 then "true" else "false" end' "$SAVED")" ] \
           && [ "$INS" = "$(jq -r 'if .allowInsecure==true or .allowInsecure=="1" or .allowInsecure==1 then "true" else "false" end' "$SAVED")" ] \
           && [ "$SNI" = "$(jq -r '.sni // empty' "$SAVED")" ]; then
        _keep=1
      fi
    fi
    if [ "$_keep" = 1 ]; then
      return 0
    fi
    PASS=$(jq -r '.pass // empty' "$SAVED")
    [ "${#PASS}" -le 256 ] || err "login or password is too long"
  fi
  OUT=/tmp/proxy-$P.json
  umask 077
  if [ "$P" = http ]; then
    jq -n --arg a "$ADDR" --argjson p "$PORT" --arg u "$USER" --arg w "$PASS" --argjson tls "$TLS" --arg s "$SNI" --argjson ins "$INS" \
      '{address:$a,port:$p,user:$u,pass:$w,tls:$tls,sni:$s,allowInsecure:$ins}' > "$OUT" || err "jq"
  else
    jq -n --arg a "$ADDR" --argjson p "$PORT" --arg u "$USER" --arg w "$PASS" \
      '{address:$a,port:$p,user:$u,pass:$w}' > "$OUT" || err "jq"
  fi
  chmod 600 "$OUT"
  mv "$OUT" "$D/$P.json"
  chmod 600 "$D/$P.json"
}

merge_proxy_cfg(){
  P=$1
  case "$P" in socks|http) ;; *) err "mergecfg socks|http";; esac
  [ -s "$2" ] && [ -s "$3" ] || err "no config"
  jq -e . "$2" >/dev/null 2>&1 && jq -e . "$3" >/dev/null 2>&1 || err "could not read the config"
  if [ "$P" = socks ]; then
    jq --slurpfile s "$3" '
      def server:
        {address:$s[0].address, port:($s[0].port|tonumber)} as $b
        | if (($s[0].user//"")!="" or ($s[0].pass//"")!="")
          then $b + {user:($s[0].user//""), pass:($s[0].pass//"")}
          else $b end;
      (.outbounds[] | select(.tag=="proxy")) |= {
        tag:"proxy", protocol:"socks",
        settings:server,
        streamSettings:{sockopt:{mark:255}}
      }
    ' "$2" > "$4" || err "jq"
  else
    jq --slurpfile s "$3" '
      def server:
        {address:$s[0].address, port:($s[0].port|tonumber)} as $b
        | if (($s[0].user//"")!="" or ($s[0].pass//"")!="")
          then $b + {user:($s[0].user//""), pass:($s[0].pass//"")}
          else $b end;
      def stream:
        {sockopt:{mark:255}} +
        (if $s[0].tls==true then
          {security:"tls", tlsSettings:{
            serverName:(if ($s[0].sni//"")!="" then $s[0].sni else $s[0].address end),
            allowInsecure:($s[0].allowInsecure==true)
          }}
         else {} end);
      (.outbounds[] | select(.tag=="proxy")) |= {
        tag:"proxy", protocol:"http",
        settings:server,
        streamSettings:stream
      }
      | .outbounds += [
          {tag:"dns-out",protocol:"dns",settings:{network:"tcp",address:"1.1.1.1",port:53}},
          {tag:"block",protocol:"blackhole"}
        ]
      | .dns = {servers:["tcp://1.1.1.1","tcp://8.8.8.8"],queryStrategy:"UseIPv4"}
      | .routing.rules = [
          {type:"field",inboundTag:["dns-in"],outboundTag:"dns-out"},
          {type:"field",network:"udp",port:"53",outboundTag:"dns-out"},
          {type:"field",network:"udp",port:"443",outboundTag:"block"}
        ] + .routing.rules[0:-1] + [
          {type:"field",network:"udp",outboundTag:"direct"}
        ] + .routing.rules[-1:]
    ' "$2" > "$4" || err "jq"
  fi
}

cardinal_tmp(){
  _t=$(mktemp "${CARDINAL_STORE_DIR:-${TMPDIR:-/tmp}}/cardinal.XXXXXX")
  chmod 600 "$_t"
  echo "$_t"
}
cardinal_validate_vless(){ # $1 link file; does not touch config.json or proto, and does not use DNS
  export VLESS_PANEL_DIR="$D"
  _vl=$(tr -d '\r\n ' < "$1")
  case "$_vl" in vless://*) ;; *) return 1;; esac
  _vf=$(cardinal_tmp)
  printf '%s\n' "$_vl" > "$_vf"
  ucode "$D/gen.uc" "$_vf" "192.0.2.1" "${MODE:-ru}" >/dev/null 2>"$_vf.err" || { rm -f "$_vf" "$_vf.err"; return 1; }
  rm -f "$_vf" "$_vf.err"
  return 0
}
cardinal_store_port(){ # $1 protocol, $2 port
  _p=$2
  case "$_p" in ''|*[!0-9]*) return 1;; esac
  [ "$_p" -ge 1 ] && [ "$_p" -le 65535 ] || return 1
  _tf=$(cardinal_tmp)
  case "$1" in
    vless)
      [ -s "$D/link.txt" ] || { rm -f "$_tf"; return 1; }
      sed -E "s#(@\\[[^]]+\\]|@[^:/?#]+):[0-9]+#\\1:$_p#" "$D/link.txt" > "$_tf" || { rm -f "$_tf"; return 1; }
      cardinal_validate_vless "$_tf" || { rm -f "$_tf"; return 1; }
      umask 077
      cp "$_tf" "$D/link.txt"
      chmod 600 "$D/link.txt"
      ;;
    hy2)
      [ -s "$D/hy2.txt" ] || { rm -f "$_tf"; return 1; }
      sed -E "s#(@\\[[^]]+\\]|@[^:/?#]+):[0-9]+#\\1:$_p#" "$D/hy2.txt" > "$_tf" || { rm -f "$_tf"; return 1; }
      store_hy2 "$_tf" || { rm -f "$_tf"; return 1; }
      ;;
    naive)
      [ -s "$D/naive.txt" ] || { rm -f "$_tf"; return 1; }
      sed -E "s#(@\\[[^]]+\\]|@[^:/?#]+):[0-9]+#\\1:$_p#" "$D/naive.txt" > "$_tf" || { rm -f "$_tf"; return 1; }
      store_naive "$_tf" || { rm -f "$_tf"; return 1; }
      ;;
    wg)
      [ -s "$D/wg.conf" ] || { rm -f "$_tf"; return 1; }
      sed -E "s/^(Endpoint[[:space:]]*=[[:space:]]*)(\\[[^]]+\\]|[^:[:space:]]+):[0-9]+/\\1\\2:$_p/" "$D/wg.conf" > "$_tf" || { rm -f "$_tf"; return 1; }
      store_wg "$_tf" || { rm -f "$_tf"; return 1; }
      ;;
    oc)
      [ -s "$OCD/config.json" ] || { rm -f "$_tf"; return 1; }
      printf 'server=%s\nport=%s\nuser=%s\npass=%s\nauthgroup=%s\nprotocol=%s\nservercert=%s\n' \
        "$(oc_get server)" "$_p" "$(oc_get user)" "$(oc_get pass)" "$(oc_get authgroup)" "$(oc_get protocol)" "$(oc_get servercert)" > "$_tf"
      store_oc "$_tf" || { rm -f "$_tf"; return 1; }
      ;;
  esac
  rm -f "$_tf"
}
store_proto(){
  case "$1" in
    vless) store_vless "$2" ;;
    hy2) store_hy2 "$2" ;;
    naive) store_naive "$2" ;;
    wg) store_wg "$2" ;;
    oc) store_oc "$2" ;;
    socks|http) store_proxy "$1" "$2" ;;
    *) err "store vless|hy2|naive|wg|oc|socks|http" ;;
  esac
}
do_src(){ # proto infile outfile fetch(0|1)
  # Input of a card's link field. An http(s) URL is a subscription: remember it
  # as the auto-update source and, with fetch=1, write the extracted link/config
  # to outfile. Anything else is copied to outfile and clears the source.
  P=$1
  au_ok_proto "$P" || err "src vless|hy2|naive|wg <infile> <outfile> <0|1>"
  c=$(tr -d '\r\n\t ' < "$2" | head -c 2048)
  case "$c" in
    http://*|https://*)
      if [ "$4" = 1 ]; then
        au_fetch "$c" "$2.fetch"
        au_extract "$2.fetch" "$P" "$3" || { rm -f "$2.fetch"; err "the response has no config for $P"; }
        rm -f "$2.fetch"
      fi
      au_src_set "$P" "$c" ;;
    *) cat "$2" > "$3"; au_src_clear "$P" ;;
  esac
  echo OK
}
do_update(){
  P=$1
  au_ok_proto "$P" || err "update vless|hy2|naive|wg"
  au_load "$P"
  URL=$(au_resolve_url "$P")
  if [ -z "$URL" ]; then
    echo "nothing to update: the saved connection link is not an http(s) subscription"
    return 0
  fi
  IN=/tmp/vless-au-$P.in
  OUT=/tmp/vless-au-$P.out
  au_fetch "$URL" "$IN"
  au_extract "$IN" "$P" "$OUT" || { rm -f "$IN"; err "the response has no config for $P"; }
  rm -f "$IN"
  CUR=$(au_current_file "$P")
  if [ -f "$CUR" ] && au_same "$P" "$CUR" "$OUT"; then
    rm -f "$OUT"
    echo "no changes"
    return 0
  fi
  B=/tmp/vless-au-bak-$$
  au_backup "$B" "$P"
  if [ "$PROTO" = "$P" ]; then
    # P is the active protocol: apply the new config to P's own service only.
    if [ "$P" = naive ] && [ ! -x /usr/bin/naive ] && [ -z "${VLESS_AU_APPLY:-}" ]; then
      rm -rf "$B" "$OUT"
      err "Install naive first: /usr/libexec/vpn-panel/install-naive.sh"
    fi
    if [ -n "${VLESS_AU_APPLY:-}" ]; then
      if ! sh "$VLESS_AU_APPLY" "$P" "$OUT"; then
        au_restore "$B" "$P"; au_reapply "$P"
        rm -rf "$B" "$OUT"
        err "could not apply the update, config rolled back"
      fi
    else
      # Child process: store/gen call err() and exit; the parent can still roll back.
      case "$P" in
        vless) cmd=save ;;
        *) cmd=reload-with ;;
      esac
      if ! "$0" "$cmd" "$OUT" ${cmd:+$P} >/tmp/vless-au-apply.out 2>&1; then
        au_restore "$B" "$P"; au_reapply "$P"
        rm -rf "$B" "$OUT"
        err "could not apply the update, config rolled back: $(cat /tmp/vless-au-apply.out 2>/dev/null)"
      fi
    fi
    if ! au_probe; then
      au_restore "$B" "$P"
      au_reapply "$P"
      rm -rf "$B" "$OUT"
      err "no internet after the update, config rolled back"
    fi
    [ "$P" = vless ] && au_tproxy
    rm -rf "$B" "$OUT"
    echo OK
  else
    if ! "$0" store "$P" "$OUT" >/tmp/vless-au-store.out 2>&1; then
      au_restore "$B" "$P"
      rm -rf "$B" "$OUT"
      err "could not save the update, files rolled back: $(cat /tmp/vless-au-store.out 2>/dev/null)"
    fi
    rm -rf "$B" "$OUT"
    echo "Saved without switching (now $PROTO)"
  fi
}
# Re-apply a protocol's restored files to that protocol's own service (nothing else is restarted).
au_reapply(){
  case "$1" in
    vless) xrestart; au_tproxy;;
    *) is_native "$1" && native_reload "$1";;
  esac
  return 0
}
# ASCII uppercase for log lines mixed into the Russian banner. Cyrillic is
# already uppercase in the messages below; tr leaves it unchanged.
upper(){ printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//'; }
# Set by the Xray restart: when it fails while transparent mode is on, a detached
# "recover" keeps trying to bring Xray and transparent mode back.
RECOVER_ON_FAIL=""
spawn_recover(){
  [ -f "$D/cardinal.released" ] && return 0
  [ "${CARDINAL_COORD:-0}" = 1 ] && return 0
  if [ -n "${VLESS_AU_RECOVER_CMD:-}" ]; then sh "$VLESS_AU_RECOVER_CMD"; return 0; fi
  setsid sh "$0" recover >/dev/null 2>&1 </dev/null &
}
fail_restart(){
  _hint=$2
  if [ -n "$RECOVER_ON_FAIL" ] && [ ! -f "$D/tproxy.disabled" ]; then
    spawn_recover
    _hint="$_hint. AUTOMATIC RECOVERY HAS STARTED: XRAY AND TRANSPARENT MODE WILL COME BACK BY THEMSELVES WITHIN A COUPLE OF MINUTES"
  fi
  printf 'ERROR: %s\n' "$1"
  printf 'HINT: %s\n' "$_hint"
  exit 1
}
# Last "Failed to start" reason Xray wrote to the log after $1 (a marker line taken before the restart).
xray_log_reason(){
  if [ -n "${VLESS_AU_LOGREAD:-}" ]; then _l=$(sh "$VLESS_AU_LOGREAD" 2>/dev/null)
  else
    _all=$(logread -e xray 2>/dev/null)
    if [ -n "$1" ] && printf '%s\n' "$_all" | grep -qF -- "$1"; then
      _l=$(printf '%s\n' "$_all" | awk -v m="$1" 'f{print} index($0,m){f=1}')
    else _l=$_all; fi
  fi
  printf '%s\n' "$_l" | grep -E 'Failed to start|panic|fatal' | tail -1 | sed -e 's/.*Failed to start: //' -e 's/.* > //' | cut -c1-160
}
busy_ports(){
  if [ -n "${VLESS_AU_PORTS_BUSY:-}" ] && [ "$VLESS_AU_PORTS_BUSY" != 1 ]; then
    printf '%s' "$VLESS_AU_PORTS_BUSY"
    return 0
  fi
  out=""
  n=$(netstat -lnt 2>/dev/null || true)
  u=$(netstat -lnu 2>/dev/null || true)
  printf '%s\n' "$n" | grep -q ':10808 ' && out="$out 10808/TCP"
  printf '%s\n' "$n" | grep -q ':12346 ' && out="$out 12346/TCP"
  printf '%s\n' "$u" | grep -q ':12345 ' && out="$out 12345/UDP"
  if [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  printf '%s' " 10808/TCP 12346/TCP 12345/UDP"
}
# $1 process name, $2 seconds. 0 if the process is up now and is still the same
# process (same pid) after the wait, i.e. it did not crash or respawn.
proc_stable(){
  p1=$(pidof "$1" 2>/dev/null) || return 1
  [ -n "$p1" ] || return 1
  [ "$2" -gt 0 ] 2>/dev/null && sleep "$2"
  p2=$(pidof "$1" 2>/dev/null) || return 1
  [ "$p1" = "$p2" ]
}
# $1 init script name, $2 process name, $3 "0" to skip enabling the service at boot
# (used for a daemon that belongs to a protocol that is not the active one).
# Full restart, then wait until the process is up and stays up for STABLE_SECS seconds.
restart_init(){
  name=$1
  proc=$2
  en=${3:-1}
  errf=/tmp/aurora-restart-$name.err
  : > "$errf"
  if [ -n "${VLESS_AU_SVC_RESTART:-}" ]; then
    sh "$VLESS_AU_SVC_RESTART" "$name" "$proc"
    return $?
  fi
  if [ ! -x "$INITD/$name" ]; then
    echo "no script $INITD/$name" > "$errf"
    return 3
  fi
  [ "$en" = 0 ] || "$INITD/$name" enable >>"$errf" 2>&1 || true
  "$INITD/$name" restart >>"$errf" 2>&1 || true
  i=0
  _start_wait=15
  while [ "$i" -lt "$_start_wait" ]; do
    if pidof "$proc" >/dev/null 2>&1; then
      proc_stable "$proc" "$STABLE_SECS" && return 0
      echo "process $proc started and exited right away" >> "$errf"
      return 1
    fi
    i=$((i+1))
    sleep 1
  done
  return 1
}
require_bin(){ # $1 path, $2 short name (XRAY|HYSTERIA|NAIVE)
  if [ ! -e "$1" ]; then
    case "$2" in
      HYSTERIA) fail_restart "FILE MISSING: $(upper "$1")" "INSTALL HYSTERIA IN /USR/BIN OR CONNECT ANOTHER PROTOCOL";;
      NAIVE) fail_restart "FILE MISSING: $(upper "$1")" "INSTALL NAIVE WITH /USR/LIBEXEC/VPN-PANEL/INSTALL-NAIVE.SH";;
      *) fail_restart "FILE MISSING: $(upper "$1")" "INSTALL XRAY IN /USR/BIN AND THE GEOIP/GEOSITE FILES IN /USR/SHARE/XRAY";;
    esac
  fi
  if [ ! -x "$1" ]; then
    fail_restart "NO PERMISSION TO START $(upper "$1")" "RUN CHMOD 755 $(upper "$1") AND RESTART AS ROOT"
  fi
}
# Fully restart the daemons the active connection needs: always Xray
# (stop, wait for ports, start), plus Hysteria or Naive when that protocol is connected.
# Each restart_* below ends the whole script through fail_restart on failure.
# $HYEN / $NAEN: 1 when that daemon belongs to the active protocol (then it is
# also enabled at boot), 0 when it is restarted on its own.
restart_hysteria(){
  if ! restart_init hysteria-client hysteria "$HYEN"; then
    e=$(tr '\n' ' ' < /tmp/aurora-restart-hysteria-client.err 2>/dev/null || true)
    case "$e" in
      *no\ script*)
        fail_restart "SCRIPT MISSING: /ETC/INIT.D/HYSTERIA-CLIENT" "REINSTALL THE VPN-PANEL-GL-INET PACKAGE: IT PROVIDES THE START SCRIPT"
        ;;
    esac
    msg="HYSTERIA DID NOT START"
    [ -n "$e" ] && msg="$msg: $(upper "$e")"
    fail_restart "$msg" "CHECK /ETC/HYSTERIA/CLIENT.YAML AND LOGREAD -E HYSTERIA, THEN RESTART AGAIN"
  fi
}
restart_naive(){
  if ! restart_init naive-client naive "$NAEN"; then
    e=$(tr '\n' ' ' < /tmp/aurora-restart-naive-client.err 2>/dev/null || true)
    case "$e" in
      *no\ script*)
        fail_restart "SCRIPT MISSING: /ETC/INIT.D/NAIVE-CLIENT" "REINSTALL THE VPN-PANEL-GL-INET PACKAGE: IT PROVIDES THE START SCRIPT"
        ;;
    esac
    msg="NAIVE DID NOT START"
    [ -n "$e" ] && msg="$msg: $(upper "$e")"
    fail_restart "$msg" "CHECK /ETC/NAIVE/CONFIG.JSON AND LOGREAD -E NAIVE, THEN RESTART AGAIN"
  fi
}
# Bring the native WireGuard service up. wg_restart returns 0/1 and leaves the
# reason in the err file; restart_wireguard reports a failure as a banner.
wg_errf=/tmp/aurora-restart-wireguard-client.err
wg_reason(){ tr '\n' ' ' < "$wg_errf" 2>/dev/null | sed 's/  */ /g; s/ $//'; }
wg_restart(){
  : > "$wg_errf"
  if [ -n "${VLESS_AU_SVC_RESTART:-}" ]; then
    sh "$VLESS_AU_SVC_RESTART" wireguard-client wireguard || return 1
    wg_up; return $?
  fi
  if [ ! -x "$INITD/wireguard-client" ]; then
    echo "no script $INITD/wireguard-client" > "$wg_errf"
    return 3
  fi
  [ "${WGEN:-1}" = 0 ] || "$INITD/wireguard-client" enable >>"$wg_errf" 2>&1 || true
  "$INITD/wireguard-client" restart >>"$wg_errf" 2>&1 || true
  wg_up && return 0
  [ -s "$wg_errf" ] || echo "interface $WGIF did not come up" > "$wg_errf"
  return 1
}
restart_wireguard(){
  if ! wg_restart; then
    e=$(wg_reason)
    case "$e" in
      *no\ script*)
        fail_restart "SCRIPT MISSING: /ETC/INIT.D/WIREGUARD-CLIENT" "REINSTALL THE VPN-PANEL-GL-INET PACKAGE: IT PROVIDES THE START SCRIPT"
        ;;
    esac
    msg="WIREGUARD DID NOT START"
    [ -n "$e" ] && msg="$msg: $(upper "$e")"
    fail_restart "$msg" "CHECK /ETC/XRAY/WG.JSON AND LOGREAD -E WIREGUARD, THEN RESTART AGAIN"
  fi
}
# Bring the native OpenConnect service up: openconnect logs in, then the bundled
# vpnc-script gives oc-aurora its address, routes and DNS. oc_restart returns 0/1 and leaves the reason
# in the err file; restart_openconnect reports a failure as a banner.
oc_errf=/tmp/aurora-restart-openconnect-client.err
oc_reason(){ tr '\n' ' ' < "$oc_errf" 2>/dev/null | sed 's/  */ /g; s/ $//'; }
oc_restart(){
  : > "$oc_errf"
  if [ -n "${VLESS_AU_SVC_RESTART:-}" ]; then
    sh "$VLESS_AU_SVC_RESTART" openconnect-client openconnect || return 1
    oc_up; return $?
  fi
  if [ ! -x "$INITD/openconnect-client" ]; then
    echo "no script $INITD/openconnect-client" > "$oc_errf"
    return 3
  fi
  [ "${OCEN:-1}" = 0 ] || "$INITD/openconnect-client" enable >>"$oc_errf" 2>&1 || true
  rm -f "${AURORA_OC_DNS_READY:-/tmp/aurora-oc-dns.ready}"
  "$INITD/openconnect-client" restart >>"$oc_errf" 2>&1 || true
  _n=0
  _oc_wait=${VLESS_OC_WAIT:-25}
  while [ "$_n" -lt "$_oc_wait" ]; do
    oc_up && [ -f "${AURORA_OC_DNS_READY:-/tmp/aurora-oc-dns.ready}" ] && return 0
    sleep 1; _n=$((_n+1))
  done
  logread -e openconnect 2>/dev/null | tail -n 2 | sed 's/^.*openconnect[^:]*: //' >> "$oc_errf"
  [ -s "$oc_errf" ] || echo "interface $OCIF did not come up" > "$oc_errf"
  return 1
}
restart_openconnect(){
  if ! oc_restart; then
    e=$(oc_reason)
    case "$e" in
      *no\ script*)
        fail_restart "SCRIPT MISSING: /ETC/INIT.D/OPENCONNECT-CLIENT" "REINSTALL THE VPN-PANEL-GL-INET PACKAGE: IT PROVIDES THE START SCRIPT"
        ;;
    esac
    msg="OPENCONNECT DID NOT START"
    [ -n "$e" ] && msg="$msg: $(upper "$e")"
    fail_restart "$msg" "CHECK THE SERVER, THE PORT, THE LOGIN AND THE PASSWORD ON THE OPENCONNECT CARD AND LOGREAD -E OPENCONNECT, THEN RESTART AGAIN"
  fi
}
restart_xray(){
  [ -f "$D/tproxy.disabled" ] || RECOVER_ON_FAIL=1
  _mark=""
  [ -z "${VLESS_AU_LOGREAD:-}" ] && _mark=$(logread -e xray 2>/dev/null | tail -n 1 | cut -c1-120)
  if ! xrestart; then
    lr=$(xray_log_reason "$_mark")
    errf=$(tail -c 400 /tmp/xray-restart.err 2>/dev/null | tr '\n' ' ')
    case "$errf $lr" in
      *[Pp]ermission\ denied*)
        fail_restart "NO PERMISSION TO START XRAY" "RESTART AS ROOT AND CHECK CHMOD 755 $(upper "$XRAY_BIN") AND THE OWNER OF /ETC/XRAY"
        ;;
      *[Aa]ddress\ already\ in\ use*)
        bp=$(printf '%s' "$lr" | sed -n 's/.*:\([0-9][0-9]*\): bind.*/\1/p')
        [ -n "$bp" ] && bp="$bp/TCP" || bp=$(busy_ports | sed 's/^ *//')
        fail_restart "PORT IN USE: $bp" "THE PORT IS STILL HELD BY CONNECTIONS OF THE OLD XRAY PROCESS: WAIT ABOUT A MINUTE AND RESTART AGAIN; IF IT PERSISTS, FIND THE PROCESS WITH NETSTAT -LNTUP AND STOP IT"
        ;;
    esac
    if xports_busy; then
      fail_restart "PORT IN USE: $(busy_ports | sed 's/^ *//')" "FIND THE PROCESS WITH NETSTAT -LNTUP, STOP IT AND RESTART AGAIN"
    fi
    extra=""
    [ -n "$lr" ] && extra=": $(upper "$lr")"
    [ -z "$extra" ] && [ -n "$errf" ] && extra=": $(upper "$errf")"
    fail_restart "XRAY DID NOT START${extra}" "CHECK LOGREAD -E XRAY, FIX THE CAUSE AND RESTART AGAIN"
  fi
  if ! proc_stable xray "$STABLE_SECS"; then
    fail_restart "XRAY STARTED AND THEN EXITED" "CHECK LOGREAD -E XRAY, FIX THE CAUSE AND RESTART AGAIN"
  fi
  if [ ! -f "$D/tproxy.disabled" ] && ! nft list table inet xray >/dev/null 2>&1; then
    fail_restart "TRANSPARENT MODE IS NOT ACTIVE: NFT TABLE INET XRAY IS MISSING" "RUN /ETC/XRAY/TPROXY.SH UP OR PRESS «ENABLE», THEN CHECK NFT LIST TABLE INET XRAY"
  fi
  rm -f "$EGRESS_CACHE"
}
# Config/binary/test checks shared by every Xray restart.
check_xray(){
  if [ ! -s "$D/config.json" ]; then
    fail_restart "CONFIG FILE MISSING: /ETC/XRAY/CONFIG.JSON" "PRESS «CONNECT» ON THE CHOSEN PROTOCOL TO CREATE THE CONFIG, THEN RESTART AGAIN"
  fi
  if [ -z "${VLESS_AU_SKIP_XRAY_TEST:-}" ]; then
    if ! XRAY_LOCATION_ASSET=${VLESS_XRAY_ASSET:-/usr/share/xray} "$XRAY_BIN" run -test -c "$D/config.json" >/tmp/vless.err 2>&1; then
      why=$(tail -c 400 /tmp/vless.err 2>/dev/null | tr '\n' ' ')
      case "$why" in
        *[Pp]ermission\ denied*)
          fail_restart "NO PERMISSION FOR THE CONFIG OR TO START XRAY" "RESTART AS ROOT AND CHECK THE PERMISSIONS OF /ETC/XRAY/CONFIG.JSON AND $(upper "$XRAY_BIN")"
          ;;
        *)
          fail_restart "XRAY REJECTED THE CONFIG: $(upper "$why")" "FIX THE CONFIG WITH XRAY RUN -TEST -C /ETC/XRAY/CONFIG.JSON, PRESS «CONNECT» AGAIN AND RESTART AGAIN"
          ;;
      esac
    fi
  fi
}
do_restart(){
  rm -f /tmp/xray-restart.err
  case "$PROTO" in
    hy2) require_bin "$HYSTERIA_BIN" HYSTERIA; nat_steer hy2 down; HYEN=1; restart_hysteria; nat_steer hy2 up;;
    naive) require_bin "$NAIVE_BIN" NAIVE; nat_steer naive down; NAEN=1; restart_naive; nat_steer naive up;;
    wg) wg_inst || fail_restart "WIREGUARD IS NOT INSTALLED" "INSTALL THE PACKAGES: OPKG UPDATE && OPKG INSTALL KMOD-WIREGUARD WIREGUARD-TOOLS"
        nat_steer wg down; WGEN=1; restart_wireguard; nat_steer wg up;;
    oc) oc_inst || fail_restart "OPENCONNECT IS NOT INSTALLED" "INSTALL THE PACKAGE: OPKG UPDATE && OPKG INSTALL OPENCONNECT"
        nat_steer oc down; OCEN=1; restart_openconnect; nat_steer oc up;;
    *) require_bin "$XRAY_BIN" XRAY; check_xray; restart_xray;;
  esac
  echo OK
}
# Restart exactly one service: xray | naive | hysteria | wireguard | openconnect. Each is its own
# service; the active protocol is never changed and no other service is touched.
do_restart_svc(){
  rm -f /tmp/xray-restart.err
  case "$1" in
    xray)
      require_bin "$XRAY_BIN" XRAY
      check_xray
      restart_xray;;
    wireguard)
      # Native WireGuard service only: Xray and transparent mode are never touched.
      wg_inst || fail_restart "WIREGUARD IS NOT INSTALLED" "INSTALL THE PACKAGES: OPKG UPDATE && OPKG INSTALL KMOD-WIREGUARD WIREGUARD-TOOLS"
      [ -s "$D/wg.json" ] || fail_restart "FILE MISSING: /ETC/XRAY/WG.JSON" "PASTE A WIREGUARD CONFIG INTO THE FIELD AND PRESS «CONNECT WIREGUARD»"
      WGEN=0; [ "$PROTO" = wg ] && WGEN=1
      [ "$PROTO" = wg ] && nat_steer wg down
      restart_wireguard
      [ "$PROTO" = wg ] && nat_steer wg up;;
    hysteria)
      require_bin "$HYSTERIA_BIN" HYSTERIA
      [ -s "$HYD/client.yaml" ] || fail_restart "FILE MISSING: /ETC/HYSTERIA/CLIENT.YAML" "PASTE A HYSTERIA2 LINK INTO THE FIELD AND PRESS «CONNECT HYSTERIA2»"
      HYEN=0; [ "$PROTO" = hy2 ] && HYEN=1
      [ "$PROTO" = hy2 ] && nat_steer hy2 down
      restart_hysteria
      [ "$PROTO" = hy2 ] && nat_steer hy2 up;;
    naive)
      require_bin "$NAIVE_BIN" NAIVE
      [ -s "$NAD/config.json" ] || fail_restart "FILE MISSING: /ETC/NAIVE/CONFIG.JSON" "PASTE A NAIVE LINK INTO THE FIELD AND PRESS «CONNECT NAIVE»"
      NAEN=0; [ "$PROTO" = naive ] && NAEN=1
      [ "$PROTO" = naive ] && nat_steer naive down
      restart_naive
      [ "$PROTO" = naive ] && nat_steer naive up;;
    openconnect)
      # Native OpenConnect service only: Xray and the other services are never touched.
      oc_inst || fail_restart "OPENCONNECT IS NOT INSTALLED" "INSTALL THE PACKAGE: OPKG UPDATE && OPKG INSTALL OPENCONNECT"
      [ -s "$OCD/config.json" ] || fail_restart "FILE MISSING: /ETC/OPENCONNECT/CONFIG.JSON" "FILL IN THE OPENCONNECT FIELDS AND PRESS «ПОДКЛЮЧИТЬ OPENCONNECT»"
      OCEN=0; [ "$PROTO" = oc ] && OCEN=1
      [ "$PROTO" = oc ] && nat_steer oc down
      restart_openconnect
      [ "$PROTO" = oc ] && nat_steer oc up;;
    *) fail_restart "UNKNOWN SERVICE" "CHOOSE XRAY, NAIVE, HYSTERIA, WIREGUARD OR OPENCONNECT";;
  esac
  echo OK
}
# Public address as seen from the far end of the active tunnel.
# 127.0.0.1:10808 is Xray's SOCKS inbound. Its proxy outbound is the next hop
# (VLESS, Hysteria on 10818, Naive on 10828, WireGuard, or an upstream SOCKS/HTTP
# proxy, which may itself chain further). An echo request through that inbound
# therefore leaves from the last hop. The saved server address is the first hop
# and is never used here.
egress_valid(){
  printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && return 0
  printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f:]+:[0-9A-Fa-f:]+$' && return 0
  return 1
}
# One probe with a 3 s limit; a good answer is cached for 60 s per
# (xray pid, protocol, config mtime), so page loads do not hammer the tunnel.
egress_key(){
  nat_set "$PROTO" 2>/dev/null
  case "$PROTO" in
    hy2|naive|wg|oc) _cf=$NCFG;; *) _cf=$D/config.json;;
  esac
  printf '%s|%s' "$PROTO" "$(stat -c %Y "$_cf" 2>/dev/null)"
}
# Public address through the active protocol's own entry (never through another protocol).
egress_fetch(){
  case "$PROTO" in
    hy2) curl -fsS -m 3 --socks5-hostname 127.0.0.1:10818 https://api.ipify.org 2>/dev/null;;
    naive) curl -fsS -m 3 --socks5-hostname 127.0.0.1:10828 https://api.ipify.org 2>/dev/null;;
    wg) curl -4 -fsS -m 3 --interface "$WGIF" https://api.ipify.org 2>/dev/null;;
    oc) curl -4 -fsS -m 3 --interface "$OCIF" https://api.ipify.org 2>/dev/null;;
    *) curl -fsS -m 3 --socks5-hostname 127.0.0.1:10808 https://api.ipify.org 2>/dev/null;;
  esac
}
# curl through the ACTIVE protocol's own local entry (never through another protocol).
# $1 = proto, the remaining arguments go to curl. Used by the panel Test/Speed buttons and by health.
entry_curl(){
  _ep=$1; shift
  case "$_ep" in
    hy2) curl --socks5-hostname 127.0.0.1:10818 "$@";;
    naive) curl --socks5-hostname 127.0.0.1:10828 "$@";;
    wg) curl -4 --interface "$WGIF" "$@";;
    oc) curl -4 --interface "$OCIF" "$@";;
    *) curl --socks5-hostname 127.0.0.1:10808 "$@";;
  esac
}
# vpn.sh probe 204|youtube|ip|speed: what the panel's Test and Speed buttons measure, for the active protocol.
do_probe(){
  case "$1" in
    204) entry_curl "$PROTO" -s -o /dev/null -m 10 -w '%{http_code} %{time_total}' https://www.google.com/generate_204 2>/dev/null;;
    youtube) entry_curl "$PROTO" -s -o /dev/null -m 10 -w '%{http_code}' https://www.youtube.com 2>/dev/null;;
    ip) entry_curl "$PROTO" -s -m 8 https://api.ipify.org 2>/dev/null;;
    speed) entry_curl "$PROTO" -s -o /dev/null -m 20 -w '%{speed_download} %{size_download}' 'https://speed.cloudflare.com/__down?bytes=50000000' 2>/dev/null;;
    *) err "probe 204|youtube|ip|speed";;
  esac
}
# vpn.sh health: does the transparent mode really pass traffic for the active protocol?
#   off     steering is not installed (direct internet)
#   down    steering is on but the active protocol's service is not running
#   broken  service runs but a connection through its own entry fails
#   ok      traffic passes
# A good or bad answer is cached for 20 s per (protocol, config mtime) so page loads stay fast.
do_health(){
  case "$PROTO" in
    vless|socks|http|hy2)
      [ -x "${AURORA_BRIDGE_NF:-/usr/libexec/vpn-panel/bridge-nf.sh}" ] && "${AURORA_BRIDGE_NF:-/usr/libexec/vpn-panel/bridge-nf.sh}" keep
      ;;
  esac
  steer_present || { echo off; return 0; }
  nat_running "$PROTO" || { echo down; return 0; }
  _hk="$PROTO|$(stat -c %Y "$D/proto" 2>/dev/null)"
  _hc=${VLESS_HEALTH_CACHE:-/tmp/aurora-health}
  if [ -f "$_hc" ]; then
    _now=$(date +%s); _mt=$(stat -c %Y "$_hc" 2>/dev/null || echo 0)
    if [ $((_now - _mt)) -lt 20 ] && [ "$(sed -n 1p "$_hc")" = "$_hk" ]; then sed -n 2p "$_hc"; return 0; fi
  fi
  _r=broken
  if [ -n "${VLESS_AU_PROBE:-}" ]; then
    sh "$VLESS_AU_PROBE" && _r=ok
  else
    _c=$(entry_curl "$PROTO" -s -o /dev/null -m 4 -w '%{http_code}' https://www.google.com/generate_204 2>/dev/null)
    [ "$_c" = 204 ] && _r=ok
  fi
  printf '%s\n%s\n' "$_hk" "$_r" > "$_hc" 2>/dev/null
  echo "$_r"
}
egress_ip(){
  if [ -n "${VLESS_AU_EGRESS:-}" ]; then
    ip=$(sh "$VLESS_AU_EGRESS" 2>/dev/null | tr -d '\r\n\t ') || true
    egress_valid "$ip" || return 1
    printf '%s\n' "$ip"
    return 0
  fi
  nat_running "$PROTO" || return 1
  key=$(egress_key)
  if [ -f "$EGRESS_CACHE" ]; then
    now=$(date +%s); mt=$(stat -c %Y "$EGRESS_CACHE" 2>/dev/null || echo 0)
    if [ $((now - mt)) -lt 60 ] && [ "$(sed -n 1p "$EGRESS_CACHE")" = "$key" ]; then
      ip=$(sed -n 2p "$EGRESS_CACHE")
      if egress_valid "$ip"; then printf '%s\n' "$ip"; return 0; fi
    fi
  fi
  ip=$(egress_fetch | tr -d '\r\n\t ') || ip=
  egress_valid "$ip" || return 1
  printf '%s\n%s\n' "$key" "$ip" > "$EGRESS_CACHE" 2>/dev/null
  printf '%s\n' "$ip"
}
# Target of `vpn.sh proto` can be prepared only when it is installed and has a saved config.
proto_ready(){
  case "$1" in
    vless) [ -s "$D/link.txt" ];;
    socks) [ -s "$D/socks.json" ];;
    http) [ -s "$D/http.json" ];;
    hy2|naive|wg|oc) nat_set "$1"; nat_inst "$1" && [ -s "$NCFG" ];;
    *) return 1;;
  esac
}
xray_proto(){ case "$1" in vless|socks|http) return 0;; esac; return 1; }
# Release the previous protocol's steering and DNS. An Xray-to-Xray switch drops
# the steering table and waits for Xray to exit, without racing gen's xrestart.
proto_release_active(){
  if is_native "$1"; then
    nat_stop "$1"
  elif xray_proto "$1" && xray_proto "$2"; then
    $D/tproxy.sh down >/dev/null 2>&1 || true
    xstop
  else
    xray_stop
  fi
}
# A failed switch must not leave the router without the previous protocol.
proto_restore_active(){
  echo "$1" > $D/proto
  PROTO=$1
  if is_native "$1"; then
    nat_start "$1" 1 >/dev/null 2>&1 && nat_steer "$1" up >/dev/null 2>&1
  else
    xray_enable
    xrestart >/dev/null 2>&1 && au_tproxy >/dev/null 2>&1
  fi
  return 0
}
# Cardinal and the panel switch with `vpn.sh proto`. Release the current protocol first
# unless the user turned the VPN off, so the next protocol resolves its server with normal DNS.
proto_switch(){
  _prev=$PROTO
  _released=0
  _was_running=0
  nat_running "$_prev" && _was_running=1
  _bak=""
  if [ "$1" != "$_prev" ] && [ ! -f "$D/tproxy.disabled" ] && proto_ready "$1"; then
    if xray_proto "$_prev"; then
      _bak=/tmp/aurora-proto-bak-$$
      mkdir -p "$_bak"
      [ -f "$D/config.json" ] && cp -a "$D/config.json" "$_bak/config.json"
      [ -f "$D/server_ip" ] && cp -a "$D/server_ip" "$_bak/server_ip"
    fi
    proto_release_active "$_prev" "$1"
    _released=1
  fi
  _rc=0
  case "$1" in
    vless|socks|http) ( gen $D/link.txt "$MODE" "$1" ) || _rc=$?;;
    *) ( native_switch "$1" ) || _rc=$?;;
  esac
  if [ "$_rc" != 0 ]; then
    if [ -n "$_bak" ]; then
      [ -f "$_bak/config.json" ] && cp -a "$_bak/config.json" "$D/config.json"
      if [ -f "$_bak/server_ip" ]; then cp -a "$_bak/server_ip" "$D/server_ip"; else rm -f "$D/server_ip"; fi
      rm -rf "$_bak"
    fi
    echo "$_prev" > $D/proto
    PROTO=$_prev
    if [ "${CARDINAL_COORD:-0}" = 1 ]; then
      # The server already stopped the previous protocol. Leave the failed target stopped.
      cardinal_stop_target "$1"
    elif [ "$_released" = 1 ] && [ "$_was_running" = 1 ]; then
      proto_restore_active "$_prev"
    elif [ "$_released" = 1 ]; then
      # The previous service was already down. Keep it down after releasing its rules.
      proto_release_active "$_prev" "$1"
    fi
    return "$_rc"
  fi
  [ -n "$_bak" ] && rm -rf "$_bak"
  [ "${CARDINAL_COORD:-0}" = 1 ] || cardinal_clear_released
  return 0
}
cardinal_released_file(){ echo "$D/cardinal.released"; }
cardinal_mark_released(){
  _f=$(cardinal_released_file)
  [ -f "$_f" ] && return 0
  echo 1 > "$_f"
}
cardinal_clear_released(){
  rm -f "$D/cardinal.released" /tmp/cardinal-released
}
cardinal_procd_registered(){ # $1 init service name; running or waiting to respawn
  command -v ubus >/dev/null 2>&1 || return 1
  ubus call service list "{\"name\":\"$1\"}" 2>/dev/null | grep -q '"instances"'
}
cardinal_launch_fail(){ # $1 message, $2 protocol
  case "$2" in
    vless|socks|http) xray_stop;;
    hy2|naive|wg|oc) nat_stop "$2";;
  esac
  err "$1"
}
cardinal_wait_gone(){ # $1 = command that succeeds while the thing is still present
  _n=0
  while eval "$1"; do
    _n=$((_n+1))
    [ "$_n" -ge "${2:-15}" ] && return 1
    sleep 1
  done
  return 0
}
cardinal_wait_released(){
  _rel_end=$(( $(date +%s) + ${CARDINAL_RELEASE_WAIT:-18} ))
  _left(){ _n=$(( _rel_end - $(date +%s) )); [ "$_n" -gt 0 ] && echo "$_n" || echo 1; }
  cardinal_wait_gone 'pidof xray >/dev/null 2>&1' "$(_left)" || { killall -9 xray >/dev/null 2>&1; sleep 1; }
  cardinal_wait_gone 'pidof hysteria >/dev/null 2>&1' "$(_left)" || { killall -9 hysteria >/dev/null 2>&1; sleep 1; }
  cardinal_wait_gone 'pidof naive >/dev/null 2>&1' "$(_left)" || { killall -9 naive >/dev/null 2>&1; sleep 1; }
  cardinal_wait_gone 'pidof openconnect >/dev/null 2>&1' "$(_left)" || { killall -9 openconnect >/dev/null 2>&1; sleep 1; }
  cardinal_wait_gone 'pidof quic-udp >/dev/null 2>&1' "$(_left)" || { killall -9 quic-udp >/dev/null 2>&1; sleep 1; }
  cardinal_wait_gone 'ip link show wg-aurora >/dev/null 2>&1' "$(_left)" || ip link del wg-aurora >/dev/null 2>&1 || true
  cardinal_wait_gone 'ip link show oc-aurora >/dev/null 2>&1' "$(_left)" || ip link del oc-aurora >/dev/null 2>&1 || true
  for _t in xray aurora_hy aurora_nv aurora_wg aurora_oc; do
    cardinal_wait_gone "nft list table inet $_t >/dev/null 2>&1" "$(_left)" || nft delete table inet "$_t" >/dev/null 2>&1 || true
  done
  ! pidof xray >/dev/null 2>&1 && ! pidof hysteria >/dev/null 2>&1 && ! pidof naive >/dev/null 2>&1 \
    && ! pidof openconnect >/dev/null 2>&1 && ! pidof quic-udp >/dev/null 2>&1 \
    && ! ip link show wg-aurora >/dev/null 2>&1 && ! ip link show oc-aurora >/dev/null 2>&1
}
cardinal_stop_target(){ # $1 protocol; stop it and disable its init script
  case "$1" in
    vless|socks|http) xray_stop;;
    hy2|naive|wg|oc) nat_stop "$1";;
  esac
  proto_release_active "$1" "$1"
  cardinal_wait_released || true
}
cardinal_tunnel_dest(){
  _port=${CARDINAL_TUNNEL_PORT:-}
  if [ -z "$_port" ] && [ -f "${VPS_SYNC_CONF:-/etc/panel/vps-sync.conf}" ]; then
    _port=$(sed -n 's/^CARDINAL_TUNNEL_PORT=//p' "${VPS_SYNC_CONF:-/etc/panel/vps-sync.conf}" | tr -d '"' | tail -1)
  fi
  [ -n "$_port" ] || _port=17892
  _addr=${CARDINAL_INTUNNEL:-}
  if [ -z "$_addr" ] && [ -s "$D/cardinal-intunnel" ]; then
    _addr=$(awk '$1=="vless" || $1=="socks" || $1=="http" { print $2; exit }' "$D/cardinal-intunnel")
  fi
  [ -n "$_addr" ] || _addr="127.0.0.1:$_port"
  case "$_addr" in
    \[*\]:*) CARDINAL_DEST_HOST=${_addr#\[}; CARDINAL_DEST_HOST=${CARDINAL_DEST_HOST%%\]*}; CARDINAL_DEST_PORT=${_addr##*:};;
    \[*\]) CARDINAL_DEST_HOST=${_addr#\[}; CARDINAL_DEST_HOST=${CARDINAL_DEST_HOST%\]}; CARDINAL_DEST_PORT=$_port;;
    *:*:*) CARDINAL_DEST_HOST=$_addr; CARDINAL_DEST_PORT=$_port;;
    *:*) CARDINAL_DEST_HOST=${_addr%:*}; CARDINAL_DEST_PORT=${_addr##*:};;
    *) CARDINAL_DEST_HOST=$_addr; CARDINAL_DEST_PORT=$_port;;
  esac
  [ -n "$CARDINAL_DEST_PORT" ] || CARDINAL_DEST_PORT=$_port
}
cardinal_ensure_route(){
  [ -s "$D/config.json" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  cardinal_tunnel_dest
  case "$CARDINAL_DEST_HOST" in
    *:*|*.*.*.*) _match=$(jq -n --arg h "$CARDINAL_DEST_HOST" --arg p "$CARDINAL_DEST_PORT" '{type:"field",inboundTag:["socks"],network:"tcp",ip:[$h],port:$p,outboundTag:"proxy"}');;
    *) _match=$(jq -n --arg h "$CARDINAL_DEST_HOST" --arg p "$CARDINAL_DEST_PORT" '{type:"field",inboundTag:["socks"],network:"tcp",domain:[$h],port:$p,outboundTag:"proxy"}');;
  esac
  if jq -e --argjson rule "$_match" '
      (.routing.rules | map(select(.inboundTag==["socks"] and .outboundTag=="proxy" and .network=="tcp")) | .[0]) == $rule
      and ((.routing.rules | map(.ip==["geoip:private"]) | index(true)) as $i
           | (.routing.rules | map(.inboundTag==["socks"] and .outboundTag=="proxy" and .network=="tcp") | index(true)) as $j
           | $i != null and $j != null and $j < $i)
    ' "$D/config.json" >/dev/null 2>&1; then
    return 0
  fi
  _tmp=$D/config.cardinal.json
  _mode=$(stat -c %a "$D/config.json" 2>/dev/null || echo 600)
  jq --argjson rule "$_match" '
    .routing.rules |= (
      map(select((.inboundTag==["socks"] and .outboundTag=="proxy" and .network=="tcp") | not))
      | (map(.ip==["geoip:private"]) | index(true)) as $i
      | if $i == null then [$rule] + . else .[0:$i] + [$rule] + .[$i:] end
    )
  ' "$D/config.json" > "$_tmp" && mv "$_tmp" "$D/config.json" && chmod "$_mode" "$D/config.json" || { rm -f "$_tmp"; return 1; }
  CARDINAL_ROUTE_CHANGED=1
  return 0
}
SAVE_ONLY=""
# The VPN counts as switched off when "Выключить" was pressed, or when the active protocol's service is not running.
vpn_off(){
  [ -f "$D/tproxy.disabled" ] && return 0
  ! nat_running "$PROTO"
}
MODE=$(cat $D/mode 2>/dev/null || echo ru)
case "$1" in
save) store_vless "$2"; vpn_off && SAVE_ONLY=1; gen $D/link.txt "$MODE" vless;;
hy2save) vpn_off && SAVE_ONLY=1; native_switch hy2 "$2";;
naive-show) naive_show;;
vless-show) vless_show;;
naivesave)
  [ -x "$NAIVE_BIN" ] || err "Install naive first: /usr/libexec/vpn-panel/install-naive.sh"
  vpn_off && SAVE_ONLY=1; native_switch naive "$2";;
wgsave) vpn_off && SAVE_ONLY=1; native_switch wg "$2";;
oc-show) oc_show;;
ocsave)
  oc_inst || err "Install OpenConnect first: opkg update && opkg install openconnect"
  vpn_off && SAVE_ONLY=1; native_switch oc "$2";;
reload-with) store_proto "$3" "$2"; is_native "$3" && { native_reload "$3" || err "$3 did not come up with the new config"; }; echo OK;;
sockssave) store_proxy socks "$2"; vpn_off && SAVE_ONLY=1; gen $D/link.txt "$MODE" socks;;
httpsave) store_proxy http "$2"; vpn_off && SAVE_ONLY=1; gen $D/link.txt "$MODE" http;;
store) store_proto "$2" "$3"; echo OK;;
cardinal-store) # $2 protocol, $3 mode-600 file; store only, do not start or switch
  case "$2" in vless|hy2|naive|wg|oc) ;; *) err "cardinal-store vless|hy2|naive|wg|oc <file>";; esac
  [ -f "$3" ] || err "cardinal-store needs a settings file"
  _bak=
  _store_proto=$2
  CARDINAL_STORE_DIR=$(mktemp -d)
  chmod 700 "$CARDINAL_STORE_DIR"
  export CARDINAL_STORE_DIR
  _cleanup_store(){
    rm -rf "$CARDINAL_STORE_DIR"
    [ -n "$_bak" ] && rm -rf "$_bak"
    [ "$_store_proto" = hy2 ] && rm -f /tmp/hy2.link /tmp/hy2.yaml
  }
  trap '_cleanup_store' EXIT
  if grep -q '^port=[0-9][0-9]*$' "$3" && [ "$(wc -l < "$3")" -le 1 ]; then
    if [ "$2" != vless ]; then
      _bak=$(mktemp -d)
      nat_set "$2"
      nat_bak "$2" "$_bak"
    fi
    if ! ( cardinal_store_port "$2" "$(sed -n 's/^port=//p' "$3")" ); then
      [ "$2" != vless ] && nat_rst "$2" "$_bak"
      err "could not update the $2 port"
    fi
    echo OK
    exit 0
  fi
  if [ "$2" = vless ]; then
    cardinal_validate_vless "$3" || err "invalid VLESS settings"
    umask 077
    cp "$3" "$D/link.txt" || err "could not store the VLESS settings"
    chmod 600 "$D/link.txt"
    echo OK
    exit 0
  fi
  if [ "$2" = oc ]; then
    _ocf=$(cardinal_tmp)
    _server=
    while IFS= read -r _ln || [ -n "$_ln" ]; do
      case "$_ln" in
        openconnect\ *) continue;;
        username=*) printf 'user=%s\n' "${_ln#username=}" >> "$_ocf";;
        password=*) printf 'pass=%s\n' "${_ln#password=}" >> "$_ocf";;
        server=*) _server=${_ln#server=}; printf '%s\n' "$_ln" >> "$_ocf";;
        protocol=*|port=*|default_domain=*) printf '%s\n' "$_ln" >> "$_ocf";;
      esac
    done < "$3"
    if [ -n "$_server" ] && [ "$_server" = "$(oc_get server)" ]; then
      printf 'authgroup=%s\n' "$(oc_get authgroup)" >> "$_ocf"
      printf 'servercert=%s\n' "$(oc_get servercert)" >> "$_ocf"
    fi
    _bak=$(mktemp -d)
    nat_bak oc "$_bak"
    if ! ( store_oc "$_ocf" ); then
      nat_rst oc "$_bak"
      err "could not store the OpenConnect settings"
    fi
  else
    _bak=$(mktemp -d)
    nat_set "$2"
    nat_bak "$2" "$_bak"
    if ! ( store_proto "$2" "$3" ); then
      nat_rst "$2" "$_bak"
      err "could not store the $2 settings"
    fi
  fi
  echo OK
  ;;
mergecfg) merge_proxy_cfg "$2" "$3" "$4" "$5"; echo OK;;
release)
  # Stop every protocol's steering, DNS and service. Leave the recorded protocol.
  # Do not write tproxy.disabled and do not stop vpn-sync-client.
  $D/tproxy.sh down >/dev/null 2>&1 || true
  xstop
  [ -x "$INITD/xray-client" ] && "$INITD/xray-client" disable >/dev/null 2>&1
  for _q in hy2 naive wg oc; do nat_stop "$_q"; done
  [ -x "$INITD/wg-quic" ] && "$INITD/wg-quic" stop >/dev/null 2>&1
  if ! cardinal_wait_released; then
    cardinal_mark_released
    err "release did not stop every protocol"
  fi
  cardinal_mark_released
  echo OK
  ;;
cardinal-route)
  CARDINAL_ROUTE_CHANGED=0
  cardinal_ensure_route || err "could not install the Cardinal in-tunnel route"
  if [ "$CARDINAL_ROUTE_CHANGED" = 1 ] && pidof xray >/dev/null 2>&1 && [ -z "$SAVE_ONLY" ]; then
    xrestart || err "Xray did not reload the Cardinal in-tunnel route"
  fi
  echo OK
  ;;
cardinal-launch) case "$2" in
    vless|socks|http|hy2|naive|wg|oc)
      CARDINAL_COORD=1
      export CARDINAL_COORD
      # Same cleanup as release: stop every running protocol, keep cardinal.released.
      $D/tproxy.sh down >/dev/null 2>&1 || true
      xstop
      [ -x "$INITD/xray-client" ] && "$INITD/xray-client" disable >/dev/null 2>&1
      for _q in hy2 naive wg oc; do nat_stop "$_q"; done
      [ -x "$INITD/wg-quic" ] && "$INITD/wg-quic" stop >/dev/null 2>&1
      cardinal_wait_released || true
      cardinal_mark_released
      case "$2" in
        vless|socks|http)
          if ! ( SAVE_ONLY=1 gen "$D/link.txt" "$MODE" "$2" ); then
            cardinal_launch_fail "Xray config did not generate" "$2"
          fi
          echo "$2" > $D/proto
          PROTO=$2
          AURORA_LAUNCH_ONLY=1 $INITD/xray-client start >>/tmp/xray-restart.err 2>&1 || true
          _xw=0
          while [ "$_xw" -lt 8 ]; do
            pidof xray >/dev/null 2>&1 && xports_up && break
            sleep 1
            _xw=$((_xw+1))
          done
          if ! pidof xray >/dev/null 2>&1 || ! xports_up; then
            cardinal_launch_fail "Xray did not launch" "$2"
          fi
          ;;
        hy2|naive|oc|wg)
          nat_set "$2"
          nat_inst "$2" || cardinal_launch_fail "$NNAME is not installed" "$2"
          [ -s "$NCFG" ] || cardinal_launch_fail "no saved $NNAME config" "$2"
          echo "$2" > $D/proto
          PROTO=$2
          if [ "$2" = wg ]; then
            AURORA_LAUNCH_ONLY=1 "$INITD/wireguard-client" start >/dev/null 2>&1 || true
            wg_up || cardinal_launch_fail "wg did not launch" wg
          else
            "$INITD/$NSVC" start >/dev/null 2>&1 || true
            cardinal_procd_registered "$NSVC" || cardinal_launch_fail "$2 did not launch" "$2"
          fi
          ;;
      esac
      echo OK
      ;;
    *) err "cardinal-launch vless|hy2|naive|wg|oc|socks|http";;
  esac;;
cardinal-proto) case "$2" in
    vless|socks|http|hy2|naive|wg|oc)
      CARDINAL_COORD=1
      export CARDINAL_COORD
      cardinal_ensure_route >/dev/null 2>&1 || true
      if ( proto_switch "$2" ); then
        cardinal_ensure_route >/dev/null 2>&1 || true
        cardinal_clear_released
        exit 0
      fi
      cardinal_stop_target "$2"
      exit 1
      ;;
    *) err "cardinal-proto vless|hy2|naive|wg|oc|socks|http";;
  esac;;
proto) case "$2" in
    vless|socks|http|hy2|naive|wg|oc) proto_switch "$2";;
    *) err "proto vless|hy2|naive|wg|oc|socks|http";;
  esac;;
mode) case "$2" in ru|all) ;; *) err "mode ru|all";; esac
  if is_native "$PROTO"; then native_mode "$PROTO" "$2"; else gen $D/link.txt "$2"; fi;;
# "Включить" / "Выключить" act on the active protocol only: the other services are not touched.
on) rm -f $D/tproxy.disabled
  if is_native "$PROTO"; then
    if ! nat_running "$PROTO" || ! nat_listening "$PROTO"; then
      nat_start "$PROTO" 1 || err "$(nat_reason "$PROTO")"
    else
      nat_set "$PROTO"; [ -x "$INITD/$NSVC" ] && "$INITD/$NSVC" enable >/dev/null 2>&1
    fi
    nat_steer "$PROTO" up || err "could not set up the steering rules"
  else
    xray_enable
    if pidof xray >/dev/null && xports_up; then au_tproxy; else xrestart || err "Xray did not start"; fi
  fi
  cardinal_clear_released
  echo OK;;
off) touch $D/tproxy.disabled
  if is_native "$PROTO"; then
    nat_steer "$PROTO" down
    nat_set "$PROTO"
    [ -x "$INITD/$NSVC" ] && "$INITD/$NSVC" stop >/dev/null 2>&1
    [ "$PROTO" = wg ] && { ip rule del oif "$WGIF" lookup 871 2>/dev/null; true; }
    [ "$PROTO" = oc ] && { ip rule del oif "$OCIF" lookup 881 2>/dev/null; true; }
  else
    $D/tproxy.sh down
    [ -x "$INITD/xray-client" ] && xstop
  fi
  echo OK;;
steer-boot) steer_boot;;
reactivate) # after an upgrade: rebuild the active native protocol's own config from its saved link and bring it up
  case "$PROTO" in
    hy2) native_switch hy2 "$D/hy2.txt";;
    naive) native_switch naive "$D/naive.txt";;
    wg) native_switch wg "$D/wg.conf";;
    oc) native_switch oc;;
    *) exit 0;;
  esac;;
install) exec ${VLESS_INSTALL_CLIENT:-/usr/libexec/vpn-panel/install-client.sh} start "$2";;
install-status) exec ${VLESS_INSTALL_CLIENT:-/usr/libexec/vpn-panel/install-client.sh} status "$2";;
client-update) exec /usr/libexec/vpn-panel/client-update.sh "$2" "${3:-check}";;
restart) do_restart;;
restart-svc) do_restart_svc "$2";;
recover)
  # Detached helper started after a failed Xray restart: keep trying until Xray
  # listens again (xrestart switches transparent mode back on), then stop.
  [ -f "$D/cardinal.released" ] && exit 0
  [ "${CARDINAL_COORD:-0}" = 1 ] && exit 0
  mkdir "$RECOVER_LOCK" 2>/dev/null || exit 0
  trap 'rmdir "$RECOVER_LOCK" 2>/dev/null' EXIT
  n=0
  while [ $n -lt 6 ]; do
    [ -f "$D/tproxy.disabled" ] && exit 0
    [ -f "$D/cardinal.released" ] && exit 0
    xrestart && { au_tproxy; exit 0; }
    n=$((n+1))
  done;;
egress) egress_ip || exit 1;;
probe) do_probe "$2";;
health) do_health;;
svc-running) nat_running "$PROTO";;
status)
  echo "running=$(pidof xray >/dev/null && echo 1 || echo 0)"
  echo "hysteria=$(pidof hysteria >/dev/null && echo 1 || echo 0)"
  echo "naive=$(pidof naive >/dev/null && echo 1 || echo 0)"
  echo "wireguard=$(wg_up && echo 1 || echo 0)"
  echo "openconnect=$(oc_up && echo 1 || echo 0)"
  echo "inst_xray=$([ -x "$XRAY_BIN" ] && echo 1 || echo 0)"
  echo "inst_hysteria=$([ -x "$HYSTERIA_BIN" ] && echo 1 || echo 0)"
  echo "inst_naive=$([ -x "$NAIVE_BIN" ] && echo 1 || echo 0)"
  echo "inst_wireguard=$(wg_inst && echo 1 || echo 0)"
  echo "wg_conf=$([ -s "$D/wg.json" ] && echo 1 || echo 0)"
  echo "inst_openconnect=$(oc_inst && echo 1 || echo 0)"
  echo "oc_conf=$([ -s "$OCD/config.json" ] && echo 1 || echo 0)"
  echo "tproxy=$(steer_present && echo 1 || echo 0)"
  echo "active_up=$(nat_running "$PROTO" && echo 1 || echo 0)"
  SM=$MODE
  if is_native "$PROTO"; then nat_set "$PROTO"; SM=$(sed 's/#.*//' "$NSPLIT" 2>/dev/null | awk '$1=="mode"{m=$2} END{print (m=="all"?"all":"ru")}'); fi
  echo "mode=$SM"; echo "proto=$PROTO"; SIPF=$D/server_ip
  case "$PROTO" in hy2) SIPF=$HYD/server_ip;; naive) SIPF=$NAD/server_ip;; wg) SIPF=$D/wg.server_ip;; oc) SIPF=$OCD/server_ip;; esac
  echo "server_ip=$(cat "$SIPF" 2>/dev/null)";;
autoset)
  au_save_conf "$2" "$3" "$4" || err "autoset <proto> <0|1> <1h|6h|24h>"
  echo OK;;
src) do_src "$2" "$3" "$4" "$5";;
update) do_update "$2";;
*) err "usage";;
esac
