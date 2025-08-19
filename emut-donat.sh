#!/usr/bin/env bash
# EMUT DONAT - (EMUlaTor anDroid NATive)
# Dev helper untuk Waydroid:
# - Install LXD & Waydroid (repo resmi)
# - Auto start/stop/restart session (fallback bila systemd unit tak ada)
# - Init Image: Vanilla / Custom (mock GPS + disable media) / Full (GMS)
# - Feature Toggles (persist) + Apply
# - Switch Image (Vanilla <-> GApps)
# - Browse / Install / Run APK
# - Run APK + Monitor Resource
# - Resource snapshot
# Tested: Ubuntu 22.04/24.04 (systemd)

set -euo pipefail

# ----------------------------
# Konfigurasi & Paths
# ----------------------------
CONFIG_DIR="${HOME}/.config/emut-donat"
STATE_FILE="${CONFIG_DIR}/state.env"
TOGGLES_FILE="${CONFIG_DIR}/toggles.env"
LOG_FILE="${CONFIG_DIR}/emut-donat.log"
mkdir -p "${CONFIG_DIR}"

# Muat state & toggles jika ada
if [[ -f "${STATE_FILE}" ]]; then source "${STATE_FILE}"; fi
if [[ -f "${TOGGLES_FILE}" ]]; then source "${TOGGLES_FILE}"; fi

# Defaults
APK_PATH="${APK_PATH:-}"
WAYDROID_CHANNEL="${WAYDROID_CHANNEL:-VANILLA}"   # VANILLA or GAPPS
TELEPHONY="${TELEPHONY:-on}"
CONTACTS="${CONTACTS:-on}"
LOCATION="${LOCATION:-on}"
MEDIA="${MEDIA:-off}"
GMS_PREF="${GMS_PREF:-off}"

# Helper simpan
save_state() {
  cat > "${STATE_FILE}" <<EOF
APK_PATH="${APK_PATH}"
WAYDROID_CHANNEL="${WAYDROID_CHANNEL}"
EOF
}
save_toggles() {
  cat > "${TOGGLES_FILE}" <<EOF
TELEPHONY="${TELEPHONY}"
CONTACTS="${CONTACTS}"
LOCATION="${LOCATION}"
MEDIA="${MEDIA}"
GMS_PREF="${GMS_PREF}"
EOF
}

log() { echo "[$(date '+%F %T')] $*" | tee -a "${LOG_FILE}"; }

# ----------------------------
# Header (Block, huruf D jelas)
# ----------------------------
header() {
  clear
  echo "███████╗███╗   ███╗██╗   ██╗████████╗      ██████╗  ██████╗ ███╗   ██╗ █████╗ ████████╗"
  echo "██╔════╝████╗ ████║██║   ██║╚══██╔══╝     ██╔═══██╗██╔═══██╗████╗  ██║██╔══██╗╚══██╔══╝"
  echo "█████╗  ██╔████╔██║██║   ██║   ██║        ██║   ██║██║   ██║██╔██╗ ██║███████║   ██║   "
  echo "██╔══╝  ██║╚██╔╝██║██║   ██║   ██║        ██║   ██║██║   ██║██║╚██╗██║██╔══██║   ██║   "
  echo "███████╗██║ ╚═╝ ██║╚██████╔╝   ██║        ╚██████╔╝╚██████╔╝██║ ╚████║██║  ██║   ██║   "
  echo "╚══════╝╚═╝     ╚═╝ ╚═════╝    ╚═╝         ╚═════╝  ╚═════╝ ╚═╝  ╚═══╝╚═╝  ╚═╝   ╚═╝   "
  echo "                              (EMUlaTor anDroid NATive)"
  echo
}

# ----------------------------
# Progress bar sederhana
# ----------------------------
progress_bar() {
  local seconds="${1:-10}" char="█"
  printf "Progress : ["
  for ((i=0;i<seconds;i++)); do
    printf "%s" "$char"
    sleep 1
  done
  printf "] done\n"
}

# ----------------------------
# Deteksi arsitektur (untuk info)
# ----------------------------
arch() {
  local a
  a="$(uname -m)"
  case "$a" in
    x86_64) echo "x86_64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "$a" ;;
  esac
}

# ----------------------------
# Cek / install dependency
# ----------------------------
ensure_base_deps() {
  log "Installing base deps (curl, jq, aapt, mesa-utils, ca-certs)..."
  sudo apt-get update -y
  sudo apt-get install -y curl jq unzip lzip apt-transport-https ca-certificates || true
  if ! command -v aapt >/dev/null 2>&1; then
    sudo apt-get install -y aapt || true
  fi
  if ! command -v glxinfo >/dev/null 2>&1; then
    sudo apt-get install -y mesa-utils || true
  fi
}

