#!/usr/bin/env bash
# End-to-end test: runs the real commands and connects real clients from network namespaces.
# Needs root, systemd and internet access (packages). It installs packages and changes
# the firewall, so run it on a throwaway machine. CI runs it on a GitHub runner.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WGM_DIR=/root/wgm-test    # the audit timer only accepts a script that only root can change
WGM="$WGM_DIR/wg-manager"
SERVER_IP=192.0.2.1
FAILS=0

(( EUID == 0 )) || { echo "Run as root." >&2; exit 1; }
if [[ -e /etc/wireguard/wg-manager || -e /etc/wireguard/wg0.conf ]]; then
    echo "This machine already has a WireGuard setup; refusing to run." >&2
    exit 1
fi

install -d -m 700 "$WGM_DIR"
install -m 755 "$ROOT/wg-manager" "$WGM"
TMP=$(mktemp -d)
cleanup() {
    ip netns del wgt-full 2>/dev/null
    ip netns del wgt-split 2>/dev/null
    ip addr del "$SERVER_IP/32" dev lo 2>/dev/null
    [[ ! -e /etc/wireguard/wg-manager/settings.conf ]] || "$WGM" uninstall --yes >/dev/null 2>&1
    rm -rf "$TMP" "$WGM_DIR"
}
trap cleanup EXIT

# check <description> <command...>; check_not expects the command to fail.
check() {
    if "${@:2}" > "$TMP/out" 2>&1; then
        printf 'ok   %s\n' "$1"
    else
        printf 'FAIL %s\n' "$1"
        sed 's/^/     /' "$TMP/out"
        FAILS=$(( FAILS + 1 ))
    fi
}
not() { ! "$@"; }
check_not() { check "$1" not "${@:2}"; }
said() { grep -q -- "$1" "$TMP/last"; }
rules() { iptables-save 2>/dev/null | grep '^-A' | sort; }

# add_client <user> <number>: a namespace whose only way out is this host.
add_client() {
    local user=$1 n=$2 ns="wgt-$1"
    ip netns add "$ns"
    ip link add "wgt$n" type veth peer name eth0 netns "$ns"
    ip addr add "172.31.$n.1/24" dev "wgt$n"
    ip link set "wgt$n" up
    ip -n "$ns" addr add "172.31.$n.2/24" dev eth0
    ip -n "$ns" link set lo up
    ip -n "$ns" link set eth0 up
    ip -n "$ns" route add default via "172.31.$n.1"
    # wg-quick would change the host's resolver for a DNS line.
    grep -v '^DNS' "/etc/wireguard/wg-manager/users/$user/$user.conf" > "$TMP/$user.conf"
    ip netns exec "$ns" wg-quick up "$TMP/$user.conf"
}
route_dev() { ip -n "wgt-$1" route get "$2" | grep -q "dev $3 "; }

before=$(rules)
ip addr add "$SERVER_IP/32" dev lo

# --- a resolver failure during install can be recovered
mkdir "$TMP/bin"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/unbound-checkconf"
chmod +x "$TMP/bin/unbound-checkconf"
PATH="$TMP/bin:$PATH" "$WGM" install --endpoint "$SERVER_IP" --encrypted-dns > "$TMP/last" 2>&1
check     "failed resolver: install fails"             test $? -ne 0
check     "failed resolver: install says how to retry" said 'encrypted-dns on'
check     "failed resolver: WireGuard is up"           wg show wg0
"$WGM" doctor > "$TMP/last" 2>&1
check     "failed resolver: doctor suggests the retry" said 'Run: sudo .* encrypted-dns on'
check_not "failed resolver: doctor skips repair-network" said 'repair-network'
check     "encrypted-dns on recovers"                  "$WGM" encrypted-dns on
check     "doctor passes"                              "$WGM" doctor
check_not "encrypted-dns on again refuses"             "$WGM" encrypted-dns on

# --- audit log
AUDIT=wg-manager-audit
audit_run() { systemctl start $AUDIT.service; }
audit_says() { cat /var/log/wg-manager/audit-*.jsonl | grep -q "\"event\":\"$1\",\"user\":\"$2\""; }
install -m 757 "$ROOT/wg-manager" "$WGM_DIR/writable"
check_not "audit on refuses a script others can change" "$WGM_DIR/writable" audit on
check     "audit on"                                  "$WGM" audit on
check_not "audit on again refuses"                    "$WGM" audit on
check     "audit log is readable by root only"        test "$(stat -c %a /var/log/wg-manager)" = 700

