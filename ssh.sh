#!/usr/bin/env bash

# Colors & Formatting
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

# Auto-copy to Phone/Browser Clipboard (OSC 52)
copy_to_clipboard() {
  local text="$1"
  local b64
  b64=$(printf "%s" "$text" | base64 | tr -d '\n\r')
  printf "\033]52;c;%s\a" "$b64"
}

# Clean Screen without Web-SSH WWWW glitch
clean_screen() {
  printf "\033[H\033[2J"
}

# Smooth Spinner Animation
spinner() {
  local pid=$1
  local msg=$2
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i+1) % 10 ))
    printf "\r  ${CYAN}${spin:$i:1}${RESET} ${WHITE}%s${RESET}" "$msg"
    sleep 0.08
  done
  printf "\r\033[K"
}

# Universal Package Installer for Any Linux VPS
install_deps() {
  local need_curl=0
  local need_ssh=0
  command -v curl >/dev/null 2>&1 || need_curl=1
  command -v ssh >/dev/null 2>&1 || need_ssh=1

  if [ "$need_curl" -eq 0 ] && [ "$need_ssh" -eq 0 ]; then
    return 0
  fi

  (
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq >/dev/null 2>&1
      apt-get install -y -qq curl openssh-client openssh-server ca-certificates >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl openssh-clients openssh-server >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q curl openssh-clients openssh-server >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache curl openssh-client openssh >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
      pacman -Sy --noconfirm curl openssh >/dev/null 2>&1
    fi
  ) &
  spinner $! "Checking & preparing VPS dependencies..."
}

# Auto-Detect Best Pinggy Region (Asia / Europe / US)
detect_pinggy_server() {
  local tz=""
  local country=""

  if [ -f /etc/timezone ]; then
    tz=$(cat /etc/timezone 2>/dev/null)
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

  # Fallback quick IP check (1.5s timeout so it never hangs)
  country=$(curl -s --max-time 2 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' || true)
  case "$country" in
    BD|IN|SG|JP|AE|ID|MY|PH|TH|VN|KR|CN|HK|TW|PK|LK|NP)
      PINGGY_HOST="ap.a.pinggy.io"
      PINGGY_REGION="Asia-Pacific (Auto)"
      ;;
    GB|DE|FR|NL|PL|IT|ES|SE|FI|NO|CH|AT|BE|IE|RU|UA)
      PINGGY_HOST="eu.a.pinggy.io"
      PINGGY_REGION="Europe (Auto)"
      ;;
    *)
      PINGGY_HOST="us.a.pinggy.io"
      PINGGY_REGION="North America (Auto)"
      ;;
  esac
}

# Ensure SSH Server is Ready on Any VPS (including containers)
ensure_sshd_running() {
  mkdir -p /run/sshd /var/run/sshd 2>/dev/null || true
  if [ ! -f /etc/ssh/ssh_host_rsa_key ] && command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -A >/dev/null 2>&1 || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl start ssh >/dev/null 2>&1 || systemctl start sshd >/dev/null 2>&1 || true
  fi
  if command -v service >/dev/null 2>&1; then
    service ssh start >/dev/null 2>&1 || service sshd start >/dev/null 2>&1 || true
  fi
  if ! pgrep -x sshd >/dev/null 2>&1 && [ -x /usr/sbin/sshd ]; then
    /usr/sbin/sshd >/dev/null 2>&1 || true
  fi
}

