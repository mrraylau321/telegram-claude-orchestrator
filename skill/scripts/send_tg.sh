#!/bin/sh
# send_tg.sh — send a message / photo / file to your phone via the Telegram bot.
#
# Usage:
#   send_tg.sh text  "your message"
#   send_tg.sh photo /path/to/image.png  ["optional caption"]
#   send_tg.sh file  /path/to/anything   ["optional caption"]
#
# Credentials: $CONF (default $HOME/.config/cc-orchestrator/telegram.conf), chmod 600,
#   holding TG_TOKEN=... and TG_CHAT_ID=...  The token is never printed.
# Exit 0 on success; prints the Telegram API error (token-free) on failure.

CONF="${CONF:-$HOME/.config/cc-orchestrator/telegram.conf}"
[ -f "$CONF" ] || { echo "missing $CONF"; exit 1; }

TOK=$(grep '^TG_TOKEN=' "$CONF" | cut -d= -f2-)
CHAT=$(grep '^TG_CHAT_ID=' "$CONF" | cut -d= -f2-)
[ -n "$TOK" ] && [ -n "$CHAT" ] || { echo "conf missing TG_TOKEN/TG_CHAT_ID"; exit 1; }

API="https://api.telegram.org/bot${TOK}"
MODE="$1"; shift

case "$MODE" in
  text)
    RESP=$(curl -sS "${API}/sendMessage" \
      --data-urlencode "chat_id=${CHAT}" \
      --data-urlencode "text=$1");;
  photo)
    F="$1"; CAP="${2:-}"
    [ -f "$F" ] || { echo "no such file: $F"; exit 1; }
    RESP=$(curl -sS -F "chat_id=${CHAT}" -F "photo=@${F}" -F "caption=${CAP}" "${API}/sendPhoto");;
  file)
    F="$1"; CAP="${2:-}"
    [ -f "$F" ] || { echo "no such file: $F"; exit 1; }
    RESP=$(curl -sS -F "chat_id=${CHAT}" -F "document=@${F}" -F "caption=${CAP}" "${API}/sendDocument");;
  *)
    echo "usage: send_tg.sh text|photo|file ..."; exit 1;;
esac

echo "$RESP" | grep -q '"ok":true' && { echo "sent"; exit 0; }
echo "FAILED: $RESP"; exit 1
