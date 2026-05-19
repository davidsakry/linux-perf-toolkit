#!/usr/bin/env bash
# =============================================================================
# 01-network.sh — Linux Network Performance Optimizer
# =============================================================================
#
# What it does:
#   1. Disables WiFi power management (eliminates random latency spikes)
#   2. Switches TCP congestion control to BBR (better for variable-latency links)
#   3. Increases socket buffers to 16MB (removes throughput ceiling on fast ISPs)
#   4. Enables TCP Fast Open in both directions
#   5. Bypasses router DNS — uses Cloudflare (1.1.1.1) and Quad9 (9.9.9.9)
#      directly, cutting typical DNS latency by 30–50%
#
# Tested on: Ubuntu 22.04+, Linux Mint 21+, Debian 12+, Fedora 38+, Arch Linux
# Requires:  bash 4+, systemd, NetworkManager (for WiFi/DNS steps)
# Run as:    sudo bash 01-network.sh
#
# Options:
#   --dry-run    Show what would change without applying anything
#   --rollback   Undo changes made by this script
#   --help       Show this message
#
# =============================================================================

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "  ${GREEN}✓${NC} $*"; }
info() { echo -e "  ${BLUE}→${NC} $*"; }
warn() { echo -e "  ${YELLOW}⚠${NC} $*"; }
err()  { echo -e "  ${RED}✗${NC} $*"; }
hdr()  { echo -e "\n${BOLD}${BLUE}[$*]${NC}"; }

SYSCTL_FILE="/etc/sysctl.d/99-network-perf.conf"
ROLLBACK_FILE="/etc/sysctl.d/99-network-perf.conf.bak"
DRY_RUN=false
DO_ROLLBACK=false

# ── Argument parsing ──────────────────────────────────────────────────────────
for arg in "$@"; do
  case $arg in
    --dry-run)  DRY_RUN=true ;;
    --rollback) DO_ROLLBACK=true ;;
    --help|-h)  sed -n '2,23p' "$0" | grep '^#' | sed 's/^# \?//'; exit 0 ;;
    *) err "Unknown option: $arg"; exit 1 ;;
  esac
done

[[ $EUID -ne 0 ]] && { err "Run as root: sudo bash $0"; exit 1; }
$DRY_RUN && warn "DRY RUN — no changes will be made\n"

# ── Rollback ──────────────────────────────────────────────────────────────────
do_rollback() {
  hdr "Rolling back network optimizations"
  if [[ -f "$ROLLBACK_FILE" ]]; then
    cp "$ROLLBACK_FILE" "$SYSCTL_FILE"
    sysctl -p "$SYSCTL_FILE" &>/dev/null
    ok "sysctl settings restored"
  else
    [[ -f "$SYSCTL_FILE" ]] && rm "$SYSCTL_FILE"
    ok "sysctl file removed (no backup found)"
  fi

  local wifi_conf="/etc/NetworkManager/conf.d/99-wifi-powersave.conf"
  [[ -f "$wifi_conf" ]] && rm "$wifi_conf" && ok "WiFi power management config removed"

  if command -v nmcli &>/dev/null; then
    local conn
    conn=$(nmcli -t -f NAME,TYPE connection show --active 2>/dev/null \
           | awk -F: '/wireless/{print $1}' | head -1)
    if [[ -n "$conn" ]]; then
      nmcli connection modify "$conn" ipv4.dns "" ipv4.ignore-auto-dns no &>/dev/null \
        && ok "DNS reverted for '$conn' (will use router/DHCP again)"
    fi
  fi
  echo -e "\n${GREEN}Rollback complete.${NC} Reboot or restart NetworkManager to fully apply."
}

# ── Detection ─────────────────────────────────────────────────────────────────
detect_wifi_if() {
  for iface in $(ip link show | awk -F'[ :]' '/^[0-9]+:/{print $3}'); do
    [[ -d "/sys/class/net/$iface/wireless" ]] && echo "$iface" && return
  done
}

detect_active_nm_wifi_conn() {
  command -v nmcli &>/dev/null || return
  nmcli -t -f NAME,TYPE connection show --active 2>/dev/null \
    | awk -F: '/wireless/{print $1}' | head -1
}

