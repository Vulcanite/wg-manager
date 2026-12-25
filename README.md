# wg-manager

`wg-manager` is a single Bash script that sets up a WireGuard VPN server on a systemd-based Linux machine and manages its users. It installs the packages, writes the server config, enables IPv4 forwarding and NAT, and then lets you add and remove users, print a client config as a QR code, and see per-user traffic and last handshake. All state is plain files under `/etc/wireguard`; there is no daemon or database.

## Why I built this

I didn't want to depend on VPN providers like NordVPN or Surfshark. I just wanted a VPN built from the free resources available online.

With Oracle Cloud's free tier I got access to three machines: two x86 machines with 1 GB of RAM, and one Arm machine with 2 cores and 12 GB of RAM. I use one of the 1 GB machines for this. The script installs WireGuard, adds and removes users, generates a QR code for each user, and shows basic traffic stats, so you can see how much data is going through the VPN.

That is good enough for a simple WireGuard network. A lot of people don't know that you can set up your own VPN server with free resources. You don't get a choice of region, but that depends on your account. I live in Singapore, but because my main address is in India, my Oracle account is in India. If you get a free server anywhere else, the script works the same.

The purpose of the project is a simple script that installs WireGuard, adds users to your server and gives each one a QR code. Then you scan the QR code with the WireGuard app (available on both the iOS and Android app stores), and it imports the configuration into your phone straight away. You can also set your own DNS servers, or run an encrypted DNS resolver on the server itself.

## Requirements

- Linux with systemd (`wg-quick@.service` is used to run the interface)
- Bash 4 or newer
- Root (every command except `help` must be run with `sudo`)
- A kernel with WireGuard support (mainline since 5.6)
- One of these package managers: `apt-get`, `dnf`, `pacman`, `zypper`. The script installs `wireguard-tools`, `qrencode`, `iproute2` and `iptables` with it, plus `unbound` for encrypted DNS (see the tested-on table for what has actually been checked)
- A public IP or hostname, and the chosen UDP port (default 51820) open in any cloud or provider firewall

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/Vulcanite/wg-manager/main/wg-manager -o wg-manager && sudo install -m 755 -o root -g root wg-manager /usr/local/sbin/wg-manager
```

Read the script before running it as root. It is one file.

## Quick start

```sh
# Set up the server (installs packages, creates wg0, starts it)
sudo wg-manager install --endpoint vpn.example.com

# Or with an encrypted DNS resolver for clients (see "Encrypted DNS")
sudo wg-manager install --endpoint vpn.example.com --encrypted-dns

# Add a user; prints a QR code you can scan with the WireGuard mobile app
# (asks two questions, see "Full and split tunnel" and "Reaching other clients")
sudo wg-manager add alice

# The same without the questions
sudo wg-manager add bob --tunnel split --reachable yes

# Show the QR code again later
sudo wg-manager qr alice

# List users with status and last handshake
sudo wg-manager list

# Traffic for everyone, or for one user
sudo wg-manager traffic
sudo wg-manager traffic alice

