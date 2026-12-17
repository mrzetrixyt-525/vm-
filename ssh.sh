#!/usr/bin/env bash
# RGNODES(TM) - SSHX + SSH via Pinggy TCP
# SSH mode uses an isolated sshd bound to 127.0.0.1. It does not edit the
# VPS provider's normal sshd_config or change its normal SSH listener.

set -u
set -o pipefail
umask 077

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
RUNTIME_DIR="/tmp/rgnodes-${UID}"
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

mkdir -p "$RUNTIME_DIR" 2>/dev/null || { echo "Cannot create runtime directory: $RUNTIME_DIR" >&2; exit 1; }
chmod 700 "$RUNTIME_DIR" 2>/dev/null || true

SSHD_BIN=""
SSH_USER=""
SSH_PASSWORD=""
LOCAL_SSH_PORT=""

# ----------------------------- Helpers --------------------------------------
clean_screen() { printf '\033[H\033[2J'; }

strip_ansi() {
  sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g'
}

has_root() { [ "$(id -u)" -eq 0 ]; }

copy_to_clipboard() {
  local value="$1" b64=""
  b64=$(printf '%s' "$value" | base64 2>/dev/null | tr -d '\n\r' || true)
  [ -n "$b64" ] && printf '\033]52;c;%s\a' "$b64"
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
  echo -e " ${CYAN}╔════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET}  ${WHITE}${BOLD}RGNODES™${RESET}    ${CYAN}║${RESET}"
  echo -e " ${CYAN}╠════════════════════════════════════════╣${RESET}"
  echo -e " ${CYAN}║${RESET}  ${GREEN}[1]${RESET} ${WHITE}SSHX${RESET}  ${GRAY}• Web Shell${RESET}                 ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET}  ${YELLOW}[2]${RESET} ${WHITE}SSH${RESET}   ${GRAY}• Pinggy SSH${RESET} ${CYAN}║${RESET}"
  echo -e " ${CYAN}╚════════════════════════════════════════╝${RESET}"
  echo
}

spinner() {
  local pid="$1" message="$2" spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' i=0
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r  %s%s%s %s%s%s' "$CYAN" "${spin:i:1}" "$RESET" "$WHITE" "$message" "$RESET"
    i=$(( (i + 1) % 10 ))
    sleep 0.12
  done
  wait "$pid" 2>/dev/null || true
  printf '\r\033[K'
}

stop_managed_process() {
  local pid_file="$1" label="$2" pid=""
  [ -f "$pid_file" ] || return 0
  pid=$(cat "$pid_file" 2>/dev/null || true)
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    for _ in {1..30}; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -f "$pid_file"
}

require_root() {
  if ! has_root; then
    echo -e " ${RED}✖ SSH setup needs root privileges.${RESET}"
    echo -e " ${YELLOW}Run: sudo $0${RESET}"
    return 1
  fi
}

ensure_directories() {
  require_root || return 1
  mkdir -p "$STATE_DIR" "$RUNTIME_DIR" /run/sshd /var/run/sshd || return 1
  chmod 755 /run/sshd /var/run/sshd 2>/dev/null || true
  chown root:root "$STATE_DIR" "$RUNTIME_DIR" 2>/dev/null || true
  chmod 700 "$STATE_DIR" "$RUNTIME_DIR" 2>/dev/null || true
}

