#!/usr/bin/env bash
# ============================================================
#  ez-update.sh — Fedora update automation
#  Always runs: DNF config, RPM Fusion, system packages,
#               firmware, essentials, clean up.
#  Opt-in via flags: kernel, drivers, Flatpak, Snap.
#
#  Usage: sudo ./ez-update.sh [OPTIONS]
#    -k, --kernel     include kernel update
#    -d, --drivers    include driver update (NVIDIA/AMD/Intel)
#    -f, --flatpak    include Flatpak update
#    -s, --snap       include Snap update
#    -a, --all        include all opt-in sections
#    -n, --dry-run    no changes, print commands only
#    -v, --verbose    show full command output
#    -h, --help       show this help
# ============================================================
set -euo pipefail
IFS=$'\n\t'

# ── Script metadata ────────────────────────────────────────────
readonly SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_VERSION="2.1.0"
readonly LOG_FILE="/var/log/ez-update-$(date +%Y%m%d-%H%M%S).log"
readonly LOCK_FILE="/var/run/ez-update.lock"

# ── Colour output ──────────────────────────────────────────────
if [[ -t 1 ]]; then   # only colourise when stdout is a terminal
  RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
  CYAN='\033[0;36m'; BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'
else
  RED=''; YELLOW=''; GREEN=''; CYAN=''; BLUE=''; BOLD=''; RESET=''
fi

info()    { echo -e "${CYAN}[INFO]${RESET}    $*"; }
ok()      { echo -e "${GREEN}[OK]${RESET}      $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}    $*"; }
error()   { echo -e "${RED}[ERROR]${RESET}   $*" >&2; }
step()    { echo -e "${BLUE}[STEP]${RESET}    $*"; }
header()  { echo -e "\n${BOLD}${CYAN}┌─────────────────────────────────────────┐${RESET}"; \
            printf "${BOLD}${CYAN}│  %-39s │${RESET}\n" "$*"; \
            echo -e "${BOLD}${CYAN}└─────────────────────────────────────────┘${RESET}"; }
dryrun()  { echo -e "${YELLOW}[DRY-RUN]${RESET} $*"; }

# ── Option defaults ────────────────────────────────────────────
# Kernel, drivers, Flatpak and Snap are OPT-IN.
# Pass the matching flag to include them; omitting runs the safe core only.
DO_KERNEL=false
DO_DRIVERS=false
DO_FLATPAK=false
DO_SNAP=false
DRY_RUN=false
VERBOSE=false
REBOOT_NEEDED=false

# ── Section result tracking ────────────────────────────────────
declare -A SECTION_STATUS=()

# ── Timing helpers ─────────────────────────────────────────────
_SECTION_START=0
section_start() { _SECTION_START=$(date +%s); }
section_elapsed() {
  local elapsed=$(( $(date +%s) - _SECTION_START ))
  echo "${elapsed}s"
}

# ── Help ───────────────────────────────────────────────────────
usage() {
  cat <<EOF
${BOLD}${SCRIPT_NAME} v${SCRIPT_VERSION}${RESET} — Fedora update automation

${BOLD}Usage:${RESET}
  sudo $SCRIPT_NAME [OPTIONS]

${BOLD}Always runs:${RESET}
  DNF config · RPM Fusion · system packages · firmware · essentials · clean up

${BOLD}Opt-in options:${RESET}
  -k, --kernel     Include kernel update
  -d, --drivers    Include graphics/network driver update
  -f, --flatpak    Include Flatpak update
  -s, --snap       Include Snap update
  -a, --all        Include all of the above (kernel + drivers + flatpak + snap)

${BOLD}Other options:${RESET}
  -n, --dry-run    Print commands only — make no changes
  -v, --verbose    Show full command output (not suppressed)
  -h, --help       Show this help and exit

${BOLD}Examples:${RESET}
  sudo $SCRIPT_NAME              # core update only (safe, fast)
  sudo $SCRIPT_NAME -k -d        # core + kernel + drivers
  sudo $SCRIPT_NAME --all        # everything
  sudo $SCRIPT_NAME -a --dry-run # preview full run
EOF
  exit 0
}

