#!/usr/bin/env bash
set -u

# Colors & UI Styles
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

PASS_FILE="/tmp/rgnodes_ssh.pass"
PASS_SET_OK=0
SSHD_READY=0
PINGGY_HOST="free.pinggy.io"
PINGGY_REGION="Free Global (pinggy.io)"

has_priv() {
  if [ "$(id -u)" -eq 0 ]; then
    return 0
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    return 0
  fi
  return 1
}

run_priv() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n "$@"
  else
    return 1
  fi
}

strip_ansi() {
  sed -E 's/\x1B\[[0-9;]*[ -/]*[@-~]//g; s/\r//g'
}

copy_to_clipboard() {
  local text="$1"
  local b64
  b64=$(printf "%s" "$text" | base64 2>/dev/null | tr -d '\n\r' || true)
  [ -n "$b64" ] && printf "\033]52;c;%s\a" "$b64"
  if command -v termux-clipboard-set >/dev/null 2>&1; then
    printf "%s" "$text" | termux-clipboard-set >/dev/null 2>&1 || true
  elif command -v xclip >/dev/null 2>&1; then
    printf "%s" "$text" | xclip -selection clipboard >/dev/null 2>&1 || true
  elif command -v xsel >/dev/null 2>&1; then
    printf "%s" "$text" | xsel -clipboard --input >/dev/null 2>&1 || true
  elif command -v wl-copy >/dev/null 2>&1; then
    printf "%s" "$text" | wl-copy >/dev/null 2>&1 || true
  fi
}

clean_screen() {
  printf "\033[H\033[2J"
}

spinner() {
  local pid=$1
  local msg=$2
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i + 1) % 10 ))
    printf "\r  ${CYAN}${spin:$i:1}${RESET} ${WHITE}%s${RESET}" "$msg"
    sleep 0.08
  done
  wait "$pid" 2>/dev/null || true
  printf "\r\033[K"
}

install_deps() {
  local need_pkg=0
  for cmd in curl ssh openssl; do
    command -v "$cmd" >/dev/null 2>&1 || need_pkg=1
  done
  if [ ! -x /usr/sbin/sshd ] && ! command -v sshd >/dev/null 2>&1; then
    need_pkg=1
  fi
  [ "$need_pkg" -eq 0 ] && return 0

  if ! has_priv; then
    echo -e "\n ${YELLOW}⚠ Missing packages, but no root/passwordless sudo available.${RESET}"
    return 0
  fi

  (
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      run_priv apt-get update -qq >/dev/null 2>&1 || true
      run_priv apt-get install -y -qq curl openssh-client openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      run_priv dnf install -y -q curl openssh-clients openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      run_priv yum install -y -q curl openssh-clients openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
      run_priv apk add --no-cache curl openssh-client openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
      run_priv pacman -Sy --noconfirm curl openssh openssl ca-certificates >/dev/null 2>&1 || true
    fi
  ) &
  spinner $! "Preparing system packages..."
}

setup_ssh_password() {
  local user
  user="$(whoami)"
  PASS_SET_OK=0

  if [ -s "$PASS_FILE" ]; then
    GENERATED_PASS="$(tr -d '[:space:]' < "$PASS_FILE")"
  fi

  if [ -z "${GENERATED_PASS:-}" ]; then
    GENERATED_PASS="$(openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 14 || true)"
    [ -z "$GENERATED_PASS" ] && GENERATED_PASS="RgNode$(date +%s | tail -c 6)"
    printf "%s\n" "$GENERATED_PASS" > "$PASS_FILE"
    chmod 600 "$PASS_FILE" 2>/dev/null || true
  fi

  if [ "$(id -u)" -eq 0 ] || has_priv; then
    if command -v chpasswd >/dev/null 2>&1; then
      if printf "%s:%s\n" "$user" "$GENERATED_PASS" | run_priv chpasswd >/dev/null 2>&1; then
        PASS_SET_OK=1
      fi
    fi
    if [ "$PASS_SET_OK" -eq 0 ] && command -v passwd >/dev/null 2>&1; then
      if printf "%s\n%s\n" "$GENERATED_PASS" "$GENERATED_PASS" | run_priv passwd "$user" >/dev/null 2>&1; then
        PASS_SET_OK=1
      fi
    fi
  fi

  if [ -f /etc/ssh/sshd_config ] && has_priv; then
    run_priv sed -i 's/^#\?PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config 2>/dev/null || true
    run_priv sed -i 's/^#\?PermitRootLogin .*/PermitRootLogin yes/' /etc/ssh/sshd_config 2>/dev/null || true
    if ! grep -qE '^PasswordAuthentication[[:space:]]+yes' /etc/ssh/sshd_config 2>/dev/null; then
      printf "\nPasswordAuthentication yes\n" | run_priv tee -a /etc/ssh/sshd_config >/dev/null 2>&1 || true
    fi
  fi
}

