#!/bin/sh
# SSHX Phone Manager — Termux-first helper for the official sshx client.
# Copyright (c) OpenAI. This helper installs the official upstream binary.

set -u
umask 077

APP_NAME="sshx-phone"
SESSION_NAME="sshx-phone"
SSHX_URL_BASE="https://s3.amazonaws.com/sshx"
RESTART_DELAY="5"

HOME_DIR=${HOME:-"$(pwd)"}
PREFIX_DIR=${PREFIX:-}

if [ -n "$PREFIX_DIR" ] && [ -d "$PREFIX_DIR/bin" ]; then
  BIN_DIR="$PREFIX_DIR/bin"
  SHELL_PATH="$PREFIX_DIR/bin/sh"
  IS_TERMUX=1
else
  BIN_DIR="$HOME_DIR/.local/bin"
  SHELL_PATH="$(command -v sh 2>/dev/null || printf '%s' /bin/sh)"
  IS_TERMUX=0
fi

APP_DIR="$HOME_DIR/.sshx-phone"
RUNNER_FILE="$APP_DIR/runner.sh"
LOG_FILE="$APP_DIR/session.log"
STOP_FILE="$APP_DIR/STOP"
BOOT_FILE="$HOME_DIR/.termux/boot/sshx-phone"
SSHX_BIN="$BIN_DIR/sshx"
MANAGER_BIN="$BIN_DIR/sshx-phone"

say() { printf '%s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Missing command: $1. Install it first, then rerun this command."
}

shell_quote() {
  # Return a shell-safe single-quoted representation.
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

get_arch_suffix() {
  OS_NAME=$(uname -s 2>/dev/null || printf unknown)
  MACHINE=$(uname -m 2>/dev/null || printf unknown)

  case "$OS_NAME" in
    Linux*) OS_SUFFIX='-unknown-linux-musl' ;;
    Darwin*) OS_SUFFIX='-apple-darwin' ;;
    FreeBSD*) OS_SUFFIX='-unknown-freebsd' ;;
    *) fail "Unsupported operating system: $OS_NAME" ;;
  esac

  case "$MACHINE" in
    aarch64|aarch64_be|arm64|armv8b|armv8l) ARCH='aarch64' ;;
    x86_64|x64|amd64) ARCH='x86_64' ;;
    armv6l) ARCH='arm'; OS_SUFFIX="${OS_SUFFIX}eabihf" ;;
    armv7l|armv7*) ARCH='armv7'; OS_SUFFIX="${OS_SUFFIX}eabihf" ;;
    *) fail "Unsupported CPU architecture: $MACHINE" ;;
  esac

  DOWNLOAD_URL="${SSHX_URL_BASE}/sshx-${ARCH}${OS_SUFFIX}.tar.gz"
}

ensure_layout() {
  mkdir -p "$BIN_DIR" "$APP_DIR" || fail "Cannot create install folders. Check storage permissions."
  chmod 700 "$APP_DIR" 2>/dev/null || true
  : >> "$LOG_FILE" || fail "Cannot write log file: $LOG_FILE"
  chmod 600 "$LOG_FILE" 2>/dev/null || true
}