ensure_lxd() {
  if ! snap list 2>/dev/null | grep -q '^lxd '; then
    log "Installing LXD (snap)..."
    sudo snap install lxd
    log "lxd init --auto"
    sudo lxd init --auto
  else
    log "LXD already installed."
  fi
}

ensure_waydroid_pkg() {
  if ! command -v waydroid >/dev/null 2>&1; then
    log "Adding official Waydroid repository..."
    curl -s https://repo.waydro.id | sudo bash
    sudo apt-get update -y
    sudo apt-get install -y waydroid
  else
    log "Waydroid already installed."
  fi
}

ensure_binderfs() {
  if mount | grep -q 'on /dev/binderfs type binder'; then
    log "binderfs already mounted."
    return 0
  fi
  if grep -qw binder /proc/filesystems; then
    log "Mounting binderfs to /dev/binderfs..."
    sudo mkdir -p /dev/binderfs
    sudo mount -t binder binder /dev/binderfs || true
    if mount | grep -q 'on /dev/binderfs type binder'; then
      log "binderfs mounted."
    else
      log "WARN: failed to mount binderfs. Kernel may miss binder support."
    fi
  else
    log "WARN: kernel filesystem 'binder' not present. Check kernel config."
  fi
}

# ----------------------------
# GPU check (peringatan llvmpipe)
# ----------------------------
check_gpu_renderer() {
  if ! command -v glxinfo >/dev/null 2>&1; then return 0; fi
  local r
  r="$(glxinfo 2>/dev/null | awk -F: '/OpenGL renderer string/ {print $2; exit}' | sed 's/^ *//;s/ *$//')"
  [[ -z "$r" ]] && return 0
  log "OpenGL renderer: $r"
  if echo "$r" | grep -iq 'llvmpipe\|softpipe'; then
    echo -e "\n⚠️  Renderer = $r (software). Waydroid UI mungkin lambat/sering crash."
    echo "   Disarankan: install driver GPU (NVIDIA/AMD/Intel) lalu reboot."
    echo
  fi
}

# ----------------------------
# Helper service: ada unit atau tidak?
# ----------------------------
has_systemd_unit() {
  systemctl list-unit-files 2>/dev/null | grep -q '^waydroid-container.service'
}

# Start/Stop/Restart container (fallback jika unit tidak ada)
container_start() {
  if has_systemd_unit; then
    sudo systemctl start waydroid-container
  else
    sudo waydroid container start
  fi
}
container_stop() {
  if has_systemd_unit; then
    sudo systemctl stop waydroid-container || true
  else
    sudo waydroid container stop || true
  fi
}
container_restart() {
  if has_systemd_unit; then
    sudo systemctl restart waydroid-container
  else
    sudo waydroid container stop || true
    sleep 1
    sudo waydroid container start
  fi
}
enable_service_if_exists() {
  sudo systemctl daemon-reload || true
  if has_systemd_unit; then
    sudo systemctl enable --now waydroid-container || true
  else
    log "INFO: waydroid-container.service not found (fallback to manual container start)."
  fi
}

# ----------------------------
# Status & session control
# ----------------------------
waydroid_inited() {
  [[ -d "/var/lib/waydroid/images" ]] && [[ -n "$(ls -A /var/lib/waydroid/images 2>/dev/null || true)" ]]
}

ensure_session() {
  enable_service_if_exists
  # start container jika belum
  if ! waydroid status 2>/dev/null | grep -qi 'Container: RUNNING'; then
    log "Starting container..."
    container_start
    sleep 2
  fi
  # jika belum init, beritahu user
  if ! waydroid_inited; then
    echo "❗ Waydroid belum di-init. Gunakan menu 2) Init Android Image."
    return 1
  fi
  # start session bila belum RUNNING
  if ! waydroid status 2>/dev/null | grep -qi 'Session: RUNNING'; then
    log "Starting session..."
    nohup waydroid session start >>"${LOG_FILE}" 2>&1 &
    sleep 3
  fi
  return 0
}

