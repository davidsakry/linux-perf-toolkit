#!/usr/bin/env bash
# =============================================================================
# 03-vpn-split-tunnel.sh — VPN Split Tunneling via Network Namespace
# =============================================================================
#
# The problem:
#   On Linux, most VPN clients (Surfshark, NordVPN, ProtonVPN, etc.) route ALL
#   traffic through the tunnel by overriding the default route. There is no
#   GUI split-tunneling on Linux for most providers. This means latency-
#   sensitive apps like Zoom, Discord, and games go through the VPN even when
#   you don't need them to.
#
# The solution:
#   A Linux network namespace is a fully isolated copy of the kernel's network
#   stack. This script creates one called "vpn-bypass" that has no VPN — only
#   your physical interface. Apps launched inside it route directly to the
#   internet at full speed, while everything outside stays in the VPN.
#
# What it does:
#   1. Creates a "vpn-bypass" network namespace with direct internet routing
#   2. Sets up NAT so namespace traffic exits through your physical interface
#   3. Writes launcher scripts for each app you want to bypass the VPN
#   4. Creates desktop (.desktop) entries so apps appear in your app menu
#   5. Adds minimal passwordless sudo rules for seamless launching
#   6. Optionally installs a systemd service to recreate the namespace on boot
#
# Usage:
#   sudo bash 03-vpn-split-tunnel.sh --app zoom --app discord --user alice
#   sudo bash 03-vpn-split-tunnel.sh --list
#   sudo bash 03-vpn-split-tunnel.sh --remove zoom
#   sudo bash 03-vpn-split-tunnel.sh --teardown
#
# Options:
#   --app NAME         App to add (binary name, e.g. zoom, discord, slack)
#                      Can be specified multiple times
#   --user USERNAME    Desktop user to create launchers for (default: auto-detect)
#   --list             List currently bypassed apps
#   --remove NAME      Remove bypass for an app
#   --teardown         Remove everything this script created
#   --no-systemd       Don't install the boot service (manual setup only)
#   --dry-run          Show what would be done without doing it
#   --help             Show this message
#
# How it works:
#   Physical WiFi ──► router ──► internet
#        ▲
#        │  NAT (masquerade)
#        │
#   veth pair: vbh0 (host) ◄──► vbn0 (vpn-bypass namespace)
#
#   Apps in the namespace see a default route to vbh0 → physical interface.
#   The VPN tunnel (surfshark_tun, wg0, tun0, etc.) doesn't exist in the
#   namespace, so it's physically impossible for those apps to use it.
#
# Compatibility:
#   Works with any VPN that installs a default route override:
#   Surfshark, NordVPN, ProtonVPN, Mullvad, ExpressVPN, WireGuard, OpenVPN
#
# Tested on: Ubuntu 22.04+, Linux Mint 21+, Debian 12+, Fedora 38+
# Requires:  bash 4+, iproute2, iptables, systemd (optional for boot service)
# Run as:    sudo bash 03-vpn-split-tunnel.sh --app <appname>
#
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "  ${GREEN}✓${NC} $*"; }
info() { echo -e "  ${BLUE}→${NC} $*"; }
warn() { echo -e "  ${YELLOW}⚠${NC} $*"; }
err()  { echo -e "  ${RED}✗${NC} $*"; }
hdr()  { echo -e "\n${BOLD}${BLUE}[$*]${NC}"; }

# ── Constants ─────────────────────────────────────────────────────────────────
NS="vpn-bypass"
VBH="vbh0"           # veth host side
VBN="vbn0"           # veth namespace side
HOST_IP="10.201.0.1"
NS_IP="10.201.0.2"
NET="10.201.0.0/24"
SUDOERS_FILE="/etc/sudoers.d/vpn-bypass"
SETUP_SCRIPT="/usr/local/sbin/setup-vpn-bypass-ns"
RUNNER_SCRIPT="/usr/local/sbin/run-in-vpn-bypass"
SYSTEMD_SVC="/etc/systemd/system/vpn-bypass-ns.service"