install_all() {
  need_cmd curl
  need_cmd tar
  need_cmd grep
  need_cmd sed
  need_cmd mktemp

  get_arch_suffix
  ensure_layout

  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sshx-phone.XXXXXX") || fail "Could not create a temporary folder."
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap 'exit 130' HUP INT TERM
  ARCHIVE="$TMP_DIR/sshx.tar.gz"
  STAGE="$TMP_DIR/unpacked"
  mkdir -p "$STAGE" || fail "Could not create a staging folder."

  say "Downloading official SSHX binary for ${OS_NAME}/${MACHINE}..."
  if ! curl --fail --location --silent --show-error \
      --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 \
      --proto '=https' --tlsv1.2 "$DOWNLOAD_URL" -o "$ARCHIVE"; then
    fail "Download failed. Check your internet connection and try again."
  fi

  # Reject suspicious archive paths and require the expected top-level binary.
  if ! tar -tzf "$ARCHIVE" >/dev/null 2>&1; then
    fail "The downloaded file is not a valid gzip tar archive."
  fi
  if tar -tzf "$ARCHIVE" | awk '$0 ~ /^\// || $0 ~ /(^|\/)\.\.(\/|$)/ { bad=1 } END { exit bad }'; then
    :
  else
    fail "Archive contains an unsafe file path; refusing to extract it."
  fi
  if ! tar -tzf "$ARCHIVE" | grep -qx 'sshx'; then
    fail "The archive does not contain the expected top-level 'sshx' executable."
  fi

  tar -xzf "$ARCHIVE" -C "$STAGE" || fail "Could not extract SSHX archive."
  [ -f "$STAGE/sshx" ] || fail "SSHX executable is missing after extraction."
  chmod 755 "$STAGE/sshx" || fail "Could not mark SSHX executable."

  # Detect common execution-format / missing-loader failures before replacing an existing binary.
  "$STAGE/sshx" --help >/dev/null 2>"$TMP_DIR/check.err"
  CHECK_CODE=$?
  if [ "$CHECK_CODE" -eq 126 ] || [ "$CHECK_CODE" -eq 127 ]; then
    say "The official Linux binary could not start on this device."
    if [ "$IS_TERMUX" -eq 1 ]; then
      say "Android/Termux is not explicitly listed as an upstream-supported platform."
      say "Try a Termux-native build with: pkg install rust clang pkg-config && cargo install sshx"
    fi
    cat "$TMP_DIR/check.err" >&2 2>/dev/null || true
    fail "Binary compatibility check failed; the existing installation was left untouched."
  fi

  NEW_BIN="$BIN_DIR/sshx.new.$$"
  cp "$STAGE/sshx" "$NEW_BIN" || fail "Could not copy SSHX to the install folder."
  chmod 755 "$NEW_BIN" || fail "Could not set executable permissions."
  mv -f "$NEW_BIN" "$SSHX_BIN" || fail "Could not atomically install SSHX."

  # Install a persistent copy of this manager beside the binary.
  SCRIPT_PATH=$0
  case "$SCRIPT_PATH" in
    /*) ;;
    *) SCRIPT_PATH="$(pwd)/$SCRIPT_PATH" ;;
  esac
  SCRIPT_DIR=$(CDPATH= cd "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd) || fail "Cannot resolve script folder."
  SCRIPT_SOURCE="$SCRIPT_DIR/$(basename "$SCRIPT_PATH")"
  [ -f "$SCRIPT_SOURCE" ] || fail "Cannot find this script to install the manager."
  cp "$SCRIPT_SOURCE" "$MANAGER_BIN.new.$$" || fail "Could not install the manager command."
  chmod 755 "$MANAGER_BIN.new.$$" || fail "Could not set manager permissions."
  mv -f "$MANAGER_BIN.new.$$" "$MANAGER_BIN" || fail "Could not finish manager installation."

  say ""
  say "Installation complete."
  say "SSHX binary: $SSHX_BIN"
  say "Manager:     $MANAGER_BIN"
  say ""
  say "Next: install tmux if needed, then run: sshx-phone start"
  if [ "$IS_TERMUX" -eq 1 ]; then
    say "Termux packages: pkg update && pkg install curl tar tmux"
  fi
}

write_runner() {
  ensure_layout
  cat > "$RUNNER_FILE" <<RUNNER_EOF
#!$SHELL_PATH
umask 077
SSHX_BIN=$(shell_quote "$SSHX_BIN")
STOP_FILE=$(shell_quote "$STOP_FILE")
RESTART_DELAY=$(shell_quote "$RESTART_DELAY")

# Brief delay lets the manager attach a protected tmux log pipe before SSHX starts.
sleep 2
while [ ! -f "$STOP_FILE" ]; do
  printf '\n[sshx-phone] Starting a fresh SSHX session...\n'
  printf '[sshx-phone] Share only the READ-ONLY link with other people.\n\n'
  "$SSHX_BIN" --enable-readers
  SSHX_EXIT=\$?
  [ -f "$STOP_FILE" ] && break
  printf '\n[sshx-phone] Session ended (exit: %s). A new link will be generated in %s seconds.\n' "\$SSHX_EXIT" "$RESTART_DELAY"
  sleep "$RESTART_DELAY"
done
printf '\n[sshx-phone] Stopped.\n'
RUNNER_EOF
  chmod 700 "$RUNNER_FILE" || fail "Cannot set runner permissions."
}

is_running() {
  command -v tmux >/dev/null 2>&1 && tmux has-session -t "$SESSION_NAME" 2>/dev/null
}

start_service() {
  need_cmd tmux
  [ -x "$SSHX_BIN" ] || fail "SSHX is not installed. Run: sshx-phone install"
  ensure_layout

  if is_running; then
    say "SSHX is already running in its single managed terminal."
    say "Use 'sshx-phone attach' to open it, or 'sshx-phone new' to generate a fresh link."
    return 0
  fi

  rm -f "$STOP_FILE"
  write_runner
  : > "$LOG_FILE"
  chmod 600 "$LOG_FILE" 2>/dev/null || true

  tmux new-session -d -s "$SESSION_NAME" "$RUNNER_FILE" || fail "Could not create the tmux session."

  # Keep the terminal interactive while privately recording its output for diagnostics.
  PIPE_CMD="cat >> $(shell_quote "$LOG_FILE")"
  tmux pipe-pane -o -t "$SESSION_NAME:0.0" "$PIPE_CMD" 2>/dev/null || true

  if [ "$IS_TERMUX" -eq 1 ]; then
    if command -v termux-wake-lock >/dev/null 2>&1; then
      termux-wake-lock >/dev/null 2>&1 || true
      say "Termux wake lock requested (battery use may increase)."
    else
      say "Tip: install Termux:API + the termux-api package, then run 'sshx-phone wake-lock' to reduce sleep pauses."
    fi
  fi
  say "SSHX manager started in one tmux session."
  say "Open it with: sshx-phone attach"
  say "Generate a new link later with: sshx-phone new"
  say "Check state with: sshx-phone status"
}

attach_service() {
  need_cmd tmux
  is_running || fail "SSHX is not running. Start it with: sshx-phone start"
  if [ -n "${TMUX:-}" ]; then
    tmux switch-client -t "$SESSION_NAME"
  else
    tmux attach-session -t "$SESSION_NAME"
  fi
}

new_link() {
  need_cmd tmux
  is_running || fail "SSHX is not running. Start it with: sshx-phone start"
  say "Requesting a fresh SSHX session. The old link will stop working when its session ends."
  tmux send-keys -t "$SESSION_NAME:0.0" C-c
  say "The supervisor will launch SSHX again and print a new link in the same terminal."
  say "Use 'sshx-phone attach' to view it."
}

stop_service() {
  need_cmd tmux
  if ! is_running; then
    rm -f "$STOP_FILE"
    say "SSHX is already stopped."
    return 0
  fi
  : > "$STOP_FILE"
  tmux send-keys -t "$SESSION_NAME:0.0" C-c 2>/dev/null || true
  sleep 2
  if is_running; then
    tmux kill-session -t "$SESSION_NAME" 2>/dev/null || true
  fi
  rm -f "$STOP_FILE"
  if [ "$IS_TERMUX" -eq 1 ] && command -v termux-wake-unlock >/dev/null 2>&1; then
    termux-wake-unlock >/dev/null 2>&1 || true
  fi
  say "SSHX manager stopped."
}

show_status() {
  if is_running; then
    say "Status: RUNNING"
    say "Session: $SESSION_NAME (one terminal only)"
    say "Use: sshx-phone attach"
  else
    say "Status: STOPPED"
    say "Start with: sshx-phone start"
  fi
  if [ -f "$BOOT_FILE" ]; then
    say "Boot auto-start: ENABLED (requires Termux:Boot app)"
  else
    say "Boot auto-start: disabled"
  fi
}

show_logs() {
  [ -f "$LOG_FILE" ] || fail "No log file exists yet. Start SSHX first."
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  need_cmd tail
  say "Recent output (contains private session URLs; do not share this log):"
  tail -n 60 "$LOG_FILE"
}

boot_enable() {
  [ "$IS_TERMUX" -eq 1 ] || fail "Boot auto-start is available only in Termux."
  mkdir -p "$(dirname "$BOOT_FILE")" || fail "Cannot create Termux boot folder."
  cat > "$BOOT_FILE" <<BOOT_EOF
#!$SHELL_PATH
# Termux:Boot runs this after Android starts. Startup is best-effort.
if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock >/dev/null 2>&1 || true
fi
sleep 15
$(shell_quote "$MANAGER_BIN") start >/dev/null 2>&1
BOOT_EOF
  chmod 700 "$BOOT_FILE" || fail "Cannot set boot script permissions."
  say "Boot auto-start enabled. Install/open the Termux:Boot add-on from the same trusted source as Termux."
  say "Android battery/background limits can still stop the process."
}

boot_disable() {
  rm -f "$BOOT_FILE"
  say "Boot auto-start disabled."
}

wake_lock() {
  [ "$IS_TERMUX" -eq 1 ] || fail "Wake lock is a Termux-only option."
  need_cmd termux-wake-lock
  termux-wake-lock && say "Wake lock requested. This can increase battery use."
}

wake_unlock() {
  [ "$IS_TERMUX" -eq 1 ] || fail "Wake lock is a Termux-only option."
  need_cmd termux-wake-unlock
  termux-wake-unlock && say "Wake lock released."
}

usage() {
  cat <<USAGE
SSHX Phone Manager

Usage:
  sshx-phone install       Install/update official SSHX + this manager
  sshx-phone start         Start one supervised SSHX terminal in tmux
  sshx-phone attach        Open the running terminal
  sshx-phone new           Stop current session and generate a fresh link
  sshx-phone restart       Alias for 'new'
  sshx-phone status        Show manager status
  sshx-phone logs          Show recent output (contains private links)
  sshx-phone stop          Stop the manager
  sshx-phone boot-enable   Start on Android boot (Termux + Termux:Boot)
  sshx-phone boot-disable  Remove Android boot auto-start
  sshx-phone wake-lock     Request Termux CPU wake lock (battery use)
  sshx-phone wake-unlock   Release Termux CPU wake lock
  sshx-phone help          Show this help

Security: SSHX --enable-readers prints a writable link and a read-only link.
Share ONLY the read-only link. Keep the writable link and logs private.
USAGE
}

COMMAND=${1:-help}
case "$COMMAND" in
  install|update) install_all ;;
  start) start_service ;;
  attach) attach_service ;;
  new|restart) new_link ;;
  status) show_status ;;
  logs) show_logs ;;
  stop) stop_service ;;
  boot-enable) boot_enable ;;
  boot-disable) boot_disable ;;
  wake-lock) wake_lock ;;
  wake-unlock) wake_unlock ;;
  help|-h|--help) usage ;;
  *) usage >&2; fail "Unknown command: $COMMAND" ;;
esac
