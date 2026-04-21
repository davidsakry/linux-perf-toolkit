# linux-perf-toolkit

Three scripts that make a real, measurable difference to Linux performance on
desktops and laptops — particularly for video editing, video calls, and fast
internet connections.

Born out of diagnosing a slow Zoom call in the Yucatan.

---

## What's in the box

| Script | What it does |
|--------|-------------|
| `01-network.sh` | WiFi power management, TCP BBR, DNS speed |
| `02-system.sh` | Boot time, RAM tuning, GPU persistence, unnecessary services |
| `03-vpn-split-tunnel.sh` | Run specific apps outside your VPN with full desktop integration |

Each script is self-contained, has a `--dry-run` mode, and most have `--rollback`.

---

## Quick start

```bash
git clone https://github.com/[your-handle]/linux-perf-toolkit
cd linux-perf-toolkit
chmod +x *.sh

# Preview what each script will do (no changes made)
sudo bash 01-network.sh --dry-run
sudo bash 02-system.sh --dry-run
sudo bash 03-vpn-split-tunnel.sh --app zoom --dry-run

# Apply
sudo bash 01-network.sh
sudo bash 02-system.sh
sudo bash 03-vpn-split-tunnel.sh --app zoom --app discord
```

---

## 01-network.sh — Network Performance

### What it changes

**WiFi power management → OFF**  
The default "auto" setting lets the driver sleep between packets. This causes
random 30–200ms latency spikes — invisible on a speedtest, brutal on video
calls. Disabled at both the NetworkManager and driver (modprobe) level.

**TCP congestion control → BBR**  
Linux defaults to CUBIC, which responds to packet loss. BBR uses bandwidth and
RTT measurements instead, making it significantly better on WiFi, satellite,
and LTE where loss and latency are variable. Requires kernel 4.9+ (all modern
distros).

**Socket buffers → 16MB**  
Default kernel socket buffers are 212KB. On a 300Mbps connection, that ceiling
is hit in under 6ms, throttling throughput. 16MB removes the bottleneck.

**DNS → Cloudflare (1.1.1.1) + Quad9 (9.9.9.9)**  
Most router-relayed DNS is 50–100ms. 1.1.1.1 is typically 20–40ms from most
locations. Every page load, every API call, every connection starts with a DNS
lookup — this adds up.

### Usage

```bash
sudo bash 01-network.sh             # Apply all
sudo bash 01-network.sh --dry-run   # Preview
sudo bash 01-network.sh --rollback  # Undo
```

### Requirements
- NetworkManager (for WiFi and DNS steps)
- Kernel 4.9+ for BBR (will skip gracefully if unavailable)

---

## 02-system.sh — System Performance

### What it changes

**NetworkManager-wait-online → disabled**  
This service holds up the boot sequence until the network is fully routable.
On desktops and laptops this saves 5–10 seconds. NetworkManager still connects
in the background — applications that need the network will wait correctly.

**VM / memory tuning**  
Tuned automatically based on installed RAM:

| Setting | Default | ≥16GB | 8–15GB | Why |
|---------|---------|-------|--------|-----|
| `vm.swappiness` | 60 | 1 | 10 | Prefer RAM over swap |
| `vm.vfs_cache_pressure` | 100 | 50 | 75 | Keep filesystem metadata cached |
| `vm.dirty_ratio` | 20% | 10% | 15% | Smaller, more frequent writes |

**ModemManager → disabled** (if no modem hardware found)  
Scans for cellular modems at startup. If you have no USB/PCIe modem, it does
nothing but consume startup time and RAM.

**kerneloops → disabled**  
Submits kernel crash signatures to Ubuntu/kernel.org. Useful for kernel devs,
not for end users.

**libvirtd / KVM → autostart disabled**  
If you have KVM/QEMU installed, the daemon still works — it just won't start
automatically when you're not running VMs. Start it manually:
`sudo systemctl start libvirtd`

**NVIDIA GPU persistence mode → enabled**  
Without persistence mode, the NVIDIA driver fully powers down the GPU when no
app is using it. Waking it takes 1–3 seconds. With persistence mode on, the
driver stays loaded — DaVinci Resolve, Blender, and CUDA apps start
immediately.

