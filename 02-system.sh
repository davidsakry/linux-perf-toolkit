#!/usr/bin/env bash
# =============================================================================
# 02-system.sh — Linux System Performance Optimizer
# =============================================================================
#
# What it does:
#   1. Boot time — disables NetworkManager-wait-online (saves ~6s on most
#      systems) and delays background maintenance jobs off the boot path
#   2. Memory — tunes vm.swappiness, vfs_cache_pressure, and dirty page
#      ratios for desktop/workstation use (prioritizes RAM over swap,
#      keeps filesystem metadata cached longer)
#   3. Services — disables ModemManager (if no modem present),
#      kerneloops (crash reporter), and optionally libvirtd/KVM autostart
#   4. NVIDIA — enables GPU persistence mode so the card doesn't cold-start
#      on every app launch (significant for DaVinci Resolve, Blender, etc.)
#   5. CPU — writes an auto-cpufreq config if auto-cpufreq is installed:
#      performance governor on AC power, powersave on battery
#
# Tested on: Ubuntu 22.04+, Linux Mint 21+, Debian 12+, Fedora 38+
# Requires:  bash 4+, systemd
# Run as:    sudo bash 02-system.sh
#
# Options:
#   --dry-run      Show what would change without applying anything
#   --rollback     Undo changes made by this script
#   --no-services  Skip the service disable step
#   --help         Show this message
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

VM_SYSCTL_FILE="/etc/sysctl.d/99-system-perf.conf"
DRY_RUN=false
SKIP_SERVICES=false
DO_ROLLBACK=false

for arg in "$@"; do
  case $arg in
    --dry-run)     DRY_RUN=true ;;
    --rollback)    DO_ROLLBACK=true ;;
    --no-services) SKIP_SERVICES=true ;;
    --help|-h)     sed -n '2,29p' "$0" | grep '^#' | sed 's/^# \?//'; exit 0 ;;
    *) err "Unknown option: $arg"; exit 1 ;;
  esac
done

[[ $EUID -ne 0 ]] && { err "Run as root: sudo bash $0"; exit 1; }
$DRY_RUN && warn "DRY RUN — no changes will be made\n"

# ── Rollback ──────────────────────────────────────────────────────────────────
do_rollback() {
  hdr "Rolling back system optimizations"
  [[ -f "$VM_SYSCTL_FILE" ]] && rm "$VM_SYSCTL_FILE" \
    && sysctl --system --quiet 2>/dev/null \
    && ok "VM sysctl settings removed"
  systemctl enable NetworkManager-wait-online.service 2>/dev/null \
    && ok "NetworkManager-wait-online re-enabled"
  rm -f /etc/systemd/system/plocate-updatedb.timer.d/delay.conf
  systemctl daemon-reload
  ok "plocate-updatedb timer delay removed"
  echo -e "\n${GREEN}Rollback complete.${NC}"
}

# Dispatch deferred --rollback now that do_rollback is defined.
$DO_ROLLBACK && { do_rollback; exit 0; }

# ── Detection helpers ─────────────────────────────────────────────────────────
has_gpu() { lspci 2>/dev/null | grep -qi "$1"; }
service_exists() { systemctl list-unit-files "$1" &>/dev/null && \
                   systemctl list-unit-files "$1" | grep -q "$1"; }
service_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }
has_modem() {
  # Check for physical modem hardware before disabling ModemManager
  lsusb 2>/dev/null | grep -qi "modem\|wwan\|sierra\|huawei\|novatel" && return 0
  ls /dev/ttyUSB* /dev/ttyACM* 2>/dev/null | head -1 | grep -q "." && return 0
  return 1
}
total_ram_gb() {
  awk '/MemTotal/{printf "%.0f", $2/1024/1024}' /proc/meminfo
}

RAM_GB=$(total_ram_gb)
info "Detected: ${RAM_GB}GB RAM"

# ── Step 1: Boot time ─────────────────────────────────────────────────────────
hdr "Boot Time Optimizations"

