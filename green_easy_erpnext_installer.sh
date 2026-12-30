#!/usr/bin/env bash
set -Eeuo pipefail

# Green ERPNext Installer
# Clean base ERPNext installation + crash Repair / Recovery mode.
# Green Compliance Hub and Green Expense are separate apps.
# Version-aware installer for ERPNext/Frappe v15-v16.
# Designed for Ubuntu 24.04 / 26.04 / 26.10 and Debian 13 VMs and normal sudo users.
# Core repositories: official frappe/erpnext only.
#
# Modes
#   New installation  : fresh bench + site (same flow as before, safer ordering)
#   Repair / Recovery : existing bench after a crash / broken update / broken venv.
#                       Reads the site's installed apps from the database, restores
#                       or re-downloads app code, rebuilds the Python env, Node
#                       packages and assets, migrates, regenerates Redis /
#                       Supervisor / Nginx and restarts. The database is backed up
#                       first and is never dropped or recreated.

APP_NAME="Green ERPNext Installer"
APP_VERSION="4.0.5"
FRAPPE_REPO="https://github.com/frappe/frappe.git"
ERPNEXT_REPO="https://github.com/frappe/erpnext.git"
PAYMENTS_REPO="https://github.com/frappe/payments.git"
ORIG_ARGS=("$@")
LOG_DIR="${HOME}/green_easy_erpnext_installer_logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/install-$(date +%Y%m%d-%H%M%S).log"
LOCK_FILE="/tmp/green_easy_erpnext_installer.lock"
STATE_DIR="${HOME}/.green_easy_erpnext_installer"
# One process owns the installer lock for the entire bootstrap -> dedicated-user
# hand-off. The sudo front-end process keeps holding it while the dedicated-user
# child runs, so the child never re-opens the /tmp lock file as another user.
if [[ "${GREEN_LOCK_INHERITED:-0}" != "1" ]]; then
  # Opened read-only: the file may belong to the other (login / Frappe) user.
  [[ -e "$LOCK_FILE" ]] || : >"$LOCK_FILE"
  exec 9<"$LOCK_FILE"
  flock -n 9 || {
    echo "Another Green ERPNext Installer process is already running." >&2
    echo "If you are sure no installer is running, remove: $LOCK_FILE" >&2
    exit 1
  }
fi
# Single stdout stream (no /dev/tty mirror) prevents duplicate prompts over SSH.
# The real terminal stays available on fd 7/8 for the hand-off to the Frappe user.
exec 7>&1 8>&2
exec > >(tee -a "$LOG_FILE") 2>&1

# ---------- global state ----------
INSTALL_STARTED=0
STATE_STATUS=""
STATE_STEP=""
MODE=""                 # fresh | repair
PLANNED_APPS=()
TEMP_REDIS_QUEUE_STARTED=0
TEMP_REDIS_CACHE_STARTED=0

on_error() {
  local rc=$? line="${BASH_LINENO[0]:-?}"
  printf '  [X] Command failed (exit %s, line %s): %s\n' "$rc" "$line" "${BASH_COMMAND:-?}" >&2
}
on_exit() {
  local rc=$?
  [[ "$rc" -eq 0 ]] && return 0
  stop_install_redis 2>/dev/null || true
  if [[ "$INSTALL_STARTED" -eq 1 ]]; then
    STATE_STATUS="failed"
    save_state 2>/dev/null || true
  fi
  echo
  echo "  Installation stopped (exit $rc)."
  echo "  Log: $LOG_FILE"
  if [[ "$INSTALL_STARTED" -eq 1 ]]; then
    echo "  Fix the reason shown above (internet, disk space, RAM ...) and run the"
    echo "  installer again, choosing: Repair / Recover existing bench"
    echo "     bash green_easy_erpnext_installer.sh --repair"
    echo "  The database is never dropped by Repair mode; it continues from where it stopped."
  fi
}
trap on_error ERR
trap on_exit EXIT

# ---------- UI ----------
# Keep output portable across SSH terminals: ANSI colors are emitted with printf,
# while the logo/separators use plain ASCII so no \033 or Unicode replacement boxes appear.
RESET='\033[0m'; BOLD='\033[1m'; DIM='\033[2m'
GREEN='\033[1;32m'; ORANGE='\033[38;5;208m'; CYAN='\033[38;5;45m'; BLUE='\033[38;5;75m'
YELLOW='\033[38;5;220m'; RED='\033[38;5;203m'; WHITE='\033[97m'

supports_color() {
  [[ -z "${NO_COLOR:-}" ]] || return 1
  [[ "${TERM:-}" != "dumb" ]] || return 1
  # Output is logged through tee, so stdout is a pipe even in a real SSH terminal.
  [[ -t 1 || -t 2 || -e /dev/tty ]]
}
color() { if supports_color; then printf '%b' "$1"; else printf '%s' "$2"; fi; }
line() { printf '%*s\n' "${1:-72}" '' | tr ' ' '-'; }

banner() {
  clear 2>/dev/null || true
  echo
  printf '                         '
  color "${GREEN}${BOLD}" ''; printf 'GREEN'; color "${RESET}" ''
  printf ' '
  color "${ORANGE}${BOLD}" ''; printf 'DIGITIZE'; color "${RESET}" ''
  printf '\n'
  color "${CYAN}" ''; printf '       +--------------------------------------------------------------+\n'; color "${RESET}" ''

  # Classic ANSI banner style. The center E is isolated and colored orange.
  local -a art=(
    '  ██████╗ ██████╗ ███████╗███████╗███╗   ██╗'
    ' ██╔════╝ ██╔══██╗██╔════╝██╔════╝████╗  ██║'
    ' ██║  ███╗██████╔╝█████╗  █████╗  ██╔██╗ ██║'
    ' ██║   ██║██╔══██╗██╔══╝  ██╔══╝  ██║╚██╗██║'
    ' ╚██████╔╝██║  ██║███████╗███████╗██║ ╚████║'
    '  ╚═════╝ ╚═╝  ╚═╝╚══════╝╚══════╝╚═╝  ╚═══╝'
  )
  local a
  for a in "${art[@]}"; do
    printf '       |'
    color "${GREEN}${BOLD}" ''
    printf '%s' "${a:0:18}"
    color "${ORANGE}${BOLD}" ''
    printf '%s' "${a:18:8}"
    color "${GREEN}${BOLD}" ''
    printf '%s' "${a:26}"
    color "${RESET}" ''
    printf '       |\n'
  done

  color "${CYAN}" ''; printf '       +--------------------------------------------------------------+\n'; color "${RESET}" ''
  printf '                         '
  color "${WHITE}${BOLD}" ''; printf 'ERPNext Installer v%s' "$APP_VERSION"; color "${RESET}" ''; printf '\n'
  color "${DIM}" ''; printf '            Clean Base  |  Version-aware  |  Repair & Recovery\n'; color "${RESET}" ''
  printf '                         '
  local heart='💝'; [[ "${TERM:-}" == "linux" ]] && heart='<3'
  color "${ORANGE}${BOLD}" ''; printf 'Made with %s from Pakistan' "$heart"; color "${RESET}" ''
  printf '\n\n'
}

section() { echo; color "${CYAN}${BOLD}" ''; printf '>> %s\n' "$*"; color "${RESET}" ''; line 72; }
ok() { color "${GREEN}" ''; printf '  [OK] %s\n' "$*"; color "${RESET}" ''; }
info() { color "${BLUE}" ''; printf '  [i] %s\n' "$*"; color "${RESET}" ''; }
warn() { color "${YELLOW}" ''; printf '  [!] %s\n' "$*"; color "${RESET}" ''; }
die() { color "${RED}" ''; printf '  [X] %s\n' "$*" >&2; color "${RESET}" ''; exit 1; }
step() { color "${WHITE}${BOLD}" ''; printf '  [%s] %s\n' "$1" "$2"; color "${RESET}" ''; }

# ask_yn "Question" Y|N  -> returns 0 for yes
ask_yn() {
  local ans def="${2:-N}" hint="[y/N]"
  [[ "$def" == "Y" ]] && hint="[Y/n]"
  read -rp "  $1 $hint: " ans || true
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy] ]]
}

# Hide credentials embedded in git URLs (https://user:token@host/...).
mask_url() { sed -E 's#(://)[^/@]+@#\1***@#' <<<"$1"; }

# ---------- release profiles ----------
declare -A F_BRANCH PY_VER NODE_VER DB_VER
F_BRANCH[15]="version-15"; PY_VER[15]="3.11"; NODE_VER[15]="18"; DB_VER[15]="10.6.6+"
F_BRANCH[16]="version-16"; PY_VER[16]="3.14"; NODE_VER[16]="24"; DB_VER[16]="11.8.x"

OS_ID=""
OS_VERSION=""
OS_CODENAME=""
MARIADB_REPO_VERSION=""
PYTHON_BIN=""

# Official app repositories. Custom apps are read from the app's own git remote
# or from ~/.green_easy_erpnext_installer/app-sources.conf (app  git-url  branch).
declare -A APP_REPO CUSTOM_BRANCH
APP_REPO[frappe]="$FRAPPE_REPO"
APP_REPO[erpnext]="$ERPNEXT_REPO"
APP_REPO[hrms]="https://github.com/frappe/hrms.git"
APP_REPO[education]="https://github.com/frappe/education.git"
APP_REPO[healthcare]="https://github.com/frappe/health.git"
APP_REPO[payments]="$PAYMENTS_REPO"
APP_REPO[crm]="https://github.com/frappe/crm.git"
APP_REPO[insights]="https://github.com/frappe/insights.git"
APP_REPO[helpdesk]="https://github.com/frappe/helpdesk.git"
APP_REPO[lms]="https://github.com/frappe/lms.git"

declare -A APP_BRANCH_15 APP_BRANCH_16
APP_BRANCH_15[frappe]="version-15"; APP_BRANCH_15[erpnext]="version-15"
APP_BRANCH_15[hrms]="version-15"; APP_BRANCH_15[education]="version-15.2"; APP_BRANCH_15[healthcare]="version-15"; APP_BRANCH_15[payments]="version-15"
APP_BRANCH_15[crm]="version-15"; APP_BRANCH_15[insights]="version-3"; APP_BRANCH_15[helpdesk]="version-15"; APP_BRANCH_15[lms]="version-15"
APP_BRANCH_16[frappe]="version-16"; APP_BRANCH_16[erpnext]="version-16"
APP_BRANCH_16[hrms]="version-16"; APP_BRANCH_16[education]="version-16"; APP_BRANCH_16[healthcare]="version-16"; APP_BRANCH_16[payments]=""
APP_BRANCH_16[crm]="version-16"; APP_BRANCH_16[insights]="version-3"; APP_BRANCH_16[helpdesk]="version-16"; APP_BRANCH_16[lms]="version-16"

ERP_VERSION=""
BENCH_DIR=""
SITE_NAME=""
DB_ROOT_PASSWORD=""
ADMIN_PASSWORD=""
PRODUCTION="n"
FRAPPE_USER=""
FRAPPE_HOME="$HOME"
WEB_PORT=""
SOCKETIO_PORT=""
REDIS_QUEUE_PORT=""
REDIS_CACHE_PORT=""
FILE_WATCHER_PORT=""
OPTIONAL_APPS_SELECTED=()

# fresh-install flags
RESET_MARIADB=0
MOVE_OLD_BENCH=0
EXISTING_INSTALL_BACKUP=""

# repair flags / site DB settings
REPAIR_LEVEL="quick"     # quick | deep
REPAIR_BACKUP=""
DB_NAME=""; DB_USER=""; DB_PASSWORD=""; DB_HOST=""; DB_PORT=""
REMOTE_DB=0
declare -a M_APPS=()
declare -A M_REMOTE M_REMOTE_NAME M_BRANCH M_GIT M_SITE_INSTALLED M_RECLONED

# ---------- state file (crash resume) ----------
state_file() { printf '%s/%s.state' "$STATE_DIR" "$(basename "$BENCH_DIR")"; }

save_state() {
  [[ -n "$BENCH_DIR" ]] || return 0
  mkdir -p "$STATE_DIR"
  chmod 0700 "$STATE_DIR" 2>/dev/null || true
  local f; f="$(state_file)"
  {
    echo "ERP_VERSION=${ERP_VERSION}"
    echo "SITE_NAME=${SITE_NAME}"
    echo "PRODUCTION=${PRODUCTION}"
    echo "PLANNED_APPS=${PLANNED_APPS[*]:-}"
    echo "STATUS=${STATE_STATUS}"
    echo "LAST_STEP=${STATE_STEP}"
    echo "MODE=${MODE}"
    echo "UPDATED=$(date -Is)"
  } >"${f}.tmp"
  mv -f "${f}.tmp" "$f"
}

mark_step() { STATE_STEP="$1"; save_state || true; }

