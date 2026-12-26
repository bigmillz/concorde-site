#!/usr/bin/env bash
#
# v23 — Hysteria 2 server bootstrap for Ubuntu (DigitalOcean droplet)
#
# Goals, in priority order:
#   1. Saturate the client's line. Nothing here can exceed the ISP's
#      provisioned rate; the job is to reach it on every kind of traffic.
#   2. Leak-proof DNS. The local network operator sees one UDP flow to one
#      IP and nothing else — no queries, no SNI, no plaintext :53.
#   3. Survive DPI (Sandvine et al.) via switchable obfuscation.
#
# Usage on a fresh Ubuntu 22.04/24.04 droplet, as root:
#   ./concordevpn-server.sh install
#   ./concordevpn-server.sh install --obfs --down 110 --up 14
#   ./concordevpn-server.sh uninstall
#
set -euo pipefail
# Nothing this script writes can be read by others unless it says so (review
# 2026-12-09, S30): a config holding a password was world-readable between
# its `cat >` and its chmod. A file others must read gets an explicit mode.
umask 077
# Packages install with their own modes, but their maintainer scripts follow
# the umask: they get the usual one.
apt-get() { (umask 022; command apt-get "$@"); }

# ---------------------------------------------------------------- constants --
HY_VERSION="app/v2.10.0"
HY_VERSION_PINNED="$HY_VERSION"   # the release HY_SHA_* below are for
HY_SHA_ARG=""          # --hy-sha256: the asset's SHA-256 for any other --hy-version
REPO="apernet/hysteria"
BIN_PATH="/usr/local/bin/hysteria"
CFG_DIR="/etc/hysteria"
CFG_FILE="${CFG_DIR}/config.yaml"
CERT_FILE="${CFG_DIR}/cert.pem"
KEY_FILE="${CFG_DIR}/key.pem"
STATE_DIR="/var/lib/hysteria"
V23_DIR="/etc/v23"
CLIENT_DIR="${V23_DIR}/client"
META_FILE="${V23_DIR}/v23.env"
LIB_DIR="/usr/local/lib/v23"
UNIT_FILE="/etc/systemd/system/hysteria-server.service"
SYSCTL_FILE="/etc/sysctl.d/99-v23-quic.conf"
NETPLAN_FILE="/etc/netplan/60-v23-ipv6.yaml"   # see v6_accept_ra
MEMINFO="/proc/meminfo"     # udp_mem is sized from this box's RAM
NFT_FILE="${CFG_DIR}/porthop.nft"
NFT_UNIT="/etc/systemd/system/v23-porthop.service"
# Hysteria answers on UDP 3478 too - STUN/TURN, where calls start - redirected
# to its own port, as the hop range is: a network that shapes UDP by port
# often lets call traffic through (the app races it as "Hysteria 3478")
ALT_PORT=3478
ALT_NFT_FILE="${CFG_DIR}/altport.nft"
ALT_UNIT="/etc/systemd/system/v23-altport.service"
# NextDNS for everything the server looks up on its clients' behalf. The
# profile ID is NEVER in this script: whoever sets the server up passes their
# own (the app passes its user's, from their own settings), so a copy of
# this script carries nobody's subscription.
NEXTDNS_DROPIN="/etc/systemd/resolved.conf.d/90-concordevpn-nextdns.conf"
# Vultr's images ship /etc/resolv.conf as a plain file naming Vultr's own DNS
# (resolved in "foreign" mode), so programs never asked systemd-resolved and
# the drop-in changed nothing (Miami, 2026-10-20: status "unconfigured").
# NextDNS points it at resolved's stub, keeping the original to put back.
RESOLV_CONF="/etc/resolv.conf"
RESOLV_STUB="/run/systemd/resolve/stub-resolv.conf"
RESOLV_ORIG="/etc/resolv.conf.concordevpn-orig"
NEXTDNS_ID=""
CLI_PATH="/usr/local/bin/concordevpn"
# the old name keeps working on servers that learned it
CLI_ALIAS="/usr/local/bin/v23"
SVC_USER="hysteria"
# The handover (`handover KEY LIST`, once, by the owner with sudo): the app's
# key may then set the home-LAN allow list and read the status, nothing else.
SUDOERS_FILE="/etc/sudoers.d/concordevpn"
HANDOVER_GATE="${LIB_DIR}/handover-gate"
HANDOVER_REC="${V23_DIR}/handover"     # the login it was handed to
HANDOVER_MARK="concordevpn-handover"   # the app key's line in authorized_keys
HANDOVER_KEY=""
HANDOVER_LIST=""

# ----------------------------------------------------------------- defaults --
PORT=443
PASSWORD=""
SNI="zoom.us"
MASQ_URL=""
DOMAIN=""
ACME_EMAIL=""
OBFS_PW=""            # non-empty => salamander obfuscation on
OBFS_REQUESTED=0
TROJAN_ENABLED=1      # sing-box Trojan/TLS on tcp/PORT — the client's PRIMARY
TROJAN_PW=""          # generated at install like the hysteria password
SB_VER="1.13.16"      # pinned; matches the first droplet
# VLESS + XTLS-Vision + REALITY (Xray-core), the THIRD transport. Added
# 2026-08-22 for the Japan/Korea trip. Trojan and REALITY are both TLS on
# TCP, but they fail differently: Trojan is a real TLS server with a
# self-signed cert and no website behind it, which an active prober can
# confirm in one connection; REALITY borrows a genuine third-party
# certificate and hands unauthenticated probers the real site, so there is
# nothing to confirm. That is its whole reason to exist here — see
# docs/PLAN.md and the protocol-choice note.
REALITY_ENABLED=1
REALITY_PORT=8443    # 443/tcp belongs to Trojan; see the port note below
REALITY_PORT_SET=0   # 1 once --reality-port is passed explicitly
REALITY_SNI_SET=0    # ditto for --reality-sni
REALITY_PORT_ARG=""
REALITY_SNI_ARG=""
# The borrowed site (--reality-sni). NOT a free choice: the dest must
# complete a TLS 1.3 handshake the way REALITY relays it. www.microsoft.com
# is reachable, serves TLS 1.3 and h2, and STILL fails as a dest — every
# client got "handshake did not complete successfully" (measured 2026-08-25,
# xray 26.3.27, reproduced locally against a fresh keypair). dl.google.com
# and addons.mozilla.org both work. The self-test at the end of
# install_reality is what stops a bad dest reaching a client again.
REALITY_SNI="dl.google.com"
XRAY_VER="26.3.27"   # pinned like the others; newest at time of writing
VLESS_UUID=""
REALITY_PRIV=""
REALITY_PUB=""
REALITY_SID=""
HOP_ENABLED=1
HOP_START=20000
HOP_END=45000
SRV_UP_MBPS=1000
SRV_DOWN_MBPS=1000
CLI_DOWN_MBPS=110     # set to ~90% of the MEASURED line rate, not the plan rate
CLI_UP_MBPS=14
CC_MODE="bbr"    # BBR adapts to any line (100-500+ Mbps); no per-network tuning
TUN_MTU=1400
# A new server is locked down by default; each has an opt-out flag.
FIREWALL=1       # ufw: nothing in but SSH and the VPN's own ports
ALT_ENABLED=1    # Hysteria on UDP ALT_PORT too (--no-zoom-port: off)
HARDEN_SSH=1     # key-only SSH (skipped, never forced, if root has no key)
FAIL2BAN=1       # only where OpenSSH lacks its own repeat-failure blocking
AUTO_REBOOT=1    # reboot for security updates at 04:00 in the region's time
ASSUME_YES=0
ROTATE_EVERYTHING=0
ALLOW_LAN=""          # "ADDR:PORT,..." home-LAN destinations clients may reach (none by default)
ALLOW_LAN_SET=0
ALLOW_LAN_VALUES=()

# ------------------------------------------------------------------- output --
if [[ -t 1 ]]; then
  B=$'\033[1m'; R=$'\033[0m'; G=$'\033[32m'; Y=$'\033[33m'; RD=$'\033[31m'; C=$'\033[36m'
else
  B=""; R=""; G=""; Y=""; RD=""; C=""
fi
say()  { printf '%s==>%s %s\n' "$C$B" "$R" "$*"; }
ok()   { printf '%s  ok%s %s\n' "$G" "$R" "$*"; }
warn() { printf '%swarn%s %s\n' "$Y" "$R" "$*" >&2; }
die()  { printf '%sfail%s %s\n' "$RD" "$R" "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
v23 — Hysteria 2 server bootstrap for Ubuntu

  concordevpn-server.sh install [options]
  concordevpn-server.sh uninstall [--yes]

Options:
  --password STR      Auth password (default: generated 32-char random)
  --port N            UDP listen port (default: 443)
  --sni HOST          TLS SNI / masquerade host (default: zoom.us)
  --masquerade URL    Site reverse-proxied for TCP probes (default: https://SNI/)
  --obfs [PASSWORD]   Salamander obfuscation: makes the flow unfingerprintable
                      random UDP instead of a recognizable QUIC handshake.
                      Best anti-Sandvine setting. Random password if omitted.
  --down N            Client download target, Mbps (default: 110)
  --up N              Client upload target, Mbps (default: 14)
  --cc brutal|bbr     Client congestion control (default: brutal)
  --mtu N             Client TUN MTU (default: 1400; v23-mac.sh measures this)
  --hop A-B           UDP port-hop range (default: 20000-45000)
  --no-hop            Disable port hopping
  --nextdns ID        Look names up through YOUR NextDNS profile (ID from
                      my.nextdns.io), over encrypted DNS: ad and tracker
                      blocking for every device on the VPN
  --no-zoom-port      Do not answer Hysteria on UDP 3478 (default: answer there
                      too - the port calls start on, often let through where
                      443 is shaped)
  --no-firewall       Leave the firewall off (default: on, SSH + VPN ports only)
  --keep-ssh-passwords  Leave SSH password login alone (default: key-only,
                      applied only when root already has an authorized key)
  --no-fail2ban       No fail2ban on an OpenSSH older than 9.8 (newer ones
                      block repeat login failures themselves)
  --no-auto-reboot    Install security updates but never reboot for them
  --hy-version TAG    Hysteria release tag (default: app/v2.10.0); another tag
                      needs --hy-sha256 with its linux asset's SHA-256
  --hy-sha256 HEX     SHA-256 of hysteria-linux-ARCH for --hy-version
  --no-reality        Skip the VLESS/REALITY transport (Xray-core)
  --reality-port N    TCP port for REALITY (default: 8443)
  --reality-sni HOST  Site REALITY borrows a certificate from
                      (default: www.microsoft.com). Pick one that is fast
                      from THIS droplet, speaks TLS 1.3 + HTTP/2, and is
                      not blocked where you will be connecting FROM.
  --allow-lan A:P     Let VPN clients reach one service on the server's own LAN,
                      TCP only: a private IPv4 address and port, e.g.
                      192.168.1.50:8097. Repeat the option or comma-separate for
                      more; 'none' clears. Everything else private stays blocked.
  --rotate-everything Install over a server that is already set up: NEW passwords,
                      certificate and keys, so every client must be set up again
  --yes               Skip confirmations
  -h, --help          This message

Add REALITY to a server that is already running (touches nothing else):
  ./concordevpn-server.sh reality

Add Hysteria on UDP 3478 to a server that is already set up (touches nothing
else; 'off' takes it away again):
  ./concordevpn-server.sh zoom-port          (or: zoom-port off)

Let an existing server's Trojan carry many connections in one (touches
nothing else; plain clients keep working; 'off' takes it away again):
  ./concordevpn-server.sh trojan-mux         (or: trojan-mux off)
  ./concordevpn-server.sh anytls             (or: anytls off)

Bring an existing server's UDP buffer settings up to this version's (the
kernel file 99-v23-quic.conf only; nothing restarts, no key changes):
  ./concordevpn-server.sh tune-net

Bring the proxies (Hysteria 2, sing-box, Xray) up to this script's pinned,
checksum-verified versions and restart them, with this version's concordevpn
command and log settings (no key or password changes):
  ./concordevpn-server.sh upgrade

Use your NextDNS profile for the server's lookups (or stop: 'nextdns off'):
  ./concordevpn-server.sh nextdns abc123

Change the allowed LAN list on a server that is already set up (no passwords
or keys change; only the allow rules in the live configs are edited):
  ./concordevpn-server.sh allow-lan 192.168.1.50:8097     (or: none)

Let ConcordeVPN set that list itself from now on, with no password (once, with
sudo, from the login the app will use; the key is the app's PUBLIC key, the
list must keep this server's own SSH - it is added when missing):
  sudo ./concordevpn-server.sh handover "ssh-ed25519 AAAA..." 192.168.1.2:22
The app's key then runs `concordevpn status` and `concordevpn allow-lan`
only. To take it back:  sudo ./concordevpn-server.sh handover off

Manage afterwards:  v23 status | client | tune <down> <up> | obfs on|off | allow-lan | rotate
USAGE
}

# ------------------------------------------------------------- arg handling --
ACTION="${1:-install}"
[[ "$ACTION" == "-h" || "$ACTION" == "--help" ]] && { usage; exit 0; }
case "$ACTION" in
  install|uninstall|reality|upgrade) shift || true ;;
  trojan-mux) shift || true
              TROJAN_MUX_ON=1; if [[ "${1:-}" == off ]]; then TROJAN_MUX_ON=0; shift; fi ;;
  anytls)     shift || true
              ANYTLS_ON=1; if [[ "${1:-}" == off ]]; then ANYTLS_ON=0; shift; fi ;;
  zoom-port)  shift || true
              if [[ "${1:-}" == off ]]; then ALT_ENABLED=0; shift; fi ;;
  tune-net)   shift || true ;;
  nextdns)    shift || true
              NEXTDNS_ID="${1:-}"; [[ $# -gt 0 ]] && shift ;;
  allow-lan)  shift || true
              # the list may follow as a bare word: allow-lan 192.168.1.50:8097
              if [[ -n "${1:-}" && "$1" != -* ]]; then ALLOW_LAN_VALUES+=("$1"); ALLOW_LAN_SET=1; shift; fi ;;
  handover)   shift || true
              # handover KEY LIST, or handover off
              HANDOVER_KEY="${1:-}"; [[ $# -gt 0 ]] && shift
              if [[ "$HANDOVER_KEY" != off ]]; then HANDOVER_LIST="${1:-}"; [[ $# -gt 0 ]] && shift; fi ;;
  *) ACTION="install" ;;
esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    --password)    PASSWORD="$2"; shift 2 ;;
    --port)        PORT="$2"; shift 2 ;;
    --sni)         SNI="$2"; shift 2 ;;
    --masquerade)  MASQ_URL="$2"; shift 2 ;;
    --domain)      DOMAIN="$2"; shift 2 ;;
    --email)       ACME_EMAIL="$2"; shift 2 ;;
    --obfs)
      OBFS_REQUESTED=1
      # any dash word is the next option, not a password: `--obfs -y` once
      # made '-y' the salamander password and swallowed the -y
      if [[ "${2:-}" == -* || -z "${2:-}" ]]; then shift; else OBFS_PW="$2"; shift 2; fi ;;
    --no-obfs)     OBFS_REQUESTED=0; OBFS_PW=""; shift ;;
    --down)        CLI_DOWN_MBPS="$2"; shift 2 ;;
    --up)          CLI_UP_MBPS="$2"; shift 2 ;;
    --cc)          CC_MODE="$2"; shift 2 ;;
    --mtu)         TUN_MTU="$2"; shift 2 ;;
    --hop)         HOP_START="${2%%-*}"; HOP_END="${2##*-}"; HOP_ENABLED=1; shift 2 ;;
    --no-hop)      HOP_ENABLED=0; shift ;;
    --no-zoom-port) ALT_ENABLED=0; shift ;;
    --nextdns)     NEXTDNS_ID="${2:-}"; shift 2 ;;
    --harden-ssh)  HARDEN_SSH=1; shift ;;          # the default now; kept for old scripts
    --keep-ssh-passwords) HARDEN_SSH=0; shift ;;
    --no-firewall) FIREWALL=0; shift ;;
    --no-fail2ban) FAIL2BAN=0; shift ;;
    --no-auto-reboot) AUTO_REBOOT=0; shift ;;
    --hy-version)  HY_VERSION="$2"; shift 2 ;;
    --hy-sha256)   HY_SHA_ARG="$2"; shift 2 ;;
    --no-reality)     REALITY_ENABLED=0; shift ;;
    # remembered separately so the standalone `reality` path can tell an
    # explicit flag from the value it recovered out of an existing config
    --reality-port)   REALITY_PORT="$2"; REALITY_PORT_ARG="$2"
                      REALITY_PORT_SET=1; shift 2 ;;
    --reality-sni)    REALITY_SNI="$2"; REALITY_SNI_ARG="$2"
                      REALITY_SNI_SET=1; shift 2 ;;
    --rotate-everything) ROTATE_EVERYTHING=1; shift ;;
    --allow-lan)   [[ -n "${2:-}" ]] || die "--allow-lan needs ADDRESS:PORT or 'none'"
                   ALLOW_LAN_VALUES+=("$2"); ALLOW_LAN_SET=1; shift 2 ;;
    --yes|-y)      ASSUME_YES=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die "unknown option: $1 (try --help)" ;;
  esac
done
# --domain was offered and could never finish (RC audit 2026-12-22, server-6):
# it makes no cert.pem, Trojan is always on and is pointed at one, so the
# install died at sing-box with Hysteria up and no firewall yet - and the app
# needs the pinned certificate's fingerprint, which that mode never has.
[[ -z "$DOMAIN" ]] || die "--domain is not supported: this install makes its own certificate, and the app checks the server by that certificate's fingerprint. Leave --domain (and --email) out."