# --- users and tunnel types
check "add a full tunnel user"  "$WGM" add full --tunnel full
check "add answers the prompts"  bash -c "printf 'split\nyes\n' | script -qec '$WGM add split' /dev/null"
users=/etc/wireguard/wg-manager/users
check     "full profile uses the encrypted resolver" grep -qx 'DNS = 10.66.66.1' "$users/full/full.conf"
check_not "split profile has no DNS line"            grep '^DNS' "$users/split/split.conf"
check "full client connects"    add_client full 1
check "split client connects"   add_client split 2
# -I sends through the tunnel; without it the host answers 10.66.66.1 over the veth link.
check "full client reaches the server"         ip netns exec wgt-full ping -I full -c 2 -W 3 10.66.66.1
check "split client reaches the server"        ip netns exec wgt-split ping -I split -c 2 -W 3 10.66.66.1
check "full client sends internet traffic into the tunnel" route_dev full 1.1.1.1 full
check "split client sends internet traffic direct"         route_dev split 1.1.1.1 eth0
check "split client sends subnet traffic into the tunnel"  route_dev split 10.66.66.1 split
check "full client reaches the internet"       ip netns exec wgt-full curl -sS -m 15 -o /dev/null https://1.1.1.1
# full is not reachable, split is. FORWARD accepts by default here, so the block is the script's own.
check     "a client reaches a reachable client"   ip netns exec wgt-full ping -I full -c 2 -W 3 10.66.66.3
check_not "a client cannot reach an unreachable one" ip netns exec wgt-split ping -I split -c 2 -W 2 10.66.66.2
iptables -A FORWARD -j REJECT
check     "reachable also works where FORWARD ends in REJECT" ip netns exec wgt-full ping -I full -c 2 -W 3 10.66.66.3
iptables -D FORWARD -j REJECT
"$WGM" list > "$TMP/last" 2>&1
check "list shows both users as active"        test "$(grep -c ' active ' "$TMP/last")" -eq 2
check "audit records a run"                    audit_run
check "audit logged full"                      audit_says connected full
check "audit logged split"                     audit_says connected split
"$WGM" audit > "$TMP/last" 2>&1
check "audit shows both as connected"          test "$(grep -c 'still connected' "$TMP/last")" -eq 2
check "traffic"                                "$WGM" traffic
check "traffic for one user"                   "$WGM" traffic full
check "delete"                                 "$WGM" delete full
check_not "deleted client is cut off"          ip netns exec wgt-full ping -I full -c 1 -W 2 10.66.66.1

check "audit records a run after the delete"   audit_run
check "audit logged the end for full"          audit_says disconnected full

# --- upkeep
iptables -D INPUT -p udp --dport 51820 -j ACCEPT
check_not "doctor notices a missing rule"      "$WGM" doctor
check     "repair-network"                     "$WGM" repair-network
check     "doctor passes after repair"         "$WGM" doctor
check     "reachable survives the restart"     iptables -C FORWARD -i wg0 -o wg0 -d 10.66.66.3/32 -j ACCEPT
check     "encrypted-dns off"                  "$WGM" encrypted-dns off
check     "delete a reachable client"          "$WGM" delete split
check_not "its address is closed again"        iptables -C FORWARD -i wg0 -o wg0 -d 10.66.66.3/32 -j ACCEPT
check     "add a reachable user for uninstall" "$WGM" add last --reachable yes

# --- the timer runs by itself, and quietly
last_run() { systemctl show -p ExecMainStartTimestampMonotonic --value $AUDIT.service; }
seen=$(last_run)
for _ in $(seq 70); do [[ $(last_run) == "$seen" ]] || break; sleep 1; done
check_not "the timer runs without help"        test "$(last_run)" = "$seen"
check     "the last timer run succeeded"       "$WGM" doctor
check     "timer runs do not fill the journal" test "$(journalctl -q -u $AUDIT.service | wc -l)" -eq 0
systemctl stop $AUDIT.timer
check_not "doctor notices a stopped audit log" "$WGM" doctor
check     "audit on starts it again"           "$WGM" audit on
check     "and keeps the entries"              audit_says connected full
mv /var/log/wg-manager "$TMP/log"
check_not "a run without its directory fails"  audit_run
check_not "doctor notices failing runs"        "$WGM" doctor
check     "audit on repairs it"                "$WGM" audit on
check     "doctor passes again"                "$WGM" doctor

# --- uninstall
check_not "uninstall needs --yes without a terminal" bash -c "'$WGM' uninstall < /dev/null"
check     "refused uninstall keeps the interface"    wg show wg0
check     "uninstall --yes"                    "$WGM" uninstall --yes
check_not "interface is gone"                  wg show wg0
check_not "files are gone"                     ls /etc/wireguard/wg-manager /etc/wireguard/wg0.conf
check_not "audit log is gone"                  ls /var/log/wg-manager
check_not "audit timer is gone"                systemctl cat $AUDIT.timer
check     "firewall is back to how it was"     test "$(rules)" = "$before"
check     "install works again afterwards"     "$WGM" install --endpoint "$SERVER_IP"
check     "uninstall by typing yes"            bash -c "printf 'yes\n' | script -qec '$WGM uninstall' /dev/null"
check_not "files are gone again"               ls /etc/wireguard/wg-manager

printf '\n%s failure(s)\n' "$FAILS"
(( FAILS == 0 ))
