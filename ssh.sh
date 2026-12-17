#!/usr/bin/env bash
# RGNODES(TM) - SSHX + Pinggy TCP launcher
# Compatible target: common Linux VPS distributions with Bash.
# This script does not change SSH authentication settings or generate passwords.

set -u
set -o pipefail

# -----------------------------------------------------------------------------
# Colors & UI (kept intentionally close to the original RGNODES design)
# -----------------------------------------------------------------------------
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

RUNTIME_DIR="${TMPDIR:-/tmp}/rgnodes"
SSHX_LOG="$RUNTIME_DIR/sshx.log"
SSHX_PID="$RUNTIME_DIR/sshx.pid"
PINGGY_LOG="$RUNTIME_DIR/pinggy.log"
PINGGY_PID="$RUNTIME_DIR/pinggy.pid"
PINGGY_RUNNER="$RUNTIME_DIR/pinggy-loop.sh"
PINGGY_ENDPOINT="$RUNTIME_DIR/pinggy-endpoint"
SSHD_LOG="$RUNTIME_DIR/sshd.log"
SSHD_PID="$RUNTIME_DIR/sshd.pid"

PINGGY_HOST="free.pinggy.io"
PINGGY_REGION="Free Global (nearest Pinggy edge)"

mkdir -p "$RUNTIME_DIR" 2>/dev/null || {
  printf '%s\n' "Cannot create runtime directory: $RUNTIME_DIR" >&2
  exit 1
}
chmod 700 "$RUNTIME_DIR" 2>/dev/null || true

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
clean_screen() { printf '\033[H\033[2J'; }

strip_ansi() {
  sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g'
}

has_root() { [ "$(id -u)" -eq 0 ]; }

has_passwordless_sudo() {
  command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1
}

run_root() {
  if has_root; then
    "$@"
  elif has_passwordless_sudo; then
    sudo -n "$@"
  else
    return 1
  fi
}

copy_to_clipboard() {
  local value="$1"
  local b64=""
  b64=$(printf '%s' "$value" | base64 2>/dev/null | tr -d '\n\r' || true)
  # OSC 52 works in terminals that explicitly support clipboard forwarding.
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

spinner() {
  local pid="$1" message="$2"
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0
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
    for _ in {1..20}; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -f "$pid_file"
  printf '  Stopped previous managed %s process (if it was running).\n' "$label"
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
  echo -e " ${CYAN}║${RESET}  ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}          ${CYAN}║${RESET}"
  echo -e " ${CYAN}╠════════════════════════════════════════╣${RESET}"
  echo -e " ${CYAN}║${RESET}  ${GREEN}[1]${RESET} ${WHITE}SSHX${RESET}  ${GRAY}• Web Shell${RESET}                 ${CYAN}║${RESET}"
  echo -e " ${CYAN}║${RESET}  ${YELLOW}[2]${RESET} ${WHITE}SSH${RESET}   ${GRAY}• Pinggy TCP Tunnel${RESET}       ${CYAN}║${RESET}"
  echo -e " ${CYAN}╚════════════════════════════════════════╝${RESET}"
  echo
}

# Install only packages actually needed. Errors are not silently swallowed.
install_packages() {
  local mode="$1" need_install=0
  command -v curl >/dev/null 2>&1 || need_install=1
  if [ "$mode" = "ssh" ]; then
    command -v ssh >/dev/null 2>&1 || need_install=1
    if [ ! -x /usr/sbin/sshd ] && ! command -v sshd >/dev/null 2>&1; then
      need_install=1
    fi
  fi
  [ "$need_install" -eq 0 ] && return 0

  if ! has_root && ! has_passwordless_sudo; then
    echo -e "\n ${RED}Missing packages and no root/passwordless sudo is available.${RESET}"
    echo -e " ${YELLOW}Run this script as root, or install curl/OpenSSH first.${RESET}"
    return 1
  fi

  local -a packages=()
  if [ "$mode" = "ssh" ]; then
    case "$(uname -s)" in
      Linux) packages=(curl ca-certificates openssh-client openssh-server) ;;
      *) echo -e " ${RED}This SSH server setup is for Linux VPS systems.${RESET}"; return 1 ;;
    esac
  else
    packages=(curl ca-certificates)
  fi

  echo -e " ${CYAN}Installing required packages...${RESET}"
  if command -v apt-get >/dev/null 2>&1; then
    run_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${packages[@]}" || return 1
  elif command -v dnf >/dev/null 2>&1; then
    # RHEL/Fedora package names use openssh-clients, not openssh-client.
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssh-clients openssh-server); fi
    run_root dnf install -y -q "${packages[@]}" || return 1
  elif command -v yum >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssh-clients openssh-server); fi
    run_root yum install -y -q "${packages[@]}" || return 1
  elif command -v apk >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssh-client openssh-server); fi
    run_root apk add --no-cache "${packages[@]}" || return 1
  elif command -v pacman >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssh); fi
    run_root pacman -Sy --noconfirm "${packages[@]}" || return 1
  elif command -v zypper >/dev/null 2>&1; then
    if [ "$mode" = "ssh" ]; then packages=(curl ca-certificates openssh); fi
    run_root zypper --non-interactive install "${packages[@]}" || return 1
  else
    echo -e " ${RED}Unsupported package manager. Install these packages manually:${RESET}"
    printf '  %s\n' "${packages[*]}"
    return 1
  fi

  command -v curl >/dev/null 2>&1 || return 1
  if [ "$mode" = "ssh" ]; then
    command -v ssh >/dev/null 2>&1 || return 1
    { [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1; } || return 1
  fi
  return 0
}

