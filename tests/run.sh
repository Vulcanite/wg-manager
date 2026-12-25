#!/usr/bin/env bash
# Unit checks for the parts of wg-manager that parse input or rewrite config.
# Needs no root, network or WireGuard: it sources the script and calls functions.
set -uo pipefail
# The WG_* variables set below are read by the sourced functions.
# shellcheck disable=SC2034

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=wg-manager
source "$ROOT/wg-manager"
set +e
IFS=$' \t\n'

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$(( FAILS + 1 )); }

expect_eq() {
    if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1: expected [$3], got [$2]"; fi
}

# Validators call die (exit 1), so run them in a subshell.
expect_ok()   { if ( "${@:2}" ) >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi; }
expect_fail() { if ( "${@:2}" ) >/dev/null 2>&1; then fail "$1"; else pass "$1"; fi; }

# --- validators
expect_ok   "username alice"            validate_username alice
expect_ok   "username with dot/dash"    validate_username a.b-c_d
expect_fail "username starting with -"  validate_username -x
expect_fail "username with slash"       validate_username ../etc
expect_fail "username 33 chars"         validate_username "$(printf 'a%.0s' {1..33})"
expect_ok   "port 51820"                validate_port 51820
expect_fail "port 0"                    validate_port 0
expect_fail "port 65536"                validate_port 65536
expect_fail "port 000051820"            validate_port 000051820
expect_ok   "subnet 10.66.66.0/24"      validate_subnet_24 10.66.66.0/24
expect_ok   "subnet 172.20.1.0/24"      validate_subnet_24 172.20.1.0/24
expect_fail "subnet public"             validate_subnet_24 8.8.8.0/24
expect_fail "subnet /16"                validate_subnet_24 10.66.0.0/16
expect_fail "subnet not .0"             validate_subnet_24 10.66.66.5/24
expect_fail "subnet zero-padded"        validate_subnet_24 10.066.66.0/24
expect_ok   "dns two servers"           validate_dns "1.1.1.1, 1.0.0.1"
expect_fail "dns with ;"                validate_dns "1.1.1.1; rm"
expect_fail "dns with newline"          validate_dns $'1.1.1.1\nPostUp = x'

# --- endpoints
expect_eq "endpoint host"           "$(normalize_endpoint vpn.example.com 51820)" "vpn.example.com:51820"
expect_eq "endpoint host:port"      "$(normalize_endpoint 1.2.3.4:9999 51820)"    "1.2.3.4:9999"
expect_eq "endpoint bare ipv6"      "$(normalize_endpoint 2001:db8::1 51820)"     "[2001:db8::1]:51820"
expect_eq "endpoint bracketed ipv6" "$(normalize_endpoint '[2001:db8::1]' 51820)" "[2001:db8::1]:51820"
expect_eq "endpoint ipv6 with port" "$(normalize_endpoint '[2001:db8::1]:7' 51820)" "[2001:db8::1]:7"

# --- remove_peer_block must drop only the exact user's block
SERVER_CONFIG="$TMP/wg0.conf"
cat > "$SERVER_CONFIG" <<'CONF'
[Interface]
Address = 10.66.66.1/24

# BEGIN_PEER alice
[Peer]
PublicKey = A
# END_PEER alice

# BEGIN_PEER alice2
[Peer]
PublicKey = B
# END_PEER alice2
CONF
( remove_peer_block alice ) >/dev/null 2>&1
if grep -q 'PublicKey = B' "$SERVER_CONFIG" && ! grep -q 'PublicKey = A' "$SERVER_CONFIG"; then
    pass "delete alice keeps alice2"
else
    fail "delete alice keeps alice2"
fi

printf '# BEGIN_PEER bob\n[Peer]\nPublicKey = C\n' >> "$SERVER_CONFIG"
before=$(cat "$SERVER_CONFIG")
expect_fail "missing END_PEER refuses" remove_peer_block bob
expect_eq   "missing END_PEER leaves file unchanged" "$(cat "$SERVER_CONFIG")" "$before"

