#!/usr/bin/env bash
# RGNODES(TM) - SSHX + SSH via Pinggy TCP
# SSH mode uses an isolated sshd bound to 127.0.0.1. It does not edit the
# VPS provider's normal sshd_config or change its normal SSH listener.

set -Eeuo pipefail
umask 077
export LC_ALL=C

# ----------------------------- RGNODES UI -----------------------------------
CYAN=$'\033[1;36m'
BLUE=$'\033[1;34m'
MAGENTA=$'\033[1;35m'
GREEN=$'\033[1;32m'
YELLOW=$'\033[1;33m'
RED=$'\033[1;31m'
WHITE=$'\033[1;37m'
GRAY=$'\033[0;90m'
BOLD=$'\033[1m'
RESET=$'\033[0m'

# Persistent files survive reboots; runtime files may be cleared with /tmp.
STATE_DIR="/var/lib/rgnodes/ssh"
CURRENT_UID="$(id -u)"
RUNTIME_DIR="/tmp/rgnodes-${CURRENT_UID}"
PASSWORD_FILE="$STATE_DIR/password"
USER_FILE="$STATE_DIR/username"
PORT_FILE="$STATE_DIR/port"
SSHD_CONFIG="$STATE_DIR/sshd_config"
SSHD_HOST_KEY="$STATE_DIR/ssh_host_ed25519_key"
SSHD_PID="$RUNTIME_DIR/sshd.pid"
SSHD_LOG="$RUNTIME_DIR/sshd.log"
SSHX_LOG="$RUNTIME_DIR/sshx.log"
SSHX_PID="$RUNTIME_DIR/sshx.pid"
PINGGY_LOG="$RUNTIME_DIR/pinggy.log"
PINGGY_PID="$RUNTIME_DIR/pinggy.pid"
PINGGY_RUNNER="$RUNTIME_DIR/pinggy-loop.sh"
PINGGY_ENDPOINT="$RUNTIME_DIR/pinggy-endpoint"
PINGGY_KNOWN_HOSTS="$STATE_DIR/pinggy_known_hosts"
PINGGY_HOST="free.pinggy.io"
PINGGY_REGION="Free Global (nearest Pinggy edge)"

mkdir -p "$RUNTIME_DIR" || {
  echo "Cannot create runtime directory: $RUNTIME_DIR" >&2
  exit 1
}
chmod 700 "$RUNTIME_DIR" || true

SSHD_BIN=""
SSH_USER=""
SSH_PASSWORD=""
LOCAL_SSH_PORT=""

# ----------------------------- Helpers --------------------------------------
clean_screen() {
  if [ -t 1 ]; then
    printf '\033[H\033[2J'
  fi
}

strip_ansi() {
  sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g'
}

has_root() {
  [ "$(id -u)" -eq 0 ]
}

copy_to_clipboard() {
  local value="$1" b64=""
  [ -n "$value" ] || return 0
  b64=$(printf '%s' "$value" | base64 2>/dev/null | tr -d '\n\r' || true)
  if [ -n "$b64" ] && [ -t 1 ]; then
    printf '\033]52;c;%s\a' "$b64"
  fi
  if command -v termux-clipboard-set >/dev/null 2>&1; then
    printf '%s' "$value" | termux-clipboard-set >/dev/null 2>&1 || true
  elif command -v xclip >/dev/null 2>&1; then
    printf '%s' "$value" | xclip -selection clipboard >/dev/null 2>&1 || true
  elif command -v xsel >/dev/null 2>&1; then
    printf '%s' "$value" | xsel --clipboard --input >/dev/null 2>&1 || true
  elif command -v wl-copy >/dev/null 2>&1; then
    printf '%s' "$value" | wl-copy >/dev/null 2>&1 || true
  fi
}

show_header() {
  clean_screen
  echo -e "${CYAN}"
  cat <<'BANNER'
  ____   ____ _   _  ___  ____  _____ ____  ™
 |  _ \ / ___| \ | |/ _ \|  _ \| ____/ ___|
 | |_) | |  _|  \| | | | | | | |  _| \___ \
 |  _ <| |_| | |\  | |_| | |_| | |___ ___) |
 |_| \_\\____|_| \_|\___/|____/|_____|____/
BANNER
  echo -e "${RESET}"
  echo -e "       ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}"
  echo
}