# Remove a user (removes the peer from the running interface and the config)
sudo wg-manager delete alice
```

Running `sudo wg-manager` with no arguments in a terminal opens a numbered menu with the same actions.

## Commands

| Command | Aliases | What it does |
|---|---|---|
| `install --endpoint <host-or-ip> [options]` | | Install packages, create the server config and keys, enable forwarding, open the port in UFW or firewalld if one is active (and in iptables through the interface's `PostUp`), start `wg-quick@<interface>`. Refuses to run if it is already installed or if `/etc/wireguard/<interface>.conf` already exists. |
| `add <username> [--tunnel full\|split] [--reachable yes\|no]` | | Create keys, a pre-shared key and the next free address for a user, add the peer to the running interface and the config, write the client config and a QR PNG, print the QR code. Options left out are asked for in a terminal; otherwise they are `full` and `no`. |
| `delete <username>` | `del`, `remove` | Remove the peer from the config and the running interface, then delete the user's directory. |
| `list` | `users` | Users, tunnel addresses, status (`active` if the last handshake was within 180 seconds, else `inactive` or `never`) and last handshake. |
| `traffic [username]` | | Received and sent bytes per user and totals. With a username, same as `traffic-user`. |
| `traffic-user <username>` | `user-traffic` | Traffic, last handshake and latest endpoint for one user. |
| `active [seconds]` | | Users with a handshake in the last N seconds (default 180). |
| `qr <username>` | | Regenerate the QR PNG and print the QR code and file paths. |
| `dns "<server1, server2>"` | | Change the DNS line in every full tunnel client config and regenerate the QR images. Split tunnel profiles have no DNS line (see [Full and split tunnel](#full-and-split-tunnel)). Devices must re-import their profile. |
| `encrypted-dns on\|off` | | Start or stop the DNS-over-TLS resolver on the server and point every full tunnel profile at it (or back at `1.1.1.1, 1.0.0.1`). Split tunnel profiles keep the device's own DNS. `on` also sets the resolver up again if it should be running but is not. Devices must re-import their profile. |
| `audit on\|off` | | Start or stop recording when users connect. `off` also deletes the recorded entries. See [Audit log](#audit-log). |
| `audit [username]` | | Show when each user, or one user, connected and was last seen. |
| `doctor` | `diagnose` | Check that the interface is up, forwarding is on, the outbound interface has not changed, every firewall rule exists and, with encrypted DNS or the audit log on, those are running. Exits non-zero if something is missing. |
| `repair-network` | `repair` | Re-detect the outbound interface, rewrite the `PostUp`/`PostDown` firewall rules, re-enable forwarding and restart the interface. |
| `config` | | Print the saved settings and whether the interface is up. |
| `uninstall [--yes]` | | Stop the tunnel and delete the server config, all users and their keys, the firewall rules and the DNS resolver. Asks first; `--yes` skips the question. See [Uninstall](#uninstall). |
| `help` | `-h`, `--help` | Print usage. |

Install options:

| Option | Default | Notes |
|---|---|---|
| `--endpoint <value>` | prompted if run in a terminal | Public hostname or IP that clients connect to. A `:port` suffix is accepted; IPv6 may be given as `2001:db8::1`, `[2001:db8::1]` or `[2001:db8::1]:port`. |
| `--port <1-65535>` | `51820` | UDP listen port. |
| `--subnet <x.x.x.0/24>` | `10.66.66.0/24` | Must be a private (RFC 1918) /24. The server takes `.1`, clients get `.2` to `.254`. |
| `--dns <servers>` | `1.1.1.1, 1.0.0.1` | Comma-separated DNS servers written into client configs. |
| `--interface <name>` | `wg0` | WireGuard interface name. |
| `--encrypted-dns` | off | Run a DNS-over-TLS resolver on the server and give full tunnel clients its tunnel address as DNS. Cannot be combined with `--dns`. |

Usernames are 1 to 32 characters: letters, digits, `.`, `_` and `-`, starting with a letter or digit.

## Where things live

| Path | Contents |
|---|---|
| `/etc/wireguard/<interface>.conf` | Server config: server private key, firewall `PostUp`/`PostDown` rules, one `# BEGIN_PEER` / `# END_PEER` block per user |
| `/etc/wireguard/wg-manager/settings.conf` | Saved install settings (interface, port, endpoint, subnet, DNS, outbound interface) |
| `/etc/wireguard/wg-manager/server-public.key` | Server public key |
| `/etc/wireguard/wg-manager/users/<name>/` | `private.key`, `public.key`, `preshared.key`, `ip`, `reachable` (only if other clients can reach it), `<name>.conf` (client config) and `<name>.png` (QR code) |
| `/etc/unbound/wg-manager-<interface>.conf`, `/etc/systemd/system/wg-manager-dns-<interface>.service` | The encrypted DNS resolver, when it is on |
| `/var/log/wg-manager/`, `/etc/systemd/system/wg-manager-audit.service` and `.timer` | The audit log, when it is on |
| `/etc/sysctl.d/99-wireguard-forward.conf` | `net.ipv4.ip_forward = 1` |
| `/run/wg-manager.lock` | Lock directory held while a command that changes state is running |