# Values typed by hand end up UNQUOTED in a file that is later `source`d, and
# inside JSON and YAML. A space, quote, $ or backtick would run as a command or
# break a config after the certificate was already made. Refuse them up front.
check_plain() {   # flag, value, what is allowed
  local re='^[A-Za-z0-9._@%+=:/?-]+$'
  [[ -z "$2" || "$2" =~ $re ]] \
    || die "$1: a character here can't be stored safely. Use letters, digits and . _ - : / ? @ % + = only (no spaces, quotes, \$ or &)."
}
check_plain --password "${PASSWORD:-}"
check_plain --sni "${SNI:-}"
check_plain --domain "${DOMAIN:-}"
check_plain --masquerade "${MASQ_URL:-}"
check_plain --obfs "${OBFS_PW:-}"
check_plain --email "${ACME_EMAIL:-}"
check_plain --reality-sni "${REALITY_SNI:-}"
# The numbers go unquoted into the sourced v23.env and straight into the client
# JSON ("up_mbps": 3O, is not JSON), so they must be plain numbers. No leading
# zero either: bash arithmetic reads 08 as bad octal.
check_num() {   # flag, value, lowest, highest
  [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] && (( $2 >= $3 && $2 <= $4 )) \
    || die "$1 must be a whole number from $3 to $4, got '$2'"
}
check_num --port "$PORT" 1 65535
check_num --down "$CLI_DOWN_MBPS" 1 100000
check_num --up "$CLI_UP_MBPS" 1 100000
check_num "--hop (start)" "$HOP_START" 1 65535
check_num "--hop (end)" "$HOP_END" 1 65535
(( HOP_START <= HOP_END )) || die "--hop A-B needs A no bigger than B, got ${HOP_START}-${HOP_END}"
# Another Hysteria release is installed only against a hash given with it
# (review 2026-12-09, S9): the pinned ones are for the pinned release alone.
[[ "$HY_VERSION" =~ ^app/v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--hy-version looks like app/v2.10.0, got '${HY_VERSION}'"
if [[ -n "$HY_SHA_ARG" ]]; then
  [[ "$HY_SHA_ARG" =~ ^[0-9a-f]{64}$ ]] || die "--hy-sha256 must be 64 lowercase hex digits"
elif [[ "$HY_VERSION" != "$HY_VERSION_PINNED" ]]; then
  die "--hy-version ${HY_VERSION} needs --hy-sha256 <SHA-256 of hysteria-linux-$( [[ "$(uname -m)" == aarch64 ]] && echo arm64 || echo amd64 )> - only ${HY_VERSION_PINNED} is pinned here"
fi
[[ "$CC_MODE" == "brutal" || "$CC_MODE" == "bbr" ]] || die "--cc must be 'brutal' or 'bbr'"
[[ "$TUN_MTU" =~ ^[0-9]+$ ]] && (( TUN_MTU >= 1200 && TUN_MTU <= 1500 )) \
  || die "--mtu must be 1200-1500"
[[ -n "$DOMAIN" ]] && SNI="$DOMAIN"
[[ -z "$MASQ_URL" ]] && MASQ_URL="https://${SNI}/"

# v23.env is written early in an install (the generators read it), long before
# the firewall, key-only SSH, updates and the concordevpn command. An install
# that died in between (a GitHub hiccup on a download, the REALITY self-test)
# left a v23.env that every re-run took for a finished server: install refused,
# pi-setup said "already installed" and went on to a firewall that was never
# installed. So write_meta records V23_INSTALLED=0 and the very last step
# turns it to 1. A v23.env with NO such line was written by an older script
# and still counts as finished, as before: guessing wrong that way only
# refuses, guessing wrong the other way rotates passwords clients are using.
install_unfinished() { [[ -r "$META_FILE" ]] && grep -qx 'V23_INSTALLED=0' "$META_FILE"; }

# ----------------------------------------------------------------- handover --
# A home server takes no root logins and its sudo wants a password, so the
# app could not change the allow list itself: every change was a command for
# the owner to run by hand, and from the road not even that (Pat,
# 2026-11-11). `handover KEY LIST`, run once with sudo, gives the app's key
# a login as the owner's user, held to handover-gate (no shell, no
# forwarding), and a sudoers rule for exactly two commands of the CLI. The
# owner's own login and sudo stay as they were.
handover_key_check() {   # $1 = a public key line; prints "TYPE BASE64", or dies
  local re='^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) ([A-Za-z0-9+/]{40,}={0,3})( [^[:cntrl:]]*)?$'
  [[ "$1" =~ $re ]] \
    || die "handover: that is not an SSH public key (ssh-ed25519 AAAA..., from the app). A private key is never needed."
  local k="${BASH_REMATCH[1]} ${BASH_REMATCH[3]}" tmp
  if command -v ssh-keygen >/dev/null 2>&1; then
    tmp="$(mktemp)"
    echo "$k" > "$tmp"
    ssh-keygen -l -f "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; die "handover: ssh-keygen does not read that key"; }
    rm -f "$tmp"
  fi
  echo "$k"
}

handover_keys() {   # $1 user, $2 home, $3 "TYPE BASE64" to put in, or "" to take out
  local d="$2/.ssh" f="$2/.ssh/authorized_keys" g tmp
  # the owner's own files: never followed through a link into root's
  [[ ! -L "$d" && ! -L "$f" ]] || die "handover: $d or its authorized_keys is a link; refusing to write through it"
  if [[ -z "$3" && ! -f "$f" ]]; then return 0; fi
  g="$(id -gn "$1")"
  if [[ ! -d "$d" ]]; then
    mkdir -p "$d"; chown "$1:$g" "$d"; chmod 0700 "$d"
  fi
  tmp="$(mktemp)"
  # every other line exactly as it was; the app's own line (by its mark) once
  if [[ -f "$f" ]]; then grep -v " ${HANDOVER_MARK}\$" "$f" > "$tmp" || true; fi
  [[ -z "$3" ]] || echo "restrict,command=\"${HANDOVER_GATE}\" $3 ${HANDOVER_MARK}" >> "$tmp"
  cat "$tmp" > "$f"
  rm -f "$tmp"
  chown "$1:$g" "$f"; chmod 0600 "$f"
}

handover_sudoers() {   # $1 user; prints a checked temp file beside SUDOERS_FILE, or dies
  local tmp
  # a name with a dot: sudo skips it in sudoers.d until it is moved in place
  tmp="$(mktemp "${SUDOERS_FILE}.XXXXXX")"
  cat > "$tmp" <<SUDO
# ConcordeVPN (concordevpn-server.sh handover): $1 may set the home-LAN allow
# list and read the status without a password - nothing else. Taken back by
# concordevpn-server.sh handover off.
Defaults!${CLI_PATH} !requiretty
$1 ALL=(root) NOPASSWD: ${CLI_PATH} allow-lan *, ${CLI_PATH} status
SUDO
  chmod 0440 "$tmp"
  if ! visudo -cf "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    die "handover: visudo does not accept the rule; nothing was changed"
  fi
  echo "$tmp"
}

write_handover_gate() {
cat > "$HANDOVER_GATE" <<'GATE'
#!/usr/bin/env bash
# The command the app's key is held to (authorized_keys command=, written by
# concordevpn-server.sh handover): the status, or the allow list, through
# sudo's rule for exactly these two. Anything else is refused.
CLI=/usr/local/bin/concordevpn
cmd="${SSH_ORIGINAL_COMMAND:-}"
if [[ "$cmd" == "sudo -n $CLI status" ]]; then
  exec sudo -n "$CLI" status
fi
if [[ "$cmd" =~ ^sudo\ -n\ /usr/local/bin/concordevpn\ allow-lan\ ([0-9.:,]+|none)$ ]]; then
  exec sudo -n "$CLI" allow-lan "${BASH_REMATCH[1]}"
fi
echo "this key runs 'concordevpn status' and 'concordevpn allow-lan' only" >&2
exit 1
GATE
chmod 0755 "$HANDOVER_GATE"
}

# this machine's own SSH on its home network, "ADDR:PORT[,...]", or nothing
# when it has no private address (as pi-setup.sh finds it)
own_lan_ssh() {
  local ip p out=""
  ip="$(ip -o -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)"
  [[ "$ip" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] || return 0
  for p in $(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un); do
    out="${out:+${out},}${ip}:${p}"
  done
  echo "${out:-${ip}:22}"
}

handover_off() {   # the key, the rule and the gate go; the allow list stays
  local user home
  user="$(cat "$HANDOVER_REC" 2>/dev/null || true)"
  user="${user:-${SUDO_USER:-}}"
  if [[ "$user" =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]]; then
    home="$(getent passwd "$user" | cut -d: -f6 || true)"
    [[ -z "$home" || ! -d "$home" ]] || handover_keys "$user" "$home" ""
  fi
  rm -f "$SUDOERS_FILE" "$HANDOVER_GATE" "$HANDOVER_REC"
  ok "handover taken back: the app's key and its sudo rule are gone${user:+ (from $user)}"
}

# ---------------------------------------------------------------- uninstall --
# our netplan file goes and netplan is told (see v6_accept_ra, which made it)
v6_ra_undo() {
  [[ -e "$NETPLAN_FILE" ]] || return 0
  rm -f "$NETPLAN_FILE"
  netplan generate >/dev/null 2>&1 || true
}
do_uninstall() {
  [[ $EUID -eq 0 ]] || die "must run as root"
  if [[ $ASSUME_YES -eq 0 ]]; then
    printf 'This removes the hysteria service, configs, certs and client files.\nType %sREMOVE%s to continue: ' "$B" "$R"
    read -r reply
    [[ "$reply" == "REMOVE" ]] || die "aborted"
  fi
  if [[ -e "$SUDOERS_FILE" || -e "$HANDOVER_REC" ]]; then handover_off; fi
  systemctl disable --now hysteria-server.service 2>/dev/null || true
  systemctl disable --now sing-box.service 2>/dev/null || true
  systemctl disable --now xray.service 2>/dev/null || true
  systemctl disable --now v23-porthop.service 2>/dev/null || true
  nft delete table inet v23hop 2>/dev/null || true
  systemctl disable --now v23-altport.service 2>/dev/null || true
  nft delete table inet v23alt 2>/dev/null || true
  if [[ -f "$NEXTDNS_DROPIN" || -e "$RESOLV_ORIG" || -L "$RESOLV_ORIG" ]]; then
    rm -f "$NEXTDNS_DROPIN"
    if [[ -e "$RESOLV_ORIG" || -L "$RESOLV_ORIG" ]]; then
      rm -f "$RESOLV_CONF" && cp -pP "$RESOLV_ORIG" "$RESOLV_CONF" && rm -f "$RESOLV_ORIG"
    fi
    systemctl restart systemd-resolved 2>/dev/null || true
  fi
  rm -f "$UNIT_FILE" "$NFT_UNIT" "$ALT_UNIT" "$SYSCTL_FILE" "$CLI_PATH" "$BIN_PATH"
  v6_ra_undo
  rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/xray.service
  rm -f /usr/local/bin/sing-box /usr/local/bin/xray
  rm -rf /etc/sing-box /var/lib/sing-box /usr/local/etc/xray /var/log/xray
  userdel xray 2>/dev/null || true
  rm -f /etc/systemd/journald.conf.d/99-v23.conf
  rm -f /etc/sysctl.d/98-concordevpn-recovery.conf /etc/apt/apt.conf.d/52concordevpn-reboot \
        /etc/fail2ban/jail.d/concordevpn.local /etc/fail2ban/fail2ban.d/concordevpn.local
  rm -f /etc/systemd/system/{hysteria-server,sing-box,xray}.service.d/10-concordevpn-restart.conf
  rm -rf "$CFG_DIR" "$V23_DIR" "$STATE_DIR" "$LIB_DIR"
  systemctl daemon-reload
  systemctl restart systemd-journald 2>/dev/null || true
  sysctl --system >/dev/null 2>&1 || true
  userdel "$SVC_USER" 2>/dev/null || true
  ok "concordevpn removed (the firewall, SSH settings and swap are left in place)"
  exit 0
}
[[ "$ACTION" == "uninstall" ]] && do_uninstall

# ------------------------------------------------- hysteria on UDP 3478 --
# The redirect lives in its own nft table and unit, apart from the hop
# range, so either can go without the other. Conntrack sends the replies
# back from ALT_PORT, so the client sees the port it wrote to (unlike a DO
# reserved IP, which rewrites the address and breaks QUIC).
altport_on() {    # $1: the Hysteria port to redirect to
  cat > "$ALT_NFT_FILE" <<NFT
#!/usr/sbin/nft -f
table inet v23alt {}
delete table inet v23alt
table inet v23alt {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport ${ALT_PORT} redirect to :$1
  }
}
NFT
  chmod 0644 "$ALT_NFT_FILE"
  cat > "$ALT_UNIT" <<UNIT
[Unit]
Description=ConcordeVPN — Hysteria on UDP ${ALT_PORT}
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${ALT_NFT_FILE}
ExecStop=/usr/sbin/nft delete table inet v23alt

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  # restart, not just enable: a re-run with another Hysteria port reloads it
  if systemctl enable v23-altport.service >/dev/null 2>&1 \
      && systemctl restart v23-altport.service >/dev/null 2>&1; then
    ok "Hysteria answers on UDP ${ALT_PORT} too"
  else
    warn "the UDP ${ALT_PORT} redirect failed to load; Hysteria stays on UDP $1 only"
    return 1
  fi
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "^Status: active"; then
    ufw allow "${ALT_PORT}/udp" >/dev/null 2>&1 || warn "ufw: could not allow ${ALT_PORT}/udp"
  fi
}

altport_off() {
  systemctl disable --now v23-altport.service >/dev/null 2>&1 || true
  nft delete table inet v23alt 2>/dev/null || true
  rm -f "$ALT_UNIT" "$ALT_NFT_FILE"
  systemctl daemon-reload
  if command -v ufw >/dev/null 2>&1; then
    ufw delete allow "${ALT_PORT}/udp" >/dev/null 2>&1 || true
  fi
  ok "Hysteria no longer answers on UDP ${ALT_PORT}"
}

do_zoom_port() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  [[ -r "$META_FILE" ]] || die "no ${META_FILE} — run './concordevpn-server.sh install' first"
  local hp
  hp="$(sed -n 's/^V23_PORT=//p' "$META_FILE" | head -1)"
  [[ "$hp" =~ ^[0-9]+$ ]] || die "no Hysteria port recorded in ${META_FILE}"
  [[ "$hp" != "$ALT_PORT" ]] || die "Hysteria already listens on ${ALT_PORT}"
  if (( ALT_ENABLED )); then
    say "Hysteria on UDP ${ALT_PORT} -> ${hp}"
    altport_on "$hp" || exit 1
    # this box's own firewall is open now; one in front of it is not (the
    # app's DigitalOcean firewall gained the rule only with a new server:
    # an older exit read "no answer on 3478" after this said ok)
    warn "a cloud firewall in front of this server must allow UDP ${ALT_PORT} too;"
    warn "for DigitalOcean's, connect DigitalOcean in the app (Settings > Servers > Create a server)."
  else
    altport_off
  fi
  exit 0
}
[[ "$ACTION" == "zoom-port" ]] && do_zoom_port

# ------------------------------------------------- kernel: UDP buffers --
# QUIC runs in userspace, so throughput is gated by UDP socket buffers and how
# fast the kernel can hand packets up. Stock buffers (~208 KB) are a hard wall.
#
# quic-go (Hysteria) asks for 7 MB each way and Hysteria's own page says
# 16 MB; without CAP_NET_ADMIN it gets no more than the max, so 32 MB leaves
# room (2026-10-24). All hop ports and 3478 share ONE listening socket. The
# defaults are for the relays carrying clients' own UDP.
#
# udp_mem is the ceiling on ALL UDP queues together, in PAGES (the kernel's
# ip-sysctl.rst). The figures before 2026-10-24 were ~102 GB on a 1 GB droplet:
# a UDP backlog could eat all its memory. Now the kernel's own boot-time
# formula (net/ipv4/udp.c) from this box's RAM, doubled: pressure at a quarter,
# three-eighths at most. Room for the listening socket's 14 MB (the kernel
# counts twice the 7 MB) many times over, and never the memory the three
# servers themselves run in.
quic_udp_mem() {    # "min pressure max" pages for this box (MEMINFO, page size)
  local kb pg p
  kb="$(awk '/^MemTotal:/ {print $2; exit}' "$MEMINFO" 2>/dev/null)"
  pg="$(getconf PAGESIZE 2>/dev/null || echo 4096)"
  [[ "$kb" =~ ^[0-9]+$ && "$pg" =~ ^[0-9]+$ && $pg -gt 0 ]] || return 1
  p=$(( kb * 1024 / pg ))
  (( p >= 4096 )) || return 1          # under 16 MB of RAM: not a reading
  echo "$(( p * 3 / 16 )) $(( p / 4 )) $(( p * 3 / 8 ))"
}

quic_sysctl_conf() {    # the file's text; $1: udp_mem ("": the kernel's own)
  cat <<SYSCTL
# v23 — QUIC / Hysteria 2 tuning (concordevpn-server.sh tune-net rewrites it)
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.core.netdev_max_backlog = 32768
net.core.somaxconn = 32768
net.core.default_qdisc = fq
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
${1:+net.ipv4.udp_mem = $1
}net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.ip_local_port_range = 10240 65000
fs.file-max = 1048576
SYSCTL
}

# Writes SYSCTL_FILE; 0 = it changed, 2 = it already said this, 1 = it could
# not be written (read-only /etc, a full disk, an immutable file). Called
# after `||`, so set -e is off in here: the write's own status is the
# answer, or tune-net said "set" over the old ~102 GB (review, 2026-10-24).
# With no RAM reading udp_mem is left out (the kernel's default, sane)
# rather than the buffers going unraised. Loading it is the caller's: the
# install loads every file, tune-net only this one.
write_quic_sysctl() {
  local um new
  um="$(quic_udp_mem)" || um=""
  new="$(quic_sysctl_conf "$um")"
  if [[ -r "$SYSCTL_FILE" && "$(cat "$SYSCTL_FILE")" == "$new" ]]; then
    return 2
  fi
  printf '%s\n' "$new" > "$SYSCTL_FILE" || return 1
  chmod 0644 "$SYSCTL_FILE" || return 1
}

# fq now, not from the next reboot (2.0 review, perf B6): default_qdisc only
# shapes queues made later, so the NIC kept fq_codel until a reboot and BBR
# paced without it. Re-made only where it is not fq already - at the root,
# or under a multiqueue NIC's mq, whose children take default_qdisc when the
# root is made again. A queue swap drops what is queued at that instant; TCP
# resends it. Best effort, never fatal.
fq_now() {
  command -v tc >/dev/null 2>&1 || return 0
  local nic q
  nic="$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}')"
  [[ -n "$nic" ]] || return 0
  q="$(tc qdisc show dev "$nic" 2>/dev/null)" || return 0
  if [[ "$q" == *"qdisc mq 0: root"* ]]; then
    [[ "$q" == *"qdisc fq_codel"* || "$q" == *"qdisc pfifo_fast"* ]] || return 0
    tc qdisc replace dev "$nic" root pfifo_fast >/dev/null 2>&1 \
      && tc qdisc replace dev "$nic" root mq >/dev/null 2>&1 \
      || { tc qdisc replace dev "$nic" root mq >/dev/null 2>&1; return 0; }
  elif [[ "$q" != *"qdisc fq 0: root"* ]]; then
    tc qdisc replace dev "$nic" root fq >/dev/null 2>&1 || return 0
  fi
  ok "fq queueing active on ${nic}"
}

# IPv6 egress: with forwarding on router adverts are ignored unless asked
# for, so a provider's SLAAC address (Vultr) never arrives and every v6 flow
# a phone sends into the tunnel dies here - the 2026-12-12 message stalls.
# Best-effort, never fatal; a server without v6 just stays v4.
# Only where netplan ALREADY has this interface as an ethernet and networkd
# runs it, so the one line joins that entry (RC audit 2026-12-22, server-1).
# Anywhere else - Wi-Fi, a bond, NetworkManager on a box at home - the file
# was a second definition with no DHCP, or one netplan refuses, and the box
# came back from its next reboot with no network. A file that did not take
# is removed again: left behind, it broke every later `netplan apply`. One
# from an earlier run goes first, so netplan is asked about the box's own
# settings and not about ours.
v6_accept_ra() {
  local nic have
  [[ -d "${NETPLAN_FILE%/*}" ]] || return 0
  v6_ra_undo
  nic="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
  [[ -n "$nic" ]] || return 0
  have="$(netplan get "ethernets.${nic}" 2>/dev/null)" || return 0
  [[ -n "$have" && "$have" != null ]] || return 0
  systemctl is-active --quiet systemd-networkd || return 0
  if printf '%s\n' "# concordevpn-server.sh: take router adverts though forwarding is on" \
       "network:" "  version: 2" "  ethernets:" "    ${nic}:" "      accept-ra: true" > "$NETPLAN_FILE" \
     && chmod 600 "$NETPLAN_FILE" && netplan generate >/dev/null 2>&1 && networkctl reload >/dev/null 2>&1; then
    ok "IPv6 router adverts accepted on ${nic}"
  else
    v6_ra_undo
    warn "could not set up IPv6 router adverts on ${nic}: the network settings are as they were"
  fi
}

do_tune_net() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  [[ -r "$META_FILE" ]] || die "no ${META_FILE} — run './concordevpn-server.sh install' first"
  local was um rc=0
  was="$(sysctl -n net.ipv4.udp_mem 2>/dev/null | tr -s ' \t' ' ')"
  um="$(quic_udp_mem)" || um=""
  write_quic_sysctl || rc=$?
  (( rc != 1 )) || die "could not write ${SYSCTL_FILE}: nothing changed (udp_mem ${was:-unknown})"
  [[ -n "$um" ]] || warn "could not read this server's memory from ${MEMINFO}: udp_mem not set"
  # this file alone: --system would load every other file in sysctl.d again
  sysctl -q -p "$SYSCTL_FILE" >/dev/null 2>&1 || warn "some sysctl keys rejected by this kernel"
  [[ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" == fq ]] && fq_now
  if (( rc == 2 )); then
    ok "UDP buffers already set${um:+ (udp_mem $um pages)}"
  else
    ok "UDP buffers set: socket buffers 32 MB${um:+, udp_mem ${was:-unknown} -> $um pages}"
  fi
  # takes effect at once: the limits are read per packet, and Hysteria's
  # socket already holds the 7 MB it asked for (the max did not change)
  exit 0
}
[[ "$ACTION" == "tune-net" ]] && do_tune_net

# ----------------------------------------------------- nextdns (server side)
# Hysteria, sing-box and Xray have no resolver of their own configured, so
# every name a client asks for is looked up by systemd-resolved: pointed at
# NextDNS over DNS-over-TLS, the profile's blocking applies to every device
# on the VPN - a phone whose VPN app sends names to the server included,
# which its own DNS setting never sees. The answers come from where the
# traffic exits, which is also what CDNs should see.
check_nextdns_id() {
  [[ "$1" =~ ^[a-z0-9]{4,16}$ ]] || die "a NextDNS ID is letters and digits, like abc123 (got '$1')"
}

nextdns_on() {    # $1: the profile ID
  # warn and return, never die: install's `nextdns_on ... || true` cannot
  # catch an exit, and a Pi or Debian box without resolved stopped the
  # install before its firewall and SSH hardening (review, 2026-10-23).
  # The `nextdns` action still fails hard (do_nextdns: || exit 1).
  if ! systemctl is-active --quiet systemd-resolved; then
    warn "systemd-resolved is not running here; NextDNS needs it (the DNS is left as it was)"
    return 1
  fi
  local old=""
  [[ -f "$NEXTDNS_DROPIN" ]] && old="$(cat "$NEXTDNS_DROPIN")"
  # systemd-resolved runs as its own user and reads this folder itself
  install -d -m 0755 "$(dirname "$NEXTDNS_DROPIN")"
  cat > "$NEXTDNS_DROPIN" <<RES
# ConcordeVPN: this server's lookups go through NextDNS (concordevpn-server.sh nextdns)
[Resolve]
DNS=45.90.28.0#$1.dns.nextdns.io
DNS=2a07:a8c0::#$1.dns.nextdns.io
DNS=45.90.30.0#$1.dns.nextdns.io
DNS=2a07:a8c1::#$1.dns.nextdns.io
DNSOverTLS=yes
Domains=~.
RES
  chmod 0644 "$NEXTDNS_DROPIN"
  systemctl daemon-reload 2>/dev/null || true
  systemctl restart systemd-resolved
  # programs must ask resolved: a resolv.conf naming other servers bypasses it
  local swapped=0
  if ! grep -q '^nameserver 127\.0\.0\.53' "$RESOLV_CONF" 2>/dev/null; then
    if [[ ! -e "$RESOLV_STUB" ]]; then
      if [[ -n "$old" ]]; then printf '%s\n' "$old" > "$NEXTDNS_DROPIN"; else rm -f "$NEXTDNS_DROPIN"; fi
      systemctl restart systemd-resolved
      warn "systemd-resolved has no local stub here ($RESOLV_STUB); nothing changed"
      return 1
    fi
    [[ -e "$RESOLV_ORIG" || -L "$RESOLV_ORIG" ]] || cp -pP "$RESOLV_CONF" "$RESOLV_ORIG"
    ln -sfn "$RESOLV_STUB" "$RESOLV_CONF"
    swapped=1
  fi
  resolvectl flush-caches 2>/dev/null || true
  # proved, not assumed: NextDNS's own test page says whether the lookup
  # reached the profile. A network that blocks DNS-over-TLS (853) would
  # leave the server unable to look anything up - so then it goes back.
  local st="" i
  for i in 1 2 3 4 5; do
    sleep 2
    # -L: the page answers with a redirect to a one-off subdomain, whose
    # lookup is the one it judges (without it: an empty 302, every time)
    st="$(curl -fsSL -m 8 https://test.nextdns.io 2>/dev/null | tr -d ' \t\n' \
          | sed -n 's/.*"status":"\([a-z]*\)".*/\1/p')"
    [[ "$st" == ok ]] && break
  done
  if [[ "$st" != ok ]]; then
    if [[ -n "$old" ]]; then printf '%s\n' "$old" > "$NEXTDNS_DROPIN"; else rm -f "$NEXTDNS_DROPIN"; fi
    (( swapped )) && resolv_restore
    systemctl restart systemd-resolved
    warn "NextDNS did not answer (status: ${st:-none}); the server's DNS is back as it was"
    return 1
  fi
  ok "this server looks names up through NextDNS (profile $1)"
}

resolv_restore() {   # the resolv.conf the server had before NextDNS
  if [[ -e "$RESOLV_ORIG" || -L "$RESOLV_ORIG" ]]; then
    rm -f "$RESOLV_CONF" && cp -pP "$RESOLV_ORIG" "$RESOLV_CONF" && rm -f "$RESOLV_ORIG"
  fi
}

nextdns_off() {
  if [[ -f "$NEXTDNS_DROPIN" || -e "$RESOLV_ORIG" || -L "$RESOLV_ORIG" ]]; then
    rm -f "$NEXTDNS_DROPIN"
    resolv_restore
    systemctl restart systemd-resolved
    resolvectl flush-caches 2>/dev/null || true
  fi
  ok "this server looks names up with its own provider's DNS again"
}

do_nextdns() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  [[ -n "$NEXTDNS_ID" ]] || die "usage: concordevpn-server.sh nextdns ID   (or: nextdns off)"
  if [[ "$NEXTDNS_ID" == off ]]; then
    nextdns_off
  else
    check_nextdns_id "$NEXTDNS_ID"
    say "NextDNS for this server's lookups"
    nextdns_on "$NEXTDNS_ID" || exit 1
  fi
  exit 0
}
[[ "$ACTION" == "nextdns" ]] && do_nextdns
[[ -z "$NEXTDNS_ID" ]] || check_nextdns_id "$NEXTDNS_ID"

# ------------------------------------------------- vless + reality (TCP) --
# The third transport, and the only one that survives ACTIVE probing.
# Trojan and REALITY both look like TLS on TCP, but a prober that connects
# to the Trojan port gets a real TLS server presenting a self-signed cert
# for a site it does not actually host — one connection confirms it.
# REALITY answers an unauthenticated prober by relaying the handshake to
# the GENUINE ${REALITY_SNI}, certificate and all, so there is nothing to
# confirm; only a client holding the x25519 public key + shortId is let in.
#
# PORT: 443/tcp is already Trojan's and a TCP port cannot be shared, so
# REALITY listens on ${REALITY_PORT}. That is the one thing weaker than a
# textbook REALITY deployment (xray warns so at startup; it matters in
# China). For REALITY on 443, reinstall with --port 8443 --reality-port 443,
# which swaps them, and re-copy the client config because Trojan moves.
# Validate the REALITY port before anything is written. Called from BOTH the
# preflight and the standalone `reality` path — which exits long before
# preflight runs, and is the path most likely to be handed 443, since it is
# the SAFE way to touch a live box. $1 is the port trojan/hysteria hold (the
# CLI default on install, the recorded V23_PORT when adding to a live box).
validate_reality_port() {
  local busy="${1:-$PORT}"
  [[ "$REALITY_PORT" =~ ^[0-9]+$ ]] && (( REALITY_PORT >= 1 && REALITY_PORT <= 65535 )) \
    || die "--reality-port must be a port number, got '${REALITY_PORT}'"
  if [[ -n "$busy" ]] && (( REALITY_PORT == busy )); then
    die "--reality-port ${REALITY_PORT} collides with tcp/${busy}, which trojan
   already holds. To put reality on 443, move the others first:
     ./concordevpn-server.sh install --port 8443 --reality-port 443
   (that is a full reinstall — it rotates every password, so re-copy configs)"
  fi
}

# Open the REALITY port. The standalone `reality` path exits long before the
# main firewall section, so without this the subcommand would report success
# on a box where ufw silently drops every packet to 8443 — and the symptom
# (fallback quietly staying on trojan) looks exactly like a client-side key
# mistake. Only ever ADDS a rule; never enables ufw, never touches the rest.
open_reality_port() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "^Status: active"; then
    ufw allow "${REALITY_PORT}/tcp" >/dev/null 2>&1 || true
    ufw reload >/dev/null 2>&1 || true
    ok "ufw: opened TCP ${REALITY_PORT}"
  else
    warn "ufw inactive — if this droplet uses a DigitalOcean Cloud Firewall,"
    warn "add an inbound rule for TCP ${REALITY_PORT} or reality cannot be reached."
  fi
}

