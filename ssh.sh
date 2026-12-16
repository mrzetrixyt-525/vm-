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

run_priv() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n "$@"
  else
    "$@"
  fi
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

  (
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      run_priv apt-get update -qq >/dev/null 2>&1 || true
      run_priv apt-get install -y -qq curl openssh-client openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      run_priv dnf install -y -q curl openssh-clients openssh-server openssl >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      run_priv yum install -y -q curl openssh-clients openssh-server openssl >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
      run_priv apk add --no-cache curl openssh-client openssh-server openssl ca-certificates >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
      run_priv pacman -Sy --noconfirm curl openssh openssl >/dev/null 2>&1 || true
    fi
  ) &
  spinner $! "Preparing system packages..."
}

setup_ssh_password() {
  local user
  user="$(whoami)"

  # Generate ONLY ONCE and persist across runs
  if [ -s "$PASS_FILE" ]; then
    GENERATED_PASS="$(tr -d '[:space:]' < "$PASS_FILE")"
  fi

  if [ -z "${GENERATED_PASS:-}" ]; then
    GENERATED_PASS="$(openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 14 || true)"
    [ -z "$GENERATED_PASS" ] && GENERATED_PASS="RgNode$(date +%s | tail -c 6)"
    printf "%s\n" "$GENERATED_PASS" > "$PASS_FILE"
    chmod 600 "$PASS_FILE" 2>/dev/null || true
  fi

  if command -v chpasswd >/dev/null 2>&1; then
    printf "%s:%s\n" "$user" "$GENERATED_PASS" | run_priv chpasswd >/dev/null 2>&1 || true
  elif command -v passwd >/dev/null 2>&1; then
    printf "%s\n%s\n" "$GENERATED_PASS" "$GENERATED_PASS" | run_priv passwd "$user" >/dev/null 2>&1 || true
  fi

  if [ -f /etc/ssh/sshd_config ]; then
    run_priv sed -i 's/^#\?PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config 2>/dev/null || true
    run_priv sed -i 's/^#\?PermitRootLogin .*/PermitRootLogin yes/' /etc/ssh/sshd_config 2>/dev/null || true
    if ! grep -qE '^PasswordAuthentication[[:space:]]+yes' /etc/ssh/sshd_config 2>/dev/null; then
      printf "\nPasswordAuthentication yes\n" | run_priv tee -a /etc/ssh/sshd_config >/dev/null 2>&1 || true
    fi
  fi
}