# Values are parsed (never sourced) and validated.
STATE_LOADED=0
S_ERP_VERSION=""; S_SITE_NAME=""; S_PRODUCTION=""; S_PLANNED_APPS=""; S_STATUS=""; S_LAST_STEP=""
load_state() {
  local f; f="$(state_file)"
  [[ -f "$f" ]] || return 0
  local key val
  while IFS='=' read -r key val; do
    case "$key" in
      ERP_VERSION) [[ "$val" =~ ^1[56]$ ]] && S_ERP_VERSION="$val" ;;
      SITE_NAME) [[ "$val" =~ ^[A-Za-z0-9.-]+$ ]] && S_SITE_NAME="$val" ;;
      PRODUCTION) [[ "$val" =~ ^[yn]$ ]] && S_PRODUCTION="$val" ;;
      PLANNED_APPS) [[ "$val" =~ ^[a-z0-9_\ ]*$ ]] && S_PLANNED_APPS="$val" ;;
      STATUS) [[ "$val" =~ ^[a-z_]+$ ]] && S_STATUS="$val" ;;
      LAST_STEP) [[ "$val" =~ ^[A-Za-z0-9_.:\ -]*$ ]] && S_LAST_STEP="$val" ;;
    esac
  done <"$f"
  STATE_LOADED=1
}

# ---------- custom app sources ----------
APP_SOURCES_FILE="${STATE_DIR}/app-sources.conf"
load_custom_sources() {
  [[ -f "$APP_SOURCES_FILE" ]] || return 0
  local app url branch
  while read -r app url branch; do
    [[ -n "$app" && "${app:0:1}" != "#" ]] || continue
    [[ "$app" =~ ^[a-z0-9_]+$ && -n "$url" ]] || continue
    APP_REPO[$app]="$url"
    [[ -n "${branch:-}" ]] && CUSTOM_BRANCH[$app]="$branch"
  done <"$APP_SOURCES_FILE"
  return 0
}
remember_custom_source() {
  local app="$1" url="$2" branch="$3"
  mkdir -p "$STATE_DIR"; chmod 0700 "$STATE_DIR"
  touch "$APP_SOURCES_FILE"; chmod 0600 "$APP_SOURCES_FILE"
  grep -v -E "^${app}[[:space:]]" "$APP_SOURCES_FILE" >"${APP_SOURCES_FILE}.tmp" 2>/dev/null || true
  printf '%s %s %s\n' "$app" "$url" "$branch" >>"${APP_SOURCES_FILE}.tmp"
  mv -f "${APP_SOURCES_FILE}.tmp" "$APP_SOURCES_FILE"
  chmod 0600 "$APP_SOURCES_FILE"
}

# ---------- version / OS ----------
version_menu() {
  section "Choose ERPNext release"
  echo -e "  ${BOLD}1${RESET}  ERPNext v15  ${GREEN}(supported)${RESET}"
  echo -e "  ${BOLD}2${RESET}  ERPNext v16  ${GREEN}(supported)${RESET}"
  echo
  local choice
  read -rp "  Select [1-2]: " choice
  case "$choice" in
    1) ERP_VERSION=15;; 2) ERP_VERSION=16;;
    *) die "Invalid selection.";;
  esac
  show_version_profile
}

show_version_profile() {
  echo
  echo -e "  Selected: ${BOLD}ERPNext v${ERP_VERSION}${RESET}"
  echo "  Frappe : ${F_BRANCH[$ERP_VERSION]}"
  echo "  Python : ${PY_VER[$ERP_VERSION]}"
  echo "  Node   : ${NODE_VER[$ERP_VERSION]}"
  echo "  MariaDB target: ${DB_VER[$ERP_VERSION]}"
}

check_os() {
  [[ -r /etc/os-release ]] || die "Cannot identify operating system."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="$ID"
  OS_VERSION="$VERSION_ID"
  OS_CODENAME="${VERSION_CODENAME:-}"; export OS_CODENAME
  [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" ]] || die "Supported OS family: Ubuntu or Debian."

  info "Detected ${PRETTY_NAME:-$ID $VERSION_ID}"

  case "$OS_ID:$OS_VERSION" in
    ubuntu:24.04)
      DB_VER[15]="10.11.x (Ubuntu 24.04 native)"; DB_VER[16]="11.8.x (official MariaDB repo)" ;;
    ubuntu:26.04)
      DB_VER[15]="11.8.x (Ubuntu 26.04 native)"; DB_VER[16]="11.8.x (Ubuntu 26.04 native)" ;;
    ubuntu:26.10)
      DB_VER[15]="11.8.x (Ubuntu 26.10 native)"; DB_VER[16]="11.8.x (Ubuntu 26.10 native)"
      warn "Ubuntu 26.10 is an interim release (about 9 months of support). Ubuntu 26.04 LTS is recommended for production." ;;
    debian:13*)
      DB_VER[15]="11.8.x (Debian 13 native)"; DB_VER[16]="11.8.x (Debian 13 native)" ;;
    *)
      die "Supported releases: Ubuntu 24.04 LTS, Ubuntu 26.04 LTS, Ubuntu 26.10, Debian 13. Detected: $OS_ID $OS_VERSION." ;;
  esac
  info "OS runtime profile: Python ${PY_VER[$ERP_VERSION]} (uv, isolated) | Node ${NODE_VER[$ERP_VERSION]} | MariaDB ${DB_VER[$ERP_VERSION]}"
}

preflight_resources() {
  section "Server resources"
  local avail_kb mem_kb swap_kb
  avail_kb="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')"
  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  swap_kb="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
  info "Free disk in $HOME: $((avail_kb / 1024)) MB | RAM: $((mem_kb / 1024)) MB | Swap: $((swap_kb / 1024)) MB"
  (( avail_kb >= 3 * 1024 * 1024 )) || die "Less than 3 GB free disk space. A full disk is a common crash reason. Free space first (old backups, 'sudo journalctl --vacuum-size=200M', 'sudo apt-get clean')."
  (( avail_kb >= 10 * 1024 * 1024 )) || warn "Less than 10 GB free disk space; asset builds and backups may fail."

  # 'yarn build' / 'bench build' are often killed (JavaScript heap out of memory)
  # on 2-4 GB VMs without swap.
  if (( mem_kb < 4 * 1024 * 1024 && swap_kb < 1024 * 1024 )); then
    warn "RAM is below 4 GB and no swap exists; asset builds may be killed (out of memory)."
    if [[ ! -e /swapfile ]] && (( avail_kb >= 8 * 1024 * 1024 )) && ask_yn "Create a 4 GB swap file (/swapfile) now?" Y; then
      sudo fallocate -l 4G /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count=4096 status=none
      sudo chmod 0600 /swapfile
      sudo mkswap /swapfile >/dev/null
      sudo swapon /swapfile
      grep -qs '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
      ok "4 GB swap enabled and added to /etc/fstab."
    fi
  fi
  return 0
}

# ---------- user handling ----------
require_user() {
  [[ "${EUID}" -ne 0 ]] || die "Do not run the installer as root. Start it from a normal sudo-enabled account."
  command -v sudo >/dev/null 2>&1 || die "sudo is required."
  if [[ "${GREEN_DEDICATED_USER:-0}" == "1" ]]; then
    sudo -n true 2>/dev/null || die "Frappe user cannot run passwordless sudo; refusing to continue."
  else
    sudo -v </dev/tty || die "Current login user cannot obtain sudo privileges."
  fi
}