Directories are mode 700 and files mode 600, owned by root. If a run is killed and leaves the lock behind, remove it with `sudo rmdir /run/wg-manager.lock` (it is also cleared on reboot).

Traffic counters come from the kernel and reset when the interface is restarted or the server reboots.

## Full and split tunnel

`add` sets the `AllowedIPs` line of the client profile, which decides what the device sends into the tunnel:

| Type | `AllowedIPs` | Effect |
|---|---|---|
| `full` (default) | `0.0.0.0/0, ::/0` | All traffic goes through the VPN. |
| `split` | the tunnel subnet, `10.66.66.0/24` by default | Only traffic to the VPN server and to reachable VPN clients goes through the tunnel. Everything else, IPv6 included, uses the device's normal connection. |

Things to know about `split`:

- It covers the tunnel subnet only, not the server's LAN or VPC. To reach that as well, add its subnet to `AllowedIPs` in the profile.
- The profile has no `DNS` line, so the device keeps using its own DNS and names on the local network still resolve. This also holds with [encrypted DNS](#encrypted-dns) on: a split client's lookups do not pass through the server, so there is nothing to hide from its network.
- It is a client setting, not a restriction. The user can change `AllowedIPs` on the device and send all traffic through the server.

To change an existing user, edit `AllowedIPs` in `/etc/wireguard/wg-manager/users/<name>/<name>.conf` (for split, also remove the `DNS` line), run `sudo wg-manager qr <name>` and re-import the profile.

## Reaching other clients

`add` also asks whether other VPN clients can connect to the new device (`--reachable yes|no`, default `no`). It works for full and split tunnels.

- `yes`: any VPN client can open connections to this device, on every port. The device's own firewall still applies.
- `no`: the server rejects connections that other clients open to it. The device can still connect to reachable clients and gets their replies.

Unlike the tunnel type, this is enforced on the server, so users cannot change it. It does not affect traffic between a client and the server itself.

To change an existing user, create or delete the empty file `/etc/wireguard/wg-manager/users/<name>/reachable` and run `sudo wg-manager repair-network` (it restarts the interface). No new profile is needed.

## IPv6

The server only carries IPv4. Before 1.1.1, client configs had `AllowedIPs = 0.0.0.0/0`, so on a network with IPv6 the client sent its IPv6 traffic straight out over that network, outside the VPN.

From 1.1.1, full tunnel profiles have `AllowedIPs = 0.0.0.0/0, ::/0`. IPv6 traffic now goes into the tunnel, and the server drops it because it has no IPv6 address or route for clients. While connected, a client has no IPv6; apps fall back to IPv4. DNS is unaffected: the default servers (`1.1.1.1, 1.0.0.1`) are IPv4 and go through the tunnel.

Configs created before 1.1.1 are not changed by the upgrade, and `qr` still prints the stored config as it is (it now prints a note when the config is an old one). For each existing client, either edit the `[Peer]` section on the device so that

```
AllowedIPs = 0.0.0.0/0
```

becomes

```
AllowedIPs = 0.0.0.0/0, ::/0
```

or make the same edit in `/etc/wireguard/wg-manager/users/<name>/<name>.conf` on the server, run `sudo wg-manager qr <name>` to regenerate the QR code, and re-import the profile on the device. Nothing changes on the server side for existing peers.

## Encrypted DNS

By default clients use `1.1.1.1, 1.0.0.1`. Those queries go through the tunnel, but they leave the server as plain DNS on port 53, so the server's network can read them.

With `--encrypted-dns` at install, or `sudo wg-manager encrypted-dns on` later, the script installs `unbound` and runs its own instance (`wg-manager-dns-<interface>.service`):

- It listens only on the server's tunnel address (`10.66.66.1` by default) and answers only the tunnel subnet. It is not reachable from the internet.
- It forwards every query over DNS-over-TLS (port 853) to Cloudflare (`1.1.1.1`, `1.0.0.1`) and Quad9 (`9.9.9.9`, `149.112.112.112`), checking their certificates.
- Full tunnel profiles get `DNS = 10.66.66.1`. Existing devices keep their old DNS until they re-import the profile (`sudo wg-manager qr <name>`).
- The interface's `PostUp` adds two INPUT rules that allow port 53 from the tunnel interface only.
- The distribution's own `unbound.service` is disabled if the package was installed by this script. If `unbound` was already installed, it is left alone.

The resolver uses about 20 MB of RAM. `encrypted-dns off` stops and removes it and sets client DNS back to the default; the `unbound` package stays installed.

## Audit log

`sudo wg-manager audit on` records when each user connects and disconnects. It is off by default. `sudo wg-manager audit` shows the result, in the server's time zone:

```
USER                             CONNECTED            LAST SEEN
-------------------------------- -------------------  -------------------
laptop                           2026-12-25 09:10:44  2026-12-25 14:53:24
phone                            2026-12-25 14:58:03  still connected
```

The entries are JSON Lines, one object per event, with the time in epoch seconds:

```json
{"time":1798210683,"event":"connected","user":"phone"}
{"time":1798213280,"event":"disconnected","user":"phone"}
```

They are in `/var/log/wg-manager/audit-<date>.jsonl`, one file per UTC day, readable only by root. Files are deleted after 30 days. Only the username and the time are recorded: no IP addresses, traffic or DNS lookups.

How it works, and what follows from that:

- WireGuard does not report connections, so a systemd timer (`wg-manager-audit.timer`) checks the latest handshakes once a minute. A new connection shows up within about a minute, with the time of its handshake.
- WireGuard has no disconnect either. A connected client renews its handshake about every 2 minutes, so a user counts as disconnected after 3 minutes without one. The entry has the time of the last handshake.
- A phone that sleeps for longer than that shows up as several connections.
- Users who are already connected when you turn it on are recorded from their latest handshake.
- Deleted users stay in the log until their entries expire.
- The timer runs the script as root, so `audit on` refuses a copy that users other than root can change. Install the script as shown in [Install](#install) first.

## Upgrading

Replace the script with the new version. Settings and users are kept. From 1.2.0 the interface's `PostUp` also opens the UDP port in iptables; to get that on an existing install, run `sudo wg-manager repair-network` once (it restarts the interface, so connected clients reconnect).

From 1.3.0 traffic between clients is rejected unless the receiving client is reachable, and existing users start as not reachable. This takes effect with the next `add` or `repair-network`; until then `doctor` reports the new rules as missing. If your clients talk to each other today, mark them first (see [Reaching other clients](#reaching-other-clients)).

## Uninstall

```sh
sudo wg-manager uninstall
```

This permanently deletes the server key and every user's keys and profiles. It stops the interface, removes the firewall rules (including the UFW or firewalld port), the DNS resolver, the audit log and the forwarding setting, and works after an install that failed halfway. If the interface cannot be stopped, it deletes nothing.

It leaves these in place:

- The installed packages.
- IPv4 forwarding until the next reboot, because Docker or something else may need it. Turn it off with `sudo sysctl -w net.ipv4.ip_forward=0`.
- The script: `sudo rm /usr/local/sbin/wg-manager`.
- The port in the cloud provider's firewall, and any iptables rules you saved with `netfilter-persistent` or similar while the tunnel was up.

## Security notes

- The script runs as root. Install it owned by root and not writable by other users (the install line above does this).
- The server keeps every client's private key, pre-shared key, config and QR image under `/etc/wireguard/wg-manager/users`. Anyone with root on the server can read them and connect as that user. `delete` removes them. Keys are not generated on the client device.
- The client config and QR code contain the client's private key. `add` and `qr` print the QR code to the terminal, so mind screen sharing and terminal logs. Send `.conf` files over a private channel.
- The audit log is off by default. When it is on, root on the server can see when each user was connected during the last 30 days.
- Each user gets their own pre-shared key in addition to the key pair.
- Full tunnel profiles route `0.0.0.0/0, ::/0` through the tunnel. The server is IPv4-only, so IPv6 traffic from a connected client goes into the tunnel and is dropped there instead of leaving over the local network. See [IPv6](#ipv6).
- Firewall changes made by the script:
  - `install` opens the UDP port with `ufw allow` or `firewall-cmd --permanent --add-port` if UFW or firewalld is active. The cloud provider's firewall (for example an Oracle Cloud security list) still has to allow it; the script cannot change that.
  - `PostUp` inserts an INPUT rule for the UDP port and two FORWARD rules at the top of their chains (tunnel to internet, and established return traffic), and appends a MASQUERADE rule for the tunnel subnet. It also rejects traffic between clients, except to clients added as reachable. With encrypted DNS it also allows port 53 from the tunnel interface. `PostDown` removes them. The INPUT rule is what lets clients in on images whose INPUT chain ends in REJECT, such as Oracle Cloud's Ubuntu.
  - `net.ipv4.ip_forward` is set to 1 and persisted in `/etc/sysctl.d`.
- Usernames are checked against a strict pattern before they are used in any path or config, so they cannot inject shell or config syntax.
- Clients can reach other hosts the server can reach, including the server's LAN or VPC. Add your own FORWARD rules if they should not.

## Tested on

This table separates what has been run from what has only been read.

| Environment | What was checked | Result |
|---|---|---|
| Ubuntu 24.04, Oracle Cloud VM, kernel 6.17 | 1.3.0 runs the live `wg0`, upgraded from 1.2.0. 1.2.0 was installed there as a second instance (`wg9`, its own port and subnet) with `--encrypted-dns`, with a client in a network namespace on the same host connected through a veth pair. Checked: handshake, internet through NAT, DNS over UDP and TCP through the resolver, upstream traffic only on port 853, resolver not reachable from outside, `add` (including rollback after a failure), `delete`, `list`, `traffic`, `encrypted-dns off`/`on` with the interface up, `repair-network`, `doctor`, resolver surviving an interface restart, and a fresh `unbound` install leaving the distribution's `unbound.service` disabled. Removed afterwards; iptables matched the state before the test. | Pass. The client did not come in over the internet (the cloud security list only allows the live port), so the cloud firewall path was not part of this test. |
| `tests/run.sh` | Validators, endpoint parsing, peer block removal, firewall rule and hook generation, and `add`, `qr`, `dns`, `doctor`, `encrypted-dns`, `audit` and `uninstall` with system commands replaced. Runs in CI. | Pass |
| `tests/integration.sh`, Ubuntu 24.04 container with systemd | 1.4.0 for real: install with a failing resolver and its recovery, a full and a split tunnel client connecting from network namespaces, reachable and unreachable clients, the audit log and its timer, `delete`, `doctor`, `repair-network`, `uninstall`, and installing again. Runs in CI on a GitHub runner. | Pass |
| `bash -n`, ShellCheck | Run in CI on every push (`.github/workflows/lint.yml`) | Pass |
| Debian | apt path, same as Ubuntu | Untested |
| Fedora / RHEL / Rocky / Alma | dnf path | Untested. On RHEL-family systems `qrencode` may need EPEL, which the dnf path does not enable. With firewalld active, its own forward rules may block client traffic even though the iptables rules are present. |
| Arch | pacman path | Untested. Uses `pacman -S --needed` without refreshing the package databases; if they are stale, run `pacman -Syu` first. The `iptables` package may conflict with an installed `iptables-nft`. |
| openSUSE | zypper path | Untested. Same firewalld caveat as Fedora. |

If you run it on one of the untested systems, an issue with the result (working or not) is welcome.

## Known limitations

- IPv4 only on the server. Clients get no IPv6 while connected (see [IPv6](#ipv6)).
- With firewalld active on Fedora, RHEL-family or openSUSE, `install` opens the UDP port, but firewalld's own forwarding policy may still block client traffic to the internet even though the script's iptables rules are in place. This has not been tested.
- `yum`-only systems (EL7 and similar) are not supported: those releases are end of life and their kernels lack built-in WireGuard.
- The encrypted DNS resolver has only been run on Ubuntu. On other distributions the `unbound` user and AppArmor/SELinux policy may differ.

## Changes

### 1.4.0

- Audit log: `audit on` records when each user connects and was last seen, for 30 days; `audit` shows it (see [Audit log](#audit-log)). Off by default.

### 1.3.0

- `add` asks whether the user gets a full or split tunnel, or takes `--tunnel full|split` (see [Full and split tunnel](#full-and-split-tunnel)). Without a terminal it uses `full`, as before. Split tunnel profiles leave the device's DNS alone.
- `add` asks whether other clients can reach the new device, or takes `--reachable yes|no`. Without a terminal it uses `no`. The server now rejects traffic between clients otherwise (see [Upgrading](#upgrading)).
- `uninstall` command.
- `encrypted-dns on` sets the resolver up again when it is not running. Before, a resolver failure during `install --encrypted-dns` could only be fixed by turning it off and on.
- `doctor` suggests `encrypted-dns on`, not `repair-network`, when the resolver is down.
- `install` says so when the server has no IPv4 route instead of exiting without a message.
- Added `tests/integration.sh`, an end-to-end test run in CI.

### 1.2.0

- Encrypted DNS: `install --encrypted-dns` and `encrypted-dns on|off` run a DNS-over-TLS resolver on the tunnel address (see [Encrypted DNS](#encrypted-dns)).
- The interface's `PostUp` opens the UDP port in iptables. Before, on hosts whose INPUT chain ends in REJECT (Oracle Cloud's Ubuntu images), a fresh install never received a handshake until the port was opened by hand.
- A failed `add` is rolled back: no user folder, peer block or runtime peer is left behind, so the same name can be added again.
- The firewall rules are defined once and used by `install`, `repair-network`, `encrypted-dns` and `doctor`. `doctor` now lists each rule it checks.
- `dns` adds a DNS line to a profile that has none instead of skipping it while counting it as updated.
- The `yum` fallback was removed.
- Added `tests/run.sh`, run in CI.

### 1.1.1

- Client configs route `::/0` as well as `0.0.0.0/0`, so IPv6 no longer bypasses the VPN. Existing configs need a one-line edit (see [IPv6](#ipv6)); `qr` points this out for old configs.
- Arch: install uses `pacman -S --needed` instead of `pacman -Sy`, which was an unsupported partial upgrade.
- `install` puts its FORWARD rules at the top of the chain, as `repair-network` already did. Before, on hosts whose FORWARD chain ends in a REJECT rule (Oracle Cloud Ubuntu images ship one), clients connected but had no internet until `repair-network` was run.
- `install` validates the endpoint before installing any packages, and a bracketed IPv6 endpoint without a port (`[2001:db8::1]`) is written as `[2001:db8::1]:51820` instead of `[[2001:db8::1]]:51820`.
- Overlong port numbers and zero-padded subnet octets are rejected.
- `delete` refuses to rewrite the server config if the user's `# END_PEER` marker is missing, instead of dropping everything after it.
- The lock is kept in root-only `/run` instead of world-writable `/run/lock`.

### 1.1.0

The version that was running on the original server, imported as is.

## License

MIT. See [LICENSE](LICENSE).