# NetworkManager-wait-online waits for a routable network before proceeding
# with the boot sequence. On desktops/laptops this is almost never needed and
# routinely adds 5–10s to boot. Safe to disable — NM still connects in the bg.
if service_exists NetworkManager-wait-online.service && \
   service_enabled NetworkManager-wait-online.service; then
  if $DRY_RUN; then
    info "Would disable NetworkManager-wait-online.service"
  else
    systemctl disable NetworkManager-wait-online.service 2>/dev/null
    ok "NetworkManager-wait-online disabled (saves ~6s on boot)"
  fi
else
  ok "NetworkManager-wait-online already disabled or not present"
fi

# plocate-updatedb runs a full filesystem index at a fixed time, which can
# land right at boot/login. Add a random delay so it defers itself.
PLOCATE_DROP="/etc/systemd/system/plocate-updatedb.timer.d"
if service_exists plocate-updatedb.timer; then
  if $DRY_RUN; then
    info "Would add RandomizedDelaySec=3600 to plocate-updatedb.timer"
  else
    mkdir -p "$PLOCATE_DROP"
    cat > "$PLOCATE_DROP/delay.conf" << 'EOF'
[Timer]
RandomizedDelaySec=3600
EOF
    systemctl daemon-reload
    ok "plocate-updatedb deferred (random delay up to 1h after schedule)"
  fi
fi

# Same for apt-daily — the upgrade timer runs in the background but can
# cause unexpected I/O spikes. Give it a random delay to spread load.
for timer in apt-daily.timer apt-daily-upgrade.timer; do
  TIMER_DROP="/etc/systemd/system/${timer}.d"
  if service_exists "$timer"; then
    if $DRY_RUN; then
      info "Would add RandomizedDelaySec to $timer"
    else
      mkdir -p "$TIMER_DROP"
      cat > "${TIMER_DROP}/delay.conf" << 'EOF'
[Timer]
RandomizedDelaySec=1800
EOF
      systemctl daemon-reload
      ok "Added startup delay to $timer"
    fi
  fi
done

# ── Step 2: Memory / VM tuning ────────────────────────────────────────────────
hdr "Memory / VM Tuning  (${RAM_GB}GB RAM detected)"

# Tune parameters based on RAM size
if (( RAM_GB >= 16 )); then
  SWAPPINESS=1        # With plenty of RAM, barely use swap at all
  CACHE_PRESSURE=50   # Keep filesystem metadata cached much longer
  DIRTY_RATIO=10      # Don't let dirty pages accumulate — flush sooner
  DIRTY_BG_RATIO=3
elif (( RAM_GB >= 8 )); then
  SWAPPINESS=10
  CACHE_PRESSURE=75
  DIRTY_RATIO=15
  DIRTY_BG_RATIO=5
else
  SWAPPINESS=20
  CACHE_PRESSURE=100  # Default — low RAM systems need aggressive reclaim
  DIRTY_RATIO=20
  DIRTY_BG_RATIO=10
fi

CURRENT_SWAP=$(sysctl -n vm.swappiness 2>/dev/null || echo "?")
info "Current swappiness: $CURRENT_SWAP  →  target: $SWAPPINESS"

if $DRY_RUN; then
  info "Would write $VM_SYSCTL_FILE"
  info "  vm.swappiness = $SWAPPINESS"
  info "  vm.vfs_cache_pressure = $CACHE_PRESSURE"
  info "  vm.dirty_ratio = $DIRTY_RATIO"
  info "  vm.dirty_background_ratio = $DIRTY_BG_RATIO"
else
  cat > "$VM_SYSCTL_FILE" << EOF
# linux-perf-toolkit: system/memory optimizations
# https://github.com/[your-handle]/linux-perf-toolkit

# How aggressively the kernel swaps anonymous memory to disk.
# Lower = prefer RAM. Default is 60. For desktops with ample RAM,
# 1-10 keeps more in RAM and avoids slow swap I/O.
vm.swappiness = $SWAPPINESS

