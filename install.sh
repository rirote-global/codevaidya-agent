#!/usr/bin/env bash
#
# Installs, updates or removes the Code Vaidya agent on a Linux server that uses systemd.
#
#   sudo bash install.sh                 install, or update and keep the saved key
#   sudo bash install.sh --new-key       replace the saved secret key
#   sudo bash install.sh --uninstall     remove the agent and its saved key
#   sudo bash install.sh --help          all options
#
# What it changes on this server:
#   /opt/codevaidya-agent                         the agent and its own copy of Node.js
#   /var/lib/codevaidya-agent                     its address and secret key (its own user only)
#   /etc/systemd/system/codevaidya-agent.service  the service
#   the system user "codevaidya"                  no login, may read the systemd journal
# It does not touch your apps, web server or database, and it opens no ports.

set -euo pipefail

VERSION='0.1.0'
SHA256='9ab93cdc6f193c339920def740b2dcc5bf6d52172ef32c83874d14411e7d1ba2'
DEFAULT_URL='https://codevaidya.riroteglobal.com'
DOWNLOAD_BASE='https://github.com/rirote-global/codevaidya-agent/releases/download'
NODE_BASE='https://nodejs.org/dist/latest-v22.x'

APP_DIR='/opt/codevaidya-agent'
DATA_DIR='/var/lib/codevaidya-agent'
CONFIG="$DATA_DIR/agent.json"
UNIT_FILE='/etc/systemd/system/codevaidya-agent.service'
JOURNAL_DIR='/var/log/journal'
TTY='/dev/tty'
SERVICE='codevaidya-agent'
AGENT_USER='codevaidya'

WORK=''
URL=''
URL_GIVEN=''
KEY=''

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
  printf '\nError: %s\n' "$1" >&2
  shift
  local line
  for line in "$@"; do printf '  %s\n' "$line" >&2; done
  exit 1
}
cleanup() { if [ -n "$WORK" ]; then rm -rf "$WORK"; fi; }
has_tty() { { : <"$TTY"; } 2>/dev/null; }

usage() {
  cat <<TEXT
Code Vaidya agent installer $VERSION

Usage: sudo bash install.sh [options]

  (no options)     Install the agent. If it is already installed, update it and keep its key.
  --new-key        Ask for a new secret key and replace the saved one.
  --url <address>  Code Vaidya's address. Default: $DEFAULT_URL
  --keep-logs      Also keep this server's systemd logs on disk, so they survive a reboot.
  --uninstall      Remove the agent, its user and its saved key.
  --help           Show this text.
TEXT
}

require_root() {
  [ "$(id -u)" = 0 ] || die 'Run this with sudo.' 'sudo bash install.sh'
}

require_server() {
  [ "$(uname -s)" = Linux ] || die 'This installer is for Linux servers.'
  [ -d /run/systemd/system ] || die 'This server does not use systemd, which the agent needs.'
  local c
  for c in curl tar sha256sum install mktemp systemctl journalctl runuser useradd usermod; do
    command -v "$c" >/dev/null 2>&1 || die "The command \"$c\" is missing. Install it and try again."
  done
}

# Only plain addresses pass, so the value is also safe to write into JSON.
check_url() {
  local host='[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?'
  [[ "$1" =~ ^https://$host$ || "$1" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]{1,5})?$ ]] ||
    die "Not a valid address: $1" 'It must look like https://codevaidya.example.com'
}

saved_url() {
  # shellcheck disable=SC2016 # JavaScript, not shell
  "$APP_DIR/node" -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).url))' "$CONFIG" 2>/dev/null || true
}

# Code Vaidya answers a plain GET on the agent's address with "Cannot GET /agent".
check_reachable() {
  step "Checking the connection to $URL"
  local body code rc=0
  code="$(curl -sS -m 25 -o "$WORK/reply" -w '%{http_code}' "$URL/agent" 2>"$WORK/curl-error")" || rc=$?
  body="$(head -c 20000 "$WORK/reply" 2>/dev/null | tr -d '\0' || true)"
  if [[ $rc -eq 0 && "$body" == *'Cannot GET /agent'* ]]; then
    say 'Code Vaidya answers.'
    return
  fi
  local why
  if [ "$rc" = 6 ]; then
    why='This server cannot find that address (DNS). If it is new, wait a few minutes.'
  elif [ "$rc" != 0 ]; then
    why="$(head -n 1 "$WORK/curl-error")"
  elif [ "$code" = 403 ] || [ "$code" = 429 ] || [[ "$body" == *'Just a moment'* ]]; then
    why="Cloudflare is blocking this server (HTTP $code). Allow its IP address in Cloudflare."
  elif [[ "$code" == 5* ]]; then
    why="Code Vaidya or its tunnel is not running (HTTP $code)."
  else
    why="Something else answers at that address (HTTP $code)."
  fi
  die "Cannot reach Code Vaidya at $URL" "$why" 'Nothing was changed on this server.'
}