# Rewrite just the REALITY keys in v23.env, leaving every other line alone.
# (write_meta rebuilds the file wholesale from shell vars — wrong here.)
meta_set_reality() {
  [[ -f "$META_FILE" ]] || return 0
  local tmp; tmp="$(mktemp)"
  grep -vE '^V23_(VLESS_UUID|REALITY_PBK|REALITY_SID|REALITY_SNI|REALITY_PORT)=' \
    "$META_FILE" > "$tmp" 2>/dev/null || true
  cat >> "$tmp" <<METAR
V23_VLESS_UUID=${VLESS_UUID}
V23_REALITY_PBK=${REALITY_PUB}
V23_REALITY_SID=${REALITY_SID}
V23_REALITY_SNI=${REALITY_SNI}
V23_REALITY_PORT=${REALITY_PORT}
METAR
  install -m 0600 "$tmp" "$META_FILE"
  rm -f "$tmp"
}

# A download is installed only if it is the exact file that was pinned
# (2.0 audit, security 5): SHA-256 of each release asset, measured 2026-12-02
# (Xray's match its published .dgst files). Bump them with the version.
sha_ok() {   # sha_ok FILE EXPECTED
  local got
  got="$(sha256sum "$1" 2>/dev/null | awk '{print $1}')"
  [[ -n "$got" && "$got" == "$2" ]]
}
XRAY_SHA_64="23cd9af937744d97776ee35ecad4972cf4b2109d1e0fe6be9930467608f7c8ae"
XRAY_SHA_arm64_v8a="4d30283ae614e3057f730f67cd088a42be6fdf91f8639d82cb69e48cde80413c"
SB_SHA_amd64="e37c312859dfa84cba148f41072ff6369f08361ae91d622dc1fd3aab49611a8d"
SB_SHA_arm64="d587fb00bdc3c044227f35d15d154f271bc75108475091eda2542e4b82bb2949"
# Hysteria's too (review 2026-12-09, S9): hashes.txt from the same release
# only proved the download matched whatever that release page said.
# From app/v2.10.0's hashes.txt (build/hysteria-linux-amd64, -arm64), 2026-12-09.
HY_SHA_amd64="04f7804159ef1d798de12a817d73aab4b9040ebe45fc62e223000c5c59e987fe"
HY_SHA_arm64="8995b33085f7b07769955e23c1c53468064ebf6c408b1d7b663044556898426a"

# The three proxies, each fetched and checked against its pin before it is
# installed - by install, by reality, and by upgrade.
fetch_hysteria() {
  local arch want tmp
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
  want="HY_SHA_${arch}"; want="${HY_SHA_ARG:-${!want}}"
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "${tmp}/hysteria" \
      "https://github.com/${REPO}/releases/download/${HY_VERSION//\//%2F}/hysteria-linux-${arch}" \
    || { rm -rf "$tmp"; die "download failed: Hysteria ${HY_VERSION} (${arch})"; }
  sha_ok "${tmp}/hysteria" "$want" \
    || { rm -rf "$tmp"; die "Hysteria ${HY_VERSION} does not match its pinned checksum - refusing to install"; }
  install -m 0755 "${tmp}/hysteria" "$BIN_PATH"
  rm -rf "$tmp"
  ok "hysteria ${HY_VERSION} installed, sha256 ${want:0:16}… verified"
}
fetch_singbox() {
  local arch want tmp tgz
  arch="amd64"; [[ "$(uname -m)" == "aarch64" ]] && arch="arm64"
  tgz="sing-box-${SB_VER}-linux-${arch}.tar.gz"
  want="SB_SHA_${arch}"
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "${tmp}/${tgz}" "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/${tgz}" \
    || { rm -rf "$tmp"; die "could not download sing-box ${SB_VER}"; }
  sha_ok "${tmp}/${tgz}" "${!want}" \
    || { rm -rf "$tmp"; die "sing-box ${SB_VER} does not match its pinned checksum - refusing to install"; }
  tar -xzf "${tmp}/${tgz}" -C "$tmp"
  install -m 0755 "${tmp}"/sing-box-*/sing-box /usr/local/bin/sing-box
  rm -rf "$tmp"
  ok "sing-box $(/usr/local/bin/sing-box version | head -1 | awk '{print $3}') installed"
}
singbox_dirs() {
  install -d -m 0750 -o root -g "$SVC_USER" /etc/sing-box
  install -d -m 0750 -o "$SVC_USER" -g "$SVC_USER" /var/lib/sing-box
}
# sing-box runs as the hysteria user (review 2026-12-09, S10), not root: that
# group already reads the shared cert and key (0640), and the ambient
# capability binds :443. The route rules in its config are what stop it being
# an open relay into the VPC; the hardening is the xray unit's. The caller
# reloads systemd.
write_singbox_unit() {
  singbox_dirs
  # the Trojan password is in here: root writes it, the service's group reads it
  chown root:"$SVC_USER" /etc/sing-box/config.json
  chmod 0640 /etc/sing-box/config.json
  cat > /etc/systemd/system/sing-box.service <<SBUNIT
[Unit]
Description=ConcordeVPN — Trojan/TLS (TCP transport)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
WorkingDirectory=/var/lib/sing-box
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ReadWritePaths=/var/lib/sing-box
DevicePolicy=closed

[Install]
WantedBy=multi-user.target
SBUNIT
}
fetch_xray() {
  local arch want tmp geo
  arch="64"; [[ "$(uname -m)" == "aarch64" ]] && arch="arm64-v8a"
  want="XRAY_SHA_${arch//-/_}"
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "${tmp}/xray.zip" \
      "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER}/Xray-linux-${arch}.zip" \
    || { rm -rf "$tmp"; die "could not download Xray-core ${XRAY_VER}"; }
  sha_ok "${tmp}/xray.zip" "${!want}" \
    || { rm -rf "$tmp"; die "Xray-core ${XRAY_VER} does not match its pinned checksum - refusing to install"; }
  command -v unzip >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq unzip; }
  unzip -oq "${tmp}/xray.zip" -d "${tmp}"
  install -m 0755 "${tmp}/xray" /usr/local/bin/xray
  install -d -m 0755 /usr/local/share/xray
  for geo in geoip.dat geosite.dat; do
    if [[ -f "${tmp}/${geo}" ]]; then install -m 0644 "${tmp}/${geo}" /usr/local/share/xray/; fi
  done
  rm -rf "$tmp"
  ok "xray $(/usr/local/bin/xray version | head -1 | awk '{print $2}') installed"
}

# Xray's ACCESS log is apart from "loglevel" and on unless told "none": every
# REALITY connection wrote the client's address and where it went to the
# journal (RC audit 2026-12-22, server-3). install_reality writes it off;
# this turns it off in a config written before that - that key only, still
# strict JSON (do_reality reads it back), and xray tests the result before
# it replaces the live file. The caller restarts xray.
# The copy is NAMED config.json: xray reads a file's format from its ending,
# so a bare mktemp name failed the test every time and the log stayed on.
xray_access_off() {
  local cfg=/usr/local/etc/xray/config.json dir tmp rc=0
  [[ -f "$cfg" ]] || return 0
  dir="$(mktemp -d)"; tmp="${dir}/config.json"
  python3 - "$cfg" "$tmp" <<'PYLOG' || rc=$?
import json, sys
c = json.load(open(sys.argv[1]))
log = c.setdefault("log", {})
if log.get("access") == "none":
    sys.exit(3)
log["access"] = "none"
open(sys.argv[2], "w").write(json.dumps(c, indent=2) + "\n")
PYLOG
  if (( rc == 0 )) && /usr/local/bin/xray run -test -config "$tmp" >/dev/null 2>&1 \
       && install -m 0640 -o root -g xray "$tmp" "$cfg"; then
    ok "Xray's connection log is off (it named each client's address and where it went)"
  elif (( rc != 3 )); then
    warn "could not turn Xray's connection log off: ${cfg} is as it was"
  fi
  rm -rf "$dir"
}

# The journal: in memory only, kept about an hour. MaxRetentionSec alone never
# did that (RC audit 2026-12-22, server-4): it removes only files journald
# has closed, and the open one was closed at ~4 MB or after a month - so
# lines naming addresses (sshd's, a proxy's errors) stayed for days or weeks
# under "1h retention". MaxFileSec closes it hourly; the rotate drops what is
# older now. Logs already on disk from before are the owner's and stay.
journal_short() {
  install -d -m 0755 /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/99-v23.conf <<'JRN'
# v23: RAM-only logs, short retention — nothing durable to hand over.
[Journal]
Storage=volatile
RuntimeMaxUse=32M
MaxRetentionSec=1h
MaxFileSec=1h
ForwardToSyslog=no
JRN
  systemctl restart systemd-journald >/dev/null 2>&1 || warn "journald restart failed"
  journalctl --rotate >/dev/null 2>&1 || true
  ok "the journal is kept in memory, about an hour (logs written to disk before now are left in /var/log)"
}

