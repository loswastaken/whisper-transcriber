#!/usr/bin/env bash
# Pull fast-forward updates for the Mac transcriber and restart it.
#
# Meant to run from LaunchAgent com.los.transcriber-updater every 5 minutes
# (install with: scripts/auto-update-mac.sh --install).
# Never discards local changes: a dirty tree or a non-fast-forward is skipped
# with a line in $APP_HOME/update.log. Tracks the current branch until that
# branch is merged to main or deleted on origin, then switches to main.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin${PATH:+:$PATH}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_HOME="${APP_HOME:-$HOME/Apps/transcriber}"
VENV="$APP_HOME/venv"
LOG="$APP_HOME/update.log"
PLIST_LABEL="com.los.transcriber-updater"
TRANSCRIBER_LABEL="gui/$(id -u)/com.los.transcriber"
UPDATER_LABEL="gui/$(id -u)/${PLIST_LABEL}"
PLIST_PATH="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
LOCK_DIR="$APP_HOME/update.lock"

usage() {
  echo "usage: $0 [--install] [--help]" >&2
  echo "  no args     run one update cycle (what the LaunchAgent does)" >&2
  echo "  --install   write ~/Library/LaunchAgents/${PLIST_LABEL}.plist and load it" >&2
}

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$*"
}

install_updater() {
  mkdir -p "$HOME/Library/LaunchAgents" "$APP_HOME"
  local tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${REPO_DIR}/scripts/auto-update-mac.sh</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>WorkingDirectory</key>
  <string>${APP_HOME}</string>
</dict>
</plist>
EOF
  mv "$tmp" "$PLIST_PATH"
  if launchctl print "$UPDATER_LABEL" >/dev/null 2>&1; then
    launchctl bootout "$UPDATER_LABEL" >/dev/null 2>&1 || true
  fi
  launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
  echo "Installed ${PLIST_PATH} (StartInterval 300, RunAtLoad)."
  echo "Logs: ${LOG}"
}

release_lock() {
  rm -rf "$LOCK_DIR"
}

acquire_lock() {
  mkdir -p "$APP_HOME"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "$$" > "$LOCK_DIR/pid"
    trap release_lock EXIT
    return 0
  fi
  local old
  old="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$old" && "$old" =~ ^[0-9]+$ ]] && ps -p "$old" >/dev/null 2>&1; then
    log "skip: another update is running (pid $old)"
    return 1
  fi
  rm -rf "$LOCK_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "$$" > "$LOCK_DIR/pid"
    trap release_lock EXIT
    return 0
  fi
  log "skip: could not acquire update lock"
  return 1
}

remote_ref_exists() {
  git rev-parse --verify "refs/remotes/origin/$1" >/dev/null 2>&1
}

pr_merged_to_main() {
  local branch="$1"
  command -v gh >/dev/null 2>&1 || return 1
  local state
  state="$(gh pr view "$branch" --json state -q .state 2>/dev/null || true)"
  [[ "$state" == "MERGED" ]]
}

run_cycle() {
  mkdir -p "$APP_HOME"
  exec >>"$LOG" 2>&1
  if ! acquire_lock; then
    exit 0
  fi

  if [[ ! -d "$REPO_DIR/.git" ]] || ! git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log "skip: $REPO_DIR is not a git checkout"
    exit 0
  fi

  cd "$REPO_DIR"

  if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
    log "skip: working tree is dirty"
    git status --porcelain --untracked-files=normal | sed 's/^/  /'
    exit 0
  fi

  local current
  current="$(git rev-parse --abbrev-ref HEAD)"
  if [[ "$current" == "HEAD" ]]; then
    log "skip: detached HEAD"
    exit 0
  fi

  if ! git fetch --prune origin; then
    log "skip: git fetch failed"
    exit 0
  fi

  local track="$current"
  local switch_reason=""
  if [[ "$current" != "main" ]]; then
    if ! remote_ref_exists "$current"; then
      track="main"
      switch_reason="origin/${current} was deleted"
    elif remote_ref_exists main && git merge-base --is-ancestor HEAD origin/main; then
      track="main"
      switch_reason="HEAD is already contained in origin/main"
    elif pr_merged_to_main "$current"; then
      track="main"
      switch_reason="GitHub reports ${current} is merged"
    fi
  fi

  if [[ "$track" != "$current" ]]; then
    if ! remote_ref_exists main; then
      log "skip: would switch to main (${switch_reason}) but origin/main is missing"
      exit 0
    fi
    log "switching ${current} -> main (${switch_reason})"
    git checkout main
    current="main"
  fi

  if ! remote_ref_exists "$current"; then
    log "skip: origin/${current} is missing"
    exit 0
  fi

  local local_sha remote_sha
  local_sha="$(git rev-parse HEAD)"
  remote_sha="$(git rev-parse "origin/${current}")"
  if [[ "$local_sha" == "$remote_sha" ]]; then
    log "up to date (${current} ${local_sha})"
    exit 0
  fi

  if ! git merge-base --is-ancestor HEAD "origin/${current}"; then
    log "skip: ${current} would not be a fast-forward (local ${local_sha}, origin ${remote_sha})"
    exit 0
  fi

  local reqs="$REPO_DIR/requirements-mac.txt"
  local old_reqs=""
  if [[ -f "$reqs" ]]; then
    old_reqs="$(shasum -a 256 "$reqs" | awk '{print $1}')"
  fi

  log "pulling ${current} ${local_sha} -> ${remote_sha}"
  git pull --ff-only origin "$current"

  local new_head new_reqs
  new_head="$(git rev-parse HEAD)"
  if [[ -f "$reqs" ]]; then
    new_reqs="$(shasum -a 256 "$reqs" | awk '{print $1}')"
    if [[ "$new_reqs" != "$old_reqs" ]]; then
      if [[ -x "$VENV/bin/python" ]]; then
        log "requirements-mac.txt changed; installing into ${VENV}"
        "$VENV/bin/python" -m pip install --disable-pip-version-check -r "$reqs"
        echo "$new_reqs" > "$VENV/.requirements-mac.sha256"
      else
        log "requirements-mac.txt changed but ${VENV} is missing; run-mac.sh will install on restart"
      fi
    fi
  fi

  if launchctl print "$TRANSCRIBER_LABEL" >/dev/null 2>&1; then
    log "restarting ${TRANSCRIBER_LABEL}"
    launchctl kickstart -k "$TRANSCRIBER_LABEL"
  else
    log "warning: ${TRANSCRIBER_LABEL} is not loaded; skipped restart"
  fi
  log "updated to ${new_head}"
}

case "${1:-}" in
  --help|-h)
    usage
    exit 0
    ;;
  --install)
    install_updater
    ;;
  "")
    run_cycle
    ;;
  *)
    usage
    exit 2
    ;;
esac