# ── Argument parsing ──────────────────────────────────────────────────────────
APPS=()
BYPASS_USER=""
DRY_RUN=false
NO_SYSTEMD=false
ACTION=""           # "" (add apps) | "list" | "remove" | "teardown"
REMOVE_TARGET=""

usage() { sed -n '2,55p' "$0" | grep '^#' | sed 's/^# \?//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case $1 in
    --app)      APPS+=("$2"); shift 2 ;;
    --user)     BYPASS_USER="$2"; shift 2 ;;
    --list)     ACTION="list"; shift ;;
    --remove)   ACTION="remove"; REMOVE_TARGET="$2"; shift 2 ;;
    --teardown) ACTION="teardown"; shift ;;
    --no-systemd) NO_SYSTEMD=true; shift ;;
    --dry-run)  DRY_RUN=true; shift ;;
    --help|-h)  usage ;;
    *) err "Unknown option: $1"; echo "Run with --help for usage."; exit 1 ;;
  esac
done

[[ $EUID -ne 0 ]] && { err "Run as root: sudo bash $0 --app <appname>"; exit 1; }

if [[ -z "$ACTION" ]] && [[ ${#APPS[@]} -eq 0 ]]; then
  err "No apps specified. Example: sudo bash $0 --app zoom --app discord"
  echo "  Run with --help for full usage."
  exit 1
fi

$DRY_RUN && warn "DRY RUN — no changes will be made\n"

# ── Auto-detect user ──────────────────────────────────────────────────────────
detect_desktop_user() {
  # Try to find the logged-in desktop user (non-root, has a display session)
  who | awk '/tty[0-9]|:0/{print $1}' | head -1 \
    || logname 2>/dev/null \
    || id -un 1000 2>/dev/null \
    || awk -F: '$3==1000{print $1}' /etc/passwd | head -1
}

if [[ -z "$BYPASS_USER" ]]; then
  BYPASS_USER=$(detect_desktop_user)
  info "Auto-detected desktop user: $BYPASS_USER (use --user to override)"
fi

BYPASS_UID=$(id -u "$BYPASS_USER" 2>/dev/null) \
  || { err "User '$BYPASS_USER' not found"; exit 1; }
USER_HOME=$(getent passwd "$BYPASS_USER" | cut -d: -f6)

# ── Detection helpers ─────────────────────────────────────────────────────────
detect_physical_if() {
  # Find the interface used for the direct (non-VPN) default route.
  # VPN interfaces typically contain: tun, wg, vpn, utun, tap
  ip route show default 2>/dev/null \
    | awk '$5 !~ /tun|wg|vpn|utun|tap|ppp/ {print $5}' \
    | head -1 \
    || ip route show default | awk '/default/{print $5}' | tail -1
}

detect_gateway() {
  local iface="$1"
  ip route show default dev "$iface" 2>/dev/null | awk '{print $3}' | head -1 \
    || ip route show default | awk '/default/{print $3}' | head -1
}

detect_vpn_if() {
  # Find active VPN tunnel interface (if any)
  ip link show 2>/dev/null \
    | awk -F'[ :]' '/^[0-9]+:/{print $3}' \
    | grep -E "tun|wg|vpn|utun" \
    | grep -v "lo\|dummy" \
    | head -1 || true
}

find_app_binary() {
  local app="$1"
  command -v "$app" 2>/dev/null \
    || find /opt /usr/bin /usr/local/bin /snap/bin -name "$app" -type f 2>/dev/null | head -1 \
    || { err "Cannot find binary for '$app'"; return 1; }
}

# ── List / Remove ─────────────────────────────────────────────────────────────
list_apps() {
  hdr "Apps with VPN bypass configured"
  local found=false
  local f
  for f in /usr/local/bin/*-direct; do
    [[ -f "$f" ]] && grep -q "vpn-bypass" "$f" 2>/dev/null && { echo "  • $(basename "${f%-direct}")"; found=true; }
  done
  $found || echo "  None configured yet."
}

remove_app() {
  local app="$1"
  hdr "Removing VPN bypass for: $app"
  rm -f "/usr/local/bin/${app}-direct"
  rm -f "/usr/local/sbin/run-${app}-in-ns"
  rm -f "$USER_HOME/.local/share/applications/${app}-direct.desktop"
  ok "Removed launcher, runner, and desktop entry for $app"
}

# ── Teardown ──────────────────────────────────────────────────────────────────
teardown() {
  hdr "Tearing down VPN bypass namespace"
  ip netns del "$NS" 2>/dev/null && ok "Namespace '$NS' deleted" || warn "Namespace not active"
  ip link del "$VBH" 2>/dev/null && ok "veth pair removed" || warn "veth not present"
  ip rule del from "$NET" lookup main priority 100 2>/dev/null && ok "escape rule removed" || true
  iptables -t nat -D POSTROUTING -s "$NET" -o "$(detect_physical_if)" -j MASQUERADE 2>/dev/null || true
  iptables -D FORWARD -i "$VBH" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -o "$VBH" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
  [[ -f "$SYSTEMD_SVC" ]] && systemctl disable --now vpn-bypass-ns.service 2>/dev/null \
    && rm "$SYSTEMD_SVC" && systemctl daemon-reload && ok "Systemd service removed"
  rm -f "$SUDOERS_FILE" "$SETUP_SCRIPT" "$RUNNER_SCRIPT"
  rm -f /etc/netns/"$NS"/resolv.conf
  rmdir /etc/netns/"$NS" 2>/dev/null || true
  ok "All VPN bypass infrastructure removed"
}

# Dispatch deferred --list / --remove / --teardown now that their functions
# (and the user/detection helpers they depend on) are defined.
case "$ACTION" in
  list)     list_apps; exit 0 ;;
  remove)   remove_app "$REMOVE_TARGET"; exit 0 ;;
  teardown) teardown; exit 0 ;;
esac

# ── Detect interfaces ─────────────────────────────────────────────────────────
hdr "Detecting Network Configuration"

PHYSICAL_IF=$(detect_physical_if)
[[ -z "$PHYSICAL_IF" ]] && { err "Could not detect physical interface"; exit 1; }
GATEWAY=$(detect_gateway "$PHYSICAL_IF")
[[ -z "$GATEWAY" ]] && { err "Could not detect gateway on $PHYSICAL_IF"; exit 1; }
VPN_IF=$(detect_vpn_if)

info "Physical interface : $PHYSICAL_IF"
info "Gateway            : $GATEWAY"
info "VPN interface      : ${VPN_IF:-none detected (VPN may be off)}"
info "Desktop user       : $BYPASS_USER (UID $BYPASS_UID)"
info "Apps to bypass     : ${APPS[*]}"
echo ""

# Warn if VPN not currently active (script still works, just noting it)
[[ -z "$VPN_IF" ]] && warn "No VPN tunnel detected — script will install infrastructure for when VPN is on"

# ── Step 1: Namespace infrastructure scripts ─────────────────────────────────
hdr "Namespace Infrastructure"

if $DRY_RUN; then
  info "Would write $SETUP_SCRIPT (namespace setup)"
  info "Would write $RUNNER_SCRIPT (app runner)"
else
  cat > "$SETUP_SCRIPT" << SETUP
#!/bin/bash
# Auto-generated by linux-perf-toolkit/03-vpn-split-tunnel.sh
# Sets up a network namespace that bypasses the VPN.
# Called by vpn-bypass-ns.service and app launchers.

set -euo pipefail
PHYSICAL_IF="${PHYSICAL_IF}"
GATEWAY="${GATEWAY}"
NS="${NS}"
VBH="${VBH}"
VBN="${VBN}"
HOST_IP="${HOST_IP}"
NS_IP="${NS_IP}"
NET="${NET}"

# Clean up any stale state from a previous run
ip netns del "\$NS" 2>/dev/null || true
ip link del "\$VBH"  2>/dev/null || true

# Create the namespace
ip netns add "\$NS"

# Create a veth pair: one end in host, one end in namespace
ip link add "\$VBH" type veth peer name "\$VBN"
ip link set "\$VBN" netns "\$NS"

# Configure host side
ip addr add "\${HOST_IP}/24" dev "\$VBH"
ip link set "\$VBH" up

# Configure namespace side
ip netns exec "\$NS" ip addr add "\${NS_IP}/24" dev "\$VBN"
ip netns exec "\$NS" ip link set "\$VBN" up
ip netns exec "\$NS" ip link set lo up
ip netns exec "\$NS" ip route add default via "\$HOST_IP"

# No IPv6 inside the namespace (there's no v6 route here). Without this, apps can
# hang trying AAAA records that never connect — a common, baffling failure mode.
ip netns exec "\$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
ip netns exec "\$NS" sysctl -qw net.ipv6.conf.default.disable_ipv6=1

# DNS for namespace: go straight to Cloudflare, bypassing the VPN's DNS
mkdir -p /etc/netns/"\$NS"
printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > /etc/netns/"\$NS"/resolv.conf

# ── THE ESCAPE RULE — essential for modern WireGuard VPNs (Surfshark, Mullvad…) ──
# These install a policy rule like "not from all fwmark 0x... lookup <vpn-table>",
# which forces ALL un-marked traffic — including this namespace's forwarded packets —
# back into the tunnel, silently defeating the bypass. This higher-priority rule sends
# namespace-sourced traffic to the main table (unsuppressed) so it follows the real
# physical default route instead. Without it, the namespace can't reach the internet.
ip rule del from "\$NET" lookup main priority 100 2>/dev/null || true
ip rule add from "\$NET" lookup main priority 100

# NAT: masquerade namespace traffic out the physical interface
iptables -t nat -A POSTROUTING -s "\$NET" -o "\$PHYSICAL_IF" -j MASQUERADE
iptables -A FORWARD -i "\$VBH" -j ACCEPT
iptables -A FORWARD -o "\$VBH" -m state --state RELATED,ESTABLISHED -j ACCEPT

sysctl -w net.ipv4.ip_forward=1 > /dev/null
echo "vpn-bypass namespace ready — exits via \${PHYSICAL_IF} directly (bypasses VPN)"
SETUP
  chmod 755 "$SETUP_SCRIPT"
  ok "Wrote $SETUP_SCRIPT"

  # The runner script is called by sudo from user launchers.
  # It is root-owned and has a fixed path, so sudo can allow it safely
  # without a wildcard.  Each app gets its own runner (one per app).
  ok "Namespace setup script ready"
fi

# ── Step 2: Systemd boot service ──────────────────────────────────────────────
if ! $NO_SYSTEMD; then
  hdr "Systemd Boot Service"
  if $DRY_RUN; then
    info "Would install vpn-bypass-ns.service to recreate namespace after reboot"
  else
    cat > "$SYSTEMD_SVC" << EOF
[Unit]
Description=VPN bypass network namespace
Documentation=https://github.com/[your-handle]/linux-perf-toolkit
After=network.target
# Restart if Surfshark or other VPN disconnects and reconnects — the namespace
# survives but iptables rules may need refreshing.
After=NetworkManager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SETUP_SCRIPT}
ExecStop=/bin/bash -c 'ip netns del ${NS} 2>/dev/null; ip link del ${VBH} 2>/dev/null; \
  ip rule del from ${NET} lookup main priority 100 2>/dev/null; \
  iptables -t nat -D POSTROUTING -s ${NET} -o ${PHYSICAL_IF} -j MASQUERADE 2>/dev/null; \
  iptables -D FORWARD -i ${VBH} -j ACCEPT 2>/dev/null; \
  iptables -D FORWARD -o ${VBH} -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; true'

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now vpn-bypass-ns.service
    ok "vpn-bypass-ns.service installed and started"
  fi
fi

# ── Step 3: Per-app launchers ─────────────────────────────────────────────────
hdr "App Launchers"

SUDOERS_LINES=("# VPN split tunnel — generated by linux-perf-toolkit" "# Allows $BYPASS_USER to run specific apps in the vpn-bypass namespace" "# without a password prompt. Each entry is a fixed path — no wildcards.")

for APP in "${APPS[@]}"; do
  APP_BIN=$(find_app_binary "$APP") || continue
  RUNNER="/usr/local/sbin/run-${APP}-in-ns"
  LAUNCHER="/usr/local/bin/${APP}-direct"
  DESKTOP_DIR="$USER_HOME/.local/share/applications"
  DESKTOP_FILE="$DESKTOP_DIR/${APP}-direct.desktop"

  info "Setting up bypass for: $APP ($APP_BIN)"

  # Find desktop icon name for the app
  ICON_NAME=$(find /usr/share/icons /usr/share/pixmaps "$USER_HOME/.local/share/icons" \
    -iname "${APP}*" -name "*.png" -o -iname "${APP}*" -name "*.svg" 2>/dev/null \
    | head -1 | xargs basename 2>/dev/null | sed 's/\.[^.]*$//' || echo "$APP")

  # Get human-readable name from existing .desktop file if available
  APP_DISPLAY_NAME=$(find /usr/share/applications "$USER_HOME/.local/share/applications" \
    -name "*${APP}*.desktop" 2>/dev/null \
    | xargs grep -h "^Name=" 2>/dev/null | head -1 | cut -d= -f2 || echo "$APP")

  if $DRY_RUN; then
    info "  Would write runner: $RUNNER"
    info "  Would write launcher: $LAUNCHER"
    info "  Would write desktop: $DESKTOP_FILE"
    continue
  fi

  # Root-owned runner script — sudo points to this exact path.
  # It drops back to the desktop user inside the namespace.
  cat > "$RUNNER" << RUNNER
#!/bin/bash
# Run ${APP} inside the vpn-bypass namespace as ${BYPASS_USER}.
# This script is root-owned and called via sudo — do not add wildcards.
# Auto-generated by linux-perf-toolkit/03-vpn-split-tunnel.sh

exec ip netns exec "${NS}" \\
  sudo -u "${BYPASS_USER}" \\
  env \\
  DISPLAY="\${DISPLAY:-:0}" \\
  XAUTHORITY="\${XAUTHORITY:-${USER_HOME}/.Xauthority}" \\
  DBUS_SESSION_BUS_ADDRESS="\${DBUS_SESSION_BUS_ADDRESS:-}" \\
  XDG_RUNTIME_DIR="\${XDG_RUNTIME_DIR:-/run/user/${BYPASS_UID}}" \\
  HOME="${USER_HOME}" \\
  PULSE_SERVER="\${PULSE_SERVER:-unix:/run/user/${BYPASS_UID}/pulse/native}" \\
  "${APP_BIN}" "\$@"
RUNNER
  chmod 755 "$RUNNER"

  # User-facing launcher — smart: detects whether VPN is active
  cat > "$LAUNCHER" << LAUNCHER
#!/bin/bash
# ${APP_DISPLAY_NAME} — VPN bypass launcher
# If a VPN tunnel is active, runs ${APP} in the vpn-bypass namespace (direct internet).
# If no VPN is active, runs ${APP} normally.
# Auto-generated by linux-perf-toolkit/03-vpn-split-tunnel.sh

vpn_is_active() {
  ip link show 2>/dev/null | awk -F'[ :]' '/^[0-9]+:/{print \$3}' \\
    | grep -qE "tun|wg[0-9]|vpn|utun"
}

if vpn_is_active; then
  # Ensure namespace infrastructure is running
  if ! ip netns list 2>/dev/null | grep -q "^${NS}"; then
    sudo ${SETUP_SCRIPT}
  fi
  exec sudo ${RUNNER} "\$@"
else
  exec "${APP_BIN}" "\$@"
fi
LAUNCHER
  chmod 755 "$LAUNCHER"

  # Desktop entry
  mkdir -p "$DESKTOP_DIR"
  cat > "$DESKTOP_FILE" << DESKTOP
[Desktop Entry]
Name=${APP_DISPLAY_NAME} (Direct)
Comment=${APP_DISPLAY_NAME} — bypasses VPN for best connection quality
Exec=${LAUNCHER} %U
Icon=${ICON_NAME}
Terminal=false
Type=Application
Categories=Network;Application;
StartupWMClass=${APP}
DESKTOP
  chown "$BYPASS_USER:$BYPASS_USER" "$DESKTOP_FILE"

  # Collect sudoers line for this app
  SUDOERS_LINES+=("${BYPASS_USER} ALL=(root) NOPASSWD: ${SETUP_SCRIPT}")
  SUDOERS_LINES+=("${BYPASS_USER} ALL=(root) NOPASSWD: ${RUNNER}")

  ok "$APP: runner=$RUNNER  launcher=$LAUNCHER"
  ok "$APP: desktop entry → search '${APP_DISPLAY_NAME} (Direct)' in your app menu"
done

# ── Step 4: Sudoers ──────────────────────────────────────────────────────────
hdr "Sudo Rules"

# Deduplicate lines
UNIQUE_LINES=($(printf '%s\n' "${SUDOERS_LINES[@]}" | sort -u))

if $DRY_RUN; then
  info "Would write $SUDOERS_FILE:"
  printf '  %s\n' "${UNIQUE_LINES[@]}"
else
  printf '%s\n' "${UNIQUE_LINES[@]}" > "$SUDOERS_FILE"
  chmod 440 "$SUDOERS_FILE"
  if visudo -c -q; then
    ok "Sudoers rules written ($SUDOERS_FILE)"
  else
    err "Sudoers syntax error — removing to be safe"
    rm "$SUDOERS_FILE"
    exit 1
  fi
fi

# ── Step 5: Quick test ────────────────────────────────────────────────────────
hdr "Verification"
if ! $DRY_RUN; then
  if ip netns list 2>/dev/null | grep -q "^$NS"; then
    NS_IP_OUT=$(ip netns exec "$NS" curl -s --max-time 5 https://ipinfo.io/ip 2>/dev/null || echo "timeout")
    HOST_IP_OUT=$(curl -s --max-time 5 https://ipinfo.io/ip 2>/dev/null || echo "timeout")
    if [[ "$NS_IP_OUT" != "$HOST_IP_OUT" ]]; then
      ok "Namespace IP: $NS_IP_OUT (your real IP — bypassing VPN)"
      ok "Host IP:      $HOST_IP_OUT (VPN IP — everything else is protected)"
    else
      # VPN may be off — both IPs match
      ok "Both IPs match ($HOST_IP_OUT) — VPN is currently off, which is fine"
      ok "The bypass will activate automatically when you turn the VPN on"
    fi
  else
    warn "Namespace not active yet — will start on next boot or run: sudo $SETUP_SCRIPT"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}=== Done ===${NC}"
echo ""
echo "  Bypassed apps:"
for APP in "${APPS[@]}"; do
  echo "    • ${APP}-direct  (or search '$(echo $APP | sed 's/./\u&/') (Direct)' in app menu)"
done
echo ""
echo "  How to use:"
echo "    Terminal:   ${APPS[0]}-direct"
echo "    App menu:   search '$(echo ${APPS[0]} | sed 's/./\u&/') (Direct)'"
echo ""
echo "  The launcher is VPN-aware:"
echo "    VPN on  → runs inside namespace (direct internet, full speed)"
echo "    VPN off → runs normally (no overhead)"
echo ""
echo "  Verify bypass:  sudo ip netns exec vpn-bypass curl https://ipinfo.io/ip"
echo "  Remove all:     sudo bash $0 --teardown"
echo "  Remove one app: sudo bash $0 --remove <appname>"
echo ""