# fail2ban's own log and ban list stay in memory too (RC audit 2026-12-22,
# server-5): its defaults wrote every address that failed a login to
# /var/log/fail2ban.log and a database, the one place this install kept
# addresses on disk. Restarts fail2ban, then removes what it wrote before.
# With the list in memory a repeat offender's longer ban starts over when
# fail2ban restarts.
f2b_no_disk() {
  install -d -m 0755 /etc/fail2ban/fail2ban.d
  printf '%s\n' '[DEFAULT]' 'logtarget = SYSTEMD-JOURNAL' 'dbfile = :memory:' \
    > /etc/fail2ban/fail2ban.d/concordevpn.local
  systemctl restart fail2ban >/dev/null 2>&1 || true
  rm -f /var/log/fail2ban.log* /var/lib/fail2ban/fail2ban.sqlite3
}

# `upgrade` (review 2026-12-09, S10): a server installed once kept the
# proxies it was installed with for good. This fetches the three pinned
# binaries again (whichever this server runs), checks each against its pin,
# and restarts them. No key, password or certificate is touched, and of the
# configs only Xray's log setting (xray_access_off); the journal's and
# fail2ban's log settings are brought to this version's (journal_short,
# f2b_no_disk).
# The concordevpn command and its helpers are written again as well: a home
# server the app was handed runs the installed command for good, and would
# never get a fix to it (RC audit 2026-12-22, server-2). Called below
# write_cli for that.
do_upgrade() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  [[ -r "$META_FILE" ]] || die "no ConcordeVPN server here (${META_FILE} is missing) - nothing to upgrade"
  say "Upgrading the proxies to this script's pinned versions (keys and passwords stay as they are)"
  local units=(hysteria-server) u bad=0
  fetch_hysteria
  if [[ -x /usr/local/bin/sing-box && -f /etc/systemd/system/sing-box.service && -f /etc/sing-box/config.json ]]; then
    fetch_singbox
    # a server installed before 2026-12-09 ran sing-box as root: its unit and
    # file modes are brought to this version's (the config itself is not touched)
    write_singbox_unit
    units+=(sing-box)
  fi
  if [[ -x /usr/local/bin/xray && -f /etc/systemd/system/xray.service ]]; then fetch_xray; xray_access_off; units+=(xray); fi
  install -d -m 0755 "$LIB_DIR"
  write_genlan; write_genserver; write_cli
  journal_short
  if [[ -f /etc/fail2ban/jail.d/concordevpn.local ]]; then
    f2b_no_disk
    ok "fail2ban keeps its log and ban list in memory"
  fi
  systemctl daemon-reload
  # the session may ride one of these: its hang-up must not stop the others
  # being restarted (the first line printed afterwards then ends this)
  trap '' HUP PIPE
  for u in "${units[@]}"; do systemctl restart "$u.service" >/dev/null 2>&1 || true; done
  sleep 2
  for u in "${units[@]}"; do
    if systemctl is-active --quiet "$u.service"; then
      ok "$u running"
    else
      journalctl -u "$u.service" -n 20 --no-pager || true
      warn "$u did not come back after the upgrade (log above)"
      bad=1
    fi
  done
  (( bad == 0 )) || die "the upgrade finished, but a service is down"
  ok "upgraded: Hysteria ${HY_VERSION}, sing-box ${SB_VER}, Xray ${XRAY_VER} (where installed)"
  exit 0
}

# `trojan-mux [off]` (perf review 2026-12-10, item 4): Trojan accepts
# multiplexed connections - one TLS connection carries many streams, so a
# new connection from the Mac costs one round trip instead of three (a lab
# with a 50 ms round trip: 134 ms -> 55 ms a request). Plain Trojan clients
# keep working; nothing else is touched. The Mac multiplexes only once this
# server's V23_TROJAN_MUX reads on (concordevpn show).
#
# `anytls [off]` (raced 2026-12-26): AnyTLS beside Trojan, same sing-box and
# certificate, its own TCP port and password (made once, kept over a second
# run). It reuses its TLS connections: through a busy line a new connection
# took 41-90 ms where Trojan's took 300-358. The Mac gets the line once the
# two V23_ANYTLS keys are in its server keys.
ANYTLS_PORT=8444
do_sb_edit() {   # $1 trojan-mux | anytls, $2 on | off
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  [[ -r "$META_FILE" ]] || die "no ConcordeVPN server here (${META_FILE} is missing)"
  local cfg=/etc/sing-box/config.json tmp pw="" keys="V23_TROJAN_MUX=$2" cli=/usr/local/bin/concordevpn
  [[ -f "$cfg" ]] || die "no Trojan on this server (${cfg} is missing)"
  if [[ $1 == anytls ]]; then
    keys=""
    if [[ $2 == on ]]; then
      pw="$(sed -n 's/^V23_ANYTLS_PW=//p' "$META_FILE")"
      [[ -n "$pw" ]] || pw="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
      [[ -z "$(ss -H -lntp "sport = :$ANYTLS_PORT" 2>/dev/null | grep -v sing-box)" ]] \
        || die "TCP $ANYTLS_PORT is taken by another program; nothing changed"
      keys="V23_ANYTLS_PW=$pw"$'\n'"V23_ANYTLS_PORT=$ANYTLS_PORT"
    fi
  fi
  tmp="$(mktemp)"
  V23_WANT="$1 $2" V23_APW="$pw" python3 - "$cfg" "$tmp" "$ANYTLS_PORT" <<'PYMUX' || { rm -f "$tmp"; die "could not edit ${cfg}"; }
import json, os, sys
src, dst, port = sys.argv[1:]
c = json.load(open(src))
what, want = os.environ["V23_WANT"].split()
ibs = c.get("inbounds", [])
trojan = [ib for ib in ibs if ib.get("type") == "trojan"]
if not trojan:
    sys.exit("no trojan inbound")
if what == "anytls":
    c["inbounds"] = [ib for ib in ibs if ib.get("tag") != "anytls-in"]
    if want == "on":
        c["inbounds"].append({"type": "anytls", "tag": "anytls-in", "listen": "::", "listen_port": int(port),
                              "users": [{"name": "v23", "password": os.environ["V23_APW"]}], "tls": trojan[0]["tls"]})
else:
    for ib in trojan:
        if want == "on":
            ib["multiplex"] = {"enabled": True}
        else:
            ib.pop("multiplex", None)
json.dump(c, open(dst, "w"), indent=2)
PYMUX
  /usr/local/bin/sing-box check -c "$tmp" || { rm -f "$tmp"; die "sing-box refused the edited config; nothing changed"; }
  install -m 0640 -o root -g "$SVC_USER" "$tmp" "$cfg"
  rm -f "$tmp"
  # recorded BEFORE the restart: a session riding Trojan ends there, and
  # `show` then said off for a server that multiplexed
  tmp="$(mktemp)"
  if [[ $1 == anytls ]]; then
    grep -v '^V23_ANYTLS_' "$META_FILE" > "$tmp" || true
    if command -v ufw >/dev/null 2>&1; then
      if [[ $2 == off ]]; then ufw delete allow "$ANYTLS_PORT/tcp" >/dev/null 2>&1 || true
      elif ufw status 2>/dev/null | grep -q "^Status: active"; then
        ufw allow "$ANYTLS_PORT/tcp" >/dev/null 2>&1 || warn "ufw: could not open TCP $ANYTLS_PORT"
      fi
    fi
    # an older `concordevpn show` learns to print the two keys
    if [[ -f $cli ]] && ! grep -q V23_ANYTLS_PW $cli; then
      sed -i 's|^V23_TROJAN_MUX=${V23_TROJAN_MUX:-off}$|&\n${V23_ANYTLS_PW:+V23_ANYTLS_PW=${V23_ANYTLS_PW}}\n${V23_ANYTLS_PW:+V23_ANYTLS_PORT=${V23_ANYTLS_PORT:-8444}}|' $cli
    fi
  else
    grep -v '^V23_TROJAN_MUX=' "$META_FILE" > "$tmp" || true
  fi
  [[ -z "$keys" ]] || echo "$keys" >> "$tmp"
  install -m 0600 "$tmp" "$META_FILE"
  rm -f "$tmp"
  trap '' HUP PIPE
  systemctl restart sing-box.service >/dev/null 2>&1 || true
  sleep 2
  systemctl is-active --quiet sing-box.service || { journalctl -u sing-box.service -n 20 --no-pager || true; die "sing-box did not come back (log above)"; }
  if [[ $1 == anytls ]]; then
    ok "AnyTLS $2 (TCP $ANYTLS_PORT; open it in a cloud firewall or router too, if one guards this server)"
    echo "The Mac's server keys need this server's V23_ANYTLS lines (concordevpn show), then Reinstall."
  else
    ok "Trojan multiplexing $2"
    echo "$keys"
    echo "Add that line to the Mac's server keys (suffixed for a second exit), then Reinstall."
  fi
  exit 0
}
[[ "$ACTION" == "trojan-mux" ]] && do_sb_edit trojan-mux "$([[ ${TROJAN_MUX_ON:-1} -eq 1 ]] && echo on || echo off)"
[[ "$ACTION" == "anytls" ]] && do_sb_edit anytls "$([[ ${ANYTLS_ON:-1} -eq 1 ]] && echo on || echo off)"

install_reality() {
  say "Installing Xray-core ${XRAY_VER} (VLESS/REALITY TCP ${REALITY_PORT})"
  fetch_xray

  # Keys. `xray x25519` renamed its output labels between releases — it used
  # to print "Private key:"/"Public key:" and on 26.3.27 prints
  # "PrivateKey:"/"Password (PublicKey):" — so match on the WORD, never on a
  # fixed line number. (Both forms verified against the real binary.)
  [[ -n "$VLESS_UUID" ]] || VLESS_UUID="$(/usr/local/bin/xray uuid)"
  # ONLY the private key decides whether to generate. It used to be
  # "-z PRIV || -z PUB", which meant a failed public-key DERIVATION threw away
  # a perfectly good recovered private key and minted a new identity — after
  # do_reality had already printed "clients keep working". Every client in the
  # field would have stopped authenticating, silently. Never regenerate on the
  # strength of the half we can always recompute.
  if [[ -z "$REALITY_PRIV" ]]; then
    XR_KEYS="$(/usr/local/bin/xray x25519)"
    REALITY_PRIV="$(printf '%s\n' "$XR_KEYS" | grep -iE 'private' | head -1 | sed 's/.*: *//')"
    REALITY_PUB="$(printf '%s\n' "$XR_KEYS" | grep -iE 'password|public' | head -1 | sed 's/.*: *//')"
  elif [[ -z "$REALITY_PUB" ]]; then
    # have the private half, missing the public one: derive, and FAIL LOUDLY
    # rather than quietly rotating the identity out from under the clients
    REALITY_PUB="$(/usr/local/bin/xray x25519 -i "$REALITY_PRIV" \
      | grep -iE 'password|public' | head -1 | sed 's/.*: *//')" || true
    [[ -n "$REALITY_PUB" ]] || die \
      "recovered the reality private key but could not derive its public half.
   Refusing to continue: generating a new keypair here would silently cut off
   every client already provisioned. Check 'xray x25519 -i <key>' by hand."
  fi
  [[ -n "$REALITY_PRIV" && -n "$REALITY_PUB" ]] \
    || die "could not parse 'xray x25519' output — check the format and this parser"

  # Reachability is necessary but NOWHERE NEAR sufficient — www.microsoft.com
  # passes this and still fails as a dest. The self-test after startup is the
  # check that actually matters; this one just gives a clearer early message.
  if ! curl -fsS --max-time 8 -o /dev/null "https://${REALITY_SNI}/" 2>/dev/null; then
    warn "cannot reach https://${REALITY_SNI} from this droplet — REALITY needs"
    warn "to relay probers there, so pick a --reality-sni this box can fetch."
  fi

  id xray >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin xray
  install -d -m 0755 /usr/local/etc/xray   # the xray user reaches its config through it
  # `reality --reality-sni X` on a LIVE box: keep the working config until the
  # new one has carried a request. Without this a dest that failed the
  # self-test stayed in force - xray accepting only the new name, v23.env
  # still naming the old one, and every client already set up refused with
  # "server name mismatch" until the owner undid it by hand. Only the
  # standalone path rolls back: in an install the old file belongs to the
  # identity being replaced. cp -p keeps root:xray 0640 (the private key).
  XR_BAK=""
  if [[ "$ACTION" == reality && -f /usr/local/etc/xray/config.json ]]; then
    XR_BAK=/usr/local/etc/xray/config.json.pre-change
    cp -p /usr/local/etc/xray/config.json "$XR_BAK"
  fi
  # CONTAINMENT, explained here rather than inside the file: the routing rule
  # below is what stops this exit being an open relay into the VPC, and it has
  # to hold for HOSTNAMES, not just bare IPs.
  #   * sniffing with routeOnly:true feeds the sniffed name to the ROUTER
  #     without rewriting the connection's destination. WITHOUT routeOnly the
  #     sniffed name REPLACES the IP target, so an ip: rule only ever matches
  #     literals.
  #   * domainStrategy IPIfNonMatch makes the router resolve a name that
  #     matched no domain rule, then re-test the ip: rules against the answer.
  # Together: http://<name-that-resolves-to-169.254.169.254>/ is blocked
  # instead of reaching DigitalOcean's metadata service, which serves droplet
  # credentials over plain HTTP to anything that can open a socket. Under the
  # AsIs + no-routeOnly pair this replaced, it was reachable.
  #
  # This stays a shell comment ON PURPOSE. Xray tolerates // comments in its
  # config, but do_reality recovers the existing identity with python's
  # json.load, which does NOT — writing the rationale into the file made key
  # recovery throw, which silently rotated the keypair and cut off every
  # client. Keep /usr/local/etc/xray/config.json strict JSON.
  #
  # policy uplinkOnly 0: when the far end closes, Xray by default keeps the
  # client's connection open one more second. A reply that ENDS by closing
  # (no Content-Length: IPTV) therefore finished a second late (2026-11-17).
  # At 0 it ends when it ends: tools/uplink-lab.py, 5,000 such transfers,
  # none short or wrong (2026-12-25). downlinkOnly is left alone.
  cat > /usr/local/etc/xray/config.json <<XRCFG
{
  "log": { "access": "none", "loglevel": "warning", "dnsLog": false },
  "policy": { "levels": { "0": { "uplinkOnly": 0 } } },
  "inbounds": [
    {
      "tag": "vless-reality",
      "listen": "::",
      "port": ${REALITY_PORT},
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "${VLESS_UUID}", "flow": "xtls-rprx-vision" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${REALITY_SNI}:443",
          "xver": 0,
          "serverNames": [ "${REALITY_SNI}" ],
          "privateKey": "${REALITY_PRIV}",
          "shortIds": [ "${REALITY_SID}" ]
        }
      },
      "sniffing": { "enabled": true, "destOverride": [ "http", "tls", "quic" ],
                    "routeOnly": true }
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field",
        "ip": [ "geoip:private", "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10" ],
        "outboundTag": "block" },
      { "type": "field", "protocol": [ "bittorrent" ], "outboundTag": "block" }
    ]
  }
}
XRCFG
  apply_lan_rules   # --allow-lan rules, ahead of the private block (none by default)
  # The private key lives in here, so nobody but the service may read it.
  chown root:xray /usr/local/etc/xray/config.json
  chmod 0640 /usr/local/etc/xray/config.json

  # Runs as its own user, not root: there is no shared cert to read. The
  # ambient capability is what lets --reality-port 443 actually work — an
  # unprivileged process cannot bind below 1024, and without this the
  # documented "promote REALITY to 443" swap would die at the is-active
  # check with Trojan already moved off 443, leaving BOTH TCP transports
  # down. Harmless on 8443; the bounding set keeps it to that one capability.
  cat > /etc/systemd/system/xray.service <<XRUNIT
[Unit]
Description=ConcordeVPN — VLESS/XTLS-Vision/REALITY (Xray-core)
Documentation=https://xtls.github.io/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=xray
Group=xray
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
DevicePolicy=closed