# Brand Banner
show_banner() {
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

# Start Clean Menu
clean_screen
echo ""
echo -e " ${CYAN}╭──────────────────────────────────────╮${RESET}"
echo -e " ${CYAN}│${RESET}   ${WHITE}${BOLD}RGNODES™${RESET} ${MAGENTA}By TRISHUL CLOUD${RESET}          ${CYAN}│${RESET}"
echo -e " ${CYAN}├──────────────────────────────────────┤${RESET}"
echo -e " ${CYAN}│${RESET}  ${GREEN}[1]${RESET} ${WHITE}SSHX${RESET} ${GRAY}(Web Shell • 24/7)${RESET}         ${CYAN}│${RESET}"
echo -e " ${CYAN}│${RESET}  ${YELLOW}[2]${RESET} ${WHITE}SSH ${RESET} ${GRAY}(Pinggy TCP • Auto-Region)${RESET} ${CYAN}│${RESET}"
echo -e " ${CYAN}╰──────────────────────────────────────╯${RESET}"
echo ""
printf " ${CYAN}❯${RESET} ${WHITE}Select [1 or 2]: ${RESET}"
read -r CHOICE

# ==========================================================
# OPTION 1: SSHX (24/7 PERMANENT + AUTO-COPY)
# ==========================================================
if [ "$CHOICE" = "1" ]; then
  install_deps

  LOG_FILE="/tmp/sshx.log"
  PID_FILE="/tmp/sshx.pid"

  if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    sleep 0.5
  fi
  pkill -f "sshx" 2>/dev/null || true
  : > "$LOG_FILE"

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
    echo -e "\n ${RED}✖ Error: SSHX could not be installed on this architecture.${RESET}\n"
    exit 1
  fi

  nohup "$SSHX_BIN" >"$LOG_FILE" 2>&1 < /dev/null &
  echo $! > "$PID_FILE"
  disown 2>/dev/null || true

  (
    for _ in $(seq 1 40); do
      if grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' "$LOG_FILE" >/dev/null 2>&1; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Creating 24/7 encrypted SSHX session..."

  URL="$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$LOG_FILE" | grep -Eo 'https://sshx\.io/s/[A-Za-z0-9_-]+#[^[:space:]]+' | head -n 1 || true)"

  show_banner
  echo -e " ${CYAN}╭────────────────────────────────────────────╮${RESET}"
  echo -e " ${CYAN}│${RESET} ${GREEN}● STATUS :${RESET} ${WHITE}Online 24/7 (PID: $(cat "$PID_FILE"))${RESET}"
  echo -e " ${CYAN}│${RESET} ${MAGENTA}● UPTIME :${RESET} ${GREEN}Unlimited (Tab Close Safe)${RESET}"
  if [ -n "$URL" ]; then
    copy_to_clipboard "$URL"
    echo -e " ${CYAN}│${RESET} ${YELLOW}● COPY   :${RESET} ${GREEN}✔ Auto-Copied to Clipboard!${RESET}"
    echo -e " ${CYAN}╰────────────────────────────────────────────╯${RESET}"
    echo ""
    echo -e " ${YELLOW}🔗 LINK (Tap to Open):${RESET}"
    echo -e " ${CYAN}${URL}${RESET}"
  else
    echo -e " ${CYAN}│${RESET} ${YELLOW}● LINK   :${RESET} ${GRAY}Run 'cat /tmp/sshx.log'${RESET}"
    echo -e " ${CYAN}╰────────────────────────────────────────────╯${RESET}"
  fi
  echo ""

# ==========================================================
# OPTION 2: PINGGY TCP SSH (AUTO-REGION + 24/7 LOOP + AUTO-COPY)
# ==========================================================
elif [ "$CHOICE" = "2" ]; then
  install_deps
  ensure_sshd_running
  detect_pinggy_server

  PINGGY_LOG="/tmp/pinggy_tcp.log"
  PINGGY_PID="/tmp/pinggy_tcp.pid"
  PINGGY_RUNNER="/tmp/pinggy_daemon.sh"

  if [ -f "$PINGGY_PID" ] && kill -0 "$(cat "$PINGGY_PID" 2>/dev/null)" 2>/dev/null; then
    kill "$(cat "$PINGGY_PID")" 2>/dev/null || true
  fi
  pkill -f "pinggy.io" 2>/dev/null || true
  pkill -f "pinggy_daemon.sh" 2>/dev/null || true

  CURRENT_USER="$(whoami)"
  LOCAL_SSH_PORT="$(grep -E '^Port ' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -n1)"
  LOCAL_SSH_PORT="${LOCAL_SSH_PORT:-22}"

  # Create 24/7 Self-Healing Pinggy TCP Loop (with -tt and automatic region selection)
  cat << EOF > "$PINGGY_RUNNER"
#!/usr/bin/env bash
while true; do
  : > "$PINGGY_LOG"
  ssh -tt -p 443 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -R0:127.0.0.1:${LOCAL_SSH_PORT} tcp@${PINGGY_HOST} > "$PINGGY_LOG" 2>&1
  sleep 2
done
EOF
  chmod +x "$PINGGY_RUNNER"

  nohup "$PINGGY_RUNNER" >/dev/null 2>&1 < /dev/null &
  echo $! > "$PINGGY_PID"
  disown 2>/dev/null || true

  (
    for _ in $(seq 1 45); do
      if grep -Eo 'tcp://[a-zA-Z0-9.-]+:[0-9]+' "$PINGGY_LOG" >/dev/null 2>&1; then
        break
      fi
      sleep 0.4
    done
  ) &
  spinner $! "Auto-connecting to ${PINGGY_REGION}..."

  TCP_ADDR="$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$PINGGY_LOG" | grep -Eo 'tcp://[a-zA-Z0-9.-]+:[0-9]+' | head -n 1 || true)"
  HOST_PART="$(echo "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\1|')"
  PORT_PART="$(echo "$TCP_ADDR" | sed -E 's|tcp://([^:]+):([0-9]+)|\2|')"
  SSH_CMD="ssh ${CURRENT_USER}@${HOST_PART} -p ${PORT_PART}"

  show_banner
  echo -e " ${CYAN}╭────────────────────────────────────────────╮${RESET}"
  echo -e " ${CYAN}│${RESET} ${GREEN}● STATUS   :${RESET} ${WHITE}Pinggy TCP Online (24/7 Loop)${RESET}"
  echo -e " ${CYAN}│${RESET} ${BLUE}● REGION   :${RESET} ${CYAN}${PINGGY_REGION}${RESET}"
  if [ -n "$TCP_ADDR" ]; then
    copy_to_clipboard "$SSH_CMD"
    echo -e " ${CYAN}│${RESET} ${YELLOW}● COPY     :${RESET} ${GREEN}✔ SSH Command Auto-Copied!${RESET}"
    echo -e " ${CYAN}│${RESET} ${RED}⏳ LIMIT    :${RESET} ${YELLOW}60 Mins / Session (Auto-Renew)${RESET}"
    echo -e " ${CYAN}╰────────────────────────────────────────────╯${RESET}"
    echo ""
    echo -e " ${YELLOW}🌐 TCP URL :${RESET} ${CYAN}${TCP_ADDR}${RESET}"
    echo -e " ${BLUE}💻 SSH CMD :${RESET} ${WHITE}${SSH_CMD}${RESET}"
  else
    echo -e " ${CYAN}│${RESET} ${RED}● STATUS   :${RESET} ${YELLOW}Retrying tunnel... check log${RESET}"
    echo -e " ${CYAN}╰────────────────────────────────────────────╯${RESET}"
    echo -e " ${GRAY}Run: cat /tmp/pinggy_tcp.log${RESET}"
  fi
  echo ""

else
  echo -e "\n ${RED}✖ Invalid choice! Run again and press 1 or 2.${RESET}\n"
  exit 1
fi