# --- firewall rules and hooks
WG_INTERFACE=wg0 WG_PORT=51820 WG_SUBNET=10.66.66.0/24 WG_OUT_INTERFACE=ens3 WG_ENCRYPTED_DNS=0
USERS_DIR="$TMP/no-users"
expect_eq "6 rules without encrypted DNS" "$(firewall_rules | wc -l)" "6"
WG_ENCRYPTED_DNS=1
expect_eq "8 rules with encrypted DNS" "$(firewall_rules | wc -l)" "8"
hooks=$(hook_lines)
expect_eq "PostUp opens the UDP port" \
    "$(grep -c 'iptables -w -t filter -I INPUT -p udp --dport 51820 -j ACCEPT' <<< "$hooks")" "1"
expect_eq "PostDown deletes MASQUERADE" \
    "$(grep -c 'iptables -w -t nat -D POSTROUTING -s 10.66.66.0/24 -o ens3 -j MASQUERADE 2>/dev/null || true' <<< "$hooks")" "1"
expect_eq "repair can target the old interface" "$(firewall_rules eth9 | grep -c eth9)" "3"

# write_hooks replaces both lines and keeps peers
cat > "$SERVER_CONFIG" <<'CONF'
[Interface]
PostUp = old up
PostDown = old down

# BEGIN_PEER alice
[Peer]
# END_PEER alice
CONF
( write_hooks ) >/dev/null 2>&1
expect_eq "write_hooks: one PostUp"   "$(grep -c '^PostUp = iptables' "$SERVER_CONFIG")" "1"
expect_eq "write_hooks: one PostDown" "$(grep -c '^PostDown = iptables' "$SERVER_CONFIG")" "1"
expect_eq "write_hooks: old hooks gone" "$(grep -c 'old' "$SERVER_CONFIG")" "0"
expect_eq "write_hooks: peers kept" "$(grep -c 'BEGIN_PEER alice' "$SERVER_CONFIG")" "1"

# --- failure handling, with system commands replaced by functions
# Runs a snippet the way the script runs: a fresh bash with set -e active.
run_script() {
    bash -c 'source "$1"
        require_root() { :; }; require_systemd() { :; }; acquire_lock() { :; }
        load_state() { WG_INTERFACE=wg0 WG_PORT=51820 WG_SUBNET=10.66.66.0/24 WG_OUT_INTERFACE=ens3
            WG_SERVER_ADDRESS=10.66.66.1/24 WG_ENCRYPTED_DNS=1; }
        eval "$2"' _ "$ROOT/wg-manager" "$1" 2>&1
}

out=$(run_script 'install_packages() { :; }; ip() { return 2; }; cmd_install --endpoint vpn.example.com --interface wgtest0')
expect_eq "install without an IPv4 route explains itself" \
    "$(grep -c 'Could not detect the default outbound network interface' <<< "$out")" "1"

resolver_stubs='install_resolver_packages() { :; }; interface_is_up() { return 1; }
    setup_resolver() { echo SETUP; }; write_hooks() { :; }; set_client_dns() { :; }'
out=$(run_script "$resolver_stubs; systemctl() { return 3; }; cmd_encrypted_dns on")
expect_eq "encrypted-dns on retries a resolver that is down" "$(grep -c SETUP <<< "$out")" "1"
out=$(run_script "$resolver_stubs; systemctl() { return 0; }; cmd_encrypted_dns on")
expect_eq "encrypted-dns on refuses when the resolver runs" "$(grep -c 'already on' <<< "$out")" "1"