ask_key() {
  has_tty || die 'The secret key has to be typed in a terminal.' 'Run: sudo bash install.sh'
  local try
  for try in 1 2 3; do
    printf '\nPaste the secret key of the project (cvsk_...). It stays hidden: ' >"$TTY"
    IFS= read -rs KEY <"$TTY" || true
    printf '\n' >"$TTY"
    KEY="${KEY//[[:space:]]/}"
    if [[ "$KEY" =~ ^cvsk_[A-Za-z0-9_-]{8,190}$ ]]; then return; fi
    if [[ "$KEY" == cvpk_* ]]; then
      say 'That is the public key. The secret key starts with cvsk_.'
    else
      say "That is not a secret key (try $try of 3). It starts with cvsk_."
    fi
  done
  die 'No valid key was given.' 'Nothing was changed on this server.'
}

download_agent() {
  step "Downloading the agent $VERSION"
  local file="codevaidya-agent-$VERSION.tgz"
  curl -fsSL -m 120 -o "$WORK/agent.tgz" "$DOWNLOAD_BASE/v$VERSION/$file" ||
    die "Could not download $file."
  printf '%s  %s\n' "$SHA256" "$WORK/agent.tgz" | sha256sum -c - >/dev/null 2>&1 ||
    die 'The downloaded agent does not match its checksum, so it was not installed.'
  mkdir "$WORK/app"
  tar -xzf "$WORK/agent.tgz" -C "$WORK/app" --strip-components=1 --no-same-owner
}

# The agent gets its own Node.js, so your apps' version doesn't matter and never changes.
download_node() {
  local arch sums file want have=''
  case "$(uname -m)" in
    x86_64 | amd64) arch=x64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) die "Unsupported processor: $(uname -m)" ;;
  esac
  [ ! -x "$APP_DIR/node" ] || have="$("$APP_DIR/node" -v 2>/dev/null || true)"
  if ! sums="$(curl -fsSL -m 30 "$NODE_BASE/SHASUMS256.txt")"; then
    [[ "$have" == v22.* ]] || die 'Could not reach nodejs.org to download Node.js.'
    say "Could not reach nodejs.org; keeping Node.js $have."
    cp "$APP_DIR/node" "$WORK/app/node"
    return
  fi
  file="$(awk -v a="linux-$arch.tar.gz" 'index($2, a) { print $2; exit }' <<<"$sums")"
  want="$(awk -v f="$file" '$2 == f { print $1; exit }' <<<"$sums")"
  [[ "$file" =~ ^node-(v22\.[0-9]+\.[0-9]+)-linux- && ${#want} -eq 64 ]] ||
    die 'nodejs.org gave an unexpected answer.'
  if [ "$have" = "${BASH_REMATCH[1]}" ]; then
    cp "$APP_DIR/node" "$WORK/app/node"
    return
  fi
  step "Downloading Node.js ${BASH_REMATCH[1]} for the agent"
  curl -fsSL -m 600 -o "$WORK/node.tgz" "$NODE_BASE/$file" || die 'Could not download Node.js.'
  printf '%s  %s\n' "$want" "$WORK/node.tgz" | sha256sum -c - >/dev/null 2>&1 ||
    die 'The downloaded Node.js does not match its checksum.'
  tar -xzf "$WORK/node.tgz" -C "$WORK/app" --strip-components=2 --no-same-owner "${file%.tar.gz}/bin/node"
  "$WORK/app/node" -v >/dev/null 2>&1 ||
    die 'Node.js 22 does not run on this server.' 'It needs Ubuntu 20.04, Debian 10 or newer.'
}

create_user() {
  if ! id "$AGENT_USER" >/dev/null 2>&1; then
    useradd --system --user-group --create-home --home-dir "$DATA_DIR" \
      --shell /usr/sbin/nologin "$AGENT_USER"
  fi
  usermod -aG systemd-journal "$AGENT_USER"
  install -d -m 700 -o "$AGENT_USER" -g "$AGENT_USER" "$DATA_DIR"
}

# The key goes from the terminal into the file: never on a command line, where other users and the
# sudo log could see it.
save_config() {
  if [ -n "$KEY" ]; then
    (umask 077 && printf '{\n  "url": "%s",\n  "key": "%s"\n}\n' "$URL" "$KEY" >"$WORK/agent.json")
    install -m 600 -o "$AGENT_USER" -g "$AGENT_USER" "$WORK/agent.json" "$CONFIG"
  elif [ -n "$URL_GIVEN" ]; then
    # shellcheck disable=SC2016 # JavaScript, not shell
    runuser -u "$AGENT_USER" -- "$APP_DIR/node" -e 'const fs=require("fs"),[,f,u]=process.argv,c=JSON.parse(fs.readFileSync(f,"utf8"));c.url=u;fs.writeFileSync(f,JSON.stringify(c,null,2)+"\n")' "$CONFIG" "$URL"
  fi
}

install_files() {
  chown -R root:root "$WORK/app"
  chmod -R u=rwX,go=rX "$WORK/app"
  chmod 755 "$WORK/app/node"
  rm -rf "$APP_DIR"
  mkdir -p "$(dirname "$APP_DIR")"
  mv "$WORK/app" "$APP_DIR"
}

write_unit() {
  cat >"$UNIT_FILE" <<UNIT
[Unit]
Description=Code Vaidya agent (read-only logs)
After=network-online.target
Wants=network-online.target

[Service]
User=$AGENT_USER
Group=$AGENT_USER
SupplementaryGroups=systemd-journal
ExecStart=$APP_DIR/node $APP_DIR/bin/codevaidya-agent.js run --config $CONFIG
Restart=always
RestartSec=10
StateDirectory=codevaidya-agent
StateDirectoryMode=0700
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$UNIT_FILE"
}

# Log lines of the current start only, so an update never reads the previous run's lines.
agent_log() {
  local id
  id="$(systemctl show -p InvocationID --value "$SERVICE" 2>/dev/null || true)"
  [ -z "$id" ] || journalctl "_SYSTEMD_INVOCATION_ID=$id" -o cat --no-pager 2>/dev/null || true
}

start_agent() {
  step 'Starting the agent'
  systemctl daemon-reload
  systemctl enable "$SERVICE" >/dev/null 2>&1
  systemctl restart "$SERVICE"
  local log='' i
  for ((i = 0; i < 30; i++)); do
    sleep 1
    log="$(agent_log)"
    if [[ "$log" == *'] Connected'* ]]; then
      say 'Connected to Code Vaidya.'
      return
    fi
    if [[ "$log" == *'(4003 '* ]]; then
      systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
      die 'Code Vaidya does not know this secret key, so the agent was stopped.' \
        "Copy the project's secret key again, or create a new one on the project page. Then run:" \
        'sudo bash install.sh --new-key'
    fi
  done
  printf '\nThe agent is installed and keeps trying, but it has not connected yet.\n' >&2
  printf 'Its last log lines:\n%s\n' "$(tail -n 10 <<<"$log")" >&2
  printf 'Follow it with: sudo journalctl -u %s -f\n' "$SERVICE" >&2
  exit 1
}

keep_logs() {
  mkdir -p "$JOURNAL_DIR"
  systemd-tmpfiles --create --prefix "$JOURNAL_DIR" || true
  systemctl restart systemd-journald
  say 'This server now keeps its systemd logs after a reboot.'
}

offer_keep_logs() {
  if [ -d "$JOURNAL_DIR" ] || ! has_tty; then return; fi
  local answer=''
  cat >"$TTY" <<'TEXT'

This server loses its systemd logs on every reboot. Keeping them on disk lets you search what
happened before a crash. By default they use at most 10% of the disk, up to 4 GB.
TEXT
  printf 'Keep logs on disk? [y/N] ' >"$TTY"
  read -r answer <"$TTY" || true
  case "$answer" in
    y | Y | yes | YES) keep_logs ;;
    *) say 'Left as it is. To do it later: sudo bash install.sh --keep-logs' ;;
  esac
}