manage_session_menu() {
  header
  echo "⚙️  Manage Session"
  echo "1) Start"
  echo "2) Stop"
  echo "3) Restart"
  echo "0) Back"
  read -rp "Choose: " c
  case "$c" in
    1) container_start; nohup waydroid session start >>"${LOG_FILE}" 2>&1 & ;;
    2) waydroid session stop || true; container_stop ;;
    3) waydroid session stop || true; container_restart; nohup waydroid session start >>"${LOG_FILE}" 2>&1 & ;;
    0) ;;
    *) echo "Invalid" ;;
  esac
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# Init image helpers
# ----------------------------
do_init_channel() {
  local sys="$1"  # VANILLA or GAPPS
  log "Initializing Waydroid images: -s ${sys} -v ${sys}"
  sudo waydroid init -s "${sys}" -v "${sys}" | tee -a "${LOG_FILE}" &
  progress_bar 25
  WAYDROID_CHANNEL="${sys}"
  save_state
  enable_service_if_exists
}

apply_custom_baseline() {
  log "Applying custom baseline (mock GPS on, disable some media services)..."
  ensure_session || true
  # Mock location (best-effort)
  waydroid shell settings put secure mock_location 1 >/dev/null 2>&1 || true
  # Disable contoh media radio (jika ada)
  waydroid shell 'pm list packages | grep fmradio >/dev/null && pm disable-user --user 0 com.android.fmradio' >/dev/null 2>&1 || true
  log "Custom baseline applied."
}

init_image_menu() {
  header
  echo "📲 Init Android Image"
  echo "   🟢 1) Vanilla Minimal (paling ringan)"
  echo "   🟡 2) Custom (aktifkan Mock GPS, nonaktifkan media)"
  echo "   🔵 3) Full (GMS / Play Services)"
  echo "   0) Back"
  read -rp "Choose: " c
  case "$c" in
    1)
      do_init_channel "VANILLA"
      ;;
    2)
      do_init_channel "VANILLA"
      apply_custom_baseline
      ;;
    3)
      do_init_channel "GAPPS"
      ;;
    0) ;;
    *) echo "Invalid";;
  esac
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# Feature toggles
# ----------------------------
_pm_if_exists() {
  local pkg="$1" action="$2"
  if waydroid shell pm list packages | grep -q "$pkg"; then
    if [[ "$action" == "disable" ]]; then
      waydroid shell pm disable-user --user 0 "$pkg" >/dev/null 2>&1 || true
    else
      waydroid shell pm enable "$pkg" >/devnull 2>&1 || true
    fi
  fi
}

apply_feature_toggles() {
  log "Applying feature toggles..."
  # Telephony
  for p in com.android.phone com.android.providers.telephony com.android.dialer; do
    if [[ "${TELEPHONY}" == "off" ]]; then _pm_if_exists "$p" disable; else _pm_if_exists "$p" enable; fi
  done
  # Contacts/SMS/Email
  for p in com.android.contacts com.android.mms com.android.email com.android.messaging; do
    if [[ "${CONTACTS}" == "off" ]]; then _pm_if_exists "$p" disable; else _pm_if_exists "$p" enable; fi
  done
  # Location
  for p in com.android.location.fused com.google.android.location; do
    if [[ "${LOCATION}" == "off" ]]; then _pm_if_exists "$p" disable; else _pm_if_exists "$p" enable; fi
  done
  # Media (contoh)
  for p in com.android.fmradio; do
    if [[ "${MEDIA}" == "off" ]]; then _pm_if_exists "$p" disable; else _pm_if_exists "$p" enable; fi
  done
  # GMS
  for p in com.google.android.gms com.google.android.gsf com.android.vending; do
    if [[ "${GMS_PREF}" == "off" ]]; then _pm_if_exists "$p" disable; else _pm_if_exists "$p" enable; fi
  done
  save_toggles
  log "Feature toggles applied."
}