validate_linux_username() {
  local u="$1"
  [[ "$u" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die "Invalid Linux username: $u"
  [[ "${#u}" -le 32 ]] || die "Linux username must be 32 characters or fewer."
}

home_of() { getent passwd "$1" | cut -d: -f6; }

is_bench_dir() { [[ -f "$1/sites/apps.txt" && -d "$1/apps/frappe" && -d "$1/sites" ]]; }

find_benches() {
  local d
  for d in "$1"/*/; do
    d="${d%/}"
    [[ -d "$d" ]] || continue
    is_bench_dir "$d" && printf '%s\n' "$d"
  done
  return 0
}

install_nopasswd_rule() {
  local u="$1"
  local sudoers_file="/etc/sudoers.d/zz-green-erpnext-$u"
  local tmp_file
  tmp_file="$(mktemp)"

  # Installer system tasks (apt, services, nginx, Supervisor) must not stop at a
  # sudo password prompt half-way through a long build.
  printf '%s ALL=(ALL:ALL) NOPASSWD: ALL
' "$u" >"$tmp_file"
  chmod 0440 "$tmp_file"

  sudo visudo -cf "$tmp_file" >/dev/null || {
    rm -f "$tmp_file"
    die "Generated sudoers rule for $u is invalid."
  }

  sudo cp "$tmp_file" "$sudoers_file"
  rm -f "$tmp_file"
  sudo chown root:root "$sudoers_file"
  sudo chmod 0440 "$sudoers_file"

  sudo visudo -c >/dev/null || {
    sudo rm -f "$sudoers_file"
    die "System sudoers validation failed; the new rule was removed."
  }

  if ! grep -Eq 'NOPASSWD:[[:space:]]*(ALL|\(ALL(:ALL)?\)[[:space:]]*ALL)' <<<"$(sudo -l -U "$u" 2>/dev/null || true)"; then
    sudo -u "$u" -H sudo -n true >/dev/null 2>&1 \
      || die "Sudoers did not grant the required non-interactive privilege to $u."
  fi
}

setup_frappe_user() {
  if [[ "${GREEN_DEDICATED_USER:-0}" == "1" ]]; then
    FRAPPE_USER="$(id -un)"
    FRAPPE_HOME="$(home_of "$FRAPPE_USER")"; FRAPPE_HOME="${FRAPPE_HOME:-$HOME}"
    sudo -n true || die "Frappe user sudo test failed after account hand-off."
    return 0
  fi

  local current default_user=""
  current="$(id -un)"
  section "Frappe Linux user"
  if [[ -n "$(find_benches "$HOME")" ]]; then
    default_user="$current"
    info "An existing Frappe bench was found in $HOME."
    info "Press Enter to keep using '$current' (needed for Repair / Recovery of that bench)."
  else
    info "The installer will create/use a separate Linux user for Frappe/ERPNext."
    info "The current login user will only be used to bootstrap the installation."
  fi
  echo
  read -rp "  Frappe Linux username${default_user:+ [$default_user]}: " FRAPPE_USER
  FRAPPE_USER="${FRAPPE_USER:-$default_user}"
  [[ -n "$FRAPPE_USER" ]] || die "A username is required."
  validate_linux_username "$FRAPPE_USER"
  [[ "$FRAPPE_USER" != "root" ]] || die "Do not use root as the Frappe user."

  # Same account: no switch needed (typical when you SSH in as 'frappe').
  if [[ "$FRAPPE_USER" == "$current" ]]; then
    install_nopasswd_rule "$FRAPPE_USER"
    sudo -n true || die "Passwordless sudo test failed for $FRAPPE_USER."
    FRAPPE_HOME="$HOME"
    export GREEN_DEDICATED_USER=1 GREEN_UI_OWNER=1
    ok "Installer continues as '$FRAPPE_USER' (passwordless sudo validated)."
    return 0
  fi

  local user_choice
  if id "$FRAPPE_USER" >/dev/null 2>&1; then
    warn "User '$FRAPPE_USER' already exists."
    echo "  [1] Reuse existing user (KEEP current password + home files)"
    echo "  [2] Reuse existing user and CHANGE password"
    echo "  [3] Use a different username"
    echo "  [4] Cancel installation"
    read -rp "  Select an option [1-4]: " user_choice
    case "$user_choice" in
      1) info "Existing password will NOT be changed." ;;
      2)
        local p1 p2
        read -rsp "  New password for $FRAPPE_USER: " p1; echo
        read -rsp "  Confirm password: " p2; echo
        [[ -n "$p1" && "$p1" == "$p2" ]] || die "New user passwords do not match or are empty."
        printf '%s:%s\n' "$FRAPPE_USER" "$p1" | sudo chpasswd
        unset p1 p2
        ok "Password updated for existing user: $FRAPPE_USER"
        ;;
      3) GREEN_LOCK_INHERITED=1 exec bash "${BASH_SOURCE[0]}" "${ORIG_ARGS[@]}" >&7 2>&8 ;;
      4) echo "  Cancelled."; exit 0 ;;
      *) die "Invalid selection." ;;
    esac
    sudo usermod -aG sudo "$FRAPPE_USER"
  else
    local p1 p2
    read -rsp "  Password for $FRAPPE_USER: " p1; echo
    read -rsp "  Confirm password: " p2; echo
    [[ -n "$p1" && "$p1" == "$p2" ]] || die "New user passwords do not match or are empty."
    step "0/9" "Creating dedicated user $FRAPPE_USER"
    sudo useradd --create-home --shell /bin/bash "$FRAPPE_USER"
    printf '%s:%s\n' "$FRAPPE_USER" "$p1" | sudo chpasswd
    unset p1 p2
    sudo usermod -aG sudo "$FRAPPE_USER"
  fi

  install_nopasswd_rule "$FRAPPE_USER"
  sudo -u "$FRAPPE_USER" -H sudo -n true || die "Passwordless sudo test failed for $FRAPPE_USER before hand-off."

  # Only make the home path traversable (Nginx needs o+x); never expose it recursively.
  local uhome; uhome="$(home_of "$FRAPPE_USER")"
  [[ -n "$uhome" && -d "$uhome" ]] || die "Home directory of $FRAPPE_USER was not found."
  sudo chown "$FRAPPE_USER:$FRAPPE_USER" "$uhome"
  sudo chmod 0751 "$uhome"
  ok "Dedicated account, sudoers syntax, actual sudo execution and home traversal validated."

  # Re-enter once as the Frappe user, attached to the real TTY.
  [[ -f "${BASH_SOURCE[0]}" ]] || die "Run the installer from a saved file (bash green_easy_erpnext_installer.sh), not through a pipe."
  local bootstrap="/tmp/green_easy_erpnext_installer_reexec.sh"
  sudo cp -- "${BASH_SOURCE[0]}" "$bootstrap"
  sudo chown "$FRAPPE_USER:$FRAPPE_USER" "$bootstrap"
  sudo chmod 0755 "$bootstrap"
  info "Switching installer execution to $FRAPPE_USER."
  trap - EXIT
  # Hand over the ORIGINAL terminal descriptors (/dev/pts/N), never /dev/tty and
  # never the log pipe. sudo 1.9.16 (Debian 13) does not recognise /dev/tty as the
  # user's terminal: it switches the terminal to raw mode while the child still
  # writes to it directly, giving staircase output and a dead Enter key. With the
  # log pipe, sudo-rs (Ubuntu 26.04+) hides the menu. The child has its own log.
  [[ -t 0 && -t 7 && -t 8 ]] || die "Run the installer directly in a terminal (bash green_easy_erpnext_installer.sh), without redirecting its input or output."
  exec sudo -iu "$FRAPPE_USER" env GREEN_DEDICATED_USER=1 GREEN_LOCK_INHERITED=1 GREEN_UI_OWNER=1 bash "$bootstrap" "${ORIG_ARGS[@]}" >&7 2>&8
}

# ---------- fresh install: settings ----------
ask_settings() {
  section "Installation settings"
  read -rp "  Bench directory [${HOME}/frappe-bench-v${ERP_VERSION}]: " BENCH_DIR
  BENCH_DIR="${BENCH_DIR:-${HOME}/frappe-bench-v${ERP_VERSION}}"
  if [[ "$BENCH_DIR" != /* ]]; then
    BENCH_DIR="${HOME}/${BENCH_DIR#./}"
  fi
  BENCH_DIR="${BENCH_DIR%/}"

  read -rp "  Site name [erpnext-v${ERP_VERSION}.local]: " SITE_NAME
  SITE_NAME="${SITE_NAME:-erpnext-v${ERP_VERSION}.local}"
  [[ "$SITE_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die "Invalid site name."

  RESET_MARIADB=0
  MOVE_OLD_BENCH=0

  if [[ -e "$BENCH_DIR" ]]; then
    warn "Folder already exists: $BENCH_DIR"
    local install_choice
    if is_bench_dir "$BENCH_DIR"; then
      echo
      echo "  [1] Repair / Recover this bench  (RECOMMENDED - database and files are kept)"
      echo "  [2] WIPE: move bench aside and RESET MariaDB  (ALL DATABASES ERASED)"
      echo "  [3] Exit without changes"
      read -rp "  Select an option [1-3]: " install_choice
      case "$install_choice" in
        1) MODE="repair"; return 0 ;;
        2)
          warn "This permanently erases ALL MariaDB databases on this server."
          local wipe_confirm
          read -rp "  Type WIPE to confirm: " wipe_confirm
          [[ "$wipe_confirm" == "WIPE" ]] || die "Reset cancelled; nothing was changed."
          RESET_MARIADB=1; MOVE_OLD_BENCH=1
          ;;
        3) info "Nothing changed."; exit 0 ;;
        *) die "Invalid option." ;;
      esac
    else
      info "It is not a complete bench (probably an installation that stopped half-way)."
      echo "  [1] Move it into a backup folder and install fresh (MariaDB is not touched)"
      echo "  [2] Exit without changes"
      read -rp "  Select an option [1-2]: " install_choice
      case "$install_choice" in
        1) MOVE_OLD_BENCH=1 ;;
        *) info "Nothing changed."; exit 0 ;;
      esac
    fi
  fi

  if [[ "$RESET_MARIADB" -eq 1 ]] || ! command -v mariadb >/dev/null 2>&1; then
    read -rsp "  New MariaDB root password: " DB_ROOT_PASSWORD; echo
  else
    read -rsp "  MariaDB root password (existing, or a new one to set): " DB_ROOT_PASSWORD; echo
  fi
  local p2
  read -rsp "  Confirm MariaDB root password: " p2; echo
  [[ "$DB_ROOT_PASSWORD" == "$p2" && -n "$DB_ROOT_PASSWORD" ]] || die "MariaDB passwords do not match or are empty."

  read -rsp "  Enter ERPNext Administrator password: " ADMIN_PASSWORD; echo
  read -rsp "  Confirm ERPNext Administrator password: " p2; echo
  [[ "$ADMIN_PASSWORD" == "$p2" && -n "$ADMIN_PASSWORD" ]] || die "Administrator passwords do not match or are empty."
  unset p2

  echo
  if ask_yn "Configure production services (nginx + supervisor)?" N; then PRODUCTION="y"; else PRODUCTION="n"; fi

  section "Optional official Frappe apps"
  OPTIONAL_APPS_SELECTED=()
  ask_yn "Install Frappe HR (hrms)?" N && OPTIONAL_APPS_SELECTED+=(hrms)
  ask_yn "Install Education?" N && OPTIONAL_APPS_SELECTED+=(education)
  ask_yn "Install Healthcare?" N && OPTIONAL_APPS_SELECTED+=(healthcare)
  ask_yn "Install Frappe CRM?" N && OPTIONAL_APPS_SELECTED+=(crm)
  ask_yn "Install Frappe Insights (BI / dashboards)?" N && OPTIONAL_APPS_SELECTED+=(insights)
  ask_yn "Install Frappe Helpdesk?" N && OPTIONAL_APPS_SELECTED+=(helpdesk)
  ask_yn "Install Frappe Learning (LMS)?" N && OPTIONAL_APPS_SELECTED+=(lms)

  PLANNED_APPS=()
  [[ "$ERP_VERSION" -eq 15 ]] && PLANNED_APPS+=(payments)
  PLANNED_APPS+=(erpnext "${OPTIONAL_APPS_SELECTED[@]}")
  # With `set -e`, a false test as the last command would end the installer.
  return 0
}

# Destructive actions run only AFTER the final "Start installation?" confirmation.
apply_destructive_choices() {
  [[ "$MOVE_OLD_BENCH" -eq 1 || "$RESET_MARIADB" -eq 1 ]] || return 0
  EXISTING_INSTALL_BACKUP="${HOME}/green-erpnext-recovery-backups/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$EXISTING_INSTALL_BACKUP"
  chmod 0700 "$(dirname "$EXISTING_INSTALL_BACKUP")" "$EXISTING_INSTALL_BACKUP"
  if [[ "$MOVE_OLD_BENCH" -eq 1 && -e "$BENCH_DIR" ]]; then
    info "Moving the old folder to $EXISTING_INSTALL_BACKUP/bench (site files and encryption keys stay recoverable)."
    sudo mv "$BENCH_DIR" "$EXISTING_INSTALL_BACKUP/bench"
    sudo chown -R "$FRAPPE_USER:$FRAPPE_USER" "$EXISTING_INSTALL_BACKUP"
  fi
  reset_mariadb
}

reset_mariadb() {
  [[ "$RESET_MARIADB" -eq 1 ]] || return 0
  section "MariaDB reset"
  step "1/9" "Removing existing MariaDB server and database files"
  sudo systemctl stop mariadb 2>/dev/null || true
  # Purging only the meta package leaves the versioned server/client packages
  # installed; then the binary still exists but /var/lib/mysql is gone and the
  # fresh install step is skipped. Purge every MariaDB server/client package.
  local -a pkgs=()
  mapfile -t pkgs < <(dpkg-query -W -f='${Package} ${db:Status-Status}\n' 2>/dev/null \
    | awk '$2=="installed" && $1 ~ /^(mariadb-(server|client|common|backup|plugin)|galera)/ {print $1}')
  if (( ${#pkgs[@]} )); then
    sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkgs[@]}" || true
  fi
  sudo rm -rf /var/lib/mysql /etc/mysql
  sudo apt-get autoremove -y || true
  hash -r
  ok "MariaDB reset complete. A fresh target MariaDB will be installed."
}

# ---------- system packages ----------
mariadb_start_or_explain() {
  sudo systemctl enable mariadb >/dev/null 2>&1 || true
  if ! sudo systemctl start mariadb; then
    warn "MariaDB service failed to start. Last log lines:"
    sudo journalctl -u mariadb --no-pager -n 40 2>/dev/null || true
    sudo tail -n 40 /var/log/mysql/error.log 2>/dev/null || true
    die "MariaDB is not running. Typical reasons: full disk, damaged InnoDB files after a power cut, or a wrong config file. The data in /var/lib/mysql was NOT touched."
  fi
}

install_packages() {
  section "System packages"
  step "1/9" "Updating package index"
  sudo apt-get update

  step "2/9" "Installing build/runtime dependencies"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    git curl wget ca-certificates build-essential pkg-config \
    python3-dev python3-pip python3-setuptools python3-venv \
    redis-server \
    libffi-dev libssl-dev zlib1g-dev libbz2-dev libreadline-dev \
    libsqlite3-dev libncursesw5-dev xz-utils tk-dev \
    libxml2-dev libxmlsec1-dev liblzma-dev \
    libjpeg-dev libpng-dev libfreetype6-dev libxslt1-dev \
    libldap2-dev libsasl2-dev cron xvfb fontconfig \
    libxrender1 xfonts-75dpi xfonts-base \
    nginx supervisor ansible fail2ban certbot

  # MariaDB is selected from the detected OS first; the official MariaDB repo
  # is added only when the OS does not ship a compatible series.
  if ! command -v mariadb >/dev/null 2>&1; then
    step "2b/9" "Installing OS-compatible MariaDB"
    local need_repo=0
    if [[ "$ERP_VERSION" -eq 16 && "$OS_ID" == "ubuntu" && "$OS_VERSION" == "24.04" ]]; then
      need_repo=1; MARIADB_REPO_VERSION="mariadb-11.8"
    fi
    if (( need_repo == 1 )); then
      curl -fLsS https://downloads.mariadb.com/MariaDB/mariadb_repo_setup -o /tmp/mariadb_repo_setup
      sudo bash /tmp/mariadb_repo_setup --mariadb-server-version="$MARIADB_REPO_VERSION"
      rm -f /tmp/mariadb_repo_setup
      sudo apt-get update
    fi
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mariadb-server mariadb-client libmariadb-dev libmariadb-dev-compat
  else
    info "MariaDB is already installed; the existing server will be reused and validated."
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y libmariadb-dev libmariadb-dev-compat || true
  fi

  mariadb_start_or_explain
  sudo systemctl enable --now redis-server
  command -v ansible >/dev/null 2>&1 || die "Ansible is required and was not installed."
  install_wkhtmltopdf
  ok "System packages installed."
}

install_wkhtmltopdf() {
  section "PDF engine"
  if command -v wkhtmltopdf >/dev/null 2>&1 && wkhtmltopdf --version 2>/dev/null | grep -i "patched qt" >/dev/null; then
    info "wkhtmltopdf with patched Qt is already installed."
    return 0
  fi

  step "2c/9" "Installing wkhtmltopdf 0.12.6.1 (patched Qt)"
  local arch distro_asset deb url tmp jpeg_runtime
  case "$(uname -m)" in
    x86_64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "Unsupported CPU architecture for wkhtmltopdf: $(uname -m)" ;;
  esac

  # Upstream's final patched-Qt packages are built for Jammy and Bookworm.
  if [[ "$OS_ID" == "ubuntu" ]]; then
    distro_asset="jammy"; jpeg_runtime="libjpeg-turbo8"
  else
    distro_asset="bookworm"; jpeg_runtime="libjpeg62-turbo"
  fi
  deb="wkhtmltox_0.12.6.1-3.${distro_asset}_${arch}.deb"
  url="https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/${deb}"
  tmp="/tmp/${deb}"

  sudo apt-get remove -y wkhtmltopdf >/dev/null 2>&1 || true
  sudo apt-get install -y xfonts-75dpi xfonts-base fontconfig libfontconfig1 libfreetype6 "$jpeg_runtime" libx11-6 libxext6 libxrender1
  sudo rm -f "$tmp"
  curl -fL --retry 3 --retry-delay 2 "$url" -o "$tmp" || die "Could not download the patched-Qt wkhtmltopdf package: $url"
  sudo apt-get install -y "$tmp" || {
    sudo apt-get -f install -y
    sudo apt-get install -y "$tmp"
  }
  sudo rm -f "$tmp"
  hash -r

  [[ -x /usr/local/bin/wkhtmltopdf ]] || die "Patched wkhtmltopdf binary was not installed at /usr/local/bin/wkhtmltopdf."
  export PATH="/usr/local/bin:$PATH"
  [[ "$(/usr/local/bin/wkhtmltopdf --version 2>&1)" == *"patched qt"* ]] \
    || die "wkhtmltopdf was installed, but the required patched Qt build was not detected."
  local pdf_test="/tmp/green-wkhtmltopdf-test-$$.pdf"
  /usr/local/bin/wkhtmltopdf --quiet about:blank "$pdf_test" >/dev/null 2>&1 \
    || die "Patched wkhtmltopdf is present but failed its PDF rendering smoke test."
  [[ -s "$pdf_test" ]] || die "wkhtmltopdf smoke test did not produce a PDF file."
  rm -f "$pdf_test"
  ok "wkhtmltopdf ready and PDF smoke test passed: $(/usr/local/bin/wkhtmltopdf --version)"
}

# ---------- MariaDB ----------
write_mariadb_charset_config() {
  local conf_dir="/etc/mysql/mariadb.conf.d"
  [[ -d "$conf_dir" ]] || conf_dir="/etc/mysql/conf.d"
  sudo mkdir -p "$conf_dir"
  sudo tee "$conf_dir/99-green-erpnext.cnf" >/dev/null <<'EOF'
[mysqld]
character-set-client-handshake = FALSE
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
bind-address = 127.0.0.1

[mysql]
default-character-set = utf8mb4
EOF
}

mariadb_server_version() {
  sudo mariadb -N -B -e "SELECT VERSION();" 2>/dev/null | head -1
}

verify_mariadb_version() {
  local mariadb_version="$1"
  local db_core="${mariadb_version%%-*}"
  db_core="${db_core#1:}"
  if [[ "$ERP_VERSION" -eq 16 ]]; then
    [[ "$db_core" == 11.8.* || "$db_core" == 11.8 ]] || \
      die "Frappe v16 requires MariaDB 11.8.x. Detected ${mariadb_version}. Existing MariaDB was not modified."
  else
    local minimum_db="10.6.6" lowest
    lowest="$(printf '%s\n%s\n' "$minimum_db" "$db_core" | sort -V | head -n1)"
    [[ "$lowest" == "$minimum_db" ]] || \
      die "Frappe v15 requires MariaDB 10.6.6 or newer. Detected ${mariadb_version}. Existing MariaDB was not modified."
  fi
  ok "MariaDB compatibility verified for Frappe v${ERP_VERSION}: ${mariadb_version}"
}

sql_escape() { local s="${1//\\/\\\\}"; printf '%s' "${s//\'/\'\'}"; }

# Repair mode: administrative MariaDB access. Uses root via the local socket
# (sudo) and falls back to the root password over TCP when socket auth is off.
DB_ADMIN_MODE=""
ensure_db_admin_access() {
  [[ -n "$DB_ADMIN_MODE" ]] && return 0
  if sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1; then
    DB_ADMIN_MODE="socket"; return 0
  fi
  warn "MariaDB root is not reachable through the local socket."
  read -rsp "  MariaDB root password: " DB_ROOT_PASSWORD; echo
  MYSQL_PWD="$DB_ROOT_PASSWORD" mariadb --protocol=tcp -h 127.0.0.1 -P 3306 -u root -N -e "SELECT 1" >/dev/null 2>&1 \
    || die "MariaDB root login failed; the database was not touched."
  DB_ADMIN_MODE="password"
}
db_admin() {
  if [[ "$DB_ADMIN_MODE" == "password" ]]; then
    MYSQL_PWD="$DB_ROOT_PASSWORD" mariadb --protocol=tcp -h 127.0.0.1 -P 3306 -u root "$@"
  else
    sudo mariadb "$@"
  fi
}
db_admin_dump() {
  if [[ "$DB_ADMIN_MODE" == "password" ]]; then
    MYSQL_PWD="$DB_ROOT_PASSWORD" mariadb-dump --protocol=tcp -h 127.0.0.1 -P 3306 -u root "$@"
  else
    sudo mariadb-dump "$@"
  fi
}

configure_mariadb() {
  section "MariaDB"
  step "3/9" "Applying utf8mb4 configuration"
  write_mariadb_charset_config
  sudo systemctl restart mariadb || mariadb_start_or_explain

  step "4/9" "Configuring Frappe-compatible MariaDB authentication"
  local mariadb_version escaped
  mariadb_version="$(mariadb_server_version)"
  [[ -n "$mariadb_version" ]] || die "Cannot access MariaDB through the local administrative socket."

  # MariaDB 10.4+ creates root@localhost with unix_socket. Frappe connects over
  # TCP as a non-root OS user, so a password login on 127.0.0.1 is required.
  escaped="$(sql_escape "$DB_ROOT_PASSWORD")"
  sudo mariadb -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${escaped}') OR unix_socket; CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED BY '${escaped}'; ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '${escaped}'; GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION; FLUSH PRIVILEGES;"

  # Decisive validation: password + TCP + 127.0.0.1 (password via env, not argv).
  MYSQL_PWD="$DB_ROOT_PASSWORD" mariadb --protocol=tcp -h 127.0.0.1 -P 3306 -uroot -N -e "SELECT 1;" >/dev/null 2>&1 \
    || die "MariaDB TCP root authentication failed. Frappe site creation cannot safely continue."
  ok "MariaDB ready: ${mariadb_version} (TCP root authentication verified)"
  verify_mariadb_version "$mariadb_version"
}

# ---------- runtimes ----------
install_uv() {
  section "Python runtime"
  local py_target="${PY_VER[$ERP_VERSION]}"
  step "5/9" "Installing isolated Python ${py_target} for ${OS_ID} ${OS_VERSION}"
  export PATH="$HOME/.local/bin:$PATH"
  if ! command -v uv >/dev/null 2>&1 || ! uv --version >/dev/null 2>&1; then
    curl -LsSf https://astral.sh/uv/install.sh | sh
  fi
  command -v uv >/dev/null || die "uv was installed but is not on PATH."

  # The uv-managed interpreter is externally-managed: never `pip install` into
  # it. Bench creates its own env/ and manages packages there.
  uv python install "${py_target}" --default 2>/dev/null || uv python install "${py_target}"
  PYTHON_BIN="$(uv python find "${py_target}")"
  [[ -x "$PYTHON_BIN" ]] || die "uv could not provide Python ${py_target}."
  "$PYTHON_BIN" --version
  [[ "$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')" == "$py_target" ]] \
    || die "uv selected an unexpected Python interpreter: $PYTHON_BIN"
  uv --version
  ok "Python runtime ready: $PYTHON_BIN"
}

load_node_env() {
  export NVM_DIR="$HOME/.nvm"
  # shellcheck disable=SC1091
  [[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
  if command -v nvm >/dev/null 2>&1; then
    nvm use "erpnext-v${ERP_VERSION}" >/dev/null 2>&1 || nvm use "${NODE_VER[$ERP_VERSION]}" >/dev/null 2>&1 || true
  fi
  export PATH="$HOME/.local/bin:$PATH"
  hash -r
}

install_node() {
  section "Node.js runtime"
  step "6/9" "Installing Node.js ${NODE_VER[$ERP_VERSION]} + npm + Yarn"
  export NVM_DIR="$HOME/.nvm"
  if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
  fi
  [[ -s "$NVM_DIR/nvm.sh" ]] || die "NVM installation failed: $NVM_DIR/nvm.sh was not created."
  # shellcheck disable=SC1091
  source "$NVM_DIR/nvm.sh"

  # nvm's download has no timeout: on a slow/broken VM network (VirtualBox NAT,
  # IPv6 without a route) it can sit at 0% forever. Run it in a child shell with
  # a time limit and retry; a finished install is reused by the next attempt.
  local attempt
  for attempt in 1 2 3; do
    if timeout 600 bash -c 'export NVM_DIR="$1"; . "$NVM_DIR/nvm.sh"; nvm install "$2"' _ "$NVM_DIR" "${NODE_VER[$ERP_VERSION]}"; then
      break
    fi
    if (( attempt == 3 )); then
      die "Node.js download from nodejs.org failed or stalled 3 times. Check the VM network: curl -4 -I https://nodejs.org/dist/  (if only -4 works, IPv6 is broken in the VM)."
    fi
    warn "Node.js download failed or stalled (attempt ${attempt}/3); retrying in 5 seconds..."
    rm -rf "$NVM_DIR/.cache/bin/node-v${NODE_VER[$ERP_VERSION]}"* 2>/dev/null || true
    sleep 5
  done
  nvm alias "erpnext-v${ERP_VERSION}" "${NODE_VER[$ERP_VERSION]}"
  nvm alias default "${NODE_VER[$ERP_VERSION]}"
  nvm use "erpnext-v${ERP_VERSION}"
  hash -r

  local node_bin node_root
  node_bin="$(nvm which "${NODE_VER[$ERP_VERSION]}")"
  [[ -x "$node_bin" ]] || die "Node.js ${NODE_VER[$ERP_VERSION]} was downloaded but the executable was not installed: $node_bin"
  node_root="$(dirname "$node_bin")"
  export PATH="$node_root:$HOME/.local/bin:$PATH"

  command -v node >/dev/null 2>&1 || die "Node.js command is not available after installation."
  command -v npm >/dev/null 2>&1 || die "npm command is not available after Node.js installation."
  [[ "$(node --version)" == v${NODE_VER[$ERP_VERSION]}.* ]] \
    || die "Wrong Node.js version detected: $(node --version 2>/dev/null || echo unavailable). Expected v${NODE_VER[$ERP_VERSION]}.*"

  if ! command -v yarn >/dev/null 2>&1 || [[ "$(yarn --version 2>/dev/null)" != 1.22.* ]]; then
    npm install -g yarn@1.22.22
  fi
  hash -r
  [[ "$(yarn --version)" == 1.22.* ]] || die "Wrong Yarn version detected: $(yarn --version). Expected 1.22.x"

  # Supervisor starts outside the login shell; expose the verified nvm binaries
  # on the system PATH too (Socket.IO 'spawn error' on the Frappe forum).
  sudo ln -sfn "$node_root/node" /usr/local/bin/node
  sudo ln -sfn "$node_root/npm" /usr/local/bin/npm
  [[ -x "$node_root/npx" ]] && sudo ln -sfn "$node_root/npx" /usr/local/bin/npx
  sudo ln -sfn "$node_root/yarn" /usr/local/bin/yarn
  [[ -x "$node_root/yarnpkg" ]] && sudo ln -sfn "$node_root/yarnpkg" /usr/local/bin/yarnpkg

  [[ "$(/usr/local/bin/node --version)" == v${NODE_VER[$ERP_VERSION]}.* ]] \
    || die "System Node.js verification failed after linking /usr/local/bin/node."
  /usr/local/bin/npm --version >/dev/null 2>&1 || die "System npm verification failed."
  /usr/local/bin/yarn --version >/dev/null 2>&1 || die "System Yarn verification failed."
  ok "Node $(node --version), npm $(npm --version), Yarn $(yarn --version)"
}

verify_v16_prerequisites() {
  [[ "$ERP_VERSION" -eq 16 ]] || return 0
  section "v16 prerequisite verification"
  step "6b/9" "Verifying Frappe v16 runtime requirements"
  [[ "$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')" == "3.14" ]] || die "Frappe v16 requires Python 3.14; detected $("$PYTHON_BIN" --version 2>&1)."
  [[ "$(node --version 2>&1)" == v24.* ]] || die "Frappe v16 requires Node 24; detected $(node --version 2>&1)."
  command -v npm >/dev/null 2>&1 || die "npm is missing from the active PATH."
  [[ "$(yarn --version 2>&1)" == 1.22.* ]] || die "Frappe v16 requires Yarn 1.22+; detected $(yarn --version 2>&1)."
  command -v redis-server >/dev/null 2>&1 || die "Redis is missing."
  command -v wkhtmltopdf >/dev/null 2>&1 || die "wkhtmltopdf is missing."
  wkhtmltopdf --version 2>&1 | grep -i "patched qt" >/dev/null || die "wkhtmltopdf must be the patched Qt build."
  dpkg-query -W -f='${Status}' cron 2>/dev/null | grep '^install ok installed$' >/dev/null || die "cron package is not installed."
  ok "v16 prerequisites verified: Python 3.14 | Node 24 | npm | Yarn 1.22+ | Redis | patched wkhtmltopdf | cron"
}

install_bench() {
  section "Bench CLI"
  step "7/9" "Installing frappe-bench"
  export PATH="$HOME/.local/bin:$PATH"
  # A bench CLI built on a removed Python gives "bad interpreter"; reinstall it.
  if ! command -v bench >/dev/null 2>&1 || ! bench --version >/dev/null 2>&1; then
    uv tool install --force --python "$PYTHON_BIN" frappe-bench
    hash -r
  fi
  command -v bench >/dev/null || die "Bench CLI is not available on PATH."
  bench --version
  ok "Bench CLI ready."
}

# ---------- bench ports / redis ----------
port_in_use() { ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E "(:|\])$1$" >/dev/null; }

choose_bench_ports() {
  section "Bench service ports"
  # Separate Linux users may host separate benches on the same VM. Nginx shares
  # port 80 by hostname, but each bench needs unique internal ports.
  local candidate port occupied
  WEB_PORT=""
  for candidate in 8000 8010 8020 8030 8040 8050 8060 8070 8080 8090; do
    local -a ports=("$candidate" "$((candidate+1000))" "$((candidate+3000))" "$((candidate+5000))" "$((candidate-1213))")
    occupied=0
    for port in "${ports[@]}"; do
      if port_in_use "$port"; then occupied=1; break; fi
    done
    (( occupied == 0 )) || continue
    WEB_PORT="$candidate"
    SOCKETIO_PORT="$((candidate+1000))"
    REDIS_QUEUE_PORT="$((candidate+3000))"
    REDIS_CACHE_PORT="$((candidate+5000))"
    FILE_WATCHER_PORT="$((candidate-1213))"
    break
  done
  [[ -n "$WEB_PORT" ]] || die "Could not find a free internal port set for this bench."
  write_bench_ports
}

write_bench_ports() {
  cd "$BENCH_DIR"
  bench config set-common-config -c webserver_port "$WEB_PORT"
  bench config set-common-config -c socketio_port "$SOCKETIO_PORT"
  bench config set-common-config -c redis_queue "'redis://127.0.0.1:${REDIS_QUEUE_PORT}'"
  bench config set-common-config -c redis_cache "'redis://127.0.0.1:${REDIS_CACHE_PORT}'"
  bench config set-common-config -c redis_socketio "'redis://127.0.0.1:${REDIS_CACHE_PORT}'"
  bench config set-common-config -c file_watcher_port "$FILE_WATCHER_PORT"
  ok "Bench internal ports: web=${WEB_PORT}, socketio=${SOCKETIO_PORT}, redis-queue=${REDIS_QUEUE_PORT}, redis-cache=${REDIS_CACHE_PORT}"
}

# Reads the ports an existing bench already uses (repair mode keeps them).
load_bench_ports() {
  local common="$BENCH_DIR/sites/common_site_config.json" out
  WEB_PORT=""; SOCKETIO_PORT=""; REDIS_QUEUE_PORT=""; REDIS_CACHE_PORT=""; FILE_WATCHER_PORT=""
  if [[ -f "$common" ]]; then
    out="$(python3 -I - "$common" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        c = json.load(f)
except Exception:
    c = {}
def port(url):
    m = re.search(r":(\d+)/?$", str(url or ""))
    return m.group(1) if m else ""
vals = [str(c.get("webserver_port", "")), str(c.get("socketio_port", "")),
        port(c.get("redis_queue")), port(c.get("redis_cache")), str(c.get("file_watcher_port", ""))]
print(" ".join(v if v.isdigit() else "-" for v in vals))
PY
)" || out=""
    read -r WEB_PORT SOCKETIO_PORT REDIS_QUEUE_PORT REDIS_CACHE_PORT FILE_WATCHER_PORT <<<"$out" || true
  fi
  local v missing=0
  for v in "$WEB_PORT" "$SOCKETIO_PORT" "$REDIS_QUEUE_PORT" "$REDIS_CACHE_PORT"; do
    [[ "$v" =~ ^[0-9]+$ ]] || missing=1
  done
  if (( missing )); then
    warn "Bench port configuration is incomplete; choosing a fresh free port set."
    choose_bench_ports
    return 0
  fi
  [[ "$FILE_WATCHER_PORT" =~ ^[0-9]+$ ]] || FILE_WATCHER_PORT="$((WEB_PORT-1213))"
  ok "Existing bench ports kept: web=${WEB_PORT}, socketio=${SOCKETIO_PORT}, redis-queue=${REDIS_QUEUE_PORT}, redis-cache=${REDIS_CACHE_PORT}"
}

start_install_redis() {
  section "Installation services"
  cd "$BENCH_DIR"
  mkdir -p "$BENCH_DIR/logs"
  step "8b/9" "Starting bench Redis services"
  # The OS redis-server (6379) does not serve the bench queue/cache ports.
  # Temporary daemons are started on exactly the ports in common_site_config.json.
  if redis-cli -p "$REDIS_QUEUE_PORT" ping >/dev/null 2>&1; then
    info "Redis queue already running on ${REDIS_QUEUE_PORT}."
  else
    redis-server --bind 127.0.0.1 --port "$REDIS_QUEUE_PORT" --daemonize yes \
      --save '' --appendonly no --dir "$BENCH_DIR" \
      --logfile "$BENCH_DIR/logs/redis-queue-install.log"
    TEMP_REDIS_QUEUE_STARTED=1
  fi

  if redis-cli -p "$REDIS_CACHE_PORT" ping >/dev/null 2>&1; then
    info "Redis cache already running on ${REDIS_CACHE_PORT}."
  else
    redis-server --bind 127.0.0.1 --port "$REDIS_CACHE_PORT" --daemonize yes \
      --save '' --appendonly no --dir "$BENCH_DIR" \
      --logfile "$BENCH_DIR/logs/redis-cache-install.log"
    TEMP_REDIS_CACHE_STARTED=1
  fi

  local port ready
  for port in "$REDIS_QUEUE_PORT" "$REDIS_CACHE_PORT"; do
    ready=0
    for _ in {1..20}; do
      if redis-cli -p "$port" ping >/dev/null 2>&1; then ready=1; break; fi
      sleep 0.25
    done
    [[ "$ready" -eq 1 ]] || die "Redis did not become ready on port ${port}."
  done
  ok "Bench Redis queue/cache ready on ${REDIS_QUEUE_PORT}/${REDIS_CACHE_PORT}."
}

stop_install_redis() {
  # Stop only the temporary daemons started by this installer.
  if [[ "$TEMP_REDIS_QUEUE_STARTED" -eq 1 ]]; then
    redis-cli -p "$REDIS_QUEUE_PORT" shutdown nosave >/dev/null 2>&1 || true
    TEMP_REDIS_QUEUE_STARTED=0
  fi
  if [[ "$TEMP_REDIS_CACHE_STARTED" -eq 1 ]]; then
    redis-cli -p "$REDIS_CACHE_PORT" shutdown nosave >/dev/null 2>&1 || true
    TEMP_REDIS_CACHE_STARTED=0
  fi
}

# ---------- fresh install: bench + site ----------
init_bench() {
  section "Frappe + ERPNext"
  step "8/9" "Creating isolated bench from ${F_BRANCH[$ERP_VERSION]}"
  load_node_env
  bench init --frappe-branch "${F_BRANCH[$ERP_VERSION]}" --python "$PYTHON_BIN" "$BENCH_DIR"
  cd "$BENCH_DIR"
  ok "Frappe bench prepared."
}

create_site() {
  section "Site"
  cd "$BENCH_DIR"
  step "9/9" "Creating ${SITE_NAME} and installing Frappe Framework"
  # new-site generates a fresh random DB name; --force only replaces a stale
  # orphan DB left by an earlier failed attempt for this new site.
  bench new-site "$SITE_NAME" \
    --db-root-username root \
    --db-root-password "$DB_ROOT_PASSWORD" \
    --db-host 127.0.0.1 \
    --db-port 3306 \
    --admin-password "$ADMIN_PASSWORD" \
    --force
  bench use "$SITE_NAME"
  bench --site "$SITE_NAME" set-maintenance-mode off || true
  ok "Frappe site created. ERPNext will be installed next."
}

site_has_app() {
  local app="$1"
  bench --site "$SITE_NAME" list-apps 2>/dev/null | awk 'NF {print $1}' | grep -Fx "$app" >/dev/null
}

app_branch() {
  local app="$1"
  if [[ -n "${CUSTOM_BRANCH[$app]:-}" ]]; then echo "${CUSTOM_BRANCH[$app]}"; return 0; fi
  case "$ERP_VERSION" in
    15) echo "${APP_BRANCH_15[$app]:-}" ;;
    16) echo "${APP_BRANCH_16[$app]:-}" ;;
  esac
}

official_app_available() {
  local app="$1" branch
  branch="$(app_branch "$app")"
  [[ -n "$branch" && -n "${APP_REPO[$app]:-}" ]] || return 1
  git ls-remote --exit-code --heads "${APP_REPO[$app]}" "$branch" >/dev/null 2>&1
}

# Fetch (if missing) and install (if not yet installed) one app on the site.
ensure_app_on_site() {
  local app="$1" label="${2:-$1}" branch
  cd "$BENCH_DIR"
  if [[ ! -d "$BENCH_DIR/apps/$app" ]]; then
    branch="$(app_branch "$app")"
    [[ -n "$branch" ]] || { warn "$label has no verified branch for v${ERP_VERSION}; skipped."; return 0; }
    if ! official_app_available "$app"; then
      warn "$label is not available on branch '$branch'; skipped."
      return 0
    fi
    info "Fetching $label ($branch)"
    if [[ "$app" == "erpnext" ]]; then
      bench get-app --branch "$branch" --resolve-deps "${APP_REPO[$app]}"
    else
      bench get-app --branch "$branch" "${APP_REPO[$app]}"
    fi
  fi
  if site_has_app "$app"; then
    info "$label is already installed on $SITE_NAME."
  else
    info "Installing $label on $SITE_NAME"
    bench --site "$SITE_NAME" install-app "$app"
    ok "$label installed."
  fi
}

install_erpnext_and_optional_apps() {
  section "ERPNext + official apps"
  cd "$BENCH_DIR"
  local -A labels=(
    [payments]="Payments" [erpnext]="ERPNext"
    [hrms]="Frappe HR" [education]="Education" [healthcare]="Healthcare"
    [crm]="Frappe CRM" [insights]="Frappe Insights" [helpdesk]="Frappe Helpdesk"
    [lms]="Frappe Learning"
  )
  local app
  for app in "${PLANNED_APPS[@]}"; do
    mark_step "install-app:$app"
    ensure_app_on_site "$app" "${labels[$app]:-$app}"
  done
  bench --site "$SITE_NAME" migrate
}

# ---------- permissions ----------
configure_supervisor_socket() {
  local conf="/etc/supervisor/supervisord.conf"
  [[ -f "$conf" ]] || die "Supervisor configuration file not found: $conf"
  if sudo grep -q "^chown *= *${FRAPPE_USER}:${FRAPPE_USER}" "$conf" && sudo grep -q '^chmod *= *0760' "$conf"; then
    info "Supervisor RPC socket already owned by $FRAPPE_USER."
    return 0
  fi
  sudo cp -a "$conf" "${conf}.green-backup-$(date +%Y%m%d-%H%M%S)"
  sudo python3 -I - "$FRAPPE_USER" <<'PYCONF'
import configparser, pathlib, sys
user = sys.argv[1]
path = pathlib.Path('/etc/supervisor/supervisord.conf')
parser = configparser.ConfigParser(interpolation=None, strict=False)
parser.read(path)
if not parser.has_section('unix_http_server'):
    parser.add_section('unix_http_server')
parser.set('unix_http_server', 'file', '/var/run/supervisor.sock')
parser.set('unix_http_server', 'chmod', '0760')
parser.set('unix_http_server', 'chown', f'{user}:{user}')
with path.open('w') as f:
    parser.write(f)
PYCONF
  sudo chmod 0644 "$conf"
  # Avoids "PermissionError ... supervisor/xmlrpc.py" on `bench restart`.
  ok "Supervisor RPC socket permissions set to chmod=0760, chown=$FRAPPE_USER:$FRAPPE_USER."
}

fix_bench_ownership() {
  # Files created by an accidental `sudo bench ...` are owned by root and break
  # builds, logs and migrations later.
  local bad
  bad="$(sudo find "$BENCH_DIR" -xdev ! -user "$FRAPPE_USER" -print -quit 2>/dev/null || true)"
  if [[ -n "$bad" ]]; then
    warn "Files not owned by $FRAPPE_USER were found (e.g. $bad); fixing ownership."
    sudo chown -R "$FRAPPE_USER:$FRAPPE_USER" "$BENCH_DIR"
  fi
  ok "Bench ownership: $FRAPPE_USER"
}

secure_bench_public_permissions() {
  # Nginx (www-data) must traverse the home + bench and read static assets.
  # The most common production problem on the Frappe forum is CSS/JS 403/404
  # because /home/<user> is 0750 on Ubuntu 24.04+.
  sudo chmod 0751 "$FRAPPE_HOME"
  sudo chmod 0755 "$BENCH_DIR" "$BENCH_DIR/sites"
  [[ -d "$BENCH_DIR/apps" ]] && sudo chmod 0755 "$BENCH_DIR/apps"
  sudo chmod -R o+rX "$BENCH_DIR/sites/assets" 2>/dev/null || true
  # sites/assets/<app> are symlinks into apps/<app>/<app>/public.
  local appdir app
  for appdir in "$BENCH_DIR"/apps/*/; do
    appdir="${appdir%/}"; app="$(basename "$appdir")"
    sudo chmod o+x "$appdir" 2>/dev/null || true
    [[ -d "$appdir/$app" ]] && sudo chmod o+x "$appdir/$app"
    [[ -d "$appdir/$app/public" ]] && sudo chmod -R o+rX "$appdir/$app/public"
  done
  local site_dir="$BENCH_DIR/sites/$SITE_NAME"
  if [[ -d "$site_dir" ]]; then
    sudo chmod 0755 "$site_dir"
    [[ -d "$site_dir/public" ]] && sudo chmod -R o+rX "$site_dir/public"
    if [[ -d "$site_dir/private" ]]; then
      sudo chmod 0700 "$site_dir/private"
      sudo chmod -R go-rwx "$site_dir/private"
    fi
    [[ -f "$site_dir/site_config.json" ]] && sudo chmod 0640 "$site_dir/site_config.json"
  fi
  ok "Public web assets are readable; private uploads and site credentials remain restricted."
}

ensure_hosts_entry() {
  # Lets the server (and the health check) resolve the site name locally.
  if ! getent hosts "$SITE_NAME" >/dev/null 2>&1; then
    echo "127.0.0.1 $SITE_NAME" | sudo tee -a /etc/hosts >/dev/null
    info "Added '$SITE_NAME' to /etc/hosts on this server."
  fi
}

ensure_nginx_log_format() {
  # Bench's nginx.conf uses the access-log format "main"; some distro
  # nginx.conf variants do not define it and `nginx -t` fails.
  local format_file="/etc/nginx/conf.d/00-green-erpnext-log-format.conf"
  if ! sudo grep -RqsE '^[[:space:]]*log_format[[:space:]]+main[[:space:]]' \
      /etc/nginx/nginx.conf /etc/nginx/conf.d 2>/dev/null; then
    sudo tee "$format_file" >/dev/null <<'EOF'
# Green ERPNext Installer: Bench nginx.conf uses the "main" access-log format.
log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                '$status $body_bytes_sent "$http_referer" '
                '"$http_user_agent" "$http_x_forwarded_for"';
EOF
  fi
}

check_port80_conflict() {
  if systemctl is-active --quiet apache2 2>/dev/null; then
    warn "Apache2 is running and holds port 80, so Nginx cannot start."
    if ask_yn "Stop and disable Apache2?" Y; then
      sudo systemctl disable --now apache2
      ok "Apache2 stopped and disabled."
    else
      die "Port 80 is used by Apache2; Nginx cannot serve ERPNext."
    fi
  fi
}

# ---------- production ----------
supervisor_ready() { sudo supervisorctl pid >/dev/null 2>&1; }

wait_supervisor() {
  # Supervisor creates its RPC socket asynchronously after a restart.
  # `supervisorctl pid` answers once the socket works, even when a program is
  # stopped (`status` returns 3 in that case and is not a readiness test).
  local i
  for i in $(seq 1 30); do
    supervisor_ready && return 0
    sleep 1
  done
  die "Supervisor RPC socket did not become ready within 30 seconds."
}

show_service_diagnostics() {
  local name f
  name="$(basename "$BENCH_DIR")"
  warn "Supervisor status:"
  sudo supervisorctl status 2>&1 | sed 's/^/      /' || true
  for f in "$BENCH_DIR"/logs/*.error.log; do
    [[ -s "$f" ]] || continue
    warn "Last lines of $(basename "$f"):"
    tail -n 8 "$f" | sed 's/^/      /'
  done
  info "Supervisor group names: ${name}-web, ${name}-workers, ${name}-redis"
}

production_setup() {
  [[ "$PRODUCTION" == "y" ]] || return 0
  section "Production services"
  cd "$BENCH_DIR"
  load_node_env

  # `bench setup production` is not used: it runs `sudo <uv python> -m pip install
  # ansible`, which fails on a uv-managed (externally-managed) Python. The same
  # steps are done manually below.
  step "P1/4" "Verifying production prerequisites"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y ansible fail2ban nginx supervisor
  command -v supervisord >/dev/null || die "Supervisor is not available after installation."
  [[ -x /usr/sbin/nginx ]] || command -v nginx >/dev/null 2>&1 || die "Nginx is not available after installation."
  command -v certbot >/dev/null || die "Certbot is required by Bench sudoers setup and was not installed."
  check_port80_conflict

  step "P2/4" "Generating Redis, Socket.IO and Supervisor configuration"
  [[ "$(node --version)" == v${NODE_VER[$ERP_VERSION]}.* ]] || die "Wrong Node.js version before production setup: $(node --version)"
  configure_supervisor_socket
  bench setup redis
  bench setup socketio >/dev/null 2>&1 || true
  bench setup supervisor --yes
  sudo env "PATH=$PATH:${FRAPPE_HOME}/.local/bin:/usr/local/bin" \
    "$HOME/.local/bin/bench" setup sudoers "$FRAPPE_USER" || warn "Bench sudoers generation failed (the installer's own sudo rule is still active)."

  local supervisor_dir="/etc/supervisor/conf.d"
  [[ -d "$supervisor_dir" ]] || supervisor_dir="/etc/supervisord.d"
  sudo mkdir -p "$supervisor_dir"
  sudo ln -sfn "$BENCH_DIR/config/supervisor.conf" "$supervisor_dir/$(basename "$BENCH_DIR").conf"

  step "P3/4" "Generating Nginx configuration"
  bench setup nginx --yes
  sudo mkdir -p /etc/nginx/conf.d
  ensure_nginx_log_format
  sudo ln -sfn "$BENCH_DIR/config/nginx.conf" "/etc/nginx/conf.d/$(basename "$BENCH_DIR").conf"
  # Remove the distro welcome server so it cannot win the port-80 match.
  sudo rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default

  secure_bench_public_permissions
  ensure_hosts_entry

  step "P4/4" "Enabling and starting production services"
  sudo systemctl enable nginx supervisor mariadb redis-server
  sudo systemctl restart supervisor
  wait_supervisor
  sudo supervisorctl reread
  sudo supervisorctl update
  sudo nginx -t || die "Nginx configuration test failed (see the message above)."
  sudo systemctl restart nginx

  bench --site "$SITE_NAME" scheduler enable || true
  bench --site "$SITE_NAME" scheduler resume || true
  sudo supervisorctl restart all || warn "Supervisor could not restart every program; the final health check will show details."
  sudo supervisorctl status || true
  ok "Production services configured: Nginx + Supervisor (start automatically after reboot)."
}

# ---------- cleanup ----------
# Runs only after a successful install/repair. Removes re-downloadable caches;
# never touches the bench, env/, node_modules, sites, database, logs or backups.
cleanup_temp_files() {
  section "Cleaning temporary files"
  local before after freed
  before="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')" || before=0
  command -v uv >/dev/null 2>&1 && { timeout 300 uv cache clean >/dev/null 2>&1 || true; }
  command -v yarn >/dev/null 2>&1 && { timeout 300 yarn cache clean >/dev/null 2>&1 || true; }
  command -v npm >/dev/null 2>&1 && { timeout 300 npm cache clean --force >/dev/null 2>&1 || true; }
  rm -rf "$HOME/.cache/pip" "$HOME/.cache/node-gyp" "$HOME/.nvm/.cache" 2>/dev/null || true
  sudo apt-get clean >/dev/null 2>&1 || true
  sudo rm -f /tmp/green_easy_erpnext_installer_reexec.sh 2>/dev/null || true
  after="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')" || after="$before"
  freed=$(( (after - before) / 1024 ))
  if (( freed < 0 )); then freed=0; fi
  ok "Temporary download caches removed: ${freed} MB freed | Free disk now: $((after / 1024)) MB"
}

# ---------- final checks ----------
final_checks() {
  section "Final health check"
  cd "$BENCH_DIR"
  bench --site "$SITE_NAME" list-apps
  bench --site "$SITE_NAME" doctor || true

  if [[ "$PRODUCTION" == "y" ]]; then
    local svc_status i
    for i in $(seq 1 15); do
      svc_status="$(sudo supervisorctl status 2>&1 || true)"
      grep -Eq '\b(STARTING|BACKOFF)\b' <<<"$svc_status" || break
      sleep 2
    done
    echo "$svc_status"
    if grep -Eq '\b(FATAL|STOPPED|EXITED|UNKNOWN|BACKOFF)\b' <<<"$svc_status"; then
      show_service_diagnostics
      die "One or more production Supervisor programs are not healthy."
    fi
    sudo nginx -t >/dev/null 2>&1 || die "Final Nginx configuration test failed."

    local web_ready=0
    for i in $(seq 1 30); do
      if curl --connect-timeout 2 --max-time 5 -fsSI \
          -H "Host: ${SITE_NAME}" "http://127.0.0.1:${WEB_PORT}/" >/dev/null 2>&1; then
        web_ready=1; break
      fi
      sleep 2
    done
    (( web_ready == 1 )) || { show_service_diagnostics; die "Frappe web endpoint did not respond on port ${WEB_PORT} for Host ${SITE_NAME} after 60 seconds."; }
    ok "Frappe web (gunicorn) responded on port ${WEB_PORT}."

    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${SITE_NAME}" "http://127.0.0.1/" || true)"
    if [[ "$code" =~ ^(200|301|302|303)$ ]]; then
      ok "Nginx serves ${SITE_NAME} on port 80 (HTTP ${code})."
    else
      warn "Nginx on port 80 returned HTTP ${code:-none}. Check: sudo tail -n 30 /var/log/nginx/error.log"
    fi
    local asset_code
    asset_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${SITE_NAME}" "http://127.0.0.1/assets/frappe/images/frappe-favicon.svg" || true)"
    [[ "$asset_code" == "403" ]] && warn "Static assets return 403 (permissions). Run: sudo chmod o+rx $FRAPPE_HOME"
  fi

  STATE_STATUS="complete"
  mark_step "done"
  cleanup_temp_files || true

  echo
  echo -e "${GREEN}${BOLD}"
  if [[ "$MODE" == "repair" ]]; then
  echo "  +----------------------------------------------------------+"
  echo "  |                 REPAIR / RECOVERY COMPLETE               |"
  echo "  +----------------------------------------------------------+"
  else
  echo "  +----------------------------------------------------------+"
  echo "  |                 INSTALLATION COMPLETE                    |"
  echo "  +----------------------------------------------------------+"
  fi
  echo -e "${RESET}"
  echo "  ERPNext : v${ERP_VERSION}"
  echo "  Frappe  : ${F_BRANCH[$ERP_VERSION]}"
  echo "  Bench   : $BENCH_DIR"
  echo "  Site    : $SITE_NAME"
  [[ -n "$REPAIR_BACKUP" ]] && echo "  Backup  : $REPAIR_BACKUP"
  echo "  Log     : $LOG_FILE"
  echo
  if [[ "$PRODUCTION" == "y" ]]; then
    echo "  Mode    : Production"
    echo "  URL     : http://${SITE_NAME}"
    echo "  Note    : Add ${SITE_NAME} to the hosts file of your PC (or DNS) to open it in a browser."
  else
    echo "  Mode    : Development"
    echo "  Start   : cd $BENCH_DIR && bench start"
    echo "  URL     : http://127.0.0.1:${WEB_PORT}"
  fi
  echo
  echo "  Useful commands:"
  echo "    cd $BENCH_DIR"
  echo "    bench --site $SITE_NAME list-apps"
  echo "    bench --site $SITE_NAME migrate"
  echo "    bash green_easy_erpnext_installer.sh --repair     # after any crash"
}

# =====================================================================
#                         REPAIR / RECOVERY
# =====================================================================

select_bench_for_repair() {
  [[ -n "$BENCH_DIR" ]] && is_bench_dir "$BENCH_DIR" && return 0
  local -a benches=()
  mapfile -t benches < <(find_benches "$HOME")
  if (( ${#benches[@]} == 0 )); then
    local d
    read -rp "  No bench found in $HOME. Enter bench path: " d
    [[ -n "$d" ]] || die "No bench selected."
    is_bench_dir "$d" || die "$d is not a Frappe bench (sites/apps.txt or apps/frappe missing)."
    BENCH_DIR="${d%/}"
    return 0
  fi
  if (( ${#benches[@]} == 1 )); then
    BENCH_DIR="${benches[0]}"
  else
    local i choice
    for i in "${!benches[@]}"; do echo "  [$((i+1))] ${benches[$i]}"; done
    read -rp "  Select bench [1-${#benches[@]}]: " choice
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#benches[@]} )) || die "Invalid selection."
    BENCH_DIR="${benches[$((choice-1))]}"
  fi
  info "Bench: $BENCH_DIR"
}

detect_bench_version() {
  local fdir="$BENCH_DIR/apps/frappe" b="" v=""
  b="$(git -C "$fdir" symbolic-ref --short -q HEAD 2>/dev/null || true)"
  case "$b" in
    version-15*) v=15 ;;
    version-16*) v=16 ;;
  esac
  if [[ -z "$v" && -f "$fdir/frappe/__init__.py" ]]; then
    v="$(grep -oE '__version__ *= *"[0-9]+' "$fdir/frappe/__init__.py" | grep -oE '[0-9]+$' || true)"
  fi
  if [[ "$v" == "15" || "$v" == "16" ]]; then
    ERP_VERSION="$v"
    info "Detected Frappe/ERPNext v${ERP_VERSION} (frappe branch: ${b:-unknown})."
  elif [[ -n "$S_ERP_VERSION" ]]; then
    ERP_VERSION="$S_ERP_VERSION"
    info "Version taken from installer state file: v${ERP_VERSION}."
  else
    warn "Could not detect the Frappe version from apps/frappe."
    version_menu
  fi
}

select_site_for_repair() {
  local -a sites=()
  local d
  for d in "$BENCH_DIR"/sites/*/; do
    d="${d%/}"
    [[ -f "$d/site_config.json" ]] && sites+=("$(basename "$d")")
  done
  (( ${#sites[@]} )) || die "No site with site_config.json was found in $BENCH_DIR/sites. Nothing to recover; use New installation."
  local preferred="${S_SITE_NAME:-}"
  if [[ -z "$preferred" && -f "$BENCH_DIR/sites/currentsite.txt" ]]; then
    preferred="$(head -1 "$BENCH_DIR/sites/currentsite.txt" | tr -d '[:space:]')"
  fi
  if (( ${#sites[@]} == 1 )); then
    SITE_NAME="${sites[0]}"
  else
    local i choice def=1
    for i in "${!sites[@]}"; do
      echo "  [$((i+1))] ${sites[$i]}"
      [[ "${sites[$i]}" == "$preferred" ]] && def=$((i+1))
    done
    read -rp "  Select site [${def}]: " choice
    choice="${choice:-$def}"
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#sites[@]} )) || die "Invalid selection."
    SITE_NAME="${sites[$((choice-1))]}"
  fi
  [[ "$SITE_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die "Unsupported site name: $SITE_NAME"
  info "Site: $SITE_NAME"
}

read_site_db_config() {
  local cfg="$BENCH_DIR/sites/$SITE_NAME/site_config.json"
  local common="$BENCH_DIR/sites/common_site_config.json"
  local out
  out="$(python3 -I - "$cfg" "$common" <<'PY'
import json, sys
def load(p):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}
site, common = load(sys.argv[1]), load(sys.argv[2])
if not site:
    sys.exit(3)
def g(k, d=""):
    v = site.get(k, common.get(k, d))
    return d if v in (None, "") else str(v)
name = g("db_name")
for v in (name, g("db_user", name), g("db_password"), g("db_host", "127.0.0.1"),
          g("db_port", "3306"), g("db_type", "mariadb"),
          "yes" if site.get("encryption_key") else "no"):
    print(v.replace("\n", " "))
PY
)" || die "site_config.json of $SITE_NAME is missing or damaged (invalid JSON). Restore it from a backup first; it holds the database password and encryption key."
  local -a vals=()
  mapfile -t vals <<<"$out"
  DB_NAME="${vals[0]:-}"; DB_USER="${vals[1]:-}"; DB_PASSWORD="${vals[2]:-}"
  DB_HOST="${vals[3]:-127.0.0.1}"; DB_PORT="${vals[4]:-3306}"
  local db_type="${vals[5]:-mariadb}" has_key="${vals[6]:-no}"
  [[ "$db_type" == "mariadb" ]] || die "Database type '$db_type' is not supported by this installer."
  [[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "Could not safely read db_name from site_config.json."
  [[ "$DB_USER" =~ ^[A-Za-z0-9_]+$ ]] || die "Could not safely read db_user from site_config.json."
  [[ -n "$DB_PASSWORD" ]] || die "db_password is missing in site_config.json."
  [[ "$DB_PORT" =~ ^[0-9]+$ ]] || DB_PORT=3306
  [[ "$has_key" == "yes" ]] || warn "site_config.json has no encryption_key; saved passwords in the site cannot be decrypted."
  case "$DB_HOST" in
    localhost|127.0.0.1|::1|"") DB_HOST="127.0.0.1"; REMOTE_DB=0 ;;
    *) REMOTE_DB=1; warn "Database host is remote ($DB_HOST); local MariaDB checks are skipped." ;;
  esac
  ok "Site database: $DB_NAME on ${DB_HOST}:${DB_PORT}"
}

site_sql() {
  MYSQL_PWD="$DB_PASSWORD" mariadb --protocol=tcp -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -N -B "$DB_NAME" -e "$1"
}

local_db_exists() {
  [[ "$(db_admin -N -B -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${DB_NAME}'" 2>/dev/null)" == "1" ]]
}

ensure_site_db_user() {
  if site_sql "SELECT 1" >/dev/null 2>&1; then
    ok "Site database login works (user $DB_USER)."
    return 0
  fi
  (( REMOTE_DB == 0 )) || die "Cannot log in to the remote database ${DB_HOST} as $DB_USER."
  warn "The site's database user cannot log in (user missing or password changed)."
  ask_yn "Re-create the MariaDB user '$DB_USER' with the password stored in site_config.json (data is not touched)?" Y \
    || die "Repair stopped: the site cannot connect to its database."
  local p h sql=""
  p="$(sql_escape "$DB_PASSWORD")"
  for h in localhost 127.0.0.1; do
    sql+="CREATE USER IF NOT EXISTS '${DB_USER}'@'${h}' IDENTIFIED BY '${p}'; ALTER USER '${DB_USER}'@'${h}' IDENTIFIED BY '${p}'; GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${h}'; "
  done
  db_admin -e "${sql} FLUSH PRIVILEGES;"
  site_sql "SELECT 1" >/dev/null 2>&1 || die "Site database login still fails after re-creating the user."
  ok "Site database user repaired."
}

restore_database_if_missing() {
  (( REMOTE_DB == 0 )) || return 0
  local_db_exists && { ok "Database $DB_NAME exists."; return 0; }
  warn "Database '$DB_NAME' does NOT exist in MariaDB."
  local -a files=()
  mapfile -t files < <(
    { ls -1t "$BENCH_DIR/sites/$SITE_NAME/private/backups/"*-database.sql.gz 2>/dev/null || true
      ls -1t "$HOME"/green-erpnext-recovery-backups/*/"${SITE_NAME}-database.sql.gz" 2>/dev/null || true
    } | head -n 8)
  (( ${#files[@]} )) || die "No database backup (*.sql.gz) was found for $SITE_NAME. Copy a backup into $BENCH_DIR/sites/$SITE_NAME/private/backups/ and run Repair again."
  local i choice
  echo "  Backups found (newest first):"
  for i in "${!files[@]}"; do
    echo "  [$((i+1))] ${files[$i]}  ($(date -r "${files[$i]}" '+%Y-%m-%d %H:%M'))"
  done
  read -rp "  Restore which backup into a new empty '$DB_NAME'? [1-${#files[@]}, 0 = stop]: " choice
  [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#files[@]} )) || die "Restore cancelled."
  local f="${files[$((choice-1))]}"
  gzip -t "$f" || die "Backup file is damaged: $f"
  db_admin -e "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
  info "Importing $f (this can take a while) ..."
  gzip -dc "$f" | db_admin "$DB_NAME"
  ok "Database $DB_NAME restored from backup."
}

backup_before_repair() {
  section "Safety backup"
  REPAIR_BACKUP="${HOME}/green-erpnext-recovery-backups/repair-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$REPAIR_BACKUP/apps"
  chmod 0700 "$(dirname "$REPAIR_BACKUP")" "$REPAIR_BACKUP"
  cp -a "$BENCH_DIR/sites/$SITE_NAME/site_config.json" "$REPAIR_BACKUP/site_config.json"
  [[ -f "$BENCH_DIR/sites/common_site_config.json" ]] && cp -a "$BENCH_DIR/sites/common_site_config.json" "$REPAIR_BACKUP/"
  [[ -f "$BENCH_DIR/sites/apps.txt" ]] && cp -a "$BENCH_DIR/sites/apps.txt" "$REPAIR_BACKUP/"
  if (( REMOTE_DB == 0 )); then
    local out="$REPAIR_BACKUP/${SITE_NAME}-database.sql.gz"
    info "Dumping database $DB_NAME ..."
    db_admin_dump --single-transaction --quick --routines --triggers --events --databases "$DB_NAME" | gzip -c >"$out" \
      || die "Database backup failed; nothing has been changed yet."
    [[ -s "$out" ]] && gzip -t "$out" || die "Database backup verification failed; nothing has been changed yet."
    chmod 0600 "$out"
    ok "Database backup verified: $out ($(du -h "$out" | cut -f1))"
  else
    warn "Remote database: take a backup on the database server yourself."
  fi
  info "Site files (sites/$SITE_NAME/public + private) are never moved or deleted by Repair."
}

stop_bench_services() {
  local name; name="$(basename "$BENCH_DIR")"
  if command -v supervisorctl >/dev/null 2>&1 && supervisor_ready; then
    sudo supervisorctl stop "${name}-web:" "${name}-workers:" >/dev/null 2>&1 || true
    sudo supervisorctl stop "${name}-redis:" >/dev/null 2>&1 || true
  fi
  # Kill orphan processes of THIS user that still hold the bench ports
  # (forum: "orphan process tying up port 9000" -> socketio spawn error).
  local port pid owner
  for port in "$WEB_PORT" "$SOCKETIO_PORT" "$REDIS_QUEUE_PORT" "$REDIS_CACHE_PORT" "$FILE_WATCHER_PORT"; do
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      owner="$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
      if [[ "$owner" == "$FRAPPE_USER" ]]; then
        warn "Stopping leftover process $pid on port $port."
        kill "$pid" 2>/dev/null || true
      fi
    done < <(sudo ss -ltnpH "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u)
  done
  sleep 1
  ok "Bench services stopped for repair."
}

# --- app manifest: what the site really uses ---
git_remote_of() {
  local dir="$1" r
  for r in upstream origin; do
    git -C "$dir" remote get-url "$r" >/dev/null 2>&1 && { printf '%s %s' "$r" "$(git -C "$dir" remote get-url "$r")"; return 0; }
  done
  r="$(git -C "$dir" remote 2>/dev/null | head -1 || true)"
  [[ -n "$r" ]] && printf '%s %s' "$r" "$(git -C "$dir" remote get-url "$r")"
  return 0
}

add_manifest_app() {
  local app="$1"
  [[ "$app" =~ ^[a-z0-9_]+$ ]] || return 0
  local a
  for a in "${M_APPS[@]}"; do [[ "$a" == "$app" ]] && return 0; done
  M_APPS+=("$app")
}

build_app_manifest() {
  section "Recording installed apps"
  M_APPS=()
  local app
  add_manifest_app frappe

  # 1) apps actually installed on the site (from the database itself)
  local -a db_apps=()
  mapfile -t db_apps < <(site_sql 'SELECT app_name FROM `tabInstalled Application` ORDER BY idx' 2>/dev/null || true)
  if (( ${#db_apps[@]} == 0 )); then
    warn "Could not read 'tabInstalled Application'; using sites/apps.txt only."
  fi
  for app in "${db_apps[@]}"; do
    app="${app//[[:space:]]/}"
    [[ -n "$app" ]] || continue
    M_SITE_INSTALLED[$app]=1
    add_manifest_app "$app"
  done

  # 2) apps registered in the bench
  if [[ -f "$BENCH_DIR/sites/apps.txt" ]]; then
    while read -r app; do
      app="${app//[[:space:]]/}"
      [[ -n "$app" ]] && add_manifest_app "$app"
    done <"$BENCH_DIR/sites/apps.txt"
  fi

  # 3) git source of every app
  local dir rinfo rname rurl branch
  for app in "${M_APPS[@]}"; do
    dir="$BENCH_DIR/apps/$app"
    M_GIT[$app]=0; M_REMOTE[$app]=""; M_REMOTE_NAME[$app]="upstream"; M_BRANCH[$app]=""
    if [[ -d "$dir/.git" || -f "$dir/.git" ]]; then
      M_GIT[$app]=1
      rinfo="$(git_remote_of "$dir")"
      rname="${rinfo%% *}"; rurl="${rinfo#* }"
      [[ -n "$rinfo" ]] && { M_REMOTE_NAME[$app]="$rname"; M_REMOTE[$app]="$rurl"; }
      branch="$(git -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || true)"
      M_BRANCH[$app]="$branch"
    fi
    [[ -n "${M_REMOTE[$app]}" ]] || M_REMOTE[$app]="${APP_REPO[$app]:-}"
    [[ -n "${M_BRANCH[$app]}" ]] || M_BRANCH[$app]="$(app_branch "$app")"
  done

  # 4) write manifest (credentials masked) for the user's records
  {
    printf '# app\tinstalled_on_site\tgit\tbranch\tremote\n'
    for app in "${M_APPS[@]}"; do
      printf '%s\t%s\t%s\t%s\t%s\n' "$app" "${M_SITE_INSTALLED[$app]:-0}" "${M_GIT[$app]}" "${M_BRANCH[$app]:-?}" "$(mask_url "${M_REMOTE[$app]:-none}")"
    done
  } | tee "$REPAIR_BACKUP/apps-manifest.tsv" | { column -t -s $'\t' 2>/dev/null || cat; } | sed 's/^/    /'
  ok "App manifest saved: $REPAIR_BACKUP/apps-manifest.tsv"
}

app_source_healthy() {
  local app="$1" dir="$BENCH_DIR/apps/$1"
  [[ -d "$dir" ]] || return 1
  [[ -f "$dir/pyproject.toml" || -f "$dir/setup.py" ]] || return 1
  [[ -f "$dir/$app/__init__.py" && -s "$dir/$app/hooks.py" ]] || return 1
  if [[ "${M_GIT[$app]:-0}" -eq 1 ]]; then
    git -C "$dir" rev-parse --verify -q HEAD >/dev/null 2>&1 || return 1
    git -C "$dir" status --porcelain >/dev/null 2>&1 || return 1
  fi
  return 0
}

ask_app_source() {
  local app="$1" url branch
  warn "No download source is known for app '$app'."
  read -rp "  Git URL for '$app' (Enter = stop): " url
  [[ -n "$url" ]] || die "Repair stopped: source code of '$app' is required (it is installed on the site)."
  read -rp "  Branch for '$app' [${M_BRANCH[$app]:-main}]: " branch
  branch="${branch:-${M_BRANCH[$app]:-main}}"
  M_REMOTE[$app]="$url"; M_BRANCH[$app]="$branch"; M_REMOTE_NAME[$app]="origin"
  remember_custom_source "$app" "$url" "$branch"
  info "Saved in $APP_SOURCES_FILE for future repairs."
}

reclone_app() {
  local app="$1" dir="$BENCH_DIR/apps/$1" tmp="$BENCH_DIR/apps/.green-tmp-$1"
  [[ -n "${M_REMOTE[$app]}" ]] || ask_app_source "$app"
  local branch="${M_BRANCH[$app]}"
  [[ -n "$branch" ]] || branch="$(app_branch "$app")"
  [[ -n "$branch" ]] || die "No branch known for '$app'."
  info "Downloading '$app' ($branch) from $(mask_url "${M_REMOTE[$app]}")"
  rm -rf "$tmp"
  git clone --depth 1 --branch "$branch" --origin "${M_REMOTE_NAME[$app]:-upstream}" "${M_REMOTE[$app]}" "$tmp" \
    || die "Could not download '$app' (branch $branch). Check internet / repository access."
  if [[ -e "$dir" ]]; then
    local bk="$REPAIR_BACKUP/apps/$app"
    [[ -e "$bk" ]] && bk="${bk}.$(date +%s%N)"
    mv "$dir" "$bk"
    info "Old '$app' folder kept at $bk"
  fi
  mv "$tmp" "$dir"
  M_GIT[$app]=1
  M_RECLONED[$app]=1
  ok "'$app' source restored."
}

repair_app_sources() {
  section "App source code"
  local app dir changes
  for app in "${M_APPS[@]}"; do
    dir="$BENCH_DIR/apps/$app"
    if ! app_source_healthy "$app"; then
      if [[ -d "$dir" ]]; then warn "'$app' source is damaged or incomplete."; else warn "'$app' source folder is missing."; fi
      if [[ "${M_SITE_INSTALLED[$app]:-0}" -ne 1 && "$app" != "frappe" && -z "${M_REMOTE[$app]}" ]]; then
        warn "'$app' is not installed on $SITE_NAME and has no known source; removed from apps.txt."
        continue
      fi
      reclone_app "$app"
      continue
    fi
    if [[ "$REPAIR_LEVEL" == "deep" ]]; then
      if [[ "${M_GIT[$app]}" -ne 1 || -z "${M_REMOTE[$app]}" ]]; then
        info "'$app' was not installed from git; keeping the current healthy code."
        continue
      fi
      changes="$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null | wc -l)"
      if (( changes > 0 )); then
        warn "'$app' has $changes locally modified file(s)."
        ask_yn "Re-download '$app' anyway? (old folder is kept in the backup)" N || { info "'$app' kept as-is."; continue; }
      fi
      reclone_app "$app"
    else
      ok "'$app' source OK (${M_BRANCH[$app]:-no git branch})"
    fi
  done
  write_apps_txt
}

write_apps_txt() {
  local app tmp="$BENCH_DIR/sites/apps.txt.green-tmp"
  : >"$tmp"
  for app in "${M_APPS[@]}"; do
    app_source_healthy "$app" && printf '%s\n' "$app" >>"$tmp"
  done
  mv -f "$tmp" "$BENCH_DIR/sites/apps.txt"
  ok "sites/apps.txt: $(tr '\n' ' ' <"$BENCH_DIR/sites/apps.txt")"
}

env_python_ok() {
  local py="$BENCH_DIR/env/bin/python" v
  [[ -x "$py" ]] || return 1
  v="$("$py" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")' 2>/dev/null)" || return 1
  if [[ "$ERP_VERSION" -eq 16 ]]; then
    [[ "$v" == "3.14" ]] || return 1
  else
    [[ "$v" =~ ^3\.(11|12|13|14)$ ]] || return 1
  fi
  return 0
}

env_apps_importable() {
  local py="$BENCH_DIR/env/bin/python" app missing=()
  while read -r app; do
    [[ -n "$app" ]] || continue
    "$py" -c "import ${app}" >/dev/null 2>&1 || missing+=("$app")
  done <"$BENCH_DIR/sites/apps.txt"
  if (( ${#missing[@]} )); then
    ENV_MISSING="${missing[*]}"
    return 1
  fi
  return 0
}
ENV_MISSING=""

repair_python_env() {
  section "Python virtual environment"
  cd "$BENCH_DIR"
  local rebuild=0 reinstall=0 app
  if [[ "$REPAIR_LEVEL" == "deep" ]]; then
    rebuild=1
  elif ! env_python_ok; then
    warn "env/ is broken or uses a wrong Python version (common after OS / uv / Python upgrades)."
    rebuild=1
  elif ! env_apps_importable; then
    warn "Apps not importable in env/: $ENV_MISSING"
    reinstall=1
  fi
  if (( ${#M_RECLONED[@]} )); then reinstall=1; fi

  if (( rebuild )); then
    step "R" "Rebuilding env/ with Python ${PY_VER[$ERP_VERSION]}"
    if [[ -e "$BENCH_DIR/env" ]]; then
      mv "$BENCH_DIR/env" "$REPAIR_BACKUP/env.old"
      info "Old env moved to $REPAIR_BACKUP/env.old (delete it later to free space)."
    fi
    bench setup env --python "$PYTHON_BIN"
    reinstall=1
  fi
  if (( reinstall )); then
    step "R" "Installing every app into env/ (bench setup requirements --python)"
    bench setup requirements --python
  fi
  env_python_ok || die "env/ Python is still not correct after rebuild."
  env_apps_importable || die "These apps still cannot be imported in env/: $ENV_MISSING"
  ok "Python env healthy: $("$BENCH_DIR/env/bin/python" --version 2>&1); all apps importable."
}

# Apps that must be on the site: everything already installed + apps planned by
# an installation that crashed before finishing + ERPNext itself.
ensure_target_apps() {
  section "Resume unfinished app installation"
  local -a targets=()
  local app
  if (( ${#PLANNED_APPS[@]} )); then
    info "Previous run did not finish (last step: ${S_LAST_STEP:-unknown}); resuming planned apps: ${PLANNED_APPS[*]}"
    targets=("${PLANNED_APPS[@]}")
  fi
  if [[ "${M_SITE_INSTALLED[erpnext]:-0}" -ne 1 ]]; then
    local planned=0
    for app in "${targets[@]}"; do [[ "$app" == "erpnext" ]] && planned=1; done
    if (( planned == 0 )) && ask_yn "ERPNext is not installed on $SITE_NAME. Install it now?" Y; then
      [[ "$ERP_VERSION" -eq 15 ]] && targets=(payments "${targets[@]}")
      targets+=(erpnext)
    fi
  fi
  PLANNED_APPS=("${targets[@]}")
  save_state
  (( ${#targets[@]} )) || { ok "No unfinished app installations."; return 0; }
  for app in "${targets[@]}"; do
    [[ "$app" =~ ^[a-z0-9_]+$ ]] || continue
    mark_step "install-app:$app"
    ensure_app_on_site "$app"
  done
}

repair_ask_settings() {
  section "Repair settings"
  echo "  [1] Quick repair  - keep healthy app code; fix what is broken"
  echo "                      (Python env, missing/damaged apps, Node packages, assets,"
  echo "                       migrate, Redis/Supervisor/Nginx, permissions)"
  echo "  [2] Deep repair   - re-download ALL apps from their git source (same branch),"
  echo "                      rebuild Python env from scratch, then everything above"
  local c
  read -rp "  Select [1-2, default 1]: " c
  case "${c:-1}" in
    1) REPAIR_LEVEL="quick" ;;
    2) REPAIR_LEVEL="deep" ;;
    *) die "Invalid selection." ;;
  esac

  local name prod_default="N"
  name="$(basename "$BENCH_DIR")"
  if [[ -e "/etc/supervisor/conf.d/${name}.conf" || -e "/etc/nginx/conf.d/${name}.conf" || "${S_PRODUCTION:-}" == "y" ]]; then
    prod_default="Y"
    info "This bench was set up for production (Nginx + Supervisor)."
  fi
  if ask_yn "Run in production mode (nginx + supervisor)?" "$prod_default"; then PRODUCTION="y"; else PRODUCTION="n"; fi
}

repair_flow() {
  MODE="repair"
  section "Repair / Recovery"
  info "Database and site files are kept. A verified SQL backup is taken first."
  select_bench_for_repair
  load_state
  load_custom_sources
  # Keep the unfinished plan of a crashed run across repeated repair attempts.
  if [[ "${S_STATUS:-}" != "complete" && -n "${S_PLANNED_APPS:-}" ]]; then
    read -r -a PLANNED_APPS <<<"$S_PLANNED_APPS"
  fi
  detect_bench_version
  show_version_profile
  check_os
  select_site_for_repair
  read_site_db_config
  repair_ask_settings

  section "Review"
  echo "  Mode    : Repair (${REPAIR_LEVEL})"
  echo "  Version : v${ERP_VERSION} (${F_BRANCH[$ERP_VERSION]})"
  echo "  Bench   : ${BENCH_DIR}"
  echo "  Site    : ${SITE_NAME}"
  echo "  DB      : ${DB_NAME} (kept, backed up first)"
  echo "  Run as  : $([[ "$PRODUCTION" == "y" ]] && echo Production || echo Development)"
  [[ "$STATE_LOADED" -eq 1 ]] && echo "  Last run: ${S_STATUS:-?} (step: ${S_LAST_STEP:-?})"
  echo
  ask_yn "Start repair?" N || { echo "  Cancelled."; exit 0; }

  INSTALL_STARTED=1
  STATE_STATUS="repairing"
  mark_step "repair-start"

  install_packages
  if (( REMOTE_DB == 0 )); then
    ensure_db_admin_access
    verify_mariadb_version "$(db_admin -N -B -e "SELECT VERSION();" | head -1)"
    restore_database_if_missing
  fi
  ensure_site_db_user
  backup_before_repair
  mark_step "runtimes"
  install_uv
  install_node
  verify_v16_prerequisites
  install_bench
  load_node_env

  cd "$BENCH_DIR"
  load_bench_ports
  stop_bench_services
  fix_bench_ownership
  mark_step "app-sources"
  build_app_manifest
  repair_app_sources
  mark_step "python-env"
  repair_python_env

  mark_step "node-packages"
  step "R" "Installing Node packages for every app"
  bench setup requirements --node

  start_install_redis
  ensure_target_apps
  mark_step "migrate"
  step "R" "Migrating $SITE_NAME (schema/patches only, data is kept)"
  bench --site "$SITE_NAME" migrate
  mark_step "build"
  step "R" "Building assets"
  bench build
  bench --site "$SITE_NAME" set-maintenance-mode off || true
  bench --site "$SITE_NAME" clear-cache || true
  bench --site "$SITE_NAME" clear-website-cache || true
  bench use "$SITE_NAME" || true
  stop_install_redis

  mark_step "production"
  secure_bench_public_permissions
  production_setup
  final_checks
}

# =====================================================================
#                         NEW INSTALLATION
# =====================================================================
fresh_flow() {
  MODE="fresh"
  version_menu
  check_os
  ask_settings
  if [[ "$MODE" == "repair" ]]; then
    repair_flow
    return 0
  fi

  section "Review"
  echo "  Version : v${ERP_VERSION}"
  echo "  Frappe  : ${F_BRANCH[$ERP_VERSION]}"
  echo "  Python  : ${PY_VER[$ERP_VERSION]}"
  echo "  Node    : ${NODE_VER[$ERP_VERSION]}"
  echo "  Bench   : ${BENCH_DIR}"
  echo "  Site    : ${SITE_NAME}"
  echo "  Apps    : ${PLANNED_APPS[*]}"
  echo "  Mode    : $([[ "$PRODUCTION" == "y" ]] && echo Production || echo Development)"
  [[ "$MOVE_OLD_BENCH" -eq 1 ]] && echo "  Old bench folder will be MOVED to a backup folder."
  [[ "$RESET_MARIADB" -eq 1 ]] && echo "  MariaDB will be RESET (all databases erased)."
  echo
  ask_yn "Start installation?" N || { echo "  Cancelled."; exit 0; }

  INSTALL_STARTED=1
  STATE_STATUS="installing"
  mark_step "start"
  apply_destructive_choices

  mark_step "packages";   install_packages
  mark_step "mariadb";    configure_mariadb
  mark_step "runtimes";   install_uv; install_node; verify_v16_prerequisites; install_bench
  mark_step "bench-init"; init_bench
  choose_bench_ports
  start_install_redis
  mark_step "new-site";   create_site
  mark_step "apps";       install_erpnext_and_optional_apps
  stop_install_redis
  mark_step "production"
  secure_bench_public_permissions
  production_setup
  final_checks
}

usage() {
  echo "$APP_NAME $APP_VERSION"
  echo "Usage: bash green_easy_erpnext_installer.sh            # menu (new install / repair)"
  echo "       bash green_easy_erpnext_installer.sh --repair   # repair / recover an existing bench"
  echo "       bash green_easy_erpnext_installer.sh --version"
  echo "       bash green_easy_erpnext_installer.sh --help"
}

main() {
  local want_repair=0
  case "${1:-}" in
    --version|-v) echo "$APP_NAME $APP_VERSION"; exit 0 ;;
    --help|-h) usage; exit 0 ;;
    --repair|-r) want_repair=1 ;;
    "") ;;
    *) usage; exit 1 ;;
  esac
  require_user
  setup_frappe_user
  # Only the final (Frappe user) process may enter the interactive installer UI.
  [[ "${GREEN_UI_OWNER:-0}" == "1" ]] || die "Installer UI hand-off was not completed safely."

  banner
  preflight_resources

  if (( want_repair )); then
    repair_flow
    return 0
  fi

  local -a benches=()
  mapfile -t benches < <(find_benches "$HOME")
  if (( ${#benches[@]} )); then
    section "Choose action"
    info "Existing bench(es): ${benches[*]}"
    echo "  [1] Repair / Recover existing bench  (after crash, broken update, broken venv,"
    echo "      Nginx/Supervisor problems - database and files are kept)"
    echo "  [2] New installation (separate new bench)"
    echo "  [3] Exit"
    local c
    read -rp "  Select [1-3]: " c
    case "$c" in
      1) repair_flow ;;
      2) fresh_flow ;;
      *) echo "  Nothing changed."; exit 0 ;;
    esac
  else
    fresh_flow
  fi
}

main "$@"