healthy='wg() { :; }; sysctl() { echo 1; }; detect_out_interface() { echo ens3; }; iptables() { return 0; }'
out=$(run_script "$healthy; systemctl() { return 3; }; cmd_doctor"); rc=$?
expect_eq "doctor fails when only the resolver is down" "$rc" "1"
expect_eq "doctor suggests encrypted-dns on for the resolver" "$(grep -c 'encrypted-dns on' <<< "$out")" "1"
expect_eq "doctor does not suggest repair-network for the resolver" "$(grep -c 'repair-network' <<< "$out")" "0"
out=$(run_script "$healthy; iptables() { return 1; }; systemctl() { return 0; }; cmd_doctor")
expect_eq "doctor suggests repair-network for firewall rules" "$(grep -c 'repair-network' <<< "$out")" "1"
expect_ok "doctor passes when all is well" run_script "$healthy; systemctl() { return 0; }; cmd_doctor"

# --- tunnel type
expect_eq   "full tunnel routes everything"   "$(client_allowed_ips full)" "0.0.0.0/0, ::/0"
expect_eq   "split tunnel routes the subnet"  "$(client_allowed_ips split)" "10.66.66.0/24"
expect_fail "unknown tunnel type"             client_allowed_ips half

# --- add, qr, dns and uninstall against a temporary directory
# Paths and system commands are replaced, so nothing outside $TMP is touched.
sandbox() {
    run_script "BASE_DIR=$TMP/base USERS_DIR=$TMP/base/users STATE_FILE=$TMP/base/settings.conf
        FORWARD_SYSCTL=$TMP/forward.conf SERVER_CONFIG=$TMP/server.conf
        WG_PREFIX=10.66.66 WG_DNS=1.1.1.1 WG_ENDPOINT=vpn.example.com:51820
        wg() { case \$1 in genkey|genpsk|pubkey) echo KEY ;; show) (( WG_UP )) ;; esac; }
        qrencode() { :; }; generate_qr_png() { :; }; systemctl() { :; }; iptables() { :; }; wg-quick() { :; }
        command_exists() { return 1; }; resolver_conf() { echo $TMP/resolver.conf; }
        WG_UP=1
        $1" < /dev/null
}
allowed() { grep '^AllowedIPs' "$TMP/base/users/$1/$1.conf"; }
mkdir -p "$TMP/base/users"
echo SERVERKEY > "$TMP/base/server-public.key"
touch "$TMP/base/settings.conf" "$TMP/forward.conf"
printf '[Interface]\nPostUp = old\nPostDown = old\n' > "$TMP/server.conf"

sandbox 'cmd_add dave' >/dev/null
expect_eq "add defaults to full without a terminal" "$(allowed dave)" "AllowedIPs = 0.0.0.0/0, ::/0"
sandbox 'cmd_add --tunnel split erin' >/dev/null
expect_eq "add --tunnel split" "$(allowed erin)" "AllowedIPs = 10.66.66.0/24"
dns_line() { grep '^DNS' "$TMP/base/users/$1/$1.conf"; }
expect_eq "full tunnel profile has DNS"      "$(dns_line dave)" "DNS = 1.1.1.1"
expect_eq "split tunnel profile has no DNS"  "$(dns_line erin)" ""
expect_eq "split profile is otherwise intact" \
    "$(sed -n '1p;3,5p' "$TMP/base/users/erin/erin.conf" | tr '\n' '|')" "[Interface]|Address = 10.66.66.3/32||[Peer]|"
expect_eq "server side stays one address" "$(grep -c '^AllowedIPs = 10.66.66.3/32' "$TMP/server.conf")" "1"
expect_fail "add rejects a bad tunnel type"  sandbox 'cmd_add frank --tunnel half'
expect_fail "add rejects a missing value"    sandbox 'cmd_add frank --tunnel'
expect_fail "add rejects an extra argument"  sandbox 'cmd_add frank grace'
expect_fail "add rejects an existing user"   sandbox 'cmd_add dave'
expect_eq   "rejected adds leave no user"    "$(cd "$TMP/base/users" && echo *)" "dave erin"