# ----------------------------- Dependencies ---------------------------------
install_packages() {
  local mode="$1" need_install=0
  command -v curl >/dev/null 2>&1 || need_install=1
  if [ "$mode" = "ssh" ]; then
    command -v ssh >/dev/null 2>&1 || need_install=1
    command -v ssh-keygen >/dev/null 2>&1 || need_install=1
    command -v chpasswd >/dev/null 2>&1 || need_install=1
    command -v openssl >/dev/null 2>&1 || need_install=1
    if [ ! -x /usr/sbin/sshd ] && ! command -v sshd >/dev/null 2>&1; then need_install=1; fi
  fi
  [ "$need_install" -eq 0 ] && return 0
  require_root || return 1

  echo -e " ${CYAN}Installing required packages...${RESET}"
  local -a packages=()
  if [ "$mode" = "ssh" ]; then
    case "$(uname -s)" in
      Linux) packages=(curl ca-certificates openssl openssh-client openssh-server) ;;
      *) echo -e " ${RED}SSH server mode requires a Linux VPS.${RESET}"; return 1 ;;
    esac
  else
    packages=(curl ca-certificates)
  fi

  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || return 1
    apt-get install -y -qq "${packages[@]}" || return 1
  elif command -v dnf >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssl openssh-clients openssh-server); fi
    dnf install -y -q "${packages[@]}" || return 1
  elif command -v yum >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssl openssh-clients openssh-server); fi
    yum install -y -q "${packages[@]}" || return 1
  elif command -v apk >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssl openssh); fi
    apk add --no-cache "${packages[@]}" || return 1
  elif command -v pacman >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssl openssh); fi
    pacman -Sy --noconfirm "${packages[@]}" || return 1
  elif command -v zypper >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssl openssh); fi
    zypper --non-interactive install "${packages[@]}" || return 1
  else
    echo -e " ${RED}Unsupported package manager. Install manually:${RESET}"
    printf '  %s\n' "${packages[*]}"
    return 1
  fi

  command -v curl >/dev/null 2>&1 || return 1
  if [ "$mode" = "ssh" ]; then
    command -v ssh >/dev/null 2>&1 || return 1
    command -v ssh-keygen >/dev/null 2>&1 || return 1
    command -v chpasswd >/dev/null 2>&1 || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    { [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1; } || return 1
  fi
}

find_sshd_binary() {
  local p
  for p in /usr/sbin/sshd /usr/bin/sshd /sbin/sshd; do
    if [ -x "$p" ]; then printf '%s' "$p"; return 0; fi
  done
  command -v sshd 2>/dev/null || return 1
}