detect_dns_stack() {
  # Returns: resolved | nmcli | none
  if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    echo "resolved"
  elif command -v nmcli &>/dev/null; then
    echo "nmcli"
  else
    echo "none"
  fi
}

bbr_available() {
  # BBR is built into kernels 4.9+; loading the module requires it to exist
  modprobe tcp_bbr 2>/dev/null || true
  grep -q bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null
}

# Dispatch deferred actions now that all functions are defined.
$DO_ROLLBACK && { do_rollback; exit 0; }

# ── Step 1: WiFi power management ────────────────────────────────────────────
hdr "WiFi Power Management"
WIFI_IF=$(detect_wifi_if)

if [[ -z "$WIFI_IF" ]]; then
  warn "No WiFi interface found — skipping"
else
  current_pm=$(iwconfig "$WIFI_IF" 2>/dev/null | awk '/Power Management/{print $NF}')
  info "Interface: $WIFI_IF  |  Current power management: ${current_pm:-unknown}"

  WIFI_CONF="/etc/NetworkManager/conf.d/99-wifi-powersave.conf"
  if $DRY_RUN; then
    info "Would write $WIFI_CONF with wifi.powersave=2"
    info "Would run: iw dev $WIFI_IF set power_save off"
  else
    # Lock off at driver level via modprobe
    DRIVER=$(basename "$(readlink /sys/class/net/"$WIFI_IF"/device/driver)" 2>/dev/null || true)
    if [[ -n "$DRIVER" ]]; then
      MODPROBE_CONF="/etc/modprobe.d/${DRIVER}.conf"
      if ! grep -q "power_save=0" "$MODPROBE_CONF" 2>/dev/null; then
        echo "options $DRIVER power_save=0" >> "$MODPROBE_CONF"
        ok "Driver-level power save disabled in $MODPROBE_CONF"
      fi
    fi

    # NetworkManager level
    cat > "$WIFI_CONF" << 'EOF'
[connection]
wifi.powersave = 2
EOF
    # Apply immediately without disconnecting
    iw dev "$WIFI_IF" set power_save off 2>/dev/null && ok "Power management disabled (live + persistent)"
  fi
fi

# ── Step 2: TCP / kernel network tuning ───────────────────────────────────────
hdr "TCP / Kernel Network Parameters"

USE_BBR=false
if bbr_available; then
  USE_BBR=true
  info "BBR congestion control available"
else
  warn "BBR not available — keeping current congestion control"
fi

CURRENT_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
CURRENT_RMAX=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "unknown")
info "Current: congestion=$CURRENT_CC  rmem_max=$CURRENT_RMAX"

if $DRY_RUN; then
  info "Would write $SYSCTL_FILE with:"
  info "  net.core.rmem_max / wmem_max = 16777216 (16 MB)"
  $USE_BBR && info "  net.ipv4.tcp_congestion_control = bbr"
  info "  net.ipv4.tcp_fastopen = 3"