expect_eq "qr has no IPv6 note for split" "$(sandbox 'cmd_qr erin' | grep -c 'predates')" "0"
sed -i 's|^AllowedIPs.*|AllowedIPs = 0.0.0.0/0|' "$TMP/base/users/dave/dave.conf"
expect_eq "qr keeps the IPv6 note for old profiles" "$(sandbox 'cmd_qr dave' | grep -c 'predates')" "1"
sandbox 'cmd_dns 9.9.9.9' >/dev/null
expect_eq "dns changes keep the split tunnel" "$(allowed erin)" "AllowedIPs = 10.66.66.0/24"
expect_eq "dns updates full but not split"    "$(dns_line dave)|$(dns_line erin)" "DNS = 9.9.9.9|"
sandbox 'cmd_dns 10.66.66.1' >/dev/null
expect_eq "the tunnel's resolver goes to both" "$(dns_line dave)|$(dns_line erin)" "DNS = 10.66.66.1|DNS = 10.66.66.1"
sandbox 'cmd_dns 9.9.9.9' >/dev/null
expect_eq "leaving that resolver clears split" "$(dns_line dave)|$(dns_line erin)" "DNS = 9.9.9.9|"

# dave has 10.66.66.2 and erin 10.66.66.3; neither was made reachable.
hook_accepts() { grep '^PostUp' "$TMP/server.conf" | grep -c -- "-I FORWARD -i %i -o %i -d $1/32 -j ACCEPT"; }
expect_eq "clients are not reachable by default" "$(hook_accepts 10.66.66.3)" "0"
expect_eq "client traffic is rejected by default" \
    "$(grep '^PostUp' "$TMP/server.conf" | grep -c -- '-I FORWARD -i %i -o %i -j REJECT')" "1"
sandbox 'cmd_add heidi --reachable yes' >/dev/null
expect_eq "add --reachable yes opens only that address" "$(hook_accepts 10.66.66.4) $(hook_accepts 10.66.66.3)" "1 0"
expect_eq "the REJECT is inserted before the exceptions" \
    "$(USERS_DIR="$TMP/base/users" client_firewall_rules | sed -n '1p;$p' | tr '\n' '|')" \
    "filter I FORWARD -i %i -o %i -j REJECT|filter I FORWARD -i %i -o %i -d 10.66.66.4/32 -j ACCEPT|"
sandbox 'cmd_delete heidi' >/dev/null
expect_eq "delete closes the address again" "$(hook_accepts 10.66.66.4)" "0"
expect_fail "add rejects a bad reachable value" sandbox 'cmd_add ivan --reachable maybe'
expect_fail "add fails when a firewall rule fails" \
    sandbox 'iptables() { return 1; }; cmd_add ivan --reachable yes'
expect_eq "a failed add closes the address again" "$(hook_accepts 10.66.66.4) $(ls -d "$TMP/base/users/ivan" 2>/dev/null)" "0 "

# A full subnet of reachable clients still fits in the hooks.
mkdir -p "$TMP/many"
for i in {2..254}; do
    mkdir "$TMP/many/u$i"; echo "10.66.66.$i" > "$TMP/many/u$i/ip"; : > "$TMP/many/u$i/reachable"
done
cp "$TMP/server.conf" "$SERVER_CONFIG"
( USERS_DIR="$TMP/many"; write_hooks ) >/dev/null 2>&1
expect_eq "253 reachable clients" "$(grep '^PostUp' "$SERVER_CONFIG" | grep -o -- '-I FORWARD -i %i -o %i -d ' | wc -l)" "253"
rm -rf "$TMP/many"

expect_fail "uninstall needs --yes without a terminal" sandbox 'WG_UP=0; cmd_uninstall'
expect_fail "uninstall stops if the interface stays up" sandbox 'cmd_uninstall --yes'
expect_eq   "refused uninstalls delete nothing" "$(cd "$TMP/base/users" && echo *)" "dave erin"
expect_ok   "uninstall --yes" sandbox 'WG_UP=0; cmd_uninstall --yes'
expect_eq   "uninstall removes config, users and settings" "$(ls "$TMP")" "wg0.conf"

printf '\n%s failure(s)\n' "$FAILS"
(( FAILS == 0 ))
