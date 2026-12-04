#!/usr/bin/env bash
# panel-guard: off-site backups and alerts for a VPN admin panel VPS (install-backend.sh layout, /opt/rocketmm).
#
#   curl -fsSL https://raw.githubusercontent.com/neymaruu123-gif/rocketmm-releases/main/panel-guard.sh -o panel-guard.sh && sudo bash panel-guard.sh
#
# Asks for a Telegram bot (make one with @BotFather) and then, without anything else to do:
#   - every night 03:40: database + .env (the app's signing keys) -> one encrypted file -> your Telegram
#   - every 5 minutes: panel website, panel containers, VPN servers you list, memory, disk and signs of a miner;
#     a Telegram message when something breaks and another when it works again (no repeats in between)
# Commands afterwards:  panel-guard status | test | backup | check | restore <file.enc> | hosts "ip:port ..."
#
# Non-interactive: TG_BOT=... TG_CHAT=... CHECK_HOSTS="1.2.3.4:443 ..." [BACKUP_PASS=...] bash panel-guard.sh
# Tests: TG_API (fake Telegram), PANEL_URL, PANEL_DIR, ASSUME_YES=1.
set -euo pipefail

CONF=/etc/panel-guard.conf
BIN=/usr/local/bin/panel-guard
STATE=/var/lib/panel-guard
TG_API=${TG_API:-https://api.telegram.org}

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '\n\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fail "Run as root (sudo bash panel-guard.sh)."

PANEL_DIR=${PANEL_DIR:-/opt/rocketmm}
[ -f "$PANEL_DIR/.env" ] || fail "No panel found in $PANEL_DIR (install it with install-backend.sh first)."
DOMAIN=$(grep -E '^DOMAIN=' "$PANEL_DIR/.env" | head -1 | cut -d= -f2- | tr -d '"' || true)
PANEL_URL=${PANEL_URL:-https://$DOMAIN/api/v1/servers/version}

ask() { # ask VAR "question" [default]: keeps a value given in the environment
  local var=$1 q=$2 def=${3:-} val
  if [ -n "${!var:-}" ]; then return; fi
  if [ "${ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then printf -v "$var" '%s' "$def"; return; fi
  read -r -p "$q${def:+ [$def]}: " val; printf -v "$var" '%s' "${val:-$def}"
}

# keep settings from an earlier run
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"

say "Telegram bot"
if [ -z "${TG_BOT:-}" ]; then
  echo "    1. In Telegram open @BotFather, send /newbot, pick a name -> it gives a token like 123456:ABC..."
  echo "    2. Open your new bot and press Start (send it any message)."
fi
ask TG_BOT "Bot token"
[ -n "$TG_BOT" ] || fail "A bot token is needed."
me=$(curl -fsS -m 20 "$TG_API/bot$TG_BOT/getMe" 2>/dev/null || true)
echo "$me" | grep -q '"ok":true' || fail "Telegram did not accept this token (or this VPS cannot reach api.telegram.org)."
ok "bot @$(echo "$me" | sed -n 's/.*"username":"\([^"]*\)".*/\1/p')"
if [ -z "${TG_CHAT:-}" ]; then
  for _ in 1 2 3 4 5 6; do
    TG_CHAT=$(curl -fsS -m 20 "$TG_API/bot$TG_BOT/getUpdates" 2>/dev/null | grep -o '"chat":{"id":-\?[0-9]*' | tail -1 | grep -o -- '-\?[0-9]*$' || true)
    [ -n "$TG_CHAT" ] && break
    echo "    Waiting for your message to the bot (press Start in Telegram)..."; sleep 10
  done
fi
[ -n "${TG_CHAT:-}" ] || fail "No message found. Open the bot in Telegram, press Start, then run this again."
ok "messages go to chat $TG_CHAT"

say "VPN servers to watch"
if [ -z "${CHECK_HOSTS+x}" ]; then
  echo "    The IP (or domain) and port of each VPN server VPS, e.g.  1.2.3.4:443 1.2.3.4:22   (Enter = none)"
fi
ask CHECK_HOSTS "Servers" ""
CHECK_HOSTS=$(echo "$CHECK_HOSTS" | tr ',' ' ' | xargs || true)
[ -n "$CHECK_HOSTS" ] && ok "watching: $CHECK_HOSTS" || ok "no VPN servers (add later: panel-guard hosts \"1.2.3.4:443\")"

new_pass=0
if [ -z "${BACKUP_PASS:-}" ]; then BACKUP_PASS=$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24); new_pass=1; fi

umask 077
mkdir -p "$STATE" "$PANEL_DIR/guard-backups"
cat > "$CONF" <<EOF
# panel-guard settings (root only). BACKUP_PASS opens the backups: keep a copy outside this server.
TG_BOT='$TG_BOT'
TG_CHAT='$TG_CHAT'
TG_API='$TG_API'
PANEL_DIR='$PANEL_DIR'
PANEL_URL='$PANEL_URL'
DOMAIN='$DOMAIN'
CHECK_HOSTS='$CHECK_HOSTS'
BACKUP_PASS='$BACKUP_PASS'
EOF
chmod 600 "$CONF"

# ------------------------------------------------------------------ the command
cat > "$BIN" <<'GUARD'
#!/usr/bin/env bash
# panel-guard status | test | backup | check | restore <file.enc> | hosts "ip:port ..."
set -uo pipefail
CONF=/etc/panel-guard.conf; STATE=/var/lib/panel-guard
# shellcheck disable=SC1090
. "$CONF"
export BACKUP_PASS   # openssl reads it from the environment (never on the command line)
c() { docker compose --project-directory "$PANEL_DIR" -p rocketmm --env-file "$PANEL_DIR/.env" "$@"; }
host=$(hostname)

tg() { curl -fsS -m 30 "$TG_API/bot$TG_BOT/sendMessage" --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" >/dev/null; }
tg_file() { curl -fsS -m 300 "$TG_API/bot$TG_BOT/sendDocument" --form-string "chat_id=$TG_CHAT" --form-string "caption=$2" -F "document=@$1" >/dev/null; }

backup() {
  local t f tmp
  t=$(date +%Y%m%d-%H%M%S); f="$PANEL_DIR/guard-backups/panel-$t.tar.gz.enc"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  c exec -T db pg_dump -U rocketmm rocketmm | gzip > "$tmp/db.sql.gz" || { tg "⚠️ $DOMAIN: backup FAILED (database dump) on $host"; return 1; }
  gzip -t "$tmp/db.sql.gz" && [ "$(zcat "$tmp/db.sql.gz" | grep -c '^COPY')" -gt 0 ] || { tg "⚠️ $DOMAIN: backup FAILED (empty dump) on $host"; return 1; }
  cp "$PANEL_DIR/.env" "$tmp/env"
  tar -C "$tmp" -czf "$tmp/b.tgz" db.sql.gz env
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass env:BACKUP_PASS -in "$tmp/b.tgz" -out "$f"
  chmod 600 "$f"
  find "$PANEL_DIR/guard-backups" -name 'panel-*.tar.gz.enc' -mtime +14 -delete
  if tg_file "$f" "🗄 $DOMAIN backup $t ($(du -h "$f" | cut -f1)). Open with: panel-guard restore <file>"; then echo "sent $f"
  else echo "saved $f (sending to Telegram failed)"; return 1; fi
}

restore() {
  local f=${1:-} out
  [ -f "$f" ] || { echo "usage: panel-guard restore <panel-...tar.gz.enc>"; return 2; }
  out=/root/panel-restore-$(date +%s); mkdir -p "$out"; chmod 700 "$out"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:BACKUP_PASS -in "$f" | tar -C "$out" -xzf - || { echo "wrong password or damaged file"; return 1; }
  echo "unpacked to $out:"; ls -la "$out"
  echo "To rebuild a panel on a NEW server with it:"
  echo "  sudo DOMAIN=$DOMAIN RESTORE_ENV=$out/env RESTORE_SQL=$out/db.sql.gz BUNDLE_FILE=<bundle> bash install-backend.sh"
}

# alert only when something changes: name, ok(0/1), message
mark() {
  local good=$2 msg=$3 f="$STATE/$1" prev fails
  prev=$(cat "$f" 2>/dev/null || echo ok)
  if [ "$good" = 1 ]; then
    [ "$prev" = down ] && tg "✅ $DOMAIN: $msg is OK again ($host)"
    echo ok > "$f"; rm -f "$f.fails"
  else
    fails=$(( $(cat "$f.fails" 2>/dev/null || echo 0) + 1 )); echo "$fails" > "$f.fails"
    # two checks in a row (10 minutes) before alerting, so a restart does not wake anyone
    if [ "$fails" -ge 2 ] && [ "$prev" != down ]; then tg "🔴 $DOMAIN: $msg ($host)"; echo down > "$f"; fi
  fi
}

check() {
  local code avail disk h p
  code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "$PANEL_URL" || true)
  [ "$code" = 200 ] && mark panel 1 "panel website" || mark panel 0 "panel website not answering (HTTP ${code:-none}) — app Server Update fails"
  if [ -n "$(c ps -q backend 2>/dev/null)" ]; then
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$(c ps -q backend)" 2>/dev/null)" = healthy ] && mark backend 1 "panel backend" || mark backend 0 "panel backend unhealthy"
  fi
  for hp in $CHECK_HOSTS; do
    h=${hp%:*}; p=${hp##*:}
    timeout 6 bash -c "exec 3<>/dev/tcp/$h/$p" 2>/dev/null && mark "srv-${h//[^A-Za-z0-9.]/_}-$p" 1 "VPN server $hp" \
      || mark "srv-${h//[^A-Za-z0-9.]/_}-$p" 0 "VPN server $hp not reachable"
  done
  avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
  [ "$avail" -ge 60 ] && mark mem 1 "memory" || mark mem 0 "memory almost full (${avail} MB free)"
  disk=$(df -P / | awk 'NR==2{print int($5)}')
  [ "$disk" -lt 90 ] && mark disk 1 "disk" || mark disk 0 "disk ${disk}% full"
  # signs of a crypto miner (what hit this panel in Dec 2026)
  if ls /etc/systemd/system/*xmrig* >/dev/null 2>&1 || [ "$(stat -c %s /usr/bin/ps 2>/dev/null || echo 0)" -lt 10000 ]; then
    echo 1 > "$STATE/miner.fails"   # alert on the first sighting, not after two checks
    mark miner 0 "MALWARE signs (miner service or replaced ps). Log in and check now"
  else mark miner 1 "malware check"; fi
}

case "${1:-status}" in
  backup)  backup ;;
  restore) restore "${2:-}" ;;
  check)   check ;;
  test)    tg "👋 panel-guard on $host is watching $DOMAIN" && echo "sent a test message" ;;
  hosts)   sed -i "s|^CHECK_HOSTS=.*|CHECK_HOSTS='${2:-}'|" "$CONF" && echo "watching: ${2:-none}" ;;
  status)  echo "panel: $PANEL_URL"; echo "VPN servers: ${CHECK_HOSTS:-none}"
           for f in "$STATE"/*; do [ -f "$f" ] && case "$f" in *.fails) ;; *) echo "  $(basename "$f"): $(cat "$f")";; esac; done
           echo "backups:"; ls -1t "$PANEL_DIR"/guard-backups/ 2>/dev/null | head -3 ;;
  *) echo "usage: panel-guard status|test|backup|check|restore <file.enc>|hosts \"ip:port ...\"" ;;
esac
GUARD
chmod 700 "$BIN"

cat > /etc/cron.d/panel-guard <<'EOF'
# managed by panel-guard.sh
*/5 * * * * root /usr/local/bin/panel-guard check >/var/log/panel-guard.log 2>&1
40 3 * * * root /usr/local/bin/panel-guard backup >/var/log/panel-guard-backup.log 2>&1
EOF
chmod 644 /etc/cron.d/panel-guard

say "First backup and test message"
"$BIN" test && ok "test message sent — check Telegram"
if "$BIN" backup; then ok "first backup sent to Telegram"; else warn "first backup failed (see above)"; fi
"$BIN" check || true

say "Done"
echo "    Every night 03:40 an encrypted backup goes to Telegram; every 5 minutes the panel and servers are checked."
if [ $new_pass = 1 ]; then
  printf '\n\033[1;33m    BACKUP PASSWORD: %s\033[0m\n' "$BACKUP_PASS"
  echo "    Write it down NOW (password manager / paper). Without it the Telegram backups cannot be opened."
  echo "    (It is also kept in $CONF on this server — which you lose if the server is lost.)"
fi