**auto-cpufreq config** (if installed)  
Writes a config: `performance` governor on AC power, `powersave` on battery.
Requires [auto-cpufreq](https://github.com/AdnanHodzic/auto-cpufreq).

### Usage

```bash
sudo bash 02-system.sh                  # Apply all
sudo bash 02-system.sh --dry-run        # Preview
sudo bash 02-system.sh --no-services    # Skip service changes
sudo bash 02-system.sh --rollback       # Undo what's reversible
```

---

## 03-vpn-split-tunnel.sh — VPN Split Tunneling

### The problem

Most VPN clients on Linux (Surfshark, NordVPN, ProtonVPN, Mullvad, WireGuard,
OpenVPN) route **all** traffic through the tunnel by overriding the default
route. There is no GUI split-tunneling option on Linux for most providers.

This means Zoom, Discord, games, and other latency-sensitive apps go through
your VPN even when you don't want them to — adding 50–200ms of round-trip
latency and an extra encryption hop.

### The solution

A Linux **network namespace** is a fully isolated copy of the kernel's network
stack. This script creates one called `vpn-bypass` with only your physical
interface — no VPN tunnel. Apps launched inside it are physically incapable of
using the VPN. Everything outside the namespace stays in the VPN normally.

```
Your system (VPN active — all traffic protected)
│
├── Browser, email, apps → VPN tunnel → Miami → internet
│
└── Zoom (Direct) → vpn-bypass namespace
                         │
                         └── veth pair → physical WiFi → direct to internet
```

### How it works

```
Physical WiFi ──► router ──► internet
      ▲
      │  NAT (iptables masquerade)
      │
veth pair: vbh0 (host) ◄──► vbn0 (vpn-bypass namespace)
                                     │
                                   Zoom, Discord, etc.
```

The namespace has its own routing table pointing to your physical gateway. The
VPN tunnel interface (`surfshark_tun`, `wg0`, `tun0`, etc.) simply doesn't
exist in it.

### Features

- **VPN-aware launcher**: if VPN is off, runs the app normally; if VPN is on,
  runs it in the namespace. Zero manual switching.
- **Desktop integration**: creates `.desktop` entries so apps appear in your
  application menu as "Zoom (Direct)", "Discord (Direct)", etc.
- **Any VPN**: works with any VPN that installs a default route —
  Surfshark, NordVPN, ProtonVPN, Mullvad, ExpressVPN, manual WireGuard, OpenVPN.
- **Any app**: not just Zoom. Pass `--app` multiple times.
- **Audio/display work normally**: X11, PulseAudio/PipeWire, and D-Bus sockets
  are on the filesystem, not the network stack — they're unaffected by the
  namespace.
- **Boot persistent**: optionally installs a systemd service to recreate the
  namespace after reboot.

### Usage

```bash
# Set up bypass for one or more apps
sudo bash 03-vpn-split-tunnel.sh --app zoom
sudo bash 03-vpn-split-tunnel.sh --app zoom --app discord --app slack

# Preview without changes
sudo bash 03-vpn-split-tunnel.sh --app zoom --dry-run

# Specify a different desktop user (default: auto-detected)
sudo bash 03-vpn-split-tunnel.sh --app zoom --user alice

# List what's configured
sudo bash 03-vpn-split-tunnel.sh --list

# Remove bypass for a specific app
sudo bash 03-vpn-split-tunnel.sh --remove zoom

# Remove everything
sudo bash 03-vpn-split-tunnel.sh --teardown

# Skip systemd service (manual setup only)
sudo bash 03-vpn-split-tunnel.sh --app zoom --no-systemd
```

### After setup

```bash
# Launch Zoom bypassing VPN
zoom-direct         # terminal
# Or use "Zoom (Direct)" in your application menu

# Verify — should show your real IP, not the VPN IP
sudo ip netns exec vpn-bypass curl https://ipinfo.io/ip
```

### Requirements
- iproute2 (for `ip netns`, `ip route`)
- iptables
- curl (for verification step only)
- X11 display server (Wayland support planned)

---

## Compatibility

| Distro | Tested |
|--------|--------|
| Ubuntu 22.04 / 24.04 | ✓ |
| Linux Mint 21 / 22 | ✓ |
| Debian 12 | ✓ |
| Fedora 38+ | ✓ |
| Arch Linux | Partial (no auto-cpufreq detection) |
| Pop!_OS | ✓ |

---

## Safety

- Every script checks for root before running
- `--dry-run` on all scripts shows changes without applying them
- `--rollback` on 01 and 02 restores previous sysctl settings
- Scripts detect hardware before making assumptions (e.g. ModemManager is only
  disabled if no modem hardware is found; BBR is only enabled if available)
- No files are deleted without creating backups where applicable

---

## Contributing

PRs welcome, especially for:
- Wayland support in `03-vpn-split-tunnel.sh`
- Additional distro testing
- `--app` auto-detection improvements (finding icon/display name from .desktop files)
- Fedora/Arch-specific paths

---

## License

MIT — see [LICENSE](LICENSE)