find_sshx_binary() {
  local candidate=""
  candidate=$(command -v sshx 2>/dev/null || true)
  [ -n "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  for candidate in "$HOME/.local/bin/sshx" "$HOME/.cargo/bin/sshx" /usr/local/bin/sshx /usr/bin/sshx; do
    if [ -x "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  done
  return 1
}

# ----------------------------- SSHX -----------------------------------------
start_sshx() {
  local installer="$RUNTIME_DIR/sshx-install.sh" sshx_bin="" url="" pid=""
  install_packages web || return 1
  stop_managed_process "$SSHX_PID" "SSHX"
  : > "$SSHX_LOG"
  export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

  sshx_bin=$(find_sshx_binary || true)
  if [ -z "$sshx_bin" ]; then
    echo -e " ${CYAN}Downloading official SSHX installer...${RESET}"
    curl -fsSL --connect-timeout 10 --max-time 90 https://sshx.io/get -o "$installer" || {
      echo -e " ${RED}✖ Could not download SSHX installer.${RESET}"
      return 1
    }
    sh "$installer" || { echo -e " ${RED}✖ SSHX installer failed. See $installer${RESET}"; return 1; }
    sshx_bin=$(find_sshx_binary || true)
  fi
  [ -n "$sshx_bin" ] || { echo -e " ${RED}✖ SSHX binary not found after installation.${RESET}"; return 1; }

  nohup "$sshx_bin" >>"$SSHX_LOG" 2>&1 </dev/null &
  echo "$!" > "$SSHX_PID"

  for _ in {1..100}; do
    url=$(strip_ansi < "$SSHX_LOG" 2>/dev/null | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+(#[^[:space:]]*)?' | tail -n 1 || true)
    [ -n "$url" ] && break
    pid=$(cat "$SSHX_PID" 2>/dev/null || true)
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || break
    sleep 0.4
  done

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● MODE   :${RESET} ${WHITE}SSHX Web Shell${RESET}"
  if [ -n "$url" ]; then
    copy_to_clipboard "$url"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}SSHX session link received${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo -e "\n ${YELLOW}Session Link:${RESET}\n ${CYAN}${url}${RESET}"
    echo -e " ${GRAY}Keep this link private. Anyone with the link may be able to access the shared terminal.${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No session URL detected${RESET}"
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

  # Reject shell/config injection and accidental empty usernames.
  [[ "$candidate" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*\$?$ ]] || {
    echo -e " ${RED}✖ Invalid SSH account name in $USER_FILE${RESET}"
    return 1
  }
  id "$candidate" >/dev/null 2>&1 || {
    echo -e " ${RED}✖ Saved SSH user '$candidate' does not exist on this VPS.${RESET}"
    echo -e " ${YELLOW}Check $USER_FILE before running again.${RESET}"
    return 1
  }
  SSH_USER="$candidate"
  if [ ! -s "$USER_FILE" ]; then
    printf '%s\n' "$SSH_USER" > "$USER_FILE"
    chmod 600 "$USER_FILE"
  fi
}

load_or_create_password() {
  local old_pass=""
  if [ -s "$PASSWORD_FILE" ]; then
    SSH_PASSWORD=$(tr -d '\r\n' < "$PASSWORD_FILE")
  else
    # One-time migration from the original RGNODES script's password file.
    if [ -s /tmp/rgnodes_ssh.pass ]; then
      old_pass=$(tr -d '[:space:]' < /tmp/rgnodes_ssh.pass)
    fi
    if [ -n "$old_pass" ]; then
      SSH_PASSWORD="$old_pass"
    else
      SSH_PASSWORD=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9') || return 1
    fi
    [ -n "$SSH_PASSWORD" ] || return 1
    printf '%s\n' "$SSH_PASSWORD" > "$PASSWORD_FILE" || return 1
    chown root:root "$PASSWORD_FILE" 2>/dev/null || true
    chmod 600 "$PASSWORD_FILE"
  fi

  # Keep the same password on every run, and re-apply it if it was changed
  # outside RGNODES. Password is supplied via stdin, never as a process argument.
  if ! printf '%s:%s\n' "$SSH_USER" "$SSH_PASSWORD" | chpasswd; then
    echo -e " ${RED}✖ Could not set the saved password for account '$SSH_USER'.${RESET}"
    return 1
  fi
  return 0
}

# ----------------------------- Isolated SSH server --------------------------
port_is_listening() {
  local port="$1"
  ( exec 3<>"/dev/tcp/localhost/$port" ) >/dev/null 2>&1
}

choose_local_ssh_port() {
  local saved="" p
  if [ -s "$PORT_FILE" ]; then
    saved=$(tr -dc '0-9' < "$PORT_FILE")
    if [[ "$saved" =~ ^[0-9]{1,5}$ ]] && [ "$saved" -ge 1024 ] && [ "$saved" -le 65535 ] && ! port_is_listening "$saved"; then
      LOCAL_SSH_PORT="$saved"
      return 0
    fi
  fi
  for p in $(seq 22220 22350); do
    if ! port_is_listening "$p"; then
      LOCAL_SSH_PORT="$p"
      printf '%s\n' "$p" > "$PORT_FILE"
      chmod 600 "$PORT_FILE"
      return 0
    fi
  done
  echo -e " ${RED}✖ No SSH port found in range 22220-22350.${RESET}"
  return 1
}

prepare_isolated_sshd() {
  local effective="" pid=""
  SSHD_BIN=$(find_sshd_binary || true)
  [ -n "$SSHD_BIN" ] || { echo -e " ${RED}✖ OpenSSH server binary (sshd) is missing.${RESET}"; return 1; }

  # Re-use the saved local port where possible. Stop only our own daemon.
  stop_managed_process "$SSHD_PID" "RGNODES isolated sshd"
  choose_local_ssh_port || return 1
  printf '%s\n' "$LOCAL_SSH_PORT" > "$PORT_FILE"
  chmod 600 "$PORT_FILE"

  if [ ! -s "$SSHD_HOST_KEY" ]; then
    ssh-keygen -q -t ed25519 -N '' -f "$SSHD_HOST_KEY" || {
      echo -e " ${RED}✖ Could not create the SSH host key.${RESET}"
      return 1
    }
  fi
  chown root:root "$SSHD_HOST_KEY" "$SSHD_HOST_KEY.pub" 2>/dev/null || true
  chmod 600 "$SSHD_HOST_KEY"
  chmod 644 "$SSHD_HOST_KEY.pub" 2>/dev/null || true

  cat > "$SSHD_CONFIG" <<EOF
Port $LOCAL_SSH_PORT
AddressFamily inet
ListenAddress localhost
HostKey $SSHD_HOST_KEY
PidFile $SSHD_PID
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication yes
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
  chown root:root "$SSHD_CONFIG"
  chmod 600 "$SSHD_CONFIG"

  if ! "$SSHD_BIN" -t -f "$SSHD_CONFIG" 2>"$SSHD_LOG"; then
    echo -e " ${RED}✖ Isolated sshd configuration check failed.${RESET}"
    tail -n 30 "$SSHD_LOG" 2>/dev/null || true
    return 1
  fi

  effective=$("$SSHD_BIN" -T -f "$SSHD_CONFIG" 2>/dev/null || true)
  printf '%s\n' "$effective" | grep -qi '^passwordauthentication yes$' || {
    echo -e " ${RED}✖ sshd does not report PasswordAuthentication yes.${RESET}"
    return 1
  }
  if [ "$SSH_USER" = "root" ]; then
    printf '%s\n' "$effective" | grep -qi '^permitrootlogin yes$' || {
      echo -e " ${RED}✖ sshd does not allow root login in the isolated configuration.${RESET}"
      return 1
    }
  fi

  : > "$SSHD_LOG"
  nohup "$SSHD_BIN" -D -e -f "$SSHD_CONFIG" >>"$SSHD_LOG" 2>&1 </dev/null &
  echo "$!" > "$SSHD_PID"
  chmod 600 "$SSHD_PID"

  for _ in {1..50}; do
    if port_is_listening "$LOCAL_SSH_PORT"; then
      return 0
    fi
    pid=$(cat "$SSHD_PID" 2>/dev/null || true)
    if ! [[ "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.2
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
set -u
PORT="${1:?missing local ssh port}"
DIR="${2:?missing runtime directory}"
KNOWN_HOSTS="${3:?missing known-hosts path}"
LOG_FILE="$DIR/pinggy.log"
ENDPOINT_FILE="$DIR/pinggy-endpoint"
FIFO="$DIR/pinggy.stdin"
HOST="free.pinggy.io"
SSH_PID=""
MON_PID=""

cleanup() {
  [ -n "$SSH_PID" ] && kill "$SSH_PID" 2>/dev/null || true
  [ -n "$MON_PID" ] && kill "$MON_PID" 2>/dev/null || true
  rm -f "$FIFO"
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

monitor_endpoint() {
  local last="" current=""
  while :; do
    current=$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g' "$LOG_FILE" 2>/dev/null \
      | grep -Eo 'tcp://[A-Za-z0-9.-]+:[0-9]+' | tail -n 1 || true)
    if [ -n "$current" ] && [ "$current" != "$last" ]; then
      printf '%s\n' "$current" > "$ENDPOINT_FILE.tmp"
      mv -f "$ENDPOINT_FILE.tmp" "$ENDPOINT_FILE"
      last="$current"
    fi
    sleep 1
  done
}

[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }
monitor_endpoint &
MON_PID=$!

while :; do
  printf '\n[%s] Connecting to %s, forwarding to localhost:%s\n' "$(date -Is 2>/dev/null || date)" "$HOST" "$PORT" >> "$LOG_FILE"
  # The blank line answers Pinggy's optional blank-password prompt.
  exec 3<>"$FIFO"
  ssh -tt -F /dev/null -p 443 \
    -R "0:localhost:${PORT}" \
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
  printf '\n' >&3 2>/dev/null || true
  wait "$SSH_PID"
  RC=$?
  SSH_PID=""
  exec 3>&-
  printf '[%s] Pinggy SSH process exited (code %s); reconnecting in 5 seconds.\n' "$(date -Is 2>/dev/null || date)" "$RC" >> "$LOG_FILE"
  sleep 5
done
RUNNER_EOF
  chmod 700 "$PINGGY_RUNNER"
}

start_pinggy() {
  local tcp_addr="" host_part="" port_part="" ssh_cmd="" pid=""
  require_root || return 1
  ensure_directories || return 1
  install_packages ssh || return 1

  SSHD_BIN=$(find_sshd_binary || true)
  [ -n "$SSHD_BIN" ] || { echo -e " ${RED}✖ sshd not found after package installation.${RESET}"; return 1; }
  choose_ssh_user || return 1
  load_or_create_password || return 1

  # Restart only processes created by RGNODES.
  stop_managed_process "$PINGGY_PID" "Pinggy"
  : > "$PINGGY_LOG"
  rm -f "$PINGGY_ENDPOINT"

  prepare_isolated_sshd || return 1
  start_pinggy_runner
  nohup "$PINGGY_RUNNER" "$LOCAL_SSH_PORT" "$RUNTIME_DIR" "$PINGGY_KNOWN_HOSTS" >/dev/null 2>&1 </dev/null &
  echo "$!" > "$PINGGY_PID"
  chmod 600 "$PINGGY_PID"

  # Allow time for DNS/SSH handshake and the first allocated TCP endpoint.
  for _ in {1..100}; do
    if [ -s "$PINGGY_ENDPOINT" ]; then
      tcp_addr=$(cat "$PINGGY_ENDPOINT" 2>/dev/null || true)
      [ -n "$tcp_addr" ] && break
    fi
    pid=$(cat "$PINGGY_PID" 2>/dev/null || true)
    if ! [[ "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.5
  done

  host_part=$(printf '%s' "$tcp_addr" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\1|p')
  port_part=$(printf '%s' "$tcp_addr" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\2|p')
  ssh_cmd="ssh -p ${port_part} ${SSH_USER}@${host_part}"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${BLUE}● REGION :${RESET} ${CYAN}${PINGGY_REGION}${RESET}"
  echo -e " ${CYAN}║${RESET} ${WHITE}● USER   :${RESET} ${WHITE}${SSH_USER}${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● LOCAL  :${RESET} ${WHITE}localhost:${LOCAL_SSH_PORT}${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● AUTH   :${RESET} ${WHITE}Persistent generated password${RESET}"
  echo -e " ${CYAN}║${RESET} ${RED}● LIMIT  :${RESET} ${YELLOW}Free session may end after 60 minutes${RESET}"

  if [ -n "$host_part" ] && [ -n "$port_part" ]; then
    copy_to_clipboard "$ssh_cmd"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}Pinggy TCP endpoint received${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}TCP Endpoint:${RESET} ${CYAN}${tcp_addr}${RESET}"
    echo -e " ${BLUE}SSH Command :${RESET} ${WHITE}${ssh_cmd}${RESET}"
    echo -e " ${GREEN}SSH Password:${RESET} ${YELLOW}${SSH_PASSWORD}${RESET}"
    echo
    echo -e " ${GRAY}Password is saved at $PASSWORD_FILE (root-only, mode 600).${RESET}"
    echo -e " ${GRAY}It is reused on future runs; it is not regenerated.${RESET}"
    echo -e " ${GRAY}Latest endpoint after reconnect: cat $PINGGY_ENDPOINT${RESET}"
    echo -e " ${GRAY}Connection log: tail -f $PINGGY_LOG${RESET}"
    echo
    echo -e " ${YELLOW}Connect using the command above, then enter the SSH Password when prompted.${RESET}"
    echo -e " ${RED}Security: keep both endpoint and password private. Root login, if selected, is exposed only through the temporary tunnel.${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No TCP URL received from Pinggy${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}Pinggy log ($PINGGY_LOG):${RESET}"
    if [ -s "$PINGGY_LOG" ]; then tail -n 35 "$PINGGY_LOG"; else echo '  (Log is empty; check outbound TCP port 443 and DNS.)'; fi
    echo -e " ${YELLOW}Local SSH log ($SSHD_LOG):${RESET}"
    tail -n 20 "$SSHD_LOG" 2>/dev/null || true
    return 1
  fi
}

# ----------------------------- Main -----------------------------------------
show_menu
printf ' %s❯%s %sChoose [1 or 2]: %s' "$CYAN" "$RESET" "$WHITE" "$RESET"
read -r CHOICE || exit 1

case "$CHOICE" in
  1) start_sshx ;;
  2) start_pinggy ;;
  *) echo -e "\n ${RED}✖ Invalid selection. Choose 1 or 2.${RESET}\n"; exit 1 ;;
esac
