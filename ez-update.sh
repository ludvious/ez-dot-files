#!/usr/bin/env bash
# ============================================================
#  ez-update.sh — Fedora update automation
#  Updates: packages, kernel, drivers (NVIDIA/AMD), Flatpak,
#           Snap, firmware, and dev tools.
#  Usage: sudo ./fedora-update.sh [OPTIONS]
#    -k  skip kernel update
#    -d  skip driver update
#    -f  skip Flatpak
#    -s  skip Snap
#    -n  dry run (no changes)
#    -h  show help
# ============================================================

set -euo pipefail

# ── Colour output ─────────────────────────────────────────────
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

info() { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error() { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header() { echo -e "\n${BOLD}${CYAN}══ $* ══${RESET}"; }

# ── Option defaults ────────────────────────────────────────────
SKIP_KERNEL=false
SKIP_DRIVERS=false
SKIP_FLATPAK=false
SKIP_SNAP=false
DRY_RUN=false
LOG_FILE="/var/log/fedora-update-$(date +%Y%m%d-%H%M%S).log"

usage() {
  echo -e "${BOLD}Usage:${RESET} sudo $0 [OPTIONS]"
  echo "  -k   skip kernel update"
  echo "  -d   skip driver update"
  echo "  -f   skip Flatpak update"
  echo "  -s   skip Snap update"
  echo "  -n   dry run (print commands, no changes)"
  echo "  -h   this help"
  exit 0
}

while getopts "kdfsnNh" opt; do
  case $opt in
  k) SKIP_KERNEL=true ;;
  d) SKIP_DRIVERS=true ;;
  f) SKIP_FLATPAK=true ;;
  s) SKIP_SNAP=true ;;
  n | N) DRY_RUN=true ;;
  h) usage ;;
  *) usage ;;
  esac
done

# ── Root check ─────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
  error "This script must be run as root: sudo $0 $*"
  exit 1
fi

# ── Dry-run wrapper ────────────────────────────────────────────
run() {
  if $DRY_RUN; then
    echo -e "${YELLOW}[DRY-RUN]${RESET} $*"
  else
    eval "$@"
  fi
}

# ── Start logging ──────────────────────────────────────────────
if ! $DRY_RUN; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

echo -e "\n${BOLD}╔══════════════════════════════════════════╗"
echo -e "║   Fedora EZ Update                       ║"
echo -e "╚══════════════════════════════════════════╝${RESET}"
info "Started at: $(date)"
$DRY_RUN && warn "DRY-RUN mode — no changes will be made"

# ── Helper: check if a command exists ──────────────────────────
cmd_exists() { command -v "$1" &>/dev/null; }

# ════════════════════════════════════════════════════════════════
#  1. DNF CONFIGURATION
# ════════════════════════════════════════════════════════════════
header "DNF optimisation"

DNF_CONF="/etc/dnf/dnf.conf"
declare -A DNF_OPTS=(
  [fastestmirror]="True"
  [max_parallel_downloads]="10"
  [defaultyes]="True"
  [keepcache]="False"
)

for key in "${!DNF_OPTS[@]}"; do
  if ! grep -q "^${key}" "$DNF_CONF" 2>/dev/null; then
    run "echo '${key}=${DNF_OPTS[$key]}' >> $DNF_CONF"
    ok "Added ${key}=${DNF_OPTS[$key]} to dnf.conf"
  else
    info "${key} already set"
  fi
done

# ════════════════════════════════════════════════════════════════
#  2. ENABLE RPM FUSION (free + non-free)
# ════════════════════════════════════════════════════════════════
header "RPM Fusion repositories"

FEDORA_VER=$(rpm -E %fedora)

enable_rpmfusion() {
  local type="$1" # free or nonfree
  local pkg="rpmfusion-${type}-release"
  if ! rpm -q "$pkg" &>/dev/null; then
    info "Enabling RPM Fusion ${type}…"
    run "dnf install -y https://mirrors.rpmfusion.org/${type}/fedora/${pkg}-${FEDORA_VER}.noarch.rpm"
    ok "RPM Fusion ${type} enabled"
  else
    ok "RPM Fusion ${type} already enabled"
  fi
}

enable_rpmfusion free
enable_rpmfusion nonfree

# ════════════════════════════════════════════════════════════════
#  3. SYSTEM PACKAGE UPDATE
# ════════════════════════════════════════════════════════════════
header "System packages (dnf upgrade)"

info "Refreshing metadata…"
run "dnf makecache --refresh -y"

info "Upgrading all packages…"
run "dnf upgrade -y"
ok "System packages updated"

# ════════════════════════════════════════════════════════════════
#  4. KERNEL UPDATE
# ════════════════════════════════════════════════════════════════
if ! $SKIP_KERNEL; then
  header "Kernel"

  CURRENT_KERNEL=$(uname -r)
  LATEST_KERNEL=$(dnf info kernel 2>/dev/null | awk '/^Version/{v=$3} /^Release/{r=$3} END{print v"-"r".x86_64"}')

  info "Running kernel : ${CURRENT_KERNEL}"
  info "Available      : ${LATEST_KERNEL}"

  if [[ "$CURRENT_KERNEL" != "$LATEST_KERNEL" ]]; then
    info "Newer kernel available — installing…"
    run "dnf install -y kernel kernel-devel kernel-headers"
    ok "Kernel installed. Reboot required to activate."

    # Keep only the last 3 kernels
    info "Removing old kernels (keeping 3)…"
    run "dnf remove -y \$(dnf repoquery --installonly --latest-limit=-3 -q)"
  else
    ok "Kernel is already up to date"
  fi
else
  warn "Kernel update skipped (-k flag)"
fi