feature_toggles_menu() {
  header
  echo "🧩 Feature Toggles"
  echo "Telephony:  ${TELEPHONY}"
  echo "Contacts:   ${CONTACTS}"
  echo "Location:   ${LOCATION}"
  echo "Media:      ${MEDIA}"
  echo "GMS:        ${GMS_PREF}"
  echo "1) Toggle Telephony"
  echo "2) Toggle Contacts"
  echo "3) Toggle Location"
  echo "4) Toggle Media"
  echo "5) Toggle GMS preference"
  echo "6) Apply toggles now"
  echo "0) Back"
  read -rp "Choose: " t
  case "$t" in
    1) TELEPHONY=$([ "$TELEPHONY" = "on" ] && echo off || echo on) ;;
    2) CONTACTS=$([ "$CONTACTS" = "on" ] && echo off || echo on) ;;
    3) LOCATION=$([ "$LOCATION" = "on" ] && echo off || echo on) ;;
    4) MEDIA=$([ "$MEDIA" = "on" ] && echo off || echo on) ;;
    5) GMS_PREF=$([ "$GMS_PREF" = "on" ] && echo off || echo on) ;;
    6) ensure_session || true; apply_feature_toggles ;;
    0) save_toggles; ;;
    *) echo "Invalid" ;;
  esac
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# Switch image (Vanilla <-> GApps)
# ----------------------------
switch_to_channel() {
  local target="$1"
  log "Switching Waydroid channel -> ${target}"
  set +e
  waydroid session stop 2>/dev/null
  container_stop
  if sudo waydroid upgrade -s "${target}" -v "${target}" >>"${LOG_FILE}" 2>&1; then
    log "Upgrade to ${target} succeeded."
  else
    log "Upgrade failed, attempting forced init to ${target}..."
    sudo waydroid init -f -s "${target}" -v "${target}" >>"${LOG_FILE}" 2>&1
  fi
  set -e
  WAYDROID_CHANNEL="${target}"
  save_state
  enable_service_if_exists
  container_start
  nohup waydroid session start >>"${LOG_FILE}" 2>&1 &
}