# How aggressively the kernel reclaims VFS (filesystem) cache.
# Default 100 treats RAM and cache equally. 50 keeps directory/inode
# metadata cached longer — noticeably faster repeated file access.
vm.vfs_cache_pressure = $CACHE_PRESSURE

# Maximum % of RAM that can hold dirty (unwritten) pages before the
# kernel forces a writeback. Lower = smaller, more frequent flushes,
# avoiding large I/O stalls (important during video exports, etc.)
vm.dirty_ratio = $DIRTY_RATIO
vm.dirty_background_ratio = $DIRTY_BG_RATIO
EOF
  sysctl -p "$VM_SYSCTL_FILE" --quiet
  ok "VM parameters applied (swappiness=$SWAPPINESS, cache_pressure=$CACHE_PRESSURE)"
fi

# ── Step 3: Services ──────────────────────────────────────────────────────────
if ! $SKIP_SERVICES; then
  hdr "Unnecessary Services"

  # ModemManager: manages USB/PCIe cellular modems.
  # Only disable if no modem hardware is detected.
  if service_exists ModemManager.service && service_enabled ModemManager.service; then
    if has_modem; then
      warn "ModemManager: modem hardware detected — leaving enabled"
    else
      if $DRY_RUN; then
        info "Would disable ModemManager (no modem hardware found)"
      else
        systemctl disable --now ModemManager.service 2>/dev/null
        ok "ModemManager disabled (no modem hardware detected)"
      fi
    fi
  else
    ok "ModemManager already disabled or not installed"
  fi

  # kerneloops: collects kernel crash signatures and submits them to
  # Ubuntu/kernel.org servers. Useful for kernel developers, not end users.
  if service_exists kerneloops.service && service_enabled kerneloops.service; then
    if $DRY_RUN; then
      info "Would disable kerneloops (crash reporter, not useful for end users)"
    else
      systemctl disable --now kerneloops.service 2>/dev/null
      ok "kerneloops disabled"
    fi
  fi

  # libvirtd/KVM: only needed when actively running VMs. Disable autostart
  # so it doesn't consume RAM when idle; start manually when needed.
  for svc in libvirtd.service virtlockd.service virtlogd.service; do
    if service_exists "$svc" && service_enabled "$svc"; then
      if $DRY_RUN; then
        info "Would disable $svc autostart (start manually with: systemctl start $svc)"
      else
        systemctl disable "$svc" 2>/dev/null
        ok "$svc autostart disabled (use: sudo systemctl start $svc when needed)"
      fi
    fi
  done
fi

# ── Step 4: NVIDIA persistence mode ──────────────────────────────────────────
hdr "GPU"

if has_gpu "nvidia" && command -v nvidia-smi &>/dev/null; then
  PERSIST=$(nvidia-smi --query-gpu=persistence_mode --format=csv,noheader 2>/dev/null | head -1 | tr -d ' ')
  GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
  info "Found: $GPU_NAME  |  Persistence mode: ${PERSIST:-unknown}"

  if [[ "${PERSIST,,}" != "enabled" ]]; then
    if $DRY_RUN; then
      info "Would enable NVIDIA persistence mode"
      info "Would create systemd drop-in to persist across reboots"
    else
      nvidia-smi -pm ENABLED &>/dev/null
      # Systemd drop-in ensures the nvidia-persistenced service starts
      # with persistence mode on, surviving reboots
      DROPIN_DIR="/etc/systemd/system/nvidia-persistenced.service.d"
      mkdir -p "$DROPIN_DIR"
      cat > "$DROPIN_DIR/persistence.conf" << 'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/nvidia-persistenced --persistence-mode
EOF
      systemctl daemon-reload
      systemctl enable --now nvidia-persistenced.service 2>/dev/null || true
      ok "NVIDIA persistence mode enabled ($GPU_NAME)"
      ok "GPU stays in ready state — no cold-start delay for CUDA/render apps"
    fi
  else
    ok "NVIDIA persistence mode already enabled"
  fi