find_sshx_binary() {
  local candidate=""
  candidate=$(command -v sshx 2>/dev/null || true)
  if [ -n "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  for candidate in "$HOME/.local/bin/sshx" "$HOME/.cargo/bin/sshx" /usr/local/bin/sshx /usr/bin/sshx; do
    if [ -x "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  done
  return 1
}

start_sshx() {
  local installer="$RUNTIME_DIR/sshx-install.sh" sshx_bin="" url=""
  install_packages web || return 1
  stop_managed_process "$SSHX_PID" "SSHX"
  : > "$SSHX_LOG"
  export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

  sshx_bin=$(find_sshx_binary || true)
  if [ -z "$sshx_bin" ]; then
    echo -e " ${CYAN}Downloading the official SSHX installer...${RESET}"
    if ! curl -fsSL --connect-timeout 10 --max-time 90 https://sshx.io/get -o "$installer"; then
      echo -e " ${RED}✖ Could not download https://sshx.io/get${RESET}"
      return 1
    fi
    if ! sh "$installer"; then
      echo -e " ${RED}✖ SSHX installer failed. See $installer${RESET}"
      return 1
    fi
    sshx_bin=$(find_sshx_binary || true)
  fi

  if [ -z "$sshx_bin" ]; then
    echo -e " ${RED}✖ SSHX binary not found after installation.${RESET}"
    echo -e " ${YELLOW}Check architecture support and installer output.${RESET}"
    return 1
  fi

  nohup "$sshx_bin" >>"$SSHX_LOG" 2>&1 </dev/null &
  echo "$!" > "$SSHX_PID"

  # Accept URLs both with and without a URL-fragment key.
  for _ in {1..80}; do
    url=$(strip_ansi < "$SSHX_LOG" 2>/dev/null | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+(#[^[:space:]]*)?' | tail -n 1 || true)
    [ -n "$url" ] && break
    if ! kill -0 "$(cat "$SSHX_PID" 2>/dev/null)" 2>/dev/null; then break; fi
    sleep 0.4
  done

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● MODE   :${RESET} ${WHITE}SSHX Web Shell${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● PROCESS:${RESET} ${GREEN}Running in background${RESET}"
  if [ -n "$url" ]; then
    copy_to_clipboard "$url"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}SSHX session link received${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}Session Link:${RESET}"
    echo -e " ${CYAN}${url}${RESET}"
    echo
    echo -e " ${GRAY}Keep this link private: anyone who has access to the session link may be able to join the shared terminal.${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No session URL detected${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}SSHX log: $SSHX_LOG${RESET}"
    tail -n 20 "$SSHX_LOG" 2>/dev/null || true
    return 1
  fi
}

find_sshd_binary() {
  if [ -x /usr/sbin/sshd ]; then printf '%s' /usr/sbin/sshd; return 0; fi
  command -v sshd 2>/dev/null || return 1
}

sshd_port_from_config() {
  local binary="$1" output="" port=""
  output=$(run_root "$binary" -T 2>/dev/null || "$binary" -T 2>/dev/null || true)
  port=$(printf '%s\n' "$output" | awk 'tolower($1)=="port" {print $2; exit}')
  [[ "$port" =~ ^[0-9]+$ ]] || port=22
  printf '%s' "$port"
}

port_is_listening() {
  local port="$1"
  # Bash /dev/tcp checks the loopback target that Pinggy will forward to.
  ( exec 3<>"/dev/tcp/127.0.0.1/$port" ) >/dev/null 2>&1
}

wait_for_local_port() {
  local port="$1"
  for _ in {1..30}; do
    port_is_listening "$port" && return 0
    sleep 0.3
  done
  return 1
}

ensure_sshd() {
  local sshd_bin="" port="" started=0
  sshd_bin=$(find_sshd_binary || true)
  if [ -z "$sshd_bin" ]; then
    install_packages ssh || return 1
    sshd_bin=$(find_sshd_binary || true)
  fi
  if [ -z "$sshd_bin" ]; then
    echo -e " ${RED}✖ OpenSSH server (sshd) is not installed.${RESET}"
    return 1
  fi

  if ! has_root && ! has_passwordless_sudo; then
    echo -e " ${RED}Root privileges are needed to inspect/start sshd.${RESET}"
    echo -e " ${YELLOW}Run the script as root. Existing SSH authentication settings will not be changed.${RESET}"
    return 1
  fi

  # Create runtime directory and host keys only; do not weaken sshd_config.
  run_root mkdir -p /run/sshd /var/run/sshd || true
  if command -v ssh-keygen >/dev/null 2>&1; then
    run_root ssh-keygen -A >/dev/null 2>&1 || true
  fi

  if ! run_root "$sshd_bin" -t >/dev/null 2>&1; then
    echo -e " ${RED}✖ sshd configuration validation failed.${RESET}"
    echo -e " ${YELLOW}Run: $sshd_bin -t${RESET}"
    return 1
  fi

  port=$(sshd_port_from_config "$sshd_bin")
  if port_is_listening "$port"; then
    SSHD_READY=1
  else
    # Prefer the VPS init system if it is available.
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      run_root systemctl start ssh >/dev/null 2>&1 || run_root systemctl start sshd >/dev/null 2>&1 || true
    elif command -v service >/dev/null 2>&1; then
      run_root service ssh start >/dev/null 2>&1 || run_root service sshd start >/dev/null 2>&1 || true
    fi

    if wait_for_local_port "$port"; then
      SSHD_READY=1
    elif has_root; then
      # Containers without systemd: keep sshd in the foreground under nohup.
      stop_managed_process "$SSHD_PID" "sshd"
      nohup "$sshd_bin" -D -e >>"$SSHD_LOG" 2>&1 </dev/null &
      echo "$!" > "$SSHD_PID"
      if wait_for_local_port "$port"; then
        SSHD_READY=1
      fi
    fi
  fi

  if [ "$SSHD_READY" -ne 1 ]; then
    echo -e " ${RED}✖ sshd is not listening on 127.0.0.1:$port${RESET}"
    echo -e " ${YELLOW}Check $SSHD_LOG and the VPS provider's container restrictions.${RESET}"
    return 1
  fi

  LOCAL_SSH_PORT="$port"
  return 0
}

start_pinggy_runner() {
  cat > "$PINGGY_RUNNER" <<'RUNNER_EOF'
#!/usr/bin/env bash
set -u
PORT="${1:-22}"
DIR="${2:-/tmp/rgnodes}"
LOG_FILE="$DIR/pinggy.log"
ENDPOINT_FILE="$DIR/pinggy-endpoint"
FIFO="$DIR/pinggy.stdin"
HOST="free.pinggy.io"
SSH_PID=""
MON_PID=""

cleanup() {
  [ -n "$SSH_PID" ] && kill "$SSH_PID" 2>/dev/null || true
  [ -n "$MON_PID" ] && kill "$MON_PID" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' INT TERM

# Keep endpoint file updated whenever Pinggy issues a new TCP address.
monitor_endpoint() {
  local last="" current=""
  while :; do
    current=$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g' "$LOG_FILE" 2>/dev/null | grep -Eo 'tcp://[A-Za-z0-9.-]+:[0-9]+' | tail -n 1 || true)
    if [ -n "$current" ] && [ "$current" != "$last" ]; then
      printf '%s\n' "$current" > "$ENDPOINT_FILE.tmp"
      mv -f "$ENDPOINT_FILE.tmp" "$ENDPOINT_FILE"
      last="$current"
    fi
    sleep 1
  done
}

monitor_endpoint &
MON_PID=$!

# Keep SSH stdin open without attaching it to the user terminal. Pinggy can
# print its assigned endpoint and keep the reverse tunnel session alive.
[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }

while :; do
  printf '\n[%s] Connecting to %s (local SSH port %s)\n' "$(date -Is 2>/dev/null || date)" "$HOST" "$PORT" >> "$LOG_FILE"

  # Pinggy's documented free TCP endpoint; no guessed regional hostnames.
  exec 3<>"$FIFO"
  ssh -tt -p 443 \
    -R "0:127.0.0.1:${PORT}" \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ConnectTimeout=15 \
    -o StrictHostKeyChecking=accept-new \
    -o TCPKeepAlive=yes \
    "tcp@${HOST}" < "$FIFO" >> "$LOG_FILE" 2>&1 &
  SSH_PID=$!
  # Pinggy documents that an empty Enter may be needed if its SSH endpoint
  # presents a blank-password prompt. This also acts as a harmless blank line.
  sleep 0.2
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
  local LOCAL_SSH_PORT="" CURRENT_USER="" TCP_ADDR="" HOST_PART="" PORT_PART="" SSH_CMD=""
  install_packages ssh || return 1
  SSHD_READY=0
  ensure_sshd || return 1

  CURRENT_USER=$(id -un)
  stop_managed_process "$PINGGY_PID" "Pinggy"
  : > "$PINGGY_LOG"
  rm -f "$PINGGY_ENDPOINT"

  start_pinggy_runner "$LOCAL_SSH_PORT" "$RUNTIME_DIR"
  nohup "$PINGGY_RUNNER" "$LOCAL_SSH_PORT" "$RUNTIME_DIR" >/dev/null 2>&1 </dev/null &
  echo "$!" > "$PINGGY_PID"

  # Wait up to 40 seconds for Pinggy's first TCP endpoint.
  for _ in {1..80}; do
    if [ -s "$PINGGY_ENDPOINT" ]; then
      TCP_ADDR=$(cat "$PINGGY_ENDPOINT" 2>/dev/null || true)
      [ -n "$TCP_ADDR" ] && break
    fi
    if ! kill -0 "$(cat "$PINGGY_PID" 2>/dev/null)" 2>/dev/null; then break; fi
    sleep 0.5
  done

  HOST_PART=$(printf '%s' "$TCP_ADDR" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\1|p')
  PORT_PART=$(printf '%s' "$TCP_ADDR" | sed -nE 's|^tcp://([^:]+):([0-9]+)$|\2|p')
  SSH_CMD="ssh -p ${PORT_PART} ${CURRENT_USER}@${HOST_PART}"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${BLUE}● REGION :${RESET} ${CYAN}${PINGGY_REGION}${RESET}"
  echo -e " ${CYAN}║${RESET} ${WHITE}● USER   :${RESET} ${WHITE}${CURRENT_USER}${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● SSHD   :${RESET} ${GREEN}Listening on 127.0.0.1:${LOCAL_SSH_PORT}${RESET}"
  echo -e " ${CYAN}║${RESET} ${RED}● LIMIT  :${RESET} ${YELLOW}Free session may end after 60 minutes${RESET}"

  if [ -n "$HOST_PART" ] && [ -n "$PORT_PART" ]; then
    copy_to_clipboard "$SSH_CMD"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}Pinggy TCP endpoint received${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}TCP Endpoint:${RESET} ${CYAN}${TCP_ADDR}${RESET}"
    echo -e " ${BLUE}SSH Command :${RESET} ${WHITE}${SSH_CMD}${RESET}"
    echo
    echo -e " ${YELLOW}Important:${RESET} SSH access uses the account's existing authorized SSH key."
    echo -e " ${GRAY}After a reconnect, check the latest endpoint with:${RESET}"
    echo -e " ${WHITE}cat $PINGGY_ENDPOINT${RESET}"
    echo -e " ${GRAY}Live connection log:${RESET} ${WHITE}tail -f $PINGGY_LOG${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No TCP URL received from Pinggy${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo
    echo -e " ${YELLOW}Pinggy log ($PINGGY_LOG):${RESET}"
    if [ -s "$PINGGY_LOG" ]; then
      tail -n 25 "$PINGGY_LOG"
    else
      echo "  (Log is empty. The SSH client may not have started.)"
    fi
    echo
    echo -e " ${YELLOW}Checks:${RESET} outbound TCP port 443, DNS resolution, and SSH client availability."
    return 1
  fi
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
show_menu
printf ' %s❯%s %sChoose [1 or 2]: %s' "$CYAN" "$RESET" "$WHITE" "$RESET"
read -r CHOICE || exit 1

case "$CHOICE" in
  1) start_sshx ;;
  2) start_pinggy ;;
  *)
    echo -e "\n ${RED}✖ Invalid selection. Choose 1 or 2.${RESET}\n"
    exit 1
    ;;
esac