ensure_sshd() {
  SSHD_READY=0
  local sshd_bin=""
  if [ -x /usr/sbin/sshd ]; then
    sshd_bin="/usr/sbin/sshd"
  elif command -v sshd >/dev/null 2>&1; then
    sshd_bin="$(command -v sshd)"
  fi

  [ -z "$sshd_bin" ] && return 1

  if has_priv; then
    run_priv mkdir -p /run/sshd /var/run/sshd /var/empty/sshd 2>/dev/null || true
    run_priv chmod 711 /var/empty/sshd 2>/dev/null || true
    if command -v ssh-keygen >/dev/null 2>&1; then
      if [ ! -f /etc/ssh/ssh_host_rsa_key ] && [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
        run_priv ssh-keygen -A >/dev/null 2>&1 || true
      fi
    fi

    if ! run_priv "$sshd_bin" -t >/dev/null 2>&1; then
      return 1
    fi

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      run_priv systemctl restart ssh >/dev/null 2>&1 || run_priv systemctl restart sshd >/dev/null 2>&1 || true
    elif command -v service >/dev/null 2>&1; then
      run_priv service ssh restart >/dev/null 2>&1 || run_priv service sshd restart >/dev/null 2>&1 || true
    fi

    if ! pgrep -x sshd >/dev/null 2>&1; then
      run_priv "$sshd_bin" >/dev/null 2>&1 || true
    fi
  fi

  if pgrep -x sshd >/dev/null 2>&1; then
    SSHD_READY=1
    return 0
  fi
  return 1
}

detect_pinggy_region() {
  local tz=""
  local cc=""

  if [ -f /etc/timezone ]; then
    tz=$(cat /etc/timezone 2>/dev/null || true)
  elif command -v timedatectl >/dev/null 2>&1; then
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  fi

  if echo "$tz" | grep -qiE "Asia|Dhaka|Kolkata|Singapore|Tokyo|Dubai|Jakarta|Manila|Seoul|Shanghai|Hong_Kong|Bangkok|Karachi"; then
    PINGGY_HOST="ap.a.pinggy.io"
    PINGGY_REGION="Asia-Pacific (ap.a.pinggy.io)"
    return
  elif echo "$tz" | grep -qiE "Europe|London|Berlin|Paris|Amsterdam|Frankfurt|Warsaw|Madrid|Rome|Moscow"; then
    PINGGY_HOST="eu.a.pinggy.io"
    PINGGY_REGION="Europe (eu.a.pinggy.io)"
    return
  fi

  if command -v curl >/dev/null 2>&1; then
    cc=$(curl -s --connect-timeout 2 --max-time 3 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' || true)
    case "$cc" in
      BD|IN|SG|JP|AE|ID|MY|PH|TH|VN|KR|CN|HK|TW|PK|LK|NP)
        PINGGY_HOST="ap.a.pinggy.io"
        PINGGY_REGION="Asia-Pacific (ap.a.pinggy.io)"
        return
        ;;
      GB|DE|FR|NL|PL|IT|ES|SE|FI|NO|CH|AT|BE|IE|RU|UA)
        PINGGY_HOST="eu.a.pinggy.io"
        PINGGY_REGION="Europe (eu.a.pinggy.io)"
        return
        ;;
    esac
  fi

  PINGGY_HOST="free.pinggy.io"
  PINGGY_REGION="Free Global (free.pinggy.io)"
}

stop_existing_tunnel() {
  local pid_file="$1"
  local pattern="$2"

  if [ -f "$pid_file" ]; then
    local old_pid
    old_pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
      pkill -P "$old_pid" 2>/dev/null || true
      kill "$old_pid" 2>/dev/null || true
      sleep 0.4
    fi
    rm -f "$pid_file"
  fi

  if [ -n "$pattern" ]; then
    pkill -f "$pattern" 2>/dev/null || true
  fi
}

show_header() {
  clean_screen
  echo -e "${CYAN}"
  cat << "EOF"
  ____   ____ _   _  ___  ____  _____ ____  ™
 |  _ \ / ___| \ | |/ _ \|  _ \| ____/ ___|
 | |_) | |  _|  \| | | | | | | |  _| \___ \
 |  _ <| |_| | |\  | |_| | |_| | |___ ___) |
 |_| \_\\____|_| \_|\___/|____/|_____|____/