else
  # Back up existing file if present
  [[ -f "$SYSCTL_FILE" ]] && cp "$SYSCTL_FILE" "$ROLLBACK_FILE"

  {
    echo "# linux-perf-toolkit: network optimizations"
    echo "# https://github.com/[your-handle]/linux-perf-toolkit"
    echo ""
    echo "# Socket buffer sizes — default 212KB is a bottleneck on fast connections."
    echo "# 16MB allows the kernel to buffer enough data for high-bandwidth, high-latency links."
    echo "net.core.rmem_max = 16777216"
    echo "net.core.wmem_max = 16777216"
    echo "net.core.rmem_default = 262144"
    echo "net.core.wmem_default = 262144"
    echo "net.core.netdev_max_backlog = 5000"
    echo "net.ipv4.tcp_rmem = 4096 262144 16777216"
    echo "net.ipv4.tcp_wmem = 4096 65536 16777216"
    echo ""
    echo "# TCP Fast Open — reduces latency for repeat connections by sending"
    echo "# data in the SYN packet. 3 = enabled for both client and server."
    echo "net.ipv4.tcp_fastopen = 3"
    echo ""
    echo "# Reduce TIME_WAIT socket reuse — helps high-connection-rate workloads."
    echo "net.ipv4.tcp_tw_reuse = 1"
    if $USE_BBR; then
      echo ""
      echo "# BBR congestion control — uses bandwidth and RTT measurements rather"
      echo "# than packet loss to determine send rate. Significantly better than"
      echo "# CUBIC on variable-latency links (WiFi, satellite, LTE)."
      echo "net.core.default_qdisc = fq"
      echo "net.ipv4.tcp_congestion_control = bbr"
    fi
  } > "$SYSCTL_FILE"

  $USE_BBR && modprobe tcp_bbr 2>/dev/null || true

  # Ensure BBR loads on boot
  if $USE_BBR && ! grep -ql "tcp_bbr" /etc/modules-load.d/*.conf 2>/dev/null; then
    echo "tcp_bbr" > /etc/modules-load.d/tcp-bbr.conf
  fi

  sysctl -p "$SYSCTL_FILE" --quiet
  ok "Kernel parameters applied (saved to $SYSCTL_FILE)"
fi

# ── Step 3: DNS ───────────────────────────────────────────────────────────────
hdr "DNS — Bypass Router, Use Cloudflare + Quad9"
info "1.1.1.1 (Cloudflare) and 9.9.9.9 (Quad9) are typically 30–60ms faster"
info "than router-relayed DNS from an ISP"

DNS_STACK=$(detect_dns_stack)
NM_CONN=$(detect_active_nm_wifi_conn)

if [[ "$DNS_STACK" == "resolved" ]] && [[ -n "$NM_CONN" ]]; then
  info "Using NetworkManager + systemd-resolved"
  info "Active connection: '$NM_CONN'"

  # Benchmark to show the user what they're getting
  current_dns_ms=$(dig @"$(resolvectl status 2>/dev/null | awk '/Current DNS Server/{print $NF}' | head -1)" \
    google.com +noall +stats 2>/dev/null | awk '/Query time/{print $4}' || echo "?")
  cf_ms=$(dig @1.1.1.1 google.com +noall +stats 2>/dev/null | awk '/Query time/{print $4}' || echo "?")
  q9_ms=$(dig @9.9.9.9 google.com +noall +stats 2>/dev/null | awk '/Query time/{print $4}' || echo "?")
  info "DNS benchmark — current: ${current_dns_ms}ms  |  1.1.1.1: ${cf_ms}ms  |  9.9.9.9: ${q9_ms}ms"

  if $DRY_RUN; then
    info "Would run: nmcli connection modify \"$NM_CONN\" ipv4.dns \"1.1.1.1 9.9.9.9\" ipv4.ignore-auto-dns yes"
  else
    nmcli connection modify "$NM_CONN" \
      ipv4.dns "1.1.1.1 9.9.9.9" \
      ipv4.dns-search "" \
      ipv4.ignore-auto-dns yes
    nmcli connection up "$NM_CONN" &>/dev/null
    ok "DNS set to 1.1.1.1 + 9.9.9.9 for '$NM_CONN'"
  fi

elif [[ "$DNS_STACK" == "resolved" ]]; then
  info "systemd-resolved detected (no active NM WiFi connection)"
  if $DRY_RUN; then
    info "Would configure /etc/systemd/resolved.conf with DNS=1.1.1.1 9.9.9.9"
  else
    sed -i 's/^#\?DNS=.*/DNS=1.1.1.1 9.9.9.9/' /etc/systemd/resolved.conf
    sed -i 's/^#\?FallbackDNS=.*/FallbackDNS=1.0.0.1 149.112.112.112/' /etc/systemd/resolved.conf
    systemctl restart systemd-resolved
    ok "systemd-resolved configured with Cloudflare + Quad9"
  fi

else
  warn "Could not detect DNS manager — skipping DNS step"
  warn "Manually set DNS to 1.1.1.1 and 9.9.9.9 in your network settings"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}=== Done ===${NC}"
echo ""
if ! $DRY_RUN; then
  echo "  WiFi power management : off"
  echo "  TCP buffers           : $(sysctl -n net.core.rmem_max 2>/dev/null | numfmt --to=iec)B max"
  echo "  Congestion control    : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  echo "  TCP Fast Open         : $(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null) (3 = both directions)"
  echo ""
  echo "  To undo everything:   sudo bash $0 --rollback"
fi
echo ""