[Install]
WantedBy=multi-user.target
XRUNIT
  systemctl daemon-reload
  systemctl enable xray.service >/dev/null 2>&1
  # RESTART, not just enable --now: on a box where xray is already running
  # (every re-run of this subcommand) "enable --now" is a no-op, so a changed
  # dest or port silently keeps serving the OLD config. That is exactly how a
  # config change appeared to succeed while every client got "server name
  # mismatch" — caught by the self-test below.
  systemctl restart xray.service >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet xray.service; then
    ok "xray running (VLESS/REALITY) on TCP/${REALITY_PORT}, borrowing ${REALITY_SNI}"
    # PROVE IT CARRIES TRAFFIC. "xray is active" means only that the process
    # started; a dest that cannot serve as a REALITY target still listens
    # happily and rejects every real client with "handshake did not complete
    # successfully". That is exactly what shipped once — www.microsoft.com is
    # reachable, does TLS 1.3 + h2, and is still unusable here. So: stand up a
    # throwaway client against our own port and push one request through it.
    say "Self-test: pushing a request through REALITY"
    XR_PUB_TEST="$(/usr/local/bin/xray x25519 -i "$REALITY_PRIV" \
      | grep -iE 'password|public' | head -1 | sed 's/.*: *//')"
    XR_TDIR="$(mktemp -d)"
    cat > "${XR_TDIR}/c.json" <<XRTEST
{ "log": {"loglevel": "warning"},
  "inbounds": [{"port": 10891, "listen": "127.0.0.1", "protocol": "socks",
                "settings": {"udp": false}}],
  "outbounds": [{"protocol": "vless",
    "settings": {"vnext": [{"address": "127.0.0.1", "port": ${REALITY_PORT},
      "users": [{"id": "${VLESS_UUID}", "encryption": "none",
                 "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {"network": "tcp", "security": "reality",
      "realitySettings": {"serverName": "${REALITY_SNI}", "fingerprint": "chrome",
        "publicKey": "${XR_PUB_TEST}", "shortId": "${REALITY_SID}"}}}] }
XRTEST
    /usr/local/bin/xray run -c "${XR_TDIR}/c.json" >"${XR_TDIR}/c.log" 2>&1 &
    XR_TPID=$!
    sleep 3
    XR_SEEN="$(curl -s --socks5-hostname 127.0.0.1:10891 --max-time 20 \
      https://api.ipify.org 2>/dev/null || true)"
    # a second, unrelated endpoint: an ipify outage alone must not fail the
    # test (and, on a live box, roll back a dest that actually works)
    [[ -n "$XR_SEEN" ]] || XR_SEEN="$(curl -s --socks5-hostname 127.0.0.1:10891 --max-time 20 \
      https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true)"
    kill "$XR_TPID" 2>/dev/null || true
    rm -rf "$XR_TDIR"
    if [[ -n "$XR_SEEN" ]]; then
      ok "self-test passed — reality carried traffic, exit ${XR_SEEN}"
      [[ -z "$XR_BAK" ]] || rm -f "$XR_BAK"
    else
      warn "xray is running but REALITY did not carry a test request."
      warn "Almost always the borrowed site: it must complete a TLS 1.3"
      warn "handshake the way REALITY relays it. Reachable is NOT enough —"
      warn "www.microsoft.com passes a curl and still fails as a dest."
      warn "Known-good: dl.google.com, addons.mozilla.org."
      xr_restore_or_die "REALITY did not carry a test request with ${REALITY_SNI}"
    fi
    # The uuid and public key only exist once xray has run, long after the
    # first write_meta. Update ONLY those keys — write_meta rebuilds the whole
    # file from shell variables, which in the standalone `reality` path are
    # empty, so calling it here would blank the hysteria and trojan passwords.
    meta_set_reality
  else
    journalctl -u xray.service -n 30 --no-pager || true
    xr_restore_or_die "xray failed to start (log above)"
  fi
}

# The end of a failed install_reality. On a live box (`reality`) the previous
# config goes back and xray is restarted on it, so clients keep the REALITY
# they had; in an install there is nothing to go back to, and the way on is
# the INSTALL again - `reality` would bring xray up but never the firewall,
# key-only SSH, updates or the concordevpn command, which come after it.
xr_restore_or_die() {
  if [[ -n "${XR_BAK:-}" && -f "$XR_BAK" ]]; then
    mv -f "$XR_BAK" /usr/local/etc/xray/config.json
    systemctl restart xray.service >/dev/null 2>&1 || true
    sleep 2
    if systemctl is-active --quiet xray.service; then
      die "$1. The previous REALITY settings were put back and are serving again; clients are unaffected. Known-good dests: dl.google.com, addons.mozilla.org."
    fi
    die "$1. The previous REALITY settings were put back, but xray did not start on them either - check: journalctl -u xray.service"
  fi
  if [[ "$ACTION" == install ]]; then
    die "$1. The install stopped part-way and no client has its passwords yet: run the same install again (add --reality-sni dl.google.com if the borrowed site was the problem)."
  fi
  die "$1. Re-run with:  ./concordevpn-server.sh reality --reality-sni dl.google.com"
}

# Adding REALITY to a server that is ALREADY RUNNING. This exists because
# `install` is not safe to re-run on a live box: it generates fresh hysteria,
# obfs and trojan passwords (it never reads the existing v23.env back), so it
# would silently rotate every credential and cut off every client. This path
# touches nothing but Xray.
do_reality() {
  [[ $EUID -eq 0 ]] || die "must run as root"
  [[ -r "$META_FILE" ]] || die "no ${META_FILE} — run './concordevpn-server.sh install' first"
  # on a half-built box this would bring xray up and leave the firewall, SSH
  # and the concordevpn command missing behind a success message
  install_unfinished && die "the install on this server stopped part-way. Run the same './concordevpn-server.sh install ...' again: no client has its passwords yet."
  # Reuse what is already provisioned: re-running must not invalidate clients.
  # An UNREADABLE config here is the dangerous case, not the harmless one — a
  # config we cannot parse looks identical to "no config", and falling through
  # would mint a new identity and cut off every client. So: parse failures are
  # reported and refused, never swallowed. (Tolerating // comments because
  # xray does is exactly how this went wrong once already.)
  REALITY_RECOVERED=0
  if [[ -e /usr/local/etc/xray/config.json ]]; then
    XR_REC="$(python3 - <<'PYX'
import json, re, sys
p = "/usr/local/etc/xray/config.json"
try:
    raw = open(p).read()
except Exception as exc:
    sys.exit("cannot read %s: %s" % (p, exc))
try:
    c = json.loads(raw)
except Exception:
    # be liberal about what we accept back: strip // and /* */ comments,
    # which xray tolerates and earlier builds of this script wrote
    stripped = re.sub(r"/\*.*?\*/", "", raw, flags=re.S)
    stripped = re.sub(r"(?m)^\s*//.*$", "", stripped)
    try:
        c = json.loads(stripped)
    except Exception as exc:
        sys.exit("%s is present but unparseable (%s)" % (p, exc))
try:
    i = c["inbounds"][0]
    r = i["streamSettings"]["realitySettings"]
    print("VLESS_UUID=%s" % i["settings"]["clients"][0]["id"])
    print("REALITY_PRIV=%s" % r["privateKey"])
    print("REALITY_SID=%s" % r["shortIds"][0])
    print("REALITY_PORT=%s" % i["port"])
    print("REALITY_SNI=%s" % r["serverNames"][0])
except Exception as exc:
    sys.exit("%s has no reality inbound to reuse (%s)" % (p, exc))
PYX
)" || die "refusing to continue: ${XR_REC:-could not read the existing xray config}.
   Generating a new identity here would cut off every client already
   provisioned. Fix or move that file, then re-run."
    eval "$XR_REC"
    REALITY_RECOVERED=1
    [[ -n "$REALITY_PRIV" ]] && ok "found an existing reality identity — keeping it"
  fi
  # An explicit --reality-port wins over whatever the old config said; without
  # one, the recovered value stands. Validate whichever we end up with: this
  # path never reaches the preflight checks.
  (( REALITY_PORT_SET == 1 )) && REALITY_PORT="$REALITY_PORT_ARG"
  (( REALITY_SNI_SET == 1 )) && REALITY_SNI="$REALITY_SNI_ARG"
  validate_reality_port "$(sed -n 's/^V23_PORT=//p' "$META_FILE" | head -1)"
  [[ -n "$REALITY_SID" ]] || REALITY_SID="$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  install_reality
  open_reality_port
  SERVER_ADDR="$(sed -n 's/^V23_SERVER=//p' "$META_FILE" | head -1)"
  cat <<REALSUM

${B}${G}reality is up on ${SERVER_ADDR}.${R}  tcp ${REALITY_PORT}, borrowing ${REALITY_SNI}

Add these to ~/.concordevpn/env on the Mac (suffix per site, e.g. _SGP):
  V23_VLESS_UUID=${VLESS_UUID}
  V23_REALITY_PBK=${REALITY_PUB}
  V23_REALITY_SID=${REALITY_SID}
  V23_REALITY_SNI=${REALITY_SNI}
  V23_REALITY_PORT=${REALITY_PORT}

Then in ConcordeVPN: gear ▸ Reinstall / repair, to regenerate the profile.
Nothing else on this server was touched — hysteria, trojan and every
password are exactly as they were.
REALSUM
  exit 0
}
# ------------------------------------------------------------- allow-lan --
# By design every private destination is refused (xray geoip:private, sing-box
# ip_is_private, hysteria reject(10/8, 172.16/12, 192.168/16)), so a client can
# never reach the server's own network. --allow-lan opens ONE address and TCP
# port at a time, for something like a Wake-on-LAN relay on the home network,
# as a rule listed ahead of that block. Nothing is allowed unless asked for.
check_allow_lan() {   # $1 = list, or "none"; sets ALLOW_LAN cleaned, or dies
  local spec="$1" ent a b c d port out="" ents
  if [[ "$spec" == none ]]; then ALLOW_LAN=""; return 0; fi
  [[ -n "$spec" && "$spec" != ,* && "$spec" != *, && "$spec" != *,,* ]] \
    || die "--allow-lan: an empty entry in '${spec}'. Give ADDRESS:PORT, e.g. 192.168.1.50:8097, or 'none'."
  IFS=',' read -ra ents <<< "$spec"
  for ent in "${ents[@]}"; do
    [[ "$ent" != */* ]] \
      || die "--allow-lan ${ent}: a whole subnet is not allowed. Name one address and one port, like 192.168.1.50:8097."
    [[ "$ent" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3}):([0-9]{1,5})$ ]] \
      || die "--allow-lan ${ent}: must look like 192.168.1.50:8097 (an IPv4 address, a colon, a TCP port; no names, no IPv6)."
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"; c="${BASH_REMATCH[3]}"; d="${BASH_REMATCH[4]}"; port="${BASH_REMATCH[5]}"
    for n in "$a" "$b" "$c" "$d" "$port"; do
      [[ "$n" == 0 || "$n" != 0* ]] || die "--allow-lan ${ent}: no leading zeros (010 would be read as octal)."
    done
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) \
      || die "--allow-lan ${ent}: each part of the address must be 0-255."
    (( port >= 1 && port <= 65535 )) \
      || die "--allow-lan ${ent}: the port must be a number from 1 to 65535."
    if ! { (( a == 10 )) || (( a == 172 && b >= 16 && b <= 31 )) || (( a == 192 && b == 168 )); }; then
      die "--allow-lan ${ent}: not a private address. Only 10.x.x.x, 172.16-31.x.x and 192.168.x.x can be opened; loopback and 169.254.x.x (the cloud metadata address) never can."
    fi
    ent="${a}.${b}.${c}.${d}:${port}"
    [[ ",${out}," == *",${ent},"* ]] || out="${out:+${out},}${ent}"
  done
  ALLOW_LAN="$out"
}

# genlan.sh edits the allow rules of the three configs in place, from
# V23_ALLOW_LAN in v23.env. Install, `reality` and `allow-lan` all use it.
write_genlan() {
  cat > "${LIB_DIR}/genlan.sh" <<'GENLAN'
#!/usr/bin/env python3
# Apply V23_ALLOW_LAN (from /etc/v23/v23.env) to the three server configs.
#
#   genlan.sh            edit xray, sing-box and hysteria IN PLACE; print
#                        "changed xray|sing-box|hysteria" for each one touched
#   genlan.sh --check L  validate list L, print it cleaned (empty for none)
#
# Only the allow rules are touched: the run of allow rules at the very top of
# each private-address list is replaced, nothing else is rewritten. The
# private-address block stays below them, so everything not named here is
# still refused. Run as root; the services are restarted by the caller.
import ipaddress, json, os, re, subprocess, sys

ENV = os.environ.get("V23_ENV_FILE", "/etc/v23/v23.env")
XRAY = os.environ.get("V23_XRAY_CFG", "/usr/local/etc/xray/config.json")
SB = os.environ.get("V23_SB_CFG", "/etc/sing-box/config.json")
HY = os.environ.get("V23_HY_CFG", "/etc/hysteria/config.yaml")
PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
OCT = r"(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
# \Z, not $: "$" also matches before a final newline
IP_RE = re.compile(r"^%s(\.%s){3}\Z" % (OCT, OCT))


def parse(spec):
    spec = spec.strip()
    if spec in ("", "none"):
        return []
    out = []
    for ent in spec.split(","):
        if ent == "":
            raise ValueError("an empty entry in '%s'" % spec)
        if "/" in ent:
            raise ValueError("'%s': a whole subnet is not allowed; name one address and one port, like 192.168.1.50:8097" % ent)
        if ent.count(":") != 1:
            raise ValueError("'%s' must look like 192.168.1.50:8097 (an IPv4 address, a colon, a TCP port; no names, no IPv6)" % ent)
        ip, port = ent.split(":")
        if not IP_RE.match(ip):
            raise ValueError("'%s': '%s' is not an IPv4 address (four numbers 0-255, no leading zeros)" % (ent, ip))
        if not re.match(r"^[1-9][0-9]{0,4}\Z", port) or int(port) > 65535:
            raise ValueError("'%s': the port must be a number from 1 to 65535" % ent)
        if not any(ipaddress.ip_address(ip) in n for n in PRIVATE):
            raise ValueError("'%s' is not a private address. Only 10.x.x.x, 172.16-31.x.x and 192.168.x.x can be opened; loopback and 169.254.x.x (the cloud metadata address) never can" % ent)
        if (ip, int(port)) not in out:
            out.append((ip, int(port)))
    return out


def want_xray(allow):
    return [{"type": "field", "ip": ["%s/32" % ip], "port": str(p),
             "network": "tcp", "outboundTag": "direct"} for ip, p in allow]


def want_sb(allow):
    return [{"ip_cidr": ["%s/32" % ip], "port": [p], "network": "tcp",
             "action": "route", "outbound": "direct"} for ip, p in allow]


def is_cidr32(v):
    return isinstance(v, list) and len(v) == 1 and isinstance(v[0], str) \
        and v[0].endswith("/32") and bool(IP_RE.match(v[0][:-3]))


def managed_xray(r):
    return isinstance(r, dict) and set(r) == {"type", "ip", "port", "network", "outboundTag"} \
        and r["outboundTag"] == "direct" and r["network"] == "tcp" and is_cidr32(r["ip"]) \
        and isinstance(r["port"], str) and r["port"].isdigit()


def managed_sb(r):
    return isinstance(r, dict) and set(r) == {"ip_cidr", "port", "network", "action", "outbound"} \
        and r["outbound"] == "direct" and r["action"] == "route" and r["network"] == "tcp" \
        and is_cidr32(r["ip_cidr"]) and isinstance(r["port"], list) and len(r["port"]) == 1 \
        and isinstance(r["port"][0], int)


def check_binary(kind, path):
    if os.environ.get("V23_LAN_NOTEST"):
        return
    exe, cmd = {"xray": ("/usr/local/bin/xray", ["run", "-test", "-config"]),
                "sing-box": ("/usr/local/bin/sing-box", ["check", "-c"])}[kind]
    if not os.path.exists(exe):
        return
    r = subprocess.run([exe] + cmd + [path], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError("%s rejected the edited config: %s" % (kind, (r.stdout + r.stderr).strip()[-400:]))


def edit_json(kind, path, allow):
    if not os.path.exists(path):
        return False
    raw = open(path).read()
    cfg = json.loads(raw)
    if kind == "xray":
        rules, want, managed = cfg["routing"]["rules"], want_xray(allow), managed_xray
    else:
        rules, want, managed = cfg["route"]["rules"], want_sb(allow), managed_sb
    i = 0
    while i < len(rules) and managed(rules[i]):
        i += 1
    new = want + rules[i:]
    if new == rules:
        return False
    rules[:] = new
    open(path, "w").write(json.dumps(cfg, indent=2) + "\n")
    try:
        check_binary(kind, path)
    except Exception:
        open(path, "w").write(raw)
        raise
    return True


HY_LINE = re.compile(r"^\s*- direct\(\d+\.\d+\.\d+\.\d+, tcp/\d+\)\s*$")


def edit_hy(path, allow):
    if not os.path.exists(path):
        return False
    raw = open(path).read()
    lines = raw.split("\n")
    try:
        a = lines.index("acl:")
        s = lines.index("  inline:", a) + 1
    except ValueError:
        raise RuntimeError("%s has no 'acl:' / 'inline:' list to put the rules in" % path)
    e = s
    while e < len(lines) and re.match(r"^\s+- ", lines[e]):
        e += 1
    block = [l for l in lines[s:e] if not HY_LINE.match(l)]
    if not block:
        raise RuntimeError("%s: the acl list is empty; refusing to touch it" % path)
    ind = re.match(r"^\s*", block[0]).group(0)
    new = ["%s- direct(%s, tcp/%d)" % (ind, ip, p) for ip, p in allow] + block
    if new == lines[s:e]:
        return False
    open(path, "w").write("\n".join(lines[:s] + new + lines[e:]))
    return True


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--check":
        try:
            if len(sys.argv) < 3 or not sys.argv[2].strip():
                raise ValueError("give ADDRESS:PORT, e.g. 192.168.1.50:8097, or 'none'")
            print(",".join("%s:%d" % x for x in parse(sys.argv[2])))
        except ValueError as exc:
            sys.exit("allow-lan: %s" % exc)
        return
    spec = ""
    if os.path.exists(ENV):
        for line in open(ENV).read().splitlines():
            if line.startswith("V23_ALLOW_LAN="):
                spec = line.split("=", 1)[1].strip()
    try:
        allow = parse(spec)
    except ValueError as exc:
        sys.exit("allow-lan: V23_ALLOW_LAN in %s is invalid: %s" % (ENV, exc))
    try:
        for name, fn in (("xray", lambda: edit_json("xray", XRAY, allow)),
                         ("sing-box", lambda: edit_json("sing-box", SB, allow)),
                         ("hysteria", lambda: edit_hy(HY, allow))):
            if fn():
                print("changed " + name)
    except Exception as exc:
        sys.exit("allow-lan: %s" % exc)


main()
GENLAN
  chmod 0755 "${LIB_DIR}/genlan.sh"
}
apply_lan_rules() {   # after a config was written from scratch
  write_genlan
  "${LIB_DIR}/genlan.sh" >/dev/null
}
meta_put() {
  if grep -q "^$1=" "$META_FILE"; then sed -i "s|^$1=.*|$1=$2|" "$META_FILE"
  else echo "$1=$2" >> "$META_FILE"; fi
  chmod 0600 "$META_FILE"
}

write_genserver() {
cat > "${LIB_DIR}/genserver.sh" <<'GENSRV'
#!/usr/bin/env bash
# Regenerate /etc/hysteria/config.yaml from /etc/v23/v23.env
set -euo pipefail
. /etc/v23/v23.env
CFG=/etc/hysteria/config.yaml

if [[ -n "${V23_DOMAIN}" ]]; then
  TLS_BLOCK="acme:
  domains:
    - ${V23_DOMAIN}
  email: ${V23_EMAIL}
  dir: /var/lib/hysteria/acme"
else
  TLS_BLOCK="tls:
  cert: ${V23_CERT}
  key: ${V23_KEY}"
fi

if [[ -n "${V23_OBFS_PW}" ]]; then
  # Salamander wraps every QUIC packet so there is no TLS handshake, no SNI
  # and no QUIC header for a classifier to fingerprint. Non-matching packets
  # are dropped without reply, so active probes learn nothing.
  OBFS_BLOCK="obfs:
  type: salamander
  salamander:
    password: ${V23_OBFS_PW}"
else
  OBFS_BLOCK="# obfs off: presents a genuine TLS/QUIC handshake with SNI ${V23_SNI}"
fi

# LAN destinations the owner chose to open (--allow-lan): TCP to one private
# address and port, listed ahead of the private-address rejects. Empty by
# default, and then the file below is exactly what it always was.
LAN_ACL=""
if [[ -n "${V23_ALLOW_LAN:-}" ]]; then
  /usr/local/lib/v23/genlan.sh --check "${V23_ALLOW_LAN}" >/dev/null
  IFS=',' read -ra LAN_ENTRIES <<< "${V23_ALLOW_LAN}"
  for e in "${LAN_ENTRIES[@]}"; do
    LAN_ACL+="    - direct(${e%%:*}, tcp/${e##*:})"$'\n'
  done
fi

# TCP masquerade listeners only when nothing else owns the port (see below)
if [[ "${V23_TROJAN_PW:-}" == "" ]]; then
  MASQ_TCP_BLOCK="  listenHTTP: :80
  listenHTTPS: :${V23_PORT}
  forceHTTPS: true"
else
  MASQ_TCP_BLOCK="  # tcp/${V23_PORT} belongs to sing-box (Trojan/TLS)"
fi

cat > "$CFG" <<CONF
# v23 Hysteria 2 server — generated $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Edit /etc/v23/v23.env and run 'v23 apply' instead of editing this file.
listen: :${V23_PORT}

${TLS_BLOCK}

auth:
  type: password
  password: ${V23_PASSWORD}

${OBFS_BLOCK}

# Answer TCP probes like an ordinary HTTPS host rather than a closed port.
# NOTE: the TCP listeners are conditional. When sing-box serves Trojan on
# tcp/PORT (the default), IT owns that port and its real TLS handshake with
# the pinned cert is a better masquerade than a reverse proxy — and two
# processes cannot bind the same port ("address already in use", hit live
# on the Singapore build 2026-08-22). Only a trojan-less server opens them.
masquerade:
  type: proxy
  proxy:
    url: ${V23_MASQ}
    rewriteHost: true
${MASQ_TCP_BLOCK}

# No server bandwidth block on purpose, and the client IS listened to.
# Hysteria decides per connection: a client that declares a rate gets Brutal
# at that rate, a client that declares nothing gets BBR. That is exactly the
# split the app wants - Performance and Ultra Performance declare a measured
# rate, Balanced, Stealth and Ultra Stealth declare none and stay on BBR.
#
# Deliberately NO 'bandwidth:' block (unlike the config before 2026-08-15):
# a fixed server ceiling is a guess that caps a fast line, whereas the
# client's number comes from an actual measurement of the line in front of
# it. V23_SRV_UP/V23_SRV_DOWN stay unused for that reason.
#
# This was 'true' from 2026-08-15 to 2026-09-18, which silently discarded
# every rate the app measured: Performance's turbo tuning and the Ultra
# controller were both writing numbers nothing read. Measured on the live
# NYC exit before and after - a client asking for a 1 Mbps cap got 13.96
# Mbps with it true, and 0.97 with it false, while a client declaring
# nothing got ~14 either way.
ignoreClientBandwidth: false

# Big QUIC windows are what let one flow fill a fat pipe. A stream's window
# starts at 8 MB and grows to the max as the flow needs it (review 2026-12-09,
# P9): starting every stream at the max reserved its memory on a 1 GB box for
# streams that never used it.
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 26843545
  initConnReceiveWindow: 67108864
  maxConnReceiveWindow: 67108864
  maxIdleTimeout: 30s
  maxIncomingStreams: 1024
  disablePathMTUDiscovery: false

# No 'resolver:' block on purpose. Hysteria's own DoH/DoT resolver silently
# falls back to the system resolver when it fails, with nothing logged, which
# makes DNS behaviour impossible to reason about — and it bypasses any
# filtering configured on the host. Leaving it out means every lookup goes
# through systemd-resolved, so whatever you point that at (NextDNS, etc.)
# actually applies to proxied traffic.

# Refuse to proxy into the droplet's own networks. Without this, any client
# can read 169.254.169.254 and lift the droplet's cloud credentials. 0.0.0.0/8
# and :: reach this box itself on Linux, and 100.64/10 is the carrier-grade
# NAT space some clouds use inside (review 2026-12-09, S30).
acl:
  inline:
${LAN_ACL}    - reject(127.0.0.0/8)
    - reject(::1/128)
    - reject(169.254.0.0/16)
    - reject(fe80::/10)
    - reject(10.0.0.0/8)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(fc00::/7)
    - reject(0.0.0.0/8)
    - reject(::/128)
    - reject(100.64.0.0/10)
    - direct(all)

udpIdleTimeout: 60s

# Required for 'v23-mac.sh bench' (hysteria speedtest). Without it the server
# tries to resolve the magic host "@SpeedTest" as a real name and the test
# fails. Only authenticated clients can reach it.
speedTest: true
CONF
chown root:hysteria "$CFG"
chmod 0640 "$CFG"
GENSRV
chmod 0755 "${LIB_DIR}/genserver.sh"
}
write_cli() {
cat > "$CLI_PATH" <<'CLI'
#!/usr/bin/env bash
# v23 — management CLI. All state lives in /etc/v23/v23.env.
set -euo pipefail
META=/etc/v23/v23.env
OUT=/etc/v23/client
LIB=/usr/local/lib/v23
[[ -r "$META" ]] || { echo "concordevpn is not installed"; exit 1; }
. "$META"

need_root() { [[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }; }
set_meta() { sed -i "s|^$1=.*|$1=$2|" "$META"; }
put_meta() {   # set KEY=VALUE, adding the line when an older install lacks it
  if grep -q "^$1=" "$META"; then sed -i "s|^$1=.*|$1=$2|" "$META"; else echo "$1=$2" >> "$META"; fi
}
# Edit the xray / sing-box / hysteria allow rules from the env file and restart
# whichever one changed. $1 = "all" to include hysteria; any further words are
# units to restart whatever changed (apply: hysteria).
# The restarts are handed to systemd as ONE job two seconds on (AccuracySec:
# a timer's own default lets it fire up to a minute late), never run
# here (RC audit 2026-12-22, server-2): this session often rides one of those
# services, so the first restart cut it off, the rest never ran, and a second
# try found the files already right and restarted nothing - the others kept
# the old allow list until a reboot.
lan_sync() {
  local out rc=0 u units=("${@:2}")
  out="$("$LIB/genlan.sh")" || rc=$?
  for u in xray sing-box; do
    ! grep -qx "changed $u" <<<"$out" || units+=("$u.service")
  done
  if [[ "${1:-}" == all ]] && grep -qx "changed hysteria" <<<"$out"; then units+=(hysteria-server.service); fi
  if (( ${#units[@]} )); then
    systemd-run --quiet --on-active=2 --timer-property=AccuracySec=100ms /bin/systemctl restart "${units[@]}" || systemctl restart "${units[@]}"
    echo "restarting in 2 s: ${units[*]}"
  fi
  return $rc
}
apply_all() {
  "$LIB/genserver.sh"; "$LIB/genclient.sh"
  lan_sync "" hysteria-server.service
  echo "applied — the server restarts in 2 s"
}

case "${1:-status}" in
  show)
    # the six lines ConcordeVPN's first-run screen asks for, in the names it
    # uses, plus the REALITY line — paste the whole block into the app. The
    # hop range too, or "off" (--no-hop, a home server): the app's Hysteria
    # hopping line dials it, and a server without it would read "no answer"
    cat <<S
# --- paste this into ConcordeVPN's first-run screen ---
V23_SERVER=${V23_SERVER}
V23_TROJAN_PW=${V23_TROJAN_PW}
V23_HY2_PW=${V23_PASSWORD}
V23_OBFS_PW=${V23_OBFS_PW}
V23_CERT_PIN=${V23_PIN}
V23_NEXTDNS_ID=
V23_VLESS_UUID=${V23_VLESS_UUID}
V23_REALITY_PBK=${V23_REALITY_PBK}
V23_REALITY_SID=${V23_REALITY_SID}
V23_REALITY_SNI=${V23_REALITY_SNI}
V23_REALITY_PORT=${V23_REALITY_PORT}
V23_HOP_PORTS=$([[ "${V23_HOP:-0}" == "1" ]] && echo "${V23_HOP_START}-${V23_HOP_END}" || echo off)
V23_TROJAN_MUX=${V23_TROJAN_MUX:-off}
${V23_ANYTLS_PW:+V23_ANYTLS_PW=${V23_ANYTLS_PW}}
${V23_ANYTLS_PW:+V23_ANYTLS_PORT=${V23_ANYTLS_PORT:-8444}}
S
    echo "(V23_NEXTDNS_ID stays empty here: NextDNS is set once in the app, for every" >&2
    echo " server - Settings > Network > NextDNS, or the first-run screen.)" >&2
    ;;
  status)
    # `|| true`: systemctl status exits 3 for a stopped or failed unit (and
    # head can SIGPIPE it), which under pipefail ended the command right
    # here - no settings, no reality, no sockets, exactly when they matter
    systemctl status hysteria-server.service --no-pager -l | head -14 || true
    echo
    echo "server     ${V23_SERVER}:${V23_PORT}   sni=${V23_SNI}"
    echo "obfs       $([[ -n "${V23_OBFS_PW}" ]] && echo "salamander (on)" || echo "off")"
    echo "cc         ${V23_CC}  target ${V23_DOWN} down / ${V23_UP} up Mbps"
    echo "client mtu ${V23_MTU}"
    echo "lan allow  ${V23_ALLOW_LAN:-none}"
    [[ "${V23_HOP}" == "1" ]] && echo "port hop   ${V23_HOP_START}-${V23_HOP_END} -> ${V23_PORT}"
    echo
    if [[ -n "${V23_REALITY_PBK:-}" ]]; then
      echo "reality    tcp ${V23_REALITY_PORT:-8443} sni=${V23_REALITY_SNI:-?} $(systemctl is-active xray.service 2>/dev/null)"
    fi
    ss -lunp 2>/dev/null | grep -E "hysteria|:${V23_PORT}" || echo "(no UDP socket visible)"
    ;;
  log|logs)   journalctl -u hysteria-server.service -f --no-pager ;;
  restart)    need_root; systemctl restart hysteria-server.service; echo restarted ;;
  apply)      need_root; apply_all ;;
  client)
    for f in "$OUT"/*; do echo "───── $f"; cat "$f"; echo; done ;;
  uri)        cat "$OUT/v23.uri" ;;
  reality)
    [[ -n "${V23_REALITY_PBK:-}" ]] || { echo "reality not installed"; exit 1; }
    echo "V23_VLESS_UUID=${V23_VLESS_UUID}"
    echo "V23_REALITY_PBK=${V23_REALITY_PBK}"
    echo "V23_REALITY_SID=${V23_REALITY_SID}"
    echo "V23_REALITY_SNI=${V23_REALITY_SNI}"
    echo "V23_REALITY_PORT=${V23_REALITY_PORT:-8443}"
    ;;
  tune)
    # Client-side only; no server restart needed.
    need_root
    [[ $# -eq 3 ]] || { echo "usage: v23 tune <down_mbps> <up_mbps>"; exit 1; }
    # plain numbers only: they land unquoted in the sourced v23.env and in
    # the client JSON ("up_mbps": 3O, is not JSON)
    [[ "$2" =~ ^[1-9][0-9]{0,5}$ && "$3" =~ ^[1-9][0-9]{0,5}$ ]] \
      || { echo "tune: give two whole numbers of Mbps, e.g. v23 tune 300 30"; exit 1; }
    set_meta V23_DOWN "$2"; set_meta V23_UP "$3"
    "$LIB/genclient.sh"
    echo "targets now $2 down / $3 up Mbps — re-copy the config to your Mac"
    ;;
  mtu)
    need_root
    [[ $# -eq 2 ]] || { echo "usage: v23 mtu <1200-1500>"; exit 1; }
    [[ "$2" =~ ^1[2-5][0-9][0-9]$ ]] && (( $2 <= 1500 )) \
      || { echo "mtu: give a number from 1200 to 1500"; exit 1; }
    set_meta V23_MTU "$2"; "$LIB/genclient.sh"
    echo "client MTU now $2 — re-copy the config to your Mac"
    ;;
  obfs)
    need_root
    case "${2:-}" in
      on)
        pw="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
        set_meta V23_OBFS_PW "$pw"; apply_all
        echo "salamander obfuscation ON — re-copy the config to your Mac (it will"
        echo "not connect until both ends match)"
        ;;
      off)
        set_meta V23_OBFS_PW ""; apply_all
        echo "obfuscation OFF — re-copy the config to your Mac"
        ;;
      *) echo "usage: concordevpn obfs on|off"; exit 1 ;;
    esac
    ;;
  allow-lan)
    # Open (or close) TCP to chosen private addresses; everything else private
    # stays blocked. Edits only the allow rules, then restarts what changed.
    if [[ $# -lt 2 ]]; then echo "lan allow  ${V23_ALLOW_LAN:-none}"; exit 0; fi
    need_root
    shift
    # since a handover this runs under sudo with no password, for whatever
    # the app's key passes: genlan checks every entry, and only its cleaned
    # answer - addresses, ports and commas - ever reaches v23.env
    spec="$(IFS=,; printf '%s' "$*")"
    norm="$("$LIB/genlan.sh" --check "$spec")" || exit 1
    [[ "$norm" =~ ^[0-9.:,]*$ ]] || { echo "allow-lan: unexpected list '${norm}'" >&2; exit 1; }
    put_meta V23_ALLOW_LAN "$norm"
    lan_sync all
    echo "allowed LAN destinations: ${norm:-none}"
    ;;
  rotate)
    # The Hysteria 2 password ONLY. The Trojan password lives in sing-box's own
    # config and the REALITY identity in xray's, and nothing here rewrites
    # from v23.env - yet the help said "new auth password" and the install
    # refusal sent a suspected leak here, leaving the leaked Trojan and
    # REALITY keys working. After a leak, the app's Change passwords does
    # Trojan, Hysteria 2 and obfs and this Mac in one go; the words now say so.
    need_root
    new="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
    set_meta V23_PASSWORD "$new"; apply_all
    echo "new Hysteria 2 password: ${new}"
    # (review 2026-12-09, S30: this once sent REALITY to Change passwords,
    # which leaves the REALITY identity as it is)
    echo "(Trojan, obfs and REALITY keys are unchanged. ConcordeVPN > Settings > Servers >"
    echo " this server > Change passwords changes Trojan, Hysteria 2 and obfs; the REALITY"
    echo " identity changes only with ./concordevpn-server.sh install --rotate-everything,"
    echo " which changes every key and the certificate)"
    ;;
  speedtest)
    # Parallel streams: one TCP flow understates a fast line by 2x or more.
    echo "droplet -> internet, 4 parallel streams:"
    tmp="$(mktemp -d)"
    for i in 1 2 3 4; do
      curl -fsS -o /dev/null -w '%{speed_download}\n' --max-time 30 \
        "https://speed.cloudflare.com/__down?bytes=25000000" >"${tmp}/${i}" 2>/dev/null &
    done
    wait
    cat "${tmp}"/* 2>/dev/null \
      | awk '{s+=$1} END{ if (NR) printf "  %.1f Mbps aggregate\n", s*8/1e6;
                          else print "  measurement failed (endpoint unreachable)" }'
    rm -rf "$tmp"
    echo
    echo "If this far exceeds your client result, the droplet is not the bottleneck."
    echo "For the end-to-end tunnel number, run on the Mac:  ./v23-mac.sh bench"
    ;;
  *)
    cat <<'H'
concordevpn <command>
  show               the block to paste into ConcordeVPN's first-run screen
  status             service state and current settings
  log                follow the server log
  client             print every generated client config
  uri                print the hy2:// share URI
  tune <down> <up>   set client Brutal targets in Mbps
  mtu <n>            set client TUN MTU
  obfs on|off        toggle salamander obfuscation (both ends must match)
  allow-lan [A:P|none]  show / set the home-LAN addresses clients may reach,
                     e.g. 192.168.1.50:8097 (comma-separated; TCP only)
  rotate             new Hysteria 2 password only (Trojan, obfs and REALITY
                     keys stay; the app's Change passwords does Trojan,
                     Hysteria 2 and obfs, not REALITY)
  apply              regenerate the Hysteria 2 config and client files from
                     /etc/v23/v23.env and restart Hysteria 2 (sing-box, xray
                     and the port-hop redirect are NOT rewritten from it)
  restart            restart the server
  speedtest          check the droplet's own line
H
    ;;
esac
CLI
chmod 0755 "$CLI_PATH"
ln -sfn "${CLI_PATH}" "${CLI_ALIAS}" 2>/dev/null || true
}
[[ "$ACTION" == "upgrade" ]] && do_upgrade
# `allow-lan LIST|none` on a server that is already set up: records the list,
# refreshes the generator scripts and the concordevpn command (so a later
# 'concordevpn apply' keeps the rules) and edits ONLY the allow rules in the
# live configs. No password, key or certificate is touched.
do_allow_lan() {
  [[ $EUID -eq 0 ]] || die "must run as root"
  [[ -r "$META_FILE" ]] || die "no ${META_FILE} - run './concordevpn-server.sh install' first"
  install_unfinished && die "the install on this server stopped part-way. Run the same './concordevpn-server.sh install ...' again first (it takes --allow-lan too)."
  (( ALLOW_LAN_SET == 1 )) || die "allow-lan needs a list: ADDRESS:PORT[,ADDRESS:PORT...] or none"
  install -d -m 0755 "$LIB_DIR"
  write_genlan; write_genserver; write_cli
  ok "refreshed ${LIB_DIR} and ${CLI_PATH}"
  "$CLI_PATH" allow-lan "${ALLOW_LAN:-none}"
  exit 0
}

if (( ALLOW_LAN_SET )); then
  (( ${#ALLOW_LAN_VALUES[@]} == 1 )) || [[ " ${ALLOW_LAN_VALUES[*]} " != *" none "* ]] \
    || die "--allow-lan none cannot be combined with addresses"
  ALLOW_LAN_RAW="$(IFS=,; echo "${ALLOW_LAN_VALUES[*]}")"
  check_allow_lan "$ALLOW_LAN_RAW"
elif [[ "$ACTION" != allow-lan && -r "$META_FILE" ]]; then
  # a plain re-run keeps what is recorded
  ALLOW_LAN="$(sed -n 's/^V23_ALLOW_LAN=//p' "$META_FILE" | tail -1)"
  [[ -z "$ALLOW_LAN" ]] || check_allow_lan "$ALLOW_LAN"
fi
if [[ "$ACTION" == reality ]] && (( ALLOW_LAN_SET )); then
  die "--allow-lan is not an option of 'reality'; use: ./concordevpn-server.sh allow-lan ADDRESS:PORT"
fi
[[ "$ACTION" == "allow-lan" ]] && do_allow_lan

# `handover KEY LIST` (see the handover section): everything is checked
# first - the login, the key, the list, the sudoers rule by visudo - and
# nothing changes unless all of it passes. Then the CLI and its helpers are
# refreshed (the rule hands over THIS version's strict `allow-lan`), the
# rule, the key and the list go in. Run again, it replaces its own line and
# rule; it never adds a second.
do_handover() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo)"
  if [[ "$HANDOVER_KEY" == off ]]; then handover_off; exit 0; fi
  [[ -r "$META_FILE" ]] || die "no ${META_FILE} - run './concordevpn-server.sh install' first"
  install_unfinished && die "the install on this server stopped part-way. Run the same './concordevpn-server.sh install ...' again first."
  local user="${SUDO_USER:-}" home key tmp own e add=""
  [[ -n "$user" && "$user" != root ]] || die "handover: run it with sudo from the login the app will use, not as root"
  [[ "$user" =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || die "handover: '$user' is not a login this can write a rule for"
  home="$(getent passwd "$user" | cut -d: -f6 || true)"
  [[ -n "$home" && -d "$home" ]] || die "handover: $user has no home folder for its SSH keys"
  [[ ! -L "$home/.ssh" && ! -L "$home/.ssh/authorized_keys" ]] \
    || die "handover: $home/.ssh or its authorized_keys is a link; refusing to write through it"
  [[ -n "$HANDOVER_KEY" && -n "$HANDOVER_LIST" ]] \
    || die "usage: concordevpn-server.sh handover \"ssh-ed25519 AAAA...\" ADDRESS:PORT[,...]   (or: handover off)"
  key="$(handover_key_check "$HANDOVER_KEY")"
  check_allow_lan "$HANDOVER_LIST"
  # its own SSH stays on the list: from the road the tunnel is the only way
  # the app reaches this server to change it again
  own="$(own_lan_ssh)"
  for e in ${own//,/ }; do
    [[ ",${ALLOW_LAN}," == *",${e},"* ]] || add="${add:+${add},}${e}"
  done
  [[ -z "$add" ]] || ALLOW_LAN="${ALLOW_LAN:+${ALLOW_LAN},}${add}"
  tmp="$(handover_sudoers "$user")"
  install -d -m 0755 "$LIB_DIR"
  write_genlan; write_genserver; write_cli; write_handover_gate
  chown root:root "$tmp"
  mv -f "$tmp" "$SUDOERS_FILE"
  handover_keys "$user" "$home" "$key"
  echo "$user" > "$HANDOVER_REC"
  ok "the app's key logs in as $user and runs 'concordevpn status' and 'concordevpn allow-lan' only"
  [[ -z "$add" ]] || ok "this server's own SSH ($add) joins the list"
  "$CLI_PATH" allow-lan "${ALLOW_LAN:-none}"
  ok "handed over: ConcordeVPN sets this list itself from now on (to take it back: handover off)"
  exit 0
}
[[ "$ACTION" == "handover" ]] && do_handover
[[ "$ACTION" == "reality" ]] && do_reality



# ---------------------------------------------------------------- preflight --
say "Preflight"
[[ $EUID -eq 0 ]] || die "must run as root (sudo ./concordevpn-server.sh install)"
# `install` generates NEW passwords, a new certificate and new Reality keys:
# on a server that is already set up that locks out every client. Say so
# instead of doing it by accident (a re-run "to be safe").
# A half-built server (V23_INSTALLED=0, see install_unfinished) is the
# exception: its passwords were never printed, so no client can hold them and
# running the install again costs nothing.
if install_unfinished; then
  warn "an earlier install on this server stopped part-way; starting it again (no client has its passwords yet)"
elif [[ -r "$META_FILE" && "${ROTATE_EVERYTHING:-0}" != 1 ]]; then
  die "this server is already installed (${META_FILE}). Running install again would change every password and the certificate, and every Mac already set up would stop connecting. To change the Trojan, Hysteria 2 and obfs passwords on purpose: ConcordeVPN > Settings > Servers > this server > Change passwords ('concordevpn rotate' here changes the Hysteria 2 password only). To start over completely: ./concordevpn-server.sh install --rotate-everything"
fi
[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
. /etc/os-release
[[ "${ID:-}" == "ubuntu" || "${ID_LIKE:-}" == *debian* ]] \
  || warn "built for Ubuntu/Debian; found '${ID:-unknown}' — continuing"

case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

# Throughput here is CPU-bound on AEAD, so report whether this droplet can
# actually push the rate being asked of it.
NCPU="$(nproc)"
MEM_MB="$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))"
# The CPU's own flags on both: x86 lists "aes" under flags, arm64 under
# Features. Every arm64 used to read "yes", and a Raspberry Pi 4 has no AES
# instructions (review 2026-12-09, P9).
if grep -qE '^(flags|Features)[[:space:]]*:.*\baes\b' /proc/cpuinfo 2>/dev/null; then
  AES_HW="yes"
else
  AES_HW="no"
fi
ok "Ubuntu ${VERSION_ID:-?} · ${ARCH} · ${NCPU} vCPU · ${MEM_MB} MB RAM · AES accel: ${AES_HW}"
if [[ "$AES_HW" == "no" ]]; then warn "no AES instructions on this CPU: expect throughput to top out well under 200 Mbps"; fi
if (( NCPU < 2 )); then
  warn "1 vCPU handles roughly 300-600 Mbps of QUIC — fine for a ~123 Mbps line,"
  warn "but resize the droplet before expecting more."
fi

if [[ -z "$PASSWORD" ]]; then
  PASSWORD="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
  ok "generated auth password"
fi
if (( OBFS_REQUESTED == 1 )) && [[ -z "$OBFS_PW" ]]; then
  OBFS_PW="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
  ok "generated obfuscation password"
fi
if (( TROJAN_ENABLED == 1 )) && [[ -z "$TROJAN_PW" ]]; then
  TROJAN_PW="$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)"
  ok "generated trojan password"
fi
if (( REALITY_ENABLED == 1 )); then validate_reality_port "$PORT"; fi
if (( REALITY_ENABLED == 1 )) && [[ -z "$REALITY_SID" ]]; then
  # shortId is any even-length hex up to 16 chars; 8 is the usual choice
  REALITY_SID="$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi

# An answer is taken only if it is an address (RC audit 2026-12-22, server-7):
# it lands unquoted in v23.env, which root then sources, and the first one
# comes over plain HTTP from whatever answers 169.254.169.254 on this network
# - at home that is the router, and "1.2.3.4;command" would have run.
public_ip() {
  local a u
  for u in "-m 3 http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address" "-m 5 https://api.ipify.org"; do
    a="$(curl -fsS $u 2>/dev/null || true)"
    if [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then echo "$a"; return 0; fi
  done
  echo SERVER_IP_HERE
}
PUBLIC_IP="$(public_ip)"
DO_REGION="$(curl -fsS --max-time 3 http://169.254.169.254/metadata/v1/region 2>/dev/null || true)"
[[ "$DO_REGION" =~ ^[a-z0-9-]{1,16}$ ]] || DO_REGION=unknown
SERVER_ADDR="${DOMAIN:-$PUBLIC_IP}"
ok "address ${SERVER_ADDR} · region ${DO_REGION}"

# ---------------------------------------------------------------- packages  --
say "Installing packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  curl ca-certificates openssl nftables ethtool >/dev/null
ok "curl, openssl, nftables, ethtool"

# ---------------------------------------------------------------- kernel    --
# the values and why: see quic_udp_mem above (tune-net writes the same file)
say "Tuning kernel for high-rate QUIC"
write_quic_sysctl || (( $? == 2 )) || die "could not write ${SYSCTL_FILE}"
modprobe tcp_bbr 2>/dev/null || true
sysctl -q --system >/dev/null 2>&1 || warn "some sysctl keys rejected by this kernel"
ok "socket buffers raised to 32 MB, bbr active"
# default_qdisc only shapes qdiscs created LATER: the NIC keeps the one it
# booted with (fq_codel on Ubuntu) until it is made again - now, below
[[ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" == fq ]] && fq_now

v6_accept_ra

# NIC offloads: best-effort, purely a pps win. Never fatal. Runtime only - a
# reboot puts the NIC's defaults back (GRO/GSO/TSO are normally on anyway;
# the queue length returns to 1000), so the line below says so.
NIC="$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -n "$NIC" ]] && command -v ethtool >/dev/null 2>&1; then
  ethtool -K "$NIC" gro on gso on tso on >/dev/null 2>&1 || true
  ip link set "$NIC" txqueuelen 10000 >/dev/null 2>&1 || true
  ok "offloads enabled on ${NIC} (until the next reboot)"
fi

# ---------------------------------------------------------------- binary    --
say "Installing Hysteria ${HY_VERSION} (${ARCH})"
fetch_hysteria

# ---------------------------------------------------------------- layout   --
id -u "$SVC_USER" >/dev/null 2>&1 || \
  useradd --system --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
install -d -m 0750 -o root -g "$SVC_USER" "$CFG_DIR"
install -d -m 0750 -o "$SVC_USER" -g "$SVC_USER" "$STATE_DIR"
install -d -m 0700 -o root -g root "$V23_DIR" "$CLIENT_DIR"
install -d -m 0755 -o root -g root "$LIB_DIR"

# ---------------------------------------------------------------- TLS      --
PIN_SHA256=""
if [[ -n "$DOMAIN" ]]; then
  say "ACME mode for ${DOMAIN}"
  warn "DNS for ${DOMAIN} must already resolve to ${PUBLIC_IP}, TCP/80 reachable"
else
  say "Generating self-signed cert for ${SNI}"
  openssl ecparam -genkey -name prime256v1 -out "$KEY_FILE" 2>/dev/null
  openssl req -new -x509 -days 3650 -key "$KEY_FILE" -out "$CERT_FILE" \
    -subj "/CN=${SNI}" -addext "subjectAltName=DNS:${SNI},DNS:*.${SNI}" 2>/dev/null
  chown root:"$SVC_USER" "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
  # Pinning gives real server authentication without insecure=true.
  PIN_SHA256="$(openssl x509 -in "$CERT_FILE" -outform der 2>/dev/null \
    | sha256sum | cut -d' ' -f1 | tr 'a-f' 'A-F' | sed 's/../&:/g; s/:$//')"
  ok "cert pin ${PIN_SHA256:0:29}…"
fi

# ---------------------------------------------------------------- metadata --
# Single source of truth. The generators below read only this file, so the v23
# CLI can change settings and regenerate without ever hand-editing configs.
write_meta() {
  cat > "$META_FILE" <<META
V23_SERVER=${SERVER_ADDR}
V23_PORT=${PORT}
V23_SNI=${SNI}
V23_PASSWORD=${PASSWORD}
V23_OBFS_PW=${OBFS_PW}
V23_TROJAN_PW=${TROJAN_PW}
V23_TROJAN_MUX=$([[ $TROJAN_ENABLED -eq 1 ]] && echo on || echo off)
V23_VLESS_UUID=${VLESS_UUID}
V23_REALITY_PBK=${REALITY_PUB}
V23_REALITY_SID=${REALITY_SID}
V23_REALITY_SNI=${REALITY_SNI}
V23_REALITY_PORT=${REALITY_PORT}
V23_DOMAIN=${DOMAIN}
V23_EMAIL=${ACME_EMAIL:-admin@${SNI}}
V23_MASQ=${MASQ_URL}
V23_CERT=${CERT_FILE}
V23_KEY=${KEY_FILE}
V23_PIN=${PIN_SHA256}
V23_HOP=${HOP_ENABLED}
V23_HOP_START=${HOP_START}
V23_HOP_END=${HOP_END}
V23_DOWN=${CLI_DOWN_MBPS}
V23_UP=${CLI_UP_MBPS}
V23_SRV_UP=${SRV_UP_MBPS}
V23_SRV_DOWN=${SRV_DOWN_MBPS}
V23_CC=${CC_MODE}
V23_MTU=${TUN_MTU}
V23_ALLOW_LAN=${ALLOW_LAN}
V23_INSTALLED=0
META
  chmod 0600 "$META_FILE"
}
write_meta
ok "metadata written to ${META_FILE}"

# ------------------------------------------------------- server generator  --
write_genserver
write_genlan

# ------------------------------------------------------- client generator  --
cat > "${LIB_DIR}/genclient.sh" <<'GENCLI'
#!/usr/bin/env bash
# Regenerate macOS client configs in /etc/v23/client from /etc/v23/v23.env
set -euo pipefail
. /etc/v23/v23.env
OUT=/etc/v23/client
mkdir -p "$OUT"

# --- TLS: pin the exact self-signed cert rather than disabling verification.
if [[ -n "${V23_PIN}" && -r "${V23_CERT}" ]]; then
  CERT_JSON="$(awk 'NF{printf "%s          \"%s\"", (n++ ? ",\n" : ""), $0} END{printf "\n"}' "${V23_CERT}")"
  TLS_JSON="        \"enabled\": true,
        \"insecure\": false,
        \"server_name\": \"${V23_SNI}\",
        \"certificate\": [
${CERT_JSON}
        ],
        \"alpn\": [\"h3\"]"
else
  TLS_JSON="        \"enabled\": true,
        \"insecure\": false,
        \"server_name\": \"${V23_SNI}\",
        \"alpn\": [\"h3\"]"
fi

# --- Brutal targets, or omit entirely to fall back to BBR.
if [[ "${V23_CC}" == "brutal" ]]; then
  BW_JSON="      \"up_mbps\": ${V23_UP},
      \"down_mbps\": ${V23_DOWN},"
  BW_YAML="bandwidth:
  up: ${V23_UP} mbps
  down: ${V23_DOWN} mbps"
else
  BW_JSON=""
  BW_YAML="# bandwidth omitted -> BBR"
fi

# --- Obfuscation must match the server exactly or nothing connects.
if [[ -n "${V23_OBFS_PW}" ]]; then
  OBFS_JSON="      \"obfs\": { \"type\": \"salamander\", \"password\": \"${V23_OBFS_PW}\" },"
  OBFS_YAML="obfs:
  type: salamander
  salamander:
    password: ${V23_OBFS_PW}"
else
  OBFS_JSON=""
  OBFS_YAML="# obfs off"
fi

emit() {   # $1=outfile  $2=server_port block  $3=extra outbound lines
  cat > "$1" <<JSON
{
  "log": { "level": "warn", "timestamp": true },

  "dns": {
    "servers": [
      { "type": "https", "tag": "dns-proxy", "server": "1.1.1.1", "detour": "proxy" },
      { "type": "local", "tag": "dns-local" }
    ],
    "final": "dns-proxy",
    "strategy": "prefer_ipv4",
    "independent_cache": true
  },

  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "interface_name": "utun42",
      "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
      "mtu": ${V23_MTU},
      "auto_route": true,
      "strict_route": true,
      "endpoint_independent_nat": true,
      "stack": "system"
    }
  ],

  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "proxy",
      "server": "${V23_SERVER}",
${2}
${3}${OBFS_JSON}
${BW_JSON}
      "password": "${V23_PASSWORD}",
      "tls": {
${TLS_JSON}
      }
    },
    { "type": "direct", "tag": "direct" }
  ],

  "route": {
    "rules": [
      { "port": 53, "action": "hijack-dns" },
      { "ip_is_private": true, "outbound": "direct" }
    ],
    "default_domain_resolver": "dns-local",
    "auto_detect_interface": true
  }
}
JSON
}

emit "${OUT}/v23_mac_tun.json" "      \"server_port\": ${V23_PORT}," ""

if [[ "${V23_HOP}" == "1" ]]; then
  emit "${OUT}/v23_mac_tun_hop.json" \
    "      \"server_ports\": [\"${V23_HOP_START}:${V23_HOP_END}\"]," \
    "      \"hop_interval\": \"30s\",
"
fi

# Native client. Use this for 'hysteria speedtest', which measures the tunnel
# itself with no TUN or routing in the path.
HY_SERVER="${V23_SERVER}:${V23_PORT}"
[[ "${V23_HOP}" == "1" ]] && HY_SERVER="${V23_SERVER}:${V23_PORT},${V23_HOP_START}-${V23_HOP_END}"
{
  echo "server: ${HY_SERVER}"
  echo "auth: ${V23_PASSWORD}"
  echo
  echo "tls:"
  echo "  sni: ${V23_SNI}"
  if [[ -n "${V23_PIN}" ]]; then
    echo "  pinSHA256: ${V23_PIN}"
    echo "  insecure: true"
  fi
  echo
  echo "${OBFS_YAML}"
  echo
  echo "${BW_YAML}"
  echo
  echo "quic:"
  echo "  initStreamReceiveWindow: 26843545"
  echo "  maxStreamReceiveWindow: 26843545"
  echo "  initConnReceiveWindow: 67108864"
  echo "  maxConnReceiveWindow: 67108864"
  echo
  echo "fastOpen: true"
  echo
  echo "socks5:"
  echo "  listen: 127.0.0.1:1080"
  echo "http:"
  echo "  listen: 127.0.0.1:8080"
} > "${OUT}/v23_hysteria.yaml"

# Share URI. Cannot carry a pinned cert, hence insecure=1 here.
PW_ESC="$(printf '%s' "${V23_PASSWORD}" | sed 's/@/%40/g; s/:/%3A/g')"
URI="hy2://${PW_ESC}@${V23_SERVER}:${V23_PORT}/?sni=${V23_SNI}&insecure=1"
[[ -n "${V23_OBFS_PW}" ]] && URI="${URI}&obfs=salamander&obfs-password=${V23_OBFS_PW}"
[[ "${V23_HOP}" == "1" ]] && URI="${URI}&mport=${V23_HOP_START}-${V23_HOP_END}"
printf '%s#v23\n' "$URI" > "${OUT}/v23.uri"

chmod 0600 "${OUT}"/*
GENCLI
chmod 0755 "${LIB_DIR}/genclient.sh"

say "Generating server + client configs"
"${LIB_DIR}/genserver.sh"
"${LIB_DIR}/genclient.sh"
ok "configs generated"

# ---------------------------------------------------------------- systemd  --
say "Installing systemd unit"
cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=ConcordeVPN — Hysteria 2 (UDP transport)
Documentation=https://v2.hysteria.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
ExecStart=${BIN_PATH} server --config ${CFG_FILE}
Environment=HYSTERIA_LOG_LEVEL=warn
WorkingDirectory=${STATE_DIR}
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
LimitNPROC=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
ReadWritePaths=${STATE_DIR}
DevicePolicy=closed

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
# RESTART, not "enable --now": on a re-run the service is already running, so
# "--now" does nothing and it keeps serving the PREVIOUS run's passwords (the
# files say one thing, the process another; Pat's home Pi, 2026-09-30)
systemctl enable hysteria-server.service >/dev/null 2>&1
systemctl restart hysteria-server.service >/dev/null 2>&1
sleep 2
if systemctl is-active --quiet hysteria-server.service; then
  ok "hysteria-server running on UDP/${PORT}"
else
  journalctl -u hysteria-server.service -n 30 --no-pager || true
  die "hysteria-server failed to start (log above)"
fi

# ------------------------------------------------------------ trojan (TCP) --
# The TCP half of the pair, and the client's PRIMARY transport: sing-box
# serving Trojan over TLS on tcp/443 with the SAME self-signed cert as
# hysteria, so one pinned fingerprint authenticates both. Hysteria alone
# dies on networks that block or shape UDP — this is what carries those.
# (Provisioned by hand on the first droplet in 2026; codified here 2026-08-22
# so the stack is actually reproducible. NOT VLESS/REALITY — plain Trojan.)
if [[ $TROJAN_ENABLED -eq 1 ]]; then
  say "Installing sing-box ${SB_VER} (Trojan/TCP ${PORT})"
  fetch_singbox

  singbox_dirs
  cat > /etc/sing-box/config.json <<SBCFG
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    {
      "type": "trojan",
      "tag": "trojan-in",
      "listen": "::",
      "listen_port": ${PORT},
      "users": [ { "name": "v23", "password": "${TROJAN_PW}" } ],
      "multiplex": { "enabled": true },
      "tls": {
        "enabled": true,
        "server_name": "${SNI}",
        "certificate_path": "${CERT_FILE}",
        "key_path": "${KEY_FILE}"
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": {
    "rules": [
      { "action": "resolve" },
      { "ip_is_private": true, "action": "reject" },
      { "ip_cidr": ["169.254.0.0/16"], "action": "reject" }
    ]
  }
}
SBCFG
  apply_lan_rules   # --allow-lan rules, ahead of the private block (none by default)
  write_singbox_unit
  systemctl daemon-reload
  # restart for the same reason as hysteria-server above: a re-run rewrote
  # the Trojan password, and "enable --now" left the old one in memory
  systemctl enable sing-box.service >/dev/null 2>&1
  systemctl restart sing-box.service >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet sing-box.service; then
    ok "sing-box running (Trojan) on TCP/${PORT}"
  else
    journalctl -u sing-box.service -n 30 --no-pager || true
    die "sing-box failed to start (log above)"
  fi
fi

if [[ $REALITY_ENABLED -eq 1 ]]; then install_reality; fi

# ------------------------------------------------------------ port hopping --
# The one real lever against UDP shaping: some middleboxes rate-limit per
# 5-tuple or per destination port. Spraying across a range defeats that.
if [[ $HOP_ENABLED -eq 1 ]]; then
  say "Enabling UDP port hopping ${HOP_START}-${HOP_END} -> ${PORT}"
  cat > "$NFT_FILE" <<NFT
#!/usr/sbin/nft -f
table inet v23hop {}
delete table inet v23hop
table inet v23hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport ${HOP_START}-${HOP_END} redirect to :${PORT}
  }
}
NFT
  chmod 0644 "$NFT_FILE"
  cat > "$NFT_UNIT" <<UNIT
[Unit]
Description=ConcordeVPN — UDP port-hopping redirect
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${NFT_FILE}
ExecStop=/usr/sbin/nft delete table inet v23hop

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  if systemctl enable --now v23-porthop.service >/dev/null 2>&1; then
    ok "nftables redirect active"
  else
    warn "port hopping failed to load; clients should use port ${PORT} only"
    HOP_ENABLED=0
    write_meta
    "${LIB_DIR}/genclient.sh"
  fi
fi

if [[ $ALT_ENABLED -eq 1 && "$PORT" != "$ALT_PORT" ]]; then
  say "Hysteria on UDP ${ALT_PORT} -> ${PORT}"
  altport_on "$PORT" || ALT_ENABLED=0
fi
if [[ -n "$NEXTDNS_ID" ]]; then
  say "NextDNS for this server's lookups"
  nextdns_on "$NEXTDNS_ID" || true    # not fatal: the VPN works without it
fi

# ---------------------------------------------------------------- firewall --
# A new server takes nothing but SSH and the VPN's own ports: ufw, default
# deny inbound, IPv4 and IPv6. SSH is allowed on every port sshd really
# listens on (sshd -T reads the drop-ins too) BEFORE the firewall comes up,
# and ufw keeps established connections, so the session running this is
# never cut. TCP 80 only where something uses it: the decoy site of a server
# without Trojan, or certificate renewal for --domain. The UDP hop range is
# redirected to the Hysteria port before the firewall sees it, but is opened
# too so a firewall in front of this one can mirror these rules. A ufw that
# is already on keeps its own defaults and just gains these rules.
# sshd's effective settings, read once: under pipefail a failing sshd -T in
# a pipeline would end the install, and `| grep -q` can SIGPIPE it
SSHD_T="$(sshd -T 2>/dev/null || true)"
SSH_PORTS="$(awk '$1 == "port" {print $2}' <<<"$SSHD_T" | sort -un | tr '\n' ' ')"
[[ -z "${SSH_PORTS// }" ]] && SSH_PORTS="$( (awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/{print $2}' /etc/ssh/sshd_config 2>/dev/null || true) | tr '\n' ' ')"
[[ -z "${SSH_PORTS// }" ]] && SSH_PORTS="22"
SSH_PORTS="${SSH_PORTS% }"
NEED_80=0
[[ $TROJAN_ENABLED -ne 1 || -n "$DOMAIN" ]] && NEED_80=1
FW_ACTIVE=0
command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "^Status: active" && FW_ACTIVE=1
fw_allow() { ufw allow "$1" >/dev/null 2>&1 || warn "ufw: could not allow $1"; }
if [[ $FIREWALL -eq 1 || $FW_ACTIVE -eq 1 ]]; then
  say "Firewall"
  if ! command -v ufw >/dev/null 2>&1; then
    apt-get install -y -qq --no-install-recommends ufw >/dev/null || die "could not install ufw"
  fi
  for p in $SSH_PORTS; do fw_allow "${p}/tcp"; done
  fw_allow "${PORT}/udp"
  fw_allow "${PORT}/tcp"
  [[ $REALITY_ENABLED -eq 1 ]] && fw_allow "${REALITY_PORT}/tcp"
  [[ $NEED_80 -eq 1 ]] && fw_allow 80/tcp
  [[ $HOP_ENABLED -eq 1 ]] && fw_allow "${HOP_START}:${HOP_END}/udp"
  [[ $ALT_ENABLED -eq 1 ]] && fw_allow "${ALT_PORT}/udp"
  if [[ $FW_ACTIVE -eq 0 ]]; then
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    # blocked scans would log strangers' addresses; the log-privacy section
    # below keeps nothing it does not need
    ufw logging off >/dev/null 2>&1 || true
    ufw --force enable >/dev/null || die "could not enable ufw"
    ok "firewall on: SSH ${SSH_PORTS}, TCP ${PORT}$([[ $REALITY_ENABLED -eq 1 ]] && echo ", TCP ${REALITY_PORT}")$([[ $NEED_80 -eq 1 ]] && echo ", TCP 80"), UDP ${PORT}$([[ $HOP_ENABLED -eq 1 ]] && echo ", UDP ${HOP_START}-${HOP_END}"); everything else dropped"
  else
    ufw reload >/dev/null 2>&1 || true
    ok "ufw was already on: rules added"
  fi
else
  warn "firewall skipped (--no-firewall). Allow: UDP ${PORT}$([[ $HOP_ENABLED -eq 1 ]] && echo " and UDP ${HOP_START}-${HOP_END}"), TCP ${PORT}$([[ $REALITY_ENABLED -eq 1 ]] && echo ", TCP ${REALITY_PORT}")$([[ $NEED_80 -eq 1 ]] && echo ", TCP 80"), SSH ${SSH_PORTS}"
fi

# ------------------------------------------------------------- log privacy --
say "Reducing log retention"
journal_short

# -------------------------------------------------------------- ssh harden --
# Key-only: a password can be guessed, a key cannot. Never applied when root
# has no authorized key - that would lock the owner out.
if [[ $HARDEN_SSH -eq 1 ]]; then
  say "Hardening SSH"
  if [[ -s /root/.ssh/authorized_keys ]]; then
    install -d -m 0755 /etc/ssh/sshd_config.d
    # 00-, not 99-: sshd keeps the FIRST value it reads and reads drop-ins in
    # name order, so the old 99-v23.conf lost to the 50-cloud-init.conf a
    # droplet made with a root password gets (PasswordAuthentication yes)
    # while this said "key-only". pi-setup.sh's 00-concordevpn.conf sorts
    # first and is stricter still, so it keeps winning on a Pi. The old file
    # goes once the new one is accepted, so a re-run leaves one copy.
    cat > /etc/ssh/sshd_config.d/00-v23.conf <<'SSHD'
PasswordAuthentication no
PermitRootLogin prohibit-password
KbdInteractiveAuthentication no
SSHD
    if sshd -t 2>/dev/null; then
      rm -f /etc/ssh/sshd_config.d/99-v23.conf
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
      # say what sshd will actually do, not what was written (sshd -T is the
      # merged result of every file; captured first, see SSHD_T above)
      SSHD_NOW="$(sshd -T 2>/dev/null || true)"
      if grep -qx 'passwordauthentication no' <<<"$SSHD_NOW"; then
        ok "SSH is key-only"
      else
        warn "SSH still accepts passwords: another sshd setting overrides 00-v23.conf"
        warn "(check: sshd -T | grep -i passwordauthentication, and sshd_config's Include line)"
      fi
    else
      rm -f /etc/ssh/sshd_config.d/00-v23.conf
      warn "sshd rejected the key-only settings - left as it was"
    fi
  else
    warn "no root authorized_keys - SSH passwords left on rather than risk a lockout"
  fi
fi

# ------------------------------------------------------ repeat-failure block --
# An address that keeps failing to log in gets refused. OpenSSH 9.8 and later
# do it themselves (PerSourcePenalties, on by default - Ubuntu 26.04 ships
# 10.2), and there fail2ban would be protection in name only: its stock sshd
# filter does not see OpenSSH 10's log lines, which come from "sshd-session".
# So fail2ban is installed only where sshd lacks the built-in, reading the
# journal (logs here never reach /var/log/auth.log) and never banning a
# private address - SSH over the VPN itself arrives from one.
if [[ $FAIL2BAN -eq 1 ]]; then
  if grep -q '^persourcepenalties ' <<<"$SSHD_T"; then
    ok "OpenSSH refuses repeat login failures itself (PerSourcePenalties)"
  else
    say "Installing fail2ban (this OpenSSH has no built-in blocking)"
    if apt-get install -y -qq --no-install-recommends fail2ban python3-systemd >/dev/null; then
      install -d -m 0755 /etc/fail2ban/jail.d
      cat > /etc/fail2ban/jail.d/concordevpn.local <<F2B
[DEFAULT]
backend = systemd
banaction = nftables-multiport
banaction_allports = nftables-allports
ignoreip = 127.0.0.1/8 ::1 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7
bantime = 1h
bantime.increment = true
bantime.maxtime = 1w
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORTS// /,}
F2B
      systemctl enable fail2ban >/dev/null 2>&1 || true
      f2b_no_disk    # its own log and ban list in memory, then the restart
      sleep 2
      if fail2ban-client status sshd >/dev/null 2>&1; then
        ok "fail2ban: 5 failures in 10 min = banned for an hour, longer if they come back"
      else
        warn "fail2ban did not start its sshd jail - check 'journalctl -u fail2ban'"
      fi
    else
      warn "fail2ban could not be installed"
    fi
  fi
fi

# ---------------------------------------------------------- security updates --
# Ubuntu installs security updates by itself, but a new kernel or C library
# only takes effect after a reboot that nothing schedules: a server can run a
# kernel that is patched on disk and vulnerable in memory for months (one of
# ours went 51 days). So when an update needs it, reboot at 04:00 in the
# region's own time zone, when the fewest people are connected. Every service
# here starts at boot, and ConcordeVPN holds traffic and reconnects by itself.
say "Security updates"
apt-get install -y -qq --no-install-recommends unattended-upgrades >/dev/null 2>&1 || true
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'AUP'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
AUP
chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades   # apt run by any user reads it
if [[ $AUTO_REBOOT -eq 1 ]]; then
  # 04:00 local, as UTC (droplets run on UTC); unknown regions use the
  # server's own clock
  case "${DO_REGION:-unknown}" in
    nyc*|tor*|ric*|atl*) REBOOT_AT="09:00" ;;
    mem*|mkc*)           REBOOT_AT="10:00" ;;
    sfo*)                REBOOT_AT="12:00" ;;
    lon*)                REBOOT_AT="03:00" ;;
    ams*|fra*)           REBOOT_AT="02:00" ;;
    blr*)                REBOOT_AT="22:30" ;;
    sgp*)                REBOOT_AT="20:00" ;;
    syd*)                REBOOT_AT="17:00" ;;
    *)                   REBOOT_AT="04:00" ;;
  esac
  cat > /etc/apt/apt.conf.d/52concordevpn-reboot <<AUR
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "${REBOOT_AT}";
AUR
  chmod 0644 /etc/apt/apt.conf.d/52concordevpn-reboot
  ok "security updates daily; when one needs a reboot, it happens at ${REBOOT_AT} (server clock)"
else
  rm -f /etc/apt/apt.conf.d/52concordevpn-reboot
  ok "security updates daily; reboots left to you (--no-auto-reboot)"
fi

# ----------------------------------------------------------- crash recovery --
# Nobody watches a server set up with a few clicks. A kernel crash reboots it
# in 10 seconds instead of leaving it frozen until someone finds DigitalOcean's
# power button (the default is to hang forever). A VPN service that crashes is
# restarted every time: systemd's default gives up after five failures in ten
# seconds, which leaves the server up and serving nothing. A server with under
# 2 GB of memory gets a 1 GB swap file, so a memory spike slows it down rather
# than the kernel killing the VPN to make room. (Droplets have no watchdog
# device, so a hardware watchdog is not an option.)
say "Crash recovery"
cat > /etc/sysctl.d/98-concordevpn-recovery.conf <<'RCV'
kernel.panic = 10
kernel.panic_on_oops = 1
RCV
chmod 0644 /etc/sysctl.d/98-concordevpn-recovery.conf
sysctl -q -p /etc/sysctl.d/98-concordevpn-recovery.conf >/dev/null 2>&1 \
  || warn "could not set kernel.panic"
# drop-ins, not edits: the units are the upstream ones. All three are written
# now - Xray is installed later, by `reality`, and picks its drop-in up then
for u in hysteria-server sing-box xray; do
  install -d -m 0755 "/etc/systemd/system/${u}.service.d"
  cat > "/etc/systemd/system/${u}.service.d/10-concordevpn-restart.conf" <<'RST'
[Unit]
StartLimitIntervalSec=0

[Service]
Restart=always
RestartSec=3
RST
done
systemctl daemon-reload
MEM_MB=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
if (( MEM_MB < 2000 )) && [[ -z "$(swapon --show --noheadings 2>/dev/null || true)" ]]; then
  if [[ ! -e /swapfile ]] && { fallocate -l 1G /swapfile 2>/dev/null \
       || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none; }; then
    if chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
      grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
      echo 'vm.swappiness = 10' > /etc/sysctl.d/98-concordevpn-swap.conf
      chmod 0644 /etc/sysctl.d/98-concordevpn-swap.conf
      sysctl -q vm.swappiness=10 >/dev/null 2>&1 || true
      ok "1 GB swap file (this server has ${MEM_MB} MB of memory)"
    else
      warn "swap file could not be enabled"
    fi
  fi
fi
ok "a kernel crash reboots in 10 s; the VPN services restart every time"

# ------------------------------------------------------------------ v23 CLI --
write_cli
ok "installed ${CLI_PATH}"
# LAST: everything above is in place, so from here on a re-run of install is
# refused (it would rotate the passwords about to be printed). See
# install_unfinished.
meta_put V23_INSTALLED 1
echo
say "Paste this block into ConcordeVPN's first-run screen (again later: concordevpn show)"
"${CLI_PATH}" show

# ---------------------------------------------------------------- summary  --
cat <<SUMMARY

${B}${G}v23 is up.${R}

  server        ${B}${SERVER_ADDR}${R}
  udp port      ${PORT}$([[ $HOP_ENABLED -eq 1 ]] && echo "  (+ hop range ${HOP_START}-${HOP_END})")$([[ $ALT_ENABLED -eq 1 ]] && echo "  (+ ${ALT_PORT})")
  sni / masq    ${SNI}  (TCP probes get a reverse proxy of ${MASQ_URL})
  password      ${B}${PASSWORD}${R}
  obfuscation   $([[ -n "$OBFS_PW" ]] && echo "${B}salamander ON${R}  pw ${OBFS_PW}" || echo "off — enable later with 'v23 obfs on'")
  cc            ${CC_MODE}$([[ "$CC_MODE" == "brutal" ]] && echo "  asking for ${CLI_DOWN_MBPS} down / ${CLI_UP_MBPS} up Mbps")
  client mtu    ${TUN_MTU}
$([[ -n "$PIN_SHA256" ]] && printf '  cert pin      %s\n' "${PIN_SHA256}")
$([[ $REALITY_ENABLED -eq 1 ]] && cat <<REAL

  ${B}vless/reality${R}  tcp ${REALITY_PORT}, borrowing ${B}${REALITY_SNI}${R}
    uuid        ${B}${VLESS_UUID}${R}
    public key  ${B}${REALITY_PUB}${R}
    short id    ${B}${REALITY_SID}${R}
  Put these in ~/.concordevpn/env on the Mac — suffix them per site the same
  way as the rest (V23_VLESS_UUID_SGP=… for a second exit):
    V23_VLESS_UUID=${VLESS_UUID}
    V23_REALITY_PBK=${REALITY_PUB}
    V23_REALITY_SID=${REALITY_SID}
    V23_REALITY_SNI=${REALITY_SNI}
    V23_REALITY_PORT=${REALITY_PORT}
  ConcordeVPN drops the VLESS line from its profile when these are absent, so
  a Mac that has not been given them keeps working on Trojan + Hysteria.
REAL
)
${B}Next: run the Mac side.${R} It measures your real line rate and path MTU, then
sets the Brutal targets from the measurement instead of guesswork:

  ./v23-mac.sh setup root@${SERVER_ADDR}     # fetches the configs itself
  ./v23-mac.sh up && ./v23-mac.sh leaktest

${B}${Y}What is and isn't achievable here${R}

Your line is the ceiling. A ~123/16 Fios result is a policer at the BNG and a
token bucket at the OLT, both upstream of everything you control, so no tunnel
reaches 1.2 Gbps over it. "As fast as possible" means reaching that ceiling on
${B}every${R} kind of traffic, which is a real win where a shaper was previously
holding specific traffic below it.

The speed work that actually matters, in order of effect:
  1. Brutal targets set to ~90% of measured rate. Overshooting makes it slower,
     because Brutal ignores loss and will happily blast into a policer.
  2. Path MTU sized correctly — wrong MTU means fragmentation on every packet.
  3. 32 MB UDP socket buffers on both ends (done here; v23-mac.sh does the Mac).
  4. Enough droplet CPU: ${NCPU} vCPU, AES accel ${AES_HW}.

${B}${G}DNS privacy${R}

This is fully solved, and it was the real gap in the old config. The client
hijacks everything to port 53 into sing-box's own resolver, which answers over
DoH ${B}inside${R} the tunnel. The server then resolves over DoH too. Result:
your local network sees one UDP flow to one IP — no queries, no hostnames, no
SNI of anything you visit. Verify with:  ./v23-mac.sh leaktest

${B}${G}Sandvine${R}

Run ${B}v23 obfs on${R}. Salamander removes the TLS handshake, the SNI and the
QUIC header, so there is no protocol fingerprint left to match — it becomes
uniform random UDP. That beats signature-based classification, which is how
Sandvine identifies Hysteria/WireGuard/OpenVPN. Caveat worth knowing: a few
networks deprioritize UDP they cannot classify, so if throughput drops after
enabling it, run 'v23 obfs off' and you are back to looking like QUIC to Zoom.
Both ends must match, so re-copy the client config after toggling.

${B}Manage:${R}  v23 status | client | tune <down> <up> | obfs on|off | rotate

SUMMARY