show_menu() {
  clean_screen
  echo
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET}  ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}               ${CYAN}║${RESET}"
  echo -e " ${CYAN}╠════════════════════════════════════════════╣${RESET}"
  echo -e " ${CYAN}║${RESET}  ${GREEN}[1]${RESET} ${WHITE}SSHX${RESET}  ${GRAY}• Web Shell${RESET}                      ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET}  ${YELLOW}[2]${RESET} ${WHITE}SSH${RESET}   ${GRAY}• Pinggy TCP + Saved Password${RESET}      ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET}  ${RED}[0]${RESET} ${WHITE}Exit${RESET}                                     ${CYAN}║${RESET}"
  echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
  echo
}

spinner() {
  local pid="$1" message="$2" spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' i=0 len=10
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r  %s%s%s %s%s%s' "$CYAN" "${spin:i:1}" "$RESET" "$WHITE" "$message" "$RESET"
    i=$(( (i + 1) % len ))
    sleep 0.12
  done
  wait "$pid" 2>/dev/null || true
  printf '\r\033[K'
}

stop_managed_process() {
  local pid_file="$1" label="${2:-process}" pid="" attempt=0
  [ -f "$pid_file" ] || return 0
  pid=$(tr -dc '0-9' < "$pid_file" 2>/dev/null || true)
  if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    while [ "$attempt" -lt 30 ]; do
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      sleep 0.1
      attempt=$((attempt + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$pid_file"
}

require_root() {
  if ! has_root; then
    echo -e " ${RED}✖ SSH setup needs root privileges.${RESET}"
    echo -e " ${YELLOW}Run: sudo $0${RESET}"
    return 1
  fi
  return 0
}

ensure_directories() {
  require_root || return 1
  mkdir -p "$STATE_DIR" "$RUNTIME_DIR" /run/sshd /var/run/sshd || return 1
  chmod 755 /run/sshd /var/run/sshd || true
  chown root:root "$STATE_DIR" "$RUNTIME_DIR" || true
  chmod 700 "$STATE_DIR" "$RUNTIME_DIR" || true
  return 0
}

# ----------------------------- Dependencies ---------------------------------
has_required_binaries() {
  local mode="$1"
  command -v curl >/dev/null 2>&1 || return 1
  if [ "$mode" = "ssh" ]; then
    command -v ssh >/dev/null 2>&1 || return 1
    command -v ssh-keygen >/dev/null 2>&1 || return 1
    command -v chpasswd >/dev/null 2>&1 || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    { [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1; } || return 1
  fi
  return 0
}

install_packages() {
  local mode="$1"
  if has_required_binaries "$mode"; then
    return 0
  fi

  require_root || return 1

  echo -e " ${CYAN}Installing required packages...${RESET}"
  local -a packages=()
  if [ "$mode" = "ssh" ]; then
    case "$(uname -s)" in
      Linux) packages=(curl ca-certificates openssl openssh-client openssh-server) ;;
      *)
        echo -e " ${RED}SSH server mode requires a Linux VPS.${RESET}"
        return 1
        ;;
    esac
  else
    packages=(curl ca-certificates)
  fi

  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || return 1
    apt-get install -y -qq "${packages[@]}" || return 1
  elif command -v dnf >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then
      packages=(curl ca-certificates openssl openssh-clients openssh-server)
    fi
    dnf install -y -q "${packages[@]}" || return 1
  elif command -v yum >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then
      packages=(curl ca-certificates openssl openssh-clients openssh-server)
    fi
    yum install -y -q "${packages[@]}" || return 1
  elif command -v apk >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then
      packages=(curl ca-certificates openssl openssh)
    fi
    apk add --no-cache "${packages[@]}" || return 1
  elif command -v pacman >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then
      packages=(curl ca-certificates openssl openssh)
    fi
    pacman -Sy --noconfirm "${packages[@]}" || return 1
  elif command -v zypper >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then
      packages=(curl ca-certificates openssl openssh)
    fi
    zypper --non-interactive install "${packages[@]}" || return 1
  else
    echo -e " ${RED}Unsupported package manager. Install manually:${RESET}"
    printf '  %s\n' "${packages[@]}"
    return 1
  fi

  has_required_binaries "$mode"
}

find_sshd_binary() {
  local p=""
  for p in /usr/sbin/sshd /usr/bin/sshd /sbin/sshd; do
    if [ -x "$p" ]; then
      printf '%s' "$p"
      return 0
    fi
  done
  command -v sshd 2>/dev/null || return 1
}

find_sshx_binary() {
  local candidate=""
  candidate=$(command -v sshx 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi
  for candidate in "$HOME/.local/bin/sshx" "$HOME/.cargo/bin/sshx" /usr/local/bin/sshx /usr/bin/sshx; do
    if [ -x "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# ----------------------------- SSHX -----------------------------------------
start_sshx() {
  local installer="$RUNTIME_DIR/sshx-install.sh" sshx_bin="" url="" pid="" i=0
  install_packages web || return 1
  stop_managed_process "$SSHX_PID" "SSHX"
  : > "$SSHX_LOG"
  export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

  sshx_bin=$(find_sshx_binary || true)
  if [ -z "$sshx_bin" ]; then
    echo -e " ${CYAN}Downloading official SSHX installer...${RESET}"
    if ! curl -fsSL --connect-timeout 10 --max-time 90 https://sshx.io/get -o "$installer"; then
      echo -e " ${RED}✖ Could not download SSHX installer.${RESET}"
      return 1
    fi
    chmod 600 "$installer"
    if ! sh "$installer"; then
      echo -e " ${RED}✖ SSHX installer failed. See $installer${RESET}"
      return 1
    fi
    sshx_bin=$(find_sshx_binary || true)
  fi

  [ -n "$sshx_bin" ] || {
    echo -e " ${RED}✖ SSHX binary not found after installation.${RESET}"
    return 1
  }

  nohup "$sshx_bin" >>"$SSHX_LOG" 2>&1 </dev/null &
  pid="$!"
  printf '%s\n' "$pid" > "$SSHX_PID"
  chmod 600 "$SSHX_PID"

  while [ "$i" -lt 100 ]; do
    url=$(strip_ansi < "$SSHX_LOG" 2>/dev/null \
      | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+(#[^[:space:]]*)?' \
      | tail -n 1 || true)
    [ -n "$url" ] && break
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.4
    i=$((i + 1))
  done

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● MODE   :${RESET} ${WHITE}SSHX Web Shell${RESET}               ${CYAN}║${RESET}"
  if [ -n "$url" ]; then
    copy_to_clipboard "$url"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}SSHX session link received${RESET}   ${CYAN}║${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo -e "\n ${YELLOW}Session Link:${RESET}\n ${CYAN}${url}${RESET}"
    echo -e " ${GRAY}Keep this link private. Anyone with the link may be able to access the shared terminal.${RESET}"
    echo -e " ${GRAY}Background PID: ${pid} | Log: ${SSHX_LOG}${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No session URL detected${RESET}      ${CYAN}║${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo -e "\n ${YELLOW}SSHX log: $SSHX_LOG${RESET}"
    tail -n 20 "$SSHX_LOG" 2>/dev/null || true
    return 1
  fi
}

# ----------------------------- Persistent Credentials ----------------------
choose_ssh_user() {
  local candidate=""
  if [ -s "$USER_FILE" ]; then
    candidate=$(tr -d '\r\n' < "$USER_FILE")
  elif [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ] && id "$SUDO_USER" >/dev/null 2>&1; then
    candidate="$SUDO_USER"
  else
    candidate=$(id -un)
  fi

  if ! [[ "$candidate" =~ ^[a-z_][a-z0-9_-]*\$?$ ]]; then
    echo -e " ${RED}✖ Invalid SSH account name: '$candidate'${RESET}"
    return 1
  fi

  if ! id "$candidate" >/dev/null 2>&1; then
    echo -e " ${RED}✖ SSH user '$candidate' does not exist on this VPS.${RESET}"
    echo -e " ${YELLOW}Check $USER_FILE before running again.${RESET}"
    return 1
  fi

  SSH_USER="$candidate"
  if [ ! -s "$USER_FILE" ]; then
    printf '%s\n' "$SSH_USER" > "$USER_FILE"
    chown root:root "$USER_FILE" || true
    chmod 600 "$USER_FILE"
  fi
}

load_or_create_password() {
  local old_pass=""
  if [ -s "$PASSWORD_FILE" ]; then
    SSH_PASSWORD=$(tr -d '\r\n' < "$PASSWORD_FILE")
  else
    if [ -s /tmp/rgnodes_ssh.pass ]; then
      old_pass=$(tr -d '[:space:]' < /tmp/rgnodes_ssh.pass)
    fi
    if [ -n "$old_pass" ]; then
      SSH_PASSWORD="$old_pass"
    else
      SSH_PASSWORD=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 32)
    fi
    [ -n "$SSH_PASSWORD" ] || {
      echo -e " ${RED}✖ Failed to generate a password.${RESET}"
      return 1
    }
    printf '%s\n' "$SSH_PASSWORD" > "$PASSWORD_FILE"
    chown root:root "$PASSWORD_FILE" || true
    chmod 600 "$PASSWORD_FILE"
  fi

  if ! printf '%s:%s\n' "$SSH_USER" "$SSH_PASSWORD" | chpasswd; then
    echo -e " ${RED}✖ Could not set the saved password for account '$SSH_USER'.${RESET}"
    return 1
  fi
  return 0
}

# ----------------------------- Isolated SSH server --------------------------
port_is_listening() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -Htlpn "sport = :${port}" 2>/dev/null | grep -q "127.0.0.1:${port}"
    return $?
  fi
  ( exec 3<>"/dev/tcp/127.0.0.1/$port" ) >/dev/null 2>&1
}

choose_local_ssh_port() {
  local saved="" p=""
  if [ -s "$PORT_FILE" ]; then
    saved=$(tr -dc '0-9' < "$PORT_FILE")
    if [[ "$saved" =~ ^[0-9]+$ ]] && [ "$saved" -ge 1024 ] && [ "$saved" -le 65535 ]; then
      if ! port_is_listening "$saved"; then
        LOCAL_SSH_PORT="$saved"
        return 0
      fi
    fi
  fi

  for p in $(seq 22220 22350); do
    if ! port_is_listening "$p"; then
      LOCAL_SSH_PORT="$p"
      printf '%s\n' "$p" > "$PORT_FILE"
      chown root:root "$PORT_FILE" || true
      chmod 600 "$PORT_FILE"
      return 0
    fi
  done

  echo -e " ${RED}✖ No free localhost SSH port found in range 22220-22350.${RESET}"
  return 1
}

prepare_isolated_sshd() {
  local effective="" pid="" i=0
  SSHD_BIN=$(find_sshd_binary || true)
  [ -n "$SSHD_BIN" ] || {
    echo -e " ${RED}✖ OpenSSH server binary (sshd) is missing.${RESET}"
    return 1
  }

  stop_managed_process "$SSHD_PID" "RGNODES isolated sshd"
  choose_local_ssh_port || return 1

  if [ ! -s "$SSHD_HOST_KEY" ]; then
    rm -f "$SSHD_HOST_KEY" "${SSHD_HOST_KEY}.pub"
    ssh-keygen -q -t ed25519 -N '' -f "$SSHD_HOST_KEY" || {
      echo -e " ${RED}✖ Could not create the SSH host key.${RESET}"
      return 1
    }
  fi
  chown root:root "$SSHD_HOST_KEY" "${SSHD_HOST_KEY}.pub" || true
  chmod 600 "$SSHD_HOST_KEY"
  chmod 644 "${SSHD_HOST_KEY}.pub" || true

  cat > "$SSHD_CONFIG" <<EOF
Port $LOCAL_SSH_PORT
AddressFamily inet
ListenAddress 127.0.0.1
HostKey $SSHD_HOST_KEY
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication yes
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
PermitRootLogin yes
PermitEmptyPasswords no
UsePAM no
AllowUsers $SSH_USER
StrictModes yes
LoginGraceTime 30
MaxAuthTries 4
MaxSessions 4
ClientAliveInterval 60
ClientAliveCountMax 2
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no
PermitUserEnvironment no
PrintMotd no
Subsystem sftp internal-sftp
EOF
  chown root:root "$SSHD_CONFIG" || true
  chmod 600 "$SSHD_CONFIG"

  : > "$SSHD_LOG"
  chmod 600 "$SSHD_LOG"
  if ! "$SSHD_BIN" -t -f "$SSHD_CONFIG" 2>>"$SSHD_LOG"; then
    echo -e " ${RED}✖ Isolated sshd configuration check failed.${RESET}"
    tail -n 30 "$SSHD_LOG" 2>/dev/null || true
    return 1
  fi

  effective=$("$SSHD_BIN" -T -f "$SSHD_CONFIG" 2>/dev/null || true)
  if ! printf '%s\n' "$effective" | grep -qi '^passwordauthentication yes$'; then
    echo -e " ${RED}✖ sshd does not report PasswordAuthentication yes.${RESET}"
    return 1
  fi
  if [ "$SSH_USER" = "root" ]; then
    if ! printf '%s\n' "$effective" | grep -qi '^permitrootlogin yes$'; then
      echo -e " ${RED}✖ sshd does not allow root login in the isolated configuration.${RESET}"
      return 1
    fi
  fi

  nohup "$SSHD_BIN" -D -e -f "$SSHD_CONFIG" >>"$SSHD_LOG" 2>&1 </dev/null &
  pid="$!"
  printf '%s\n' "$pid" > "$SSHD_PID"
  chmod 600 "$SSHD_PID"

  while [ "$i" -lt 50 ]; do
    if port_is_listening "$LOCAL_SSH_PORT"; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.2
    i=$((i + 1))
  done

  echo -e " ${RED}✖ Isolated sshd failed to listen on 127.0.0.1:$LOCAL_SSH_PORT.${RESET}"
  echo -e " ${YELLOW}sshd log: $SSHD_LOG${RESET}"
  tail -n 30 "$SSHD_LOG" 2>/dev/null || true
  return 1
}

# ----------------------------- Pinggy tunnel -------------------------------
start_pinggy_runner() {
  cat > "$PINGGY_RUNNER" <<'RUNNER_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

PORT="${1:?missing local ssh port}"
DIR="${2:?missing runtime directory}"
KNOWN_HOSTS="${3:?missing known-hosts path}"
HOST="${4:-free.pinggy.io}"

LOG_FILE="$DIR/pinggy.log"
ENDPOINT_FILE="$DIR/pinggy-endpoint"
FIFO="$DIR/pinggy.stdin"
SSH_PID=""
MON_PID=""
FD3_OPEN=0

close_fd3() {
  if [ "$FD3_OPEN" -eq 1 ]; then
    exec 3>&- 2>/dev/null || true
    FD3_OPEN=0
  fi
}

cleanup() {
  trap - EXIT INT TERM HUP
  if [ -n "$SSH_PID" ] && kill -0 "$SSH_PID" 2>/dev/null; then
    kill -TERM "$SSH_PID" 2>/dev/null || true
    wait "$SSH_PID" 2>/dev/null || true
  fi
  if [ -n "$MON_PID" ] && kill -0 "$MON_PID" 2>/dev/null; then
    kill -TERM "$MON_PID" 2>/dev/null || true
    wait "$MON_PID" 2>/dev/null || true
  fi
  close_fd3
  rm -f "$FIFO" "$ENDPOINT_FILE.tmp"
}

trap cleanup EXIT INT TERM HUP

monitor_endpoint() {
  local last="" current=""
  while :; do
    if [ -f "$LOG_FILE" ]; then
      current=$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g' "$LOG_FILE" 2>/dev/null \
        | grep -Eo 'tcp://[A-Za-z0-9.-]+:[0-9]+' \
        | tail -n 1 || true)
      if [ -n "$current" ] && [ "$current" != "$last" ]; then
        printf '%s\n' "$current" > "$ENDPOINT_FILE.tmp"
        chmod 600 "$ENDPOINT_FILE.tmp"
        mv -f "$ENDPOINT_FILE.tmp" "$ENDPOINT_FILE"
        last="$current"
      fi
    fi
    sleep 1
  done
}

rm -f "$FIFO"
mkfifo "$FIFO"
chmod 600 "$FIFO"

monitor_endpoint &
MON_PID=$!

while :; do
  printf '\n[%s] Connecting to %s, forwarding to 127.0.0.1:%s\n' \
    "$(date -Is 2>/dev/null || date)" "$HOST" "$PORT" >> "$LOG_FILE"

  close_fd3
  exec 3<>"$FIFO"
  FD3_OPEN=1

  set +e
  ssh -tt -F /dev/null -p 443 \
    -R "0:127.0.0.1:${PORT}" \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ConnectTimeout=15 \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$KNOWN_HOSTS" \
    -o TCPKeepAlive=yes \
    "tcp@${HOST}" < "$FIFO" >> "$LOG_FILE" 2>&1 &
  SSH_PID=$!

  sleep 0.5
  if kill -0 "$SSH_PID" 2>/dev/null; then
    printf '\n' >&3 2>/dev/null || true
  fi

  wait "$SSH_PID"
  RC=$?
  set -e

  SSH_PID=""
  close_fd3

  printf '[%s] Pinggy SSH process exited (code %s); reconnecting in 5 seconds.\n' \
    "$(date -Is 2>/dev/null || date)" "$RC" >> "$LOG_FILE"
  sleep 5
done
RUNNER_EOF
  chmod 700 "$PINGGY_RUNNER"
}

start_pinggy() {
  local tcp_addr="" host_part="" port_part="" ssh_cmd="" pid="" i=0
  require_root || return 1
  ensure_directories || return 1
  install_packages ssh || return 1

  SSHD_BIN=$(find_sshd_binary || true)
  [ -n "$SSHD_BIN" ] || {
    echo -e " ${RED}✖ sshd not found after package installation.${RESET}"
    return 1
  }
  choose_ssh_user || return 1
  load_or_create_password || return 1

  stop_managed_process "$PINGGY_PID" "Pinggy"
  : > "$PINGGY_LOG"
  chmod 600 "$PINGGY_LOG"
  rm -f "$PINGGY_ENDPOINT"

  prepare_isolated_sshd || return 1
  start_pinggy_runner

  nohup "$PINGGY_RUNNER" "$LOCAL_SSH_PORT" "$RUNTIME_DIR" "$PINGGY_KNOWN_HOSTS" "$PINGGY_HOST" >/dev/null 2>&1 </dev/null &
  pid="$!"
  printf '%s\n' "$pid" > "$PINGGY_PID"
  chmod 600 "$PINGGY_PID"

  while [ "$i" -lt 100 ]; do
    if [ -s "$PINGGY_ENDPOINT" ]; then
      tcp_addr=$(tr -d '[:space:]' < "$PINGGY_ENDPOINT" 2>/dev/null || true)
      [ -n "$tcp_addr" ] && break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  host_part=$(printf '%s' "$tcp_addr" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\1|p')
  port_part=$(printf '%s' "$tcp_addr" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\2|p')

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${BLUE}● REGION :${RESET} ${CYAN}${PINGGY_REGION}${RESET}          ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET} ${WHITE}● USER   :${RESET} ${WHITE}${SSH_USER}${RESET}                                      ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● LOCAL  :${RESET} ${WHITE}127.0.0.1:${LOCAL_SSH_PORT}${RESET}                           ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● AUTH   :${RESET} ${WHITE}Persistent generated password${RESET}          ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET} ${RED}● LIMIT  :${RESET} ${YELLOW}Free session may end after 60 minutes${RESET}  ${CYAN}║${RESET}"

  if [ -n "$host_part" ] && [ -n "$port_part" ]; then
    ssh_cmd="ssh -p ${port_part} ${SSH_USER}@${host_part}"
    copy_to_clipboard "$ssh_cmd"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}Pinggy TCP endpoint received${RESET}           ${CYAN}║${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}TCP Endpoint:${RESET} ${CYAN}${tcp_addr}${RESET}"
    echo -e " ${BLUE}SSH Command :${RESET} ${WHITE}${ssh_cmd}${RESET}"
    echo -e " ${GREEN}SSH Password:${RESET} ${YELLOW}${SSH_PASSWORD}${RESET}"
    echo
    echo -e " ${GRAY}Password saved at: $PASSWORD_FILE (mode 600)${RESET}"
    echo -e " ${GRAY}Latest endpoint : cat $PINGGY_ENDPOINT${RESET}"
    echo -e " ${GRAY}Tunnel log      : tail -f $PINGGY_LOG${RESET}"
    echo -e " ${GRAY}Isolated sshd log: tail -f $SSHD_LOG${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No Pinggy TCP endpoint detected${RESET}      ${CYAN}║${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}Pinggy log: $PINGGY_LOG${RESET}"
    tail -n 25 "$PINGGY_LOG" 2>/dev/null || true
    return 1
  fi
}

# ----------------------------- Main Entrypoint ------------------------------
main() {
  local choice="${1:-}"
  if [ -z "$choice" ]; then
    show_menu
    printf ' %sSelect option [1/2/0]:%s ' "$WHITE" "$RESET"
    read -r choice || choice=""
  fi

  case "$choice" in
    1|sshx|SSHX)
      start_sshx
      ;;
    2|ssh|SSH|pinggy)
      start_pinggy
      ;;
    0|exit|quit|q)
      echo -e " ${GRAY}Exiting RGNODES™.${RESET}"
      exit 0
      ;;
    *)
      echo -e " ${RED}✖ Invalid selection: '$choice'${RESET}"
      return 1
      ;;
  esac
}

main "${1:-}"