switch_image_menu() {
  header
  echo "🔄 Switch System Image"
  echo "1) Switch to VANILLA"
  echo "2) Switch to GAPPS"
  echo "0) Back"
  read -rp "Choose: " s
  case "$s" in
    1) switch_to_channel "VANILLA" ;;
    2) switch_to_channel "GAPPS" ;;
    0) ;;
    *) echo "Invalid" ;;
  esac
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# Install all (Install Waydroid & LXD)
# ----------------------------
install_everything_menu() {
  header
  echo "📦 Install Waydroid & LXD"
  ensure_base_deps
  ensure_lxd
  ensure_waydroid_pkg
  ensure_binderfs
  enable_service_if_exists
  check_gpu_renderer
  echo
  echo "Status:"
  echo "- LXD:        $(snap list 2>/dev/null | grep -q '^lxd ' && echo '✅' || echo '❌')"
  echo "- Waydroid:   $(command -v waydroid >/dev/null && echo '✅' || echo '❌')"
  echo "- binderfs:   $(mount | grep -q 'on /dev/binderfs type binder' && echo '✅' || echo '⚠️  (optional)')"
  echo "- Arch host:  $(arch)"
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# APK helpers
# ----------------------------
browse_apk_menu() {
  header
  read -e -rp "📁 Masukkan path APK: " APK_PATH
  if [[ -f "$APK_PATH" ]]; then
    echo "✅ APK ditemukan: $APK_PATH"
    save_state
  else
    echo "❌ File tidak ditemukan."
  fi
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

install_apk_menu() {
  header
  if [[ -z "${APK_PATH}" || ! -f "${APK_PATH}" ]]; then
    echo "⚠️  APK belum dipilih."
    read -e -rp "📁 Masukkan path APK: " APK_PATH
    [[ -f "$APK_PATH" ]] || { echo "❌ File tidak ditemukan."; echo; read -rp "Tekan [Enter]..."; return; }
    save_state
  fi
  if ! ensure_session; then
    echo
    read -rp "Tekan [Enter] untuk kembali ke menu..."
    return
  fi
  echo "[*] Installing APK: ${APK_PATH}"
  waydroid app install "${APK_PATH}" >>"${LOG_FILE}" 2>&1 &
  progress_bar 12
  echo "✅ Selesai."
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

get_pkg_from_apk() {
  command -v aapt >/dev/null 2>&1 || { echo ""; return; }
  aapt dump badging "$1" 2>/dev/null | awk -F"'" '/package: name=/{print $2; exit}'
}

run_apk_menu() {
  header
  if [[ -z "${APK_PATH}" || ! -f "${APK_PATH}" ]]; then
    echo "⚠️  APK belum dipilih."
    read -e -rp "📁 Masukkan path APK: " APK_PATH
    [[ -f "$APK_PATH" ]] || { echo "❌ File tidak ditemukan."; echo; read -rp "Tekan [Enter]..."; return; }
    save_state
  fi
  if ! ensure_session; then
    echo
    read -rp "Tekan [Enter] untuk kembali ke menu..."
    return
  fi
  local pkg
  pkg="$(get_pkg_from_apk "${APK_PATH}")"
  if [[ -z "${pkg}" ]]; then
    echo "❌ Tidak bisa membaca package name dari APK (butuh 'aapt')."
    echo
    read -rp "Tekan [Enter] untuk kembali ke menu..."
    return
  fi
  echo "🚀 Menjalankan ${pkg} ..."
  waydroid app launch "${pkg}" >>"${LOG_FILE}" 2>&1 || echo "❌ Launch gagal. Cek ${LOG_FILE}."
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

run_apk_with_monitor_menu() {
  header
  if [[ -z "${APK_PATH}" || ! -f "${APK_PATH}" ]]; then
    echo "⚠️  APK belum dipilih."
    read -e -rp "📁 Masukkan path APK: " APK_PATH
    [[ -f "$APK_PATH" ]] || { echo "❌ File tidak ditemukan."; echo; read -rp "Tekan [Enter]..."; return; }
    save_state
  fi
  if ! ensure_session; then
    echo
    read -rp "Tekan [Enter] untuk kembali ke menu..."
    return
  fi
  local pkg
  pkg="$(get_pkg_from_apk "${APK_PATH}")"
  if [[ -z "${pkg}" ]]; then
    echo "❌ Tidak bisa membaca package name dari APK (butuh 'aapt')."
    echo
    read -rp "Tekan [Enter] untuk kembali ke menu..."
    return
  fi
  echo "🚀 Menjalankan ${pkg} ..."
  waydroid app launch "${pkg}" >>"${LOG_FILE}" 2>&1 || echo "❌ Launch gagal. Cek ${LOG_FILE}."
  echo
  echo "📊 Monitoring resource Waydroid (Ctrl+C untuk berhenti)..."
  echo "PID   COMMAND                %CPU  %MEM"
  echo "----------------------------------------"
  # loop monitoring sederhana
  trap 'echo; echo "Monitoring stopped."; ' INT
  while true; do
    ps -eo pid,comm,%cpu,%mem --sort=-%cpu | awk 'NR==1 || /waydroid/ {printf "%-5s %-21s %5s %5s\n", $1,$2,$3,$4}' | head -n 6
    sleep 2
  done
}

# ----------------------------
# Resource check (snapshot)
# ----------------------------
resource_menu() {
  header
  echo "📊 Resource Usage (snapshot)"
  echo "--------------------------------------"
  ps -eo pid,comm,%cpu,%mem --sort=-%cpu | awk 'NR==1 || /waydroid|systemd|lxd/' | head -n 15
  echo
  free -h | grep -E "Mem|Swap"
  echo
  read -rp "Tekan [Enter] untuk kembali ke menu..."
}

# ----------------------------
# Menu utama
# ----------------------------
main_menu() {
  while true; do
    header
    local waydroid_stat lxd_stat
    waydroid_stat=$(command -v waydroid >/dev/null && echo "✅" || echo "❌")
    lxd_stat=$(snap list 2>/dev/null | grep -q '^lxd ' && echo "✅" || echo "❌")
    local sess="(unknown)"
    if command -v waydroid >/dev/null 2>&1; then
      sess="$(waydroid status 2>/dev/null | awk -F': ' '/Container|Session/ {print $1": "$2}' | xargs echo)"
    fi

    echo "📦 1) Install Waydroid & LXD     [Waydroid: ${waydroid_stat} | LXD: ${lxd_stat}]"
    echo "📲 2) Init Android Image (Vanilla / Custom / GMS)"
    echo "📁 3) Browse & Install APK"
    echo "🚀 4) Run APK"
    echo "📈 5) Run APK + Monitor Resource"
    echo "📊 6) Check Resource Usage (snapshot)"
    echo "⚙️  7) Manage Session (Start/Stop/Restart)"
    echo "🧩 8) Feature Toggles (Telephony/Contacts/GPS/Media/GMS)"
    echo "🔄 9) Switch System Image (Vanilla ↔ GApps)"
    echo "❌ 0) Exit"
    echo
    echo "ℹ️  Status: ${sess}"
    echo

    read -rp "Choose [0-9]: " opt
    case "$opt" in
      1) install_everything_menu ;;
      2) init_image_menu ;;
      3)
         header
         echo "1) Browse APK"
         echo "2) Install last selected APK"
         echo "0) Back"
         read -rp "Choose: " b
         case "$b" in
           1) browse_apk_menu ;;
           2) install_apk_menu ;;
           0) ;;
           *) echo "Invalid"; sleep 1 ;;
         esac
         ;;
      4) run_apk_menu ;;
      5) run_apk_with_monitor_menu ;;   # realtime monitor
      6) resource_menu ;;
      7) manage_session_menu ;;
      8) feature_toggles_menu ;;
      9) switch_image_menu ;;
      0) echo "Bye!"; exit 0 ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

# ----------------------------
# Entry point
# ----------------------------
main_menu