# ════════════════════════════════════════════════════════════════
#  5. DRIVER UPDATE
# ════════════════════════════════════════════════════════════════
if ! $SKIP_DRIVERS; then
  header "Graphics drivers"

  # ── NVIDIA ───────────────────────────────────────────────────
  if lspci 2>/dev/null | grep -qi "nvidia"; then
    info "NVIDIA GPU detected"

    if rpm -q akmod-nvidia &>/dev/null; then
      info "Updating existing NVIDIA akmod driver…"
      run "dnf upgrade -y akmod-nvidia xorg-x11-drv-nvidia*"
      ok "NVIDIA driver updated"
    else
      info "Installing NVIDIA akmod driver…"
      run "dnf install -y akmod-nvidia xorg-x11-drv-nvidia xorg-x11-drv-nvidia-cuda"
      ok "NVIDIA driver installed"
      warn "Reboot required to load new NVIDIA kernel module"
    fi

    # Optional: CUDA support
    if rpm -q xorg-x11-drv-nvidia-cuda &>/dev/null; then
      ok "CUDA support already installed"
    fi

  # ── AMD ──────────────────────────────────────────────────────
  elif lspci 2>/dev/null | grep -qi "amd\|radeon\|amdgpu"; then
    info "AMD GPU detected"
    run "dnf install -y mesa-dri-drivers mesa-vulkan-drivers vulkan-loader"
    run "dnf install -y xorg-x11-drv-amdgpu"
    ok "AMD (mesa/amdgpu) drivers updated"

  # ── Intel ─────────────────────────────────────────────────────
  elif lspci 2>/dev/null | grep -qi "intel.*graphics\|intel.*display"; then
    info "Intel GPU detected"
    run "dnf install -y mesa-dri-drivers mesa-vulkan-drivers intel-media-driver"
    ok "Intel graphics drivers updated"

  else
    warn "No supported GPU detected — skipping graphics driver update"
  fi

  # ── Wi-Fi / network drivers ───────────────────────────────────
  header "Wi-Fi / firmware"
  run "dnf install -y iwl* linux-firmware"
  ok "Wireless firmware updated"

else
  warn "Driver update skipped (-d flag)"
fi

# ════════════════════════════════════════════════════════════════
#  6. FIRMWARE (fwupd)
# ════════════════════════════════════════════════════════════════
header "Firmware (fwupd)"

if cmd_exists fwupdmgr; then
  run "fwupdmgr refresh --force"
  run "fwupdmgr get-updates || true" # non-fatal if no updates
  run "fwupdmgr update --no-reboot-check -y || true"
  ok "Firmware check complete"
else
  info "fwupd not installed — installing…"
  run "dnf install -y fwupd"
  ok "fwupd installed"
fi

# ════════════════════════════════════════════════════════════════
#  7. FLATPAK UPDATE
# ════════════════════════════════════════════════════════════════
if ! $SKIP_FLATPAK; then
  header "Flatpak"

  if cmd_exists flatpak; then
    # Add Flathub if missing
    if ! flatpak remote-list 2>/dev/null | grep -q flathub; then
      info "Adding Flathub remote…"
      run "flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo"
    fi
    info "Updating all Flatpak apps…"
    run "flatpak update -y"
    run "flatpak uninstall --unused -y"
    ok "Flatpak apps updated"
  else
    info "Flatpak not installed — installing…"
    run "dnf install -y flatpak"
    run "flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo"
    ok "Flatpak installed. You can now install apps from Flathub."
  fi
else
  warn "Flatpak update skipped (-f flag)"
fi

# ════════════════════════════════════════════════════════════════
#  8. SNAP UPDATE (optional)
# ════════════════════════════════════════════════════════════════
if ! $SKIP_SNAP; then
  if cmd_exists snap; then
    header "Snap packages"
    run "snap refresh"
    ok "Snap packages updated"
  fi
else
  warn "Snap update skipped (-s flag)"
fi

# ════════════════════════════════════════════════════════════════
#  9. COMMON APPS & CODEC BUNDLE (install if missing)
# ════════════════════════════════════════════════════════════════
header "Essential apps & multimedia codecs"

ESSENTIAL_PKGS=(
  # Multimedia codecs
  gstreamer1-plugins-{bad-\*,good-\*,base}
  gstreamer1-plugin-openh264
  gstreamer1-libav
  ffmpeg
  vlc
  # System tools
  htop
  neofetch
  gnome-tweaks
  # Dev basics
  git
  curl
  wget
  vim
  # Archive tools
  p7zip
  p7zip-plugins
  unrar
)

info "Installing missing essentials…"
run "dnf install -y ${ESSENTIAL_PKGS[*]}"
ok "Essential packages ensured"

# ════════════════════════════════════════════════════════════════
#  10. CLEAN UP
# ════════════════════════════════════════════════════════════════
header "Clean up"

run "dnf autoremove -y"
run "dnf clean all"
ok "DNF cache and orphan packages cleaned"

# ════════════════════════════════════════════════════════════════
#  11. SUMMARY
# ════════════════════════════════════════════════════════════════
header "Done"

CURRENT_KERNEL_POST=$(uname -r)
info "Current kernel : ${CURRENT_KERNEL_POST}"

if ! $DRY_RUN; then
  info "Log saved to   : ${LOG_FILE}"
fi

echo -e "\n${GREEN}${BOLD}All tasks completed successfully!${RESET}"

# Reboot prompt if kernel was updated
if ! $SKIP_KERNEL && [[ -n "${LATEST_KERNEL:-}" ]] && [[ "$CURRENT_KERNEL_POST" != "$LATEST_KERNEL" ]]; then
  echo ""
  warn "A new kernel was installed. Reboot when ready with: sudo reboot"
fi