uninstall() {
  step 'Removing the Code Vaidya agent'
  systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
  rm -f "$UNIT_FILE"
  systemctl daemon-reload
  rm -rf "$APP_DIR"
  if id "$AGENT_USER" >/dev/null 2>&1; then
    userdel "$AGENT_USER" || die "Could not remove the user $AGENT_USER." 'Run this again in a moment.'
  fi
  rm -rf "$DATA_DIR"
  say 'Removed: the service, the agent, its user and its saved key.'
  say 'Your apps and logs were not touched.'
  say 'Last step: archive the project in Code Vaidya, so its key stops working.'
}

main() {
  local mode=install new_key='' want_logs='' fresh=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --new-key) new_key=1 ;;
      --keep-logs) want_logs=1 ;;
      --uninstall) mode=uninstall ;;
      --url)
        [ $# -ge 2 ] || die 'Missing the address after --url.'
        URL_GIVEN="${2%/}"
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "Unknown option: $1" 'See: bash install.sh --help' ;;
    esac
    shift
  done

  require_root
  require_server
  if [ "$mode" = uninstall ]; then
    uninstall
    return
  fi
  case "$VERSION$SHA256" in *@*) die 'This is the template. Use the install.sh of a release.' ;; esac

  WORK="$(mktemp -d)"
  trap cleanup EXIT

  [ -s "$CONFIG" ] || fresh=1
  URL="$URL_GIVEN"
  if [ -z "$URL" ] && [ -z "$fresh" ]; then URL="$(saved_url)"; fi
  URL="${URL:-$DEFAULT_URL}"
  check_url "$URL"

  # Everything that can fail comes first; until "Installing", nothing on the server has changed.
  check_reachable
  if [ -n "$fresh" ] || [ -n "$new_key" ]; then ask_key; fi
  download_agent
  download_node

  step 'Installing'
  systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  create_user
  install_files
  save_config
  write_unit
  start_agent

  if [ -n "$want_logs" ]; then
    keep_logs
  elif [ -n "$fresh" ]; then
    offer_keep_logs
  fi

  step "Done. The Code Vaidya agent $VERSION is running."
  say 'See it on the project page in Code Vaidya, under "Agent and logs".'
  say "Its own log:  sudo journalctl -u $SERVICE -n 50 --no-pager"
  say 'Remove it:    sudo bash install.sh --uninstall'
}

# Last line on purpose: a half-downloaded script does nothing.
main "$@"