# ── Argument parsing (supports both -x and --long-opt) ─────────
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -k|--kernel)   DO_KERNEL=true   ;;
      -d|--drivers)  DO_DRIVERS=true  ;;
      -f|--flatpak)  DO_FLATPAK=true  ;;
      -s|--snap)     DO_SNAP=true     ;;
      -a|--all)      DO_KERNEL=true; DO_DRIVERS=true; DO_FLATPAK=true; DO_SNAP=true ;;
      -n|--dry-run)  DRY_RUN=true     ;;
      -v|--verbose)  VERBOSE=true     ;;
      -h|--help)     usage            ;;
      --)            shift; break     ;;
      -*)
        # Handle combined short flags like -kdf
        local flags="${1#-}"
        while [[ -n "$flags" ]]; do
          case "${flags:0:1}" in
            k) DO_KERNEL=true  ;;
            d) DO_DRIVERS=true ;;
            f) DO_FLATPAK=true ;;
            s) DO_SNAP=true    ;;
            a) DO_KERNEL=true; DO_DRIVERS=true; DO_FLATPAK=true; DO_SNAP=true ;;
            n) DRY_RUN=true    ;;
            v) VERBOSE=true    ;;
            h) usage           ;;
            *) error "Unknown flag: -${flags:0:1}"; usage ;;
          esac
          flags="${flags:1}"
        done
        ;;
      *) error "Unknown argument: $1"; usage ;;
    esac
    shift
  done
}

# ── Root check ─────────────────────────────────────────────────
check_root() {
  if [[ $EUID -ne 0 ]]; then
    error "This script must be run as root."
    echo "  Try: sudo $SCRIPT_NAME $*"
    exit 1
  fi
}

# ── Lock file (prevent concurrent runs) ───────────────────────
acquire_lock() {
  if [[ -e "$LOCK_FILE" ]]; then
    local pid
    pid=$(cat "$LOCK_FILE" 2>/dev/null || echo "unknown")
    error "Another instance is running (PID ${pid}). Remove ${LOCK_FILE} if stale."
    exit 1
  fi
  echo $$ > "$LOCK_FILE"
}

# ── Trap: cleanup on exit ──────────────────────────────────────
cleanup() {
  local exit_code=$?
  rm -f "$LOCK_FILE"
  if [[ $exit_code -ne 0 ]]; then
    error "Script exited unexpectedly (code ${exit_code})."
    $DRY_RUN || info "Check log: ${LOG_FILE}"
  fi
}
trap cleanup EXIT
trap 'error "Interrupted."; exit 130' INT TERM

# ── Safe command runner ────────────────────────────────────────
# Uses an array — no eval, safe for arguments with spaces.
run() {
  if $DRY_RUN; then
    dryrun "$*"
    return 0
  fi
  if $VERBOSE; then
    "$@"
  else
    "$@" &>/dev/null
  fi
}

# ── Check if a command exists ──────────────────────────────────
cmd_exists() { command -v "$1" &>/dev/null; }

# ── Mark section result ────────────────────────────────────────
section_ok()   { SECTION_STATUS["$1"]="${GREEN}PASS${RESET} ($(section_elapsed))"; }
section_skip() { SECTION_STATUS["$1"]="${YELLOW}SKIP${RESET}"; }
section_fail() { SECTION_STATUS["$1"]="${RED}FAIL${RESET}"; }