ensure_sshd() {
  run_priv mkdir -p /run/sshd /var/run/sshd 2>/dev/null || true
  if command -v ssh-keygen >/dev/null 2>&1; then
    if [ ! -f /etc/ssh/ssh_host_rsa_key ] && [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
      run_priv ssh-keygen -A >/dev/null 2>&1 || true
    fi
  fi

  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    run_priv systemctl restart ssh >/dev/null 2>&1 || run_priv systemctl restart sshd >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    run_priv service ssh restart >/dev/null 2>&1 || run_priv service sshd restart >/dev/null 2>&1 || true
  fi

  if ! pgrep -x sshd >/dev/null 2>&1; then
    if [ -x /usr/sbin/sshd ]; then
      run_priv /usr/sbin/sshd >/dev/null 2>&1 || true
    elif command -v sshd >/dev/null 2>&1; then
      run_priv "$(command -v sshd)" >/dev/null 2>&1 || true
    fi
  fi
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
    PINGGY_REGION="Asia-Pacific (Auto)"
    return
  elif echo "$tz" | grep -qiE "Europe|London|Berlin|Paris|Amsterdam|Frankfurt|Warsaw|Madrid|Rome|Moscow"; then
    PINGGY_HOST="eu.a.pinggy.io"
    PINGGY_REGION="Europe (Auto)"
    return
  fi

  cc=$(curl -s --max-time 2 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' || true)
  case "$cc" in
    BD|IN|SG|JP|AE|ID|MY|PH|TH|VN|KR|CN|HK|TW|PK|LK|NP)
      PINGGY_HOST="ap.a.pinggy.io"
      PINGGY_REGION="Asia-Pacific (Auto)"
      ;;
    GB|DE|FR|NL|PL|IT|ES|SE|FI|NO|CH|AT|BE|IE|RU|UA)
      PINGGY_HOST="eu.a.pinggy.io"
      PINGGY_REGION="Europe (Auto)"
      ;;
    *)
      PINGGY_HOST="a.pinggy.io"
      PINGGY_REGION="Global Auto"
      ;;
  esac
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

  if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    sleep 0.5
  fi
  pkill -x sshx 2>/dev/null || true
  : > "$LOG_FILE"

  export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

  if ! command -v sshx >/dev/null 2>&1; then
    (curl -sSf https://sshx.io/get | sh >/dev/null 2>&1) &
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
      if sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$LOG_FILE" 2>/dev/null \
        | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' >/dev/null 2>&1; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Starting 24/7 SSHX session..."

  URL="$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$LOG_FILE" 2>/dev/null \
    | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' | head -n 1 || true)"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● MODE   :${RESET} ${WHITE}SSHX 24/7 (PID: $(cat "$PID_FILE"))${RESET}"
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

  if [ -f "$PINGGY_PID" ] && kill -0 "$(cat "$PINGGY_PID" 2>/dev/null)" 2>/dev/null; then
    kill "$(cat "$PINGGY_PID")" 2>/dev/null || true
    sleep 0.4
  fi
  pkill -f "[p]inggy_loop.sh" 2>/dev/null || true
  pkill -f "tcp@.*pinggy\.io" 2>/dev/null || true
  : > "$PINGGY_LOG"

  CURRENT_USER="$(whoami)"
  LOCAL_SSH_PORT="$(grep -E '^Port ' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -n1 || true)"
  LOCAL_SSH_PORT="${LOCAL_SSH_PORT:-22}"

  cat << EOF > "$PINGGY_RUNNER"
#!/usr/bin/env bash
while true; do
  : > "$PINGGY_LOG"
  ssh -N -T -p 443 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -R0:127.0.0.1:${LOCAL_SSH_PORT} tcp@${PINGGY_HOST} >> "$PINGGY_LOG" 2>&1 || \
  ssh -N -T -p 443 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -R0:127.0.0.1:${LOCAL_SSH_PORT} tcp@a.pinggy.io >> "$PINGGY_LOG" 2>&1
  sleep 3
done
EOF
  chmod +x "$PINGGY_RUNNER"

  nohup "$PINGGY_RUNNER" >/dev/null 2>&1 < /dev/null &
  echo $! > "$PINGGY_PID"
  disown 2>/dev/null || true

  (
    for _ in $(seq 1 75); do
      if sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$PINGGY_LOG" 2>/dev/null \
        | grep -qE 'tcp://[A-Za-z0-9.-]+:[0-9]+'; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Connecting to ${PINGGY_REGION}..."

  CLEAN_LOG="$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$PINGGY_LOG" 2>/dev/null || true)"
  TCP_ADDR="$(printf "%s\n" "$CLEAN_LOG" | grep -Eo 'tcp://[A-Za-z0-9.-]+:[0-9]+' | head -n 1 || true)"
  HOST_PART="$(printf "%s" "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\1|')"
  PORT_PART="$(printf "%s" "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\2|')"
  SSH_CMD="ssh ${CURRENT_USER}@${HOST_PART} -p ${PORT_PART}"

  show_header
  echo -e " ${CYAN}╔════════════════════════════════════════════╗${RESET}"
  echo -e " ${CYAN}║${RESET} ${BLUE}● REGION :${RESET} ${CYAN}${PINGGY_REGION}${RESET}"
  echo -e " ${CYAN}║${RESET} ${WHITE}● USER   :${RESET} ${WHITE}${CURRENT_USER}${RESET}"
  echo -e " ${CYAN}║${RESET} ${GREEN}● PASS   :${RESET} ${YELLOW}${GENERATED_PASS}${RESET}"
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