EOF
  echo -e "${RESET}"
  echo -e "       ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}"
  echo ""
}

clean_screen
echo ""
echo -e " ${CYAN}╔════════════════════════════════════════╗${RESET}"
echo -e " ${CYAN}║${RESET}  ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}          ${CYAN}║${RESET}"
echo -e " ${CYAN}╠════════════════════════════════════════╣${RESET}"
echo -e " ${CYAN}║${RESET}  ${GREEN}[1]${RESET} ${WHITE}SSHX${RESET}  ${GRAY}• 24/7 Web Shell${RESET}           ${CYAN}║${RESET}"
echo -e " ${CYAN}║${RESET}  ${YELLOW}[2]${RESET} ${WHITE}SSH${RESET}   ${GRAY}• Pinggy TCP + Auto Pass${RESET}   ${CYAN}║${RESET}"
echo -e " ${CYAN}╚════════════════════════════════════════╝${RESET}"
echo ""
printf " ${CYAN}❯${RESET} ${WHITE}Choose [1 or 2]: ${RESET}"
read -r CHOICE

if [ "$CHOICE" = "1" ]; then
  install_deps

  LOG_FILE="/tmp/sshx.log"
  PID_FILE="/tmp/sshx.pid"

  stop_existing_tunnel "$PID_FILE" "[s]shx"
  : > "$LOG_FILE"

  export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

  if ! command -v sshx >/dev/null 2>&1; then
    (curl -sSf --connect-timeout 5 --max-time 60 https://sshx.io/get | sh >/dev/null 2>&1) &
    spinner $! "Installing SSHX..."
  fi

  SSHX_BIN="$(command -v sshx || true)"
  if [ -z "$SSHX_BIN" ]; then
    for p in "$HOME/.local/bin/sshx" "/usr/local/bin/sshx" "/usr/bin/sshx"; do
      [ -x "$p" ] && SSHX_BIN="$p" && break
    done
  fi

  if [ -z "$SSHX_BIN" ]; then
    echo -e "\n ${RED}✖ SSHX binary not found after install.${RESET}\n"
    exit 1
  fi

  nohup "$SSHX_BIN" >"$LOG_FILE" 2>&1 < /dev/null &
  echo $! > "$PID_FILE"
  disown 2>/dev/null || true

  (
    for _ in $(seq 1 75); do
      if strip_ansi < "$LOG_FILE" 2>/dev/null \
        | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' >/dev/null 2>&1; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Starting 24/7 SSHX session..."

  URL="$(strip_ansi < "$LOG_FILE" 2>/dev/null \
    | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' | head -n 1 || true)"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● MODE   :${RESET} ${WHITE}SSHX 24/7 (PID: $(cat "$PID_FILE" 2>/dev/null || echo "?")) ${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● PERSIST:${RESET} ${GREEN}Active After Closing Tab${RESET}"
  if [ -n "$URL" ]; then
    copy_to_clipboard "$URL"
    echo -e " ${CYAN}║${RESET} ${YELLOW}● CLIP   :${RESET} ${GREEN}OSC 52 Sent (Long-press to copy)${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo ""
    echo -e " ${YELLOW}Session Link:${RESET}"
    echo -e " ${CYAN}${URL}${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${YELLOW}● LINK   :${RESET} ${GRAY}Check 'cat /tmp/sshx.log'${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo ""
    if [ -s "$LOG_FILE" ]; then
      echo -e " ${YELLOW}SSHX Log (/tmp/sshx.log):${RESET}"
      strip_ansi < "$LOG_FILE" | tail -n 10
    fi
  fi
  echo ""

elif [ "$CHOICE" = "2" ]; then
  install_deps
  setup_ssh_password
  ensure_sshd
  detect_pinggy_region

  PINGGY_LOG="/tmp/pinggy_tcp.log"
  PINGGY_PID="/tmp/pinggy_tcp.pid"
  PINGGY_RUNNER="/tmp/pinggy_loop.sh"

  stop_existing_tunnel "$PINGGY_PID" "[p]inggy_loop.sh"
  : > "$PINGGY_LOG"

  CURRENT_USER="$(whoami)"
  LOCAL_SSH_PORT="$(grep -E '^Port[[:space:]]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -n1 || true)"
  LOCAL_SSH_PORT="${LOCAL_SSH_PORT:-22}"

  cat << EOF > "$PINGGY_RUNNER"
#!/usr/bin/env bash
set -u
LOG_FILE="$PINGGY_LOG"
TARGET_HOST="$PINGGY_HOST"
FALLBACK_HOST="free.pinggy.io"
LOCAL_PORT="$LOCAL_SSH_PORT"

run_pinggy_once() {
  local host="\$1"
  local tmp_log="\${LOG_FILE}.part"
  : > "\$tmp_log"

  # Use -tt or standard ssh depending on environment; free.pinggy.io prints tunnel info on stdout/stderr
  ssh -p 443 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o TCPKeepAlive=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -R0:127.0.0.1:\${LOCAL_PORT} "tcp@\${host}" >"\$tmp_log" 2>&1
  local rc=\$?

  if [ -s "\$tmp_log" ]; then
    cp "\$tmp_log" "\$LOG_FILE"
  fi
  rm -f "\$tmp_log"
  return \$rc
}

while true; do
  run_pinggy_once "\$TARGET_HOST"
  if [ "\$TARGET_HOST" != "\$FALLBACK_HOST" ]; then
    sleep 1
    run_pinggy_once "\$FALLBACK_HOST"
  fi
  sleep 3
done
EOF
  chmod +x "$PINGGY_RUNNER"

  nohup "$PINGGY_RUNNER" >/dev/null 2>&1 < /dev/null &
  echo $! > "$PINGGY_PID"
  disown 2>/dev/null || true

  (
    for _ in $(seq 1 75); do
      if strip_ansi < "$PINGGY_LOG" 2>/dev/null \
        | grep -qE 'tcp://[A-Za-z0-9.-]+:[0-9]+'; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Connecting to ${PINGGY_REGION}..."

  CLEAN_LOG="$(strip_ansi < "$PINGGY_LOG" 2>/dev/null || true)"
  TCP_ADDR="$(printf "%s\n" "$CLEAN_LOG" | grep -Eo 'tcp://[A-Za-z0-9.-]+:[0-9]+' | head -n 1 || true)"
  HOST_PART="$(printf "%s" "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\1|')"
  PORT_PART="$(printf "%s" "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\2|')"
  SSH_CMD="ssh ${CURRENT_USER}@${HOST_PART} -p ${PORT_PART}"

  PASS_DISPLAY="${GENERATED_PASS:-N/A}"
  [ "$PASS_SET_OK" -eq 0 ] && PASS_DISPLAY="${GENERATED_PASS:-N/A} (unchanged/no priv)"

  SSHD_STATUS_TEXT="Running"
  [ "$SSHD_READY" -eq 0 ] && SSHD_STATUS_TEXT="Check sshd (port ${LOCAL_SSH_PORT})"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${BLUE}● REGION :${RESET} ${CYAN}${PINGGY_REGION}${RESET}"
  echo -e " ${CYAN}║${RESET} ${WHITE}● USER   :${RESET} ${WHITE}${CURRENT_USER}${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● PASS   :${RESET} ${YELLOW}${PASS_DISPLAY}${RESET}"
  echo -e " ${CYAN}║${RESET} ${MAGENTA}● SSHD   :${RESET} ${WHITE}${SSHD_STATUS_TEXT}${RESET}"
  echo -e " ${CYAN}║${RESET} ${RED}● LIMIT  :${RESET} ${YELLOW}60 Mins / Session (Auto-Renew)${RESET}"

  if [ -n "$TCP_ADDR" ] && [ -n "$HOST_PART" ] && [ -n "$PORT_PART" ]; then
    copy_to_clipboard "$SSH_CMD"
    echo -e " ${CYAN}║${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}Pinggy TCP Online (24/7 Loop)${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo ""
    echo -e " ${YELLOW}TCP Endpoint:${RESET} ${CYAN}${TCP_ADDR}${RESET}"
    echo -e " ${BLUE}SSH Command :${RESET} ${WHITE}${SSH_CMD}${RESET}"
  else
    echo -e " ${CYAN}║${RESET} ${RED}● STATUS :${RESET} ${YELLOW}No TCP URL received from Pinggy${RESET}"
    echo -e " ${CYAN}╚════════════════════════════════════════════╝${RESET}"
    echo ""
    echo -e " ${YELLOW}Pinggy Output (/tmp/pinggy_tcp.log):${RESET}"
    if [ -n "$CLEAN_LOG" ]; then
      printf "%s\n" "$CLEAN_LOG" | tail -n 12
    else
      echo "  (Log is empty — check outbound port 443 / SSH access)"
    fi
  fi
  echo ""
else
  echo -e "\n ${RED}✖ Invalid selection. Run again and choose 1 or 2.${RESET}\n"
  exit 1
fi