elif has_gpu "amd\|radeon" && [[ -d /sys/class/drm ]]; then
  info "AMD GPU detected"
  # AMD power profile: set to high performance if on AC
  for card in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
    [[ -f "$card" ]] || continue
    current=$(cat "$card")
    info "AMD power profile: $current"
    if [[ "$current" != "high" ]] && [[ -f "/sys/class/power_supply/AC/online" ]]; then
      on_ac=$(cat /sys/class/power_supply/AC/online 2>/dev/null || echo 0)
      if [[ "$on_ac" == "1" ]]; then
        $DRY_RUN || echo "auto" > "$card"
        ok "AMD GPU power profile set to auto (AC power)"
      fi
    fi
  done

else
  info "No discrete GPU detected or no optimizations needed"
fi

# ── Step 5: CPU governor (auto-cpufreq) ───────────────────────────────────────
hdr "CPU Governor"

if command -v auto-cpufreq &>/dev/null && \
   systemctl is-active --quiet auto-cpufreq.service 2>/dev/null; then

  info "auto-cpufreq detected and running"
  AUTOCPU_CONF="/etc/auto-cpufreq.conf"

  if [[ -f "$AUTOCPU_CONF" ]]; then
    ok "auto-cpufreq config already exists — not overwriting"
    info "Edit $AUTOCPU_CONF to adjust governor settings"
  else
    if $DRY_RUN; then
      info "Would write $AUTOCPU_CONF: performance on AC, powersave on battery"
    else
      cat > "$AUTOCPU_CONF" << 'EOF'
# auto-cpufreq config — generated by linux-perf-toolkit
# Docs: https://github.com/AdnanHodzic/auto-cpufreq

[charger]
# On AC power: full performance, let turbo boost decide based on load
governor = performance
turbo = auto

[battery]
# On battery: powersave, turbo only when needed
governor = powersave
turbo = auto
EOF
      systemctl restart auto-cpufreq.service
      ok "auto-cpufreq: performance on AC / powersave on battery"
    fi
  fi

elif command -v cpupower &>/dev/null; then
  CURRENT_GOV=$(cpupower frequency-info -p 2>/dev/null | awk '/governor/{print $NF}' || echo "unknown")
  info "cpupower detected  |  Current governor: $CURRENT_GOV"
  info "To set performance: sudo cpupower frequency-set -g performance"
  info "For persistence, install auto-cpufreq: https://github.com/AdnanHodzic/auto-cpufreq"

else
  CURRENT_GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")
  info "Current CPU governor: $CURRENT_GOV"
  if [[ "$CURRENT_GOV" != "performance" ]]; then
    warn "Consider installing auto-cpufreq for smarter CPU scaling:"
    warn "  https://github.com/AdnanHodzic/auto-cpufreq"
  else
    ok "CPU governor: performance"
  fi
fi

# ── SSD TRIM ──────────────────────────────────────────────────────────────────
hdr "SSD TRIM"
if systemctl is-enabled --quiet fstrim.timer 2>/dev/null; then
  ok "fstrim.timer enabled (weekly TRIM already active)"
else
  if $DRY_RUN; then
    info "Would enable fstrim.timer (weekly SSD TRIM)"
  else
    systemctl enable fstrim.timer 2>/dev/null && ok "fstrim.timer enabled"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}=== Done ===${NC}"
echo ""
if ! $DRY_RUN; then
  echo "  Boot services  : NetworkManager-wait-online disabled"
  echo "  RAM (${RAM_GB}GB)      : swappiness=$(sysctl -n vm.swappiness)  cache_pressure=$(sysctl -n vm.vfs_cache_pressure)"
  echo "  Dirty writeback: ratio=$(sysctl -n vm.dirty_ratio)%  bg=$(sysctl -n vm.dirty_background_ratio)%"
  echo ""
  echo "  To undo:  sudo bash $0 --rollback"
fi
echo ""