# ════════════════════════════════════════════════════════════════
#  SECTION 1 — DNF CONFIGURATION
# ════════════════════════════════════════════════════════════════
configure_dnf() {
  header "DNF Configuration"
  section_start
  local conf="/etc/dnf/dnf.conf"

  declare -A opts=(
    [fastestmirror]="True"
    [max_parallel_downloads]="10"
    [defaultyes]="True"
    [keepcache]="False"
    [countme]="False"
  )

  local changed=0
  for key in "${!opts[@]}"; do
    local val="${opts[$key]}"
    if grep -qE "^${key}\s*=" "$conf" 2>/dev/null; then
      local current
      current=$(grep -E "^${key}\s*=" "$conf" | cut -d= -f2 | tr -d ' ')
      if [[ "$current" != "$val" ]]; then
        step "Updating ${key}: ${current} → ${val}"
        run sed -i "s|^${key}.*|${key}=${val}|" "$conf"
        (( changed++ )) || true
      else
        info "${key} already set to ${val}"
      fi
    else
      step "Adding ${key}=${val} to dnf.conf"
      run bash -c "echo '${key}=${val}' >> ${conf}"
      (( changed++ )) || true
    fi
  done

  [[ $changed -gt 0 ]] && ok "${changed} dnf.conf setting(s) applied" || ok "dnf.conf already optimal"
  section_ok "DNF Config"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 2 — RPM FUSION
# ════════════════════════════════════════════════════════════════
enable_rpmfusion() {
  header "RPM Fusion Repositories"
  section_start
  local fedora_ver
  fedora_ver=$(rpm -E %fedora)

  for type in free nonfree; do
    local pkg="rpmfusion-${type}-release"
    if ! rpm -q "$pkg" &>/dev/null; then
      step "Enabling RPM Fusion ${type}…"
      run dnf install -y \
        "https://mirrors.rpmfusion.org/${type}/fedora/${pkg}-${fedora_ver}.noarch.rpm"
      ok "RPM Fusion ${type} enabled"
    else
      ok "RPM Fusion ${type} already active"
    fi
  done
  section_ok "RPM Fusion"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 3 — SYSTEM PACKAGES
# ════════════════════════════════════════════════════════════════
update_system_packages() {
  header "System Package Update"
  section_start
  step "Refreshing metadata…"
  run dnf makecache --refresh -y
  step "Upgrading all packages…"
  run dnf upgrade -y
  ok "System packages up to date"
  section_ok "System Packages"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 4 — KERNEL
# ════════════════════════════════════════════════════════════════
update_kernel() {
  if ! $DO_KERNEL; then
    info "Kernel update not requested (use -k / --kernel to include)"
    section_skip "Kernel"
    return 0
  fi

  header "Kernel Update"
  section_start

  local current_kernel latest_version latest_release latest_kernel
  current_kernel=$(uname -r)
  latest_version=$(dnf info kernel 2>/dev/null | awk '/^Version/{print $3}' | tail -1)
  latest_release=$(dnf info kernel 2>/dev/null | awk '/^Release/{print $3}' | tail -1)
  # Normalise arch suffix to match `uname -r` format
  local arch; arch=$(uname -m)
  latest_kernel="${latest_version}-${latest_release%.fc*}.$(echo "$latest_release" | grep -oP 'fc\d+')\.${arch}"

  info "Running  : ${current_kernel}"
  info "Available: ${latest_kernel:-unknown}"

  if [[ -n "$latest_kernel" && "$current_kernel" != "$latest_kernel" ]]; then
    step "Installing new kernel…"
    run dnf install -y kernel kernel-devel kernel-headers
    ok "Kernel packages installed — reboot to activate"
    REBOOT_NEEDED=true

    step "Pruning old kernels (keeping 3)…"
    local old_kernels
    old_kernels=$(dnf repoquery --installonly --latest-limit=-3 -q 2>/dev/null || true)
    if [[ -n "$old_kernels" ]]; then
      # shellcheck disable=SC2086
      run dnf remove -y $old_kernels
      ok "Old kernels removed"
    else
      info "No old kernels to remove"
    fi
  else
    ok "Kernel is already up to date"
  fi
  section_ok "Kernel"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 5 — GPU & NETWORK DRIVERS
# ════════════════════════════════════════════════════════════════
update_drivers() {
  if ! $DO_DRIVERS; then
    info "Driver update not requested (use -d / --drivers to include)"
    section_skip "Drivers"
    return 0
  fi

  header "Graphics Drivers"
  section_start

  local lspci_out
  lspci_out=$(lspci 2>/dev/null || true)

  if echo "$lspci_out" | grep -qi "nvidia"; then
    _update_nvidia_driver

  elif echo "$lspci_out" | grep -qiE "amd|radeon|amdgpu"; then
    _update_amd_driver

  elif echo "$lspci_out" | grep -qiE "intel.*(graphics|display|uhd|iris|xe)"; then
    _update_intel_driver

  else
    warn "No recognised GPU found — skipping graphics driver update"
  fi

  header "Wi-Fi / Firmware Blobs"
  step "Installing wireless firmware…"
  run dnf install -y "iwl*" linux-firmware
  ok "Wireless firmware up to date"

  section_ok "Drivers"
}

_update_nvidia_driver() {
  info "NVIDIA GPU detected"
  if rpm -q akmod-nvidia &>/dev/null; then
    step "Updating NVIDIA akmod driver…"
    run dnf upgrade -y akmod-nvidia "xorg-x11-drv-nvidia*"
    ok "NVIDIA driver updated"
  else
    step "Installing NVIDIA akmod driver…"
    run dnf install -y akmod-nvidia xorg-x11-drv-nvidia xorg-x11-drv-nvidia-cuda
    ok "NVIDIA driver installed"
    REBOOT_NEEDED=true
    warn "Reboot required to load new NVIDIA kernel module"
  fi

  # CUDA extras (non-fatal)
  if ! rpm -q nvidia-settings &>/dev/null; then
    step "Adding nvidia-settings…"
    run dnf install -y nvidia-settings || warn "nvidia-settings install failed (non-fatal)"
  fi
}

_update_amd_driver() {
  info "AMD GPU detected"
  run dnf install -y \
    mesa-dri-drivers mesa-vulkan-drivers \
    mesa-va-drivers mesa-vdpau-drivers \
    vulkan-loader xorg-x11-drv-amdgpu
  ok "AMD (Mesa/amdgpu) drivers updated"
}

_update_intel_driver() {
  info "Intel GPU detected"
  run dnf install -y \
    mesa-dri-drivers mesa-vulkan-drivers \
    intel-media-driver intel-gmmlib
  ok "Intel graphics drivers updated"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 6 — FIRMWARE (fwupd)
# ════════════════════════════════════════════════════════════════
update_firmware() {
  header "Firmware (fwupd)"
  section_start

  if ! cmd_exists fwupdmgr; then
    step "Installing fwupd…"
    run dnf install -y fwupd
  fi

  step "Refreshing firmware metadata…"
  run fwupdmgr refresh --force || warn "fwupdmgr refresh failed (non-fatal)"
  step "Checking for firmware updates…"
  run fwupdmgr get-updates   || true   # exits non-zero when nothing to do
  step "Applying firmware updates…"
  run fwupdmgr update --no-reboot-check -y || true
  ok "Firmware check complete"
  section_ok "Firmware"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 7 — FLATPAK
# ════════════════════════════════════════════════════════════════
update_flatpak() {
  if ! $DO_FLATPAK; then
    info "Flatpak update not requested (use -f / --flatpak to include)"
    section_skip "Flatpak"
    return 0
  fi

  header "Flatpak"
  section_start

  if ! cmd_exists flatpak; then
    step "Installing Flatpak…"
    run dnf install -y flatpak
  fi

  if ! flatpak remote-list 2>/dev/null | grep -q "^flathub"; then
    step "Adding Flathub remote…"
    run flatpak remote-add --if-not-exists flathub \
      https://flathub.org/repo/flathub.flatpakrepo
  fi

  step "Updating Flatpak apps…"
  run flatpak update -y
  step "Removing unused Flatpak runtimes…"
  run flatpak uninstall --unused -y
  ok "Flatpak apps up to date"
  section_ok "Flatpak"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 8 — SNAP
# ════════════════════════════════════════════════════════════════
update_snap() {
  if ! $DO_SNAP; then
    info "Snap update not requested (use -s / --snap to include)"
    section_skip "Snap"
    return 0
  fi

  if ! cmd_exists snap; then
    info "Snap not installed — skipping"
    section_skip "Snap"
    return 0
  fi

  header "Snap Packages"
  section_start
  step "Refreshing Snap packages…"
  run snap refresh
  ok "Snap packages updated"
  section_ok "Snap"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 9 — ESSENTIAL PACKAGES & CODECS
# ════════════════════════════════════════════════════════════════
install_essentials() {
  header "Essential Apps & Multimedia Codecs"
  section_start

  local essentials=(
    # Multimedia codecs
    gstreamer1-plugins-bad-free
    gstreamer1-plugins-bad-freeworld
    gstreamer1-plugins-good
    gstreamer1-plugins-base
    gstreamer1-plugin-openh264
    gstreamer1-libav
    ffmpeg
    vlc
    # System tools
    htop
    btop
    fastfetch
    gnome-tweaks
    # Dev basics
    git
    curl
    wget
    vim
    bash-completion
    # Archive tools
    p7zip
    p7zip-plugins
    unrar
  )

  step "Installing missing essential packages…"
  run dnf install -y "${essentials[@]}"
  ok "Essential packages ensured"
  section_ok "Essentials"
}

# ════════════════════════════════════════════════════════════════
#  SECTION 10 — CLEAN UP
# ════════════════════════════════════════════════════════════════
cleanup_packages() {
  header "Clean Up"
  section_start
  step "Removing orphaned packages…"
  run dnf autoremove -y
  step "Cleaning DNF cache…"
  run dnf clean all
  ok "System cleaned"
  section_ok "Clean Up"
}

# ════════════════════════════════════════════════════════════════
#  SUMMARY TABLE
# ════════════════════════════════════════════════════════════════
print_summary() {
  echo -e "\n${BOLD}${CYAN}┌─────────────────────────────────────────┐${RESET}"
  printf  "${BOLD}${CYAN}│  %-39s │${RESET}\n" "Summary"
  echo -e "${BOLD}${CYAN}├──────────────────────────┬──────────────┤${RESET}"
  local section
  for section in \
    "DNF Config" "RPM Fusion" "System Packages" "Kernel" \
    "Drivers" "Firmware" "Flatpak" "Snap" "Essentials" "Clean Up"
  do
    local status="${SECTION_STATUS[$section]:-${YELLOW}NOT RUN${RESET}}"
    printf "${BOLD}${CYAN}│${RESET} %-26s ${BOLD}${CYAN}│${RESET} " "$section"
    echo -e "${status}        ${BOLD}${CYAN}│${RESET}"
  done
  echo -e "${BOLD}${CYAN}└──────────────────────────┴──────────────┘${RESET}"
  $DRY_RUN || echo -e "\n${CYAN}[INFO]${RESET}    Log: ${LOG_FILE}"
  if $REBOOT_NEEDED; then
    echo ""
    warn "A reboot is recommended to activate updated components."
    warn "Run: ${BOLD}sudo reboot${RESET}"
  fi
  echo -e "\n${GREEN}${BOLD}All tasks completed!${RESET}\n"
}

# ════════════════════════════════════════════════════════════════
#  BANNER
# ════════════════════════════════════════════════════════════════
print_banner() {
  echo -e "\n${BOLD}${CYAN}"
  echo "  ███████╗███████╗    ██╗   ██╗██████╗ ██████╗  █████╗ ████████╗███████╗"
  echo "  ██╔════╝╚══███╔╝    ██║   ██║██╔══██╗██╔══██╗██╔══██╗╚══██╔══╝██╔════╝"
  echo "  █████╗    ███╔╝     ██║   ██║██████╔╝██║  ██║███████║   ██║   █████╗  "
  echo "  ██╔══╝   ███╔╝      ██║   ██║██╔═══╝ ██║  ██║██╔══██║   ██║   ██╔══╝  "
  echo "  ███████╗███████╗    ╚██████╔╝██║     ██████╔╝██║  ██║   ██║   ███████╗"
  echo "  ╚══════╝╚══════╝     ╚═════╝ ╚═╝     ╚═════╝ ╚═╝  ╚═╝   ╚═╝   ╚══════╝"
  echo -e "${RESET}"
  echo -e "  ${BOLD}Fedora EZ Update v${SCRIPT_VERSION}${RESET}   |   $(date '+%Y-%m-%d %H:%M:%S')"
  $DRY_RUN && echo -e "  ${YELLOW}${BOLD}★ DRY-RUN MODE — no changes will be made ★${RESET}"

  # Show which opt-in sections are active this run
  local active=()
  $DO_KERNEL  && active+=("kernel")
  $DO_DRIVERS && active+=("drivers")
  $DO_FLATPAK && active+=("flatpak")
  $DO_SNAP    && active+=("snap")
  if [[ ${#active[@]} -gt 0 ]]; then
    echo -e "  ${BOLD}Opt-in sections:${RESET} ${active[*]}"
  else
    echo -e "  ${BOLD}Opt-in sections:${RESET} ${YELLOW}none${RESET} (core update only — use -k -d -f -s or -a)"
  fi
  echo ""
}

# ════════════════════════════════════════════════════════════════
#  MAIN
# ════════════════════════════════════════════════════════════════
main() {
  parse_args "$@"
  check_root "$@"
  acquire_lock

  # Start logging (real runs only)
  if ! $DRY_RUN; then
    exec > >(tee -a "$LOG_FILE") 2>&1
  fi

  print_banner

  configure_dnf
  enable_rpmfusion
  update_system_packages
  update_kernel
  update_drivers
  update_firmware
  update_flatpak
  update_snap
  install_essentials
  cleanup_packages

  print_summary
}

main "$@"
