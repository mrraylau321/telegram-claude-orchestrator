#!/bin/sh
# tg_listen_daemon.sh — Telegram poller daemon (layer 1).
#
# Runs as a LaunchAgent, independent of any Claude Code session. Long-polls
# getUpdates and appends each new message as one JSON line to the queue file.
# The read offset is persisted so it survives session compaction and restart.
# Document / photo / voice attachments are auto-downloaded; voice notes can be
# transcribed locally (configure the optional STT block below).
#
# This script runs NO model. It is layer 1 of the architecture.
#
# Config:
#   CONF       credentials file (TG_TOKEN / TG_CHAT_ID), default below
#   STATE_DIR  where the queue, offset and downloads live, default below
# The token is passed to the child process as argv only — never echoed to logs.

CONF="${CONF:-$HOME/.config/cc-orchestrator/telegram.conf}"
STATE_DIR="${STATE_DIR:-$HOME/.cc-orchestrator}"
QUEUE="$STATE_DIR/tg_queue.jsonl"
OFFSET_FILE="$STATE_DIR/tg_offset"
DL_DIR="$STATE_DIR/tg_downloads"

mkdir -p "$STATE_DIR"

TOK=$(grep '^TG_TOKEN=' "$CONF" | cut -d= -f2-)
CHAT=$(grep '^TG_CHAT_ID=' "$CONF" | cut -d= -f2-)
[ -n "$TOK" ] || { echo "$(date -u): missing TG_TOKEN in $CONF" >&2; exit 1; }

echo "$(date -u): poller started (PID $$)"

while true; do
  OFF=$(cat "$OFFSET_FILE" 2>/dev/null || echo 0)
  RESP=$(curl -s --max-time 45 \
    "https://api.telegram.org/bot${TOK}/getUpdates?timeout=30&offset=${OFF}" || true)

  [ -z "$RESP" ] && { sleep 5; continue; }

  # Pass TOK/CHAT as argv so they never touch stdout/logs.
  /usr/bin/env python3 -u - "$QUEUE" "$OFFSET_FILE" "$DL_DIR" "$TOK" "$CHAT" <<'PYEOF' "$RESP"
import json, os, subprocess, sys, time, urllib.parse, urllib.request

queue_path  = sys.argv[1]
offset_path = sys.argv[2]
dl_dir      = sys.argv[3]
tok         = sys.argv[4]
chat        = sys.argv[5]
raw         = sys.argv[6]

API  = f"https://api.telegram.org/bot{tok}"
FILE = f"https://api.telegram.org/file/bot{tok}"
MAX_BYTES = 20 * 1024 * 1024  # Telegram bot API getFile download limit

try:
    d = json.loads(raw)
except Exception as e:
    print(f"parse error: {e}", flush=True)
    sys.exit(0)

if not d.get("ok"):
    print(f"API error {d.get('error_code')}: {d.get('description')}", flush=True)
    sys.exit(0)

ups = d.get("result", [])
if not ups:
    sys.exit(0)


def safe_name(name):
    """Strip path separators so a malicious file_name can't escape the dl dir."""
    return os.path.basename(name).replace("/", "_").replace("\\", "_") or None


def send_ack(text):
    try:
        data = urllib.parse.urlencode({"chat_id": chat, "text": text}).encode()
        urllib.request.urlopen(API + "/sendMessage", data=data, timeout=20).read()
    except Exception as e:
        print(f"ack failed: {e}", flush=True)


def download(file_id, dest_dir, dest_name):
    """getFile -> download -> save. Returns saved path or None."""
    try:
        q = urllib.parse.urlencode({"file_id": file_id})
        with urllib.request.urlopen(f"{API}/getFile?{q}", timeout=30) as r:
            info = json.loads(r.read())
    except Exception as e:
        print(f"getFile failed: {e}", flush=True)
        return None
    if not info.get("ok"):
        print(f"getFile error: {info.get('description')}", flush=True)
        return None
    result = info["result"]
    file_path = result.get("file_path")
    if not file_path:
        print("getFile: no file_path", flush=True)
        return None
    size = result.get("file_size", 0)
    if size and size > MAX_BYTES:
        print(f"file too large ({size} bytes > 20MB), skipping", flush=True)
        return None

    os.makedirs(dest_dir, exist_ok=True)
    if not dest_name:
        dest_name = safe_name(os.path.basename(file_path)) or "file"
    dest = os.path.join(dest_dir, dest_name)
    # avoid clobbering an existing download
    base, ext = os.path.splitext(dest)
    n = 1
    while os.path.exists(dest):
        dest = f"{base}_{n}{ext}"
        n += 1
    try:
        url = f"{FILE}/{file_path}"
        with urllib.request.urlopen(url, timeout=120) as r, open(dest, "wb") as out:
            while True:
                chunk = r.read(65536)
                if not chunk:
                    break
                out.write(chunk)
    except Exception as e:
        print(f"download failed: {e}", flush=True)
        return None
    return dest


def transcribe(audio_path):
    """OPTIONAL local speech-to-text -> text, or None on any failure. NEVER raises
    (the text channel and the offset advance must never break on an STT problem).

    This is a stub: wire in your own local STT tool by setting STT_BIN / STT_ARGS
    in the environment, or edit this function. If unset, voice notes are queued as
    a placeholder so you still see that a voice message arrived.
    """
    stt_bin = os.environ.get("STT_BIN")  # path to your local speech-to-text CLI
    if not stt_bin or not os.path.exists(os.path.expanduser(stt_bin)):
        return None
    try:
        outdir = os.path.join(os.path.dirname(audio_path), "stt")
        os.makedirs(outdir, exist_ok=True)
        extra = os.environ.get("STT_ARGS", "").split()
        subprocess.run([os.path.expanduser(stt_bin), audio_path,
                        "--output-dir", outdir, "--output-format", "txt", *extra],
                       timeout=180, capture_output=True)
        base = os.path.splitext(os.path.basename(audio_path))[0]
        txtf = os.path.join(outdir, base + ".txt")
        if os.path.exists(txtf):
            with open(txtf) as f:
                return f.read().strip() or None
    except Exception as e:
        print(f"transcribe error: {e}", flush=True)
    return None


with open(queue_path, "a") as qf:
    for u in ups:
        m = u.get("message") or u.get("edited_message") or {}
        frm = (m.get("from") or {}).get("first_name", "?")
        uid = u["update_id"]

        # inbound allowlist: when TG_CHAT_ID is set, process ONLY your chat's
        # messages. The offset still advances past skipped updates below, so a
        # stranger's message is dropped once and never re-fetched.
        if chat and str((m.get("chat") or {}).get("id")) != str(chat):
            continue

        doc = m.get("document")
        photo = m.get("photo")
        voice = m.get("voice") or m.get("audio") or m.get("video_note")
        saved_path = None
        voice_txt = None

        if doc:
            fid = doc.get("file_id")
            fname = safe_name(doc.get("file_name", "")) or f"document_{uid}"
            day = time.strftime("%Y-%m-%d")
            saved_path = download(fid, os.path.join(dl_dir, day), fname)
        elif photo:
            # photo is a list of sizes; the last is the largest resolution
            fid = photo[-1].get("file_id")
            day = time.strftime("%Y-%m-%d")
            saved_path = download(fid, os.path.join(dl_dir, day), f"photo_{uid}.jpg")
        elif voice:
            # voice note / audio / video_note -> download .ogg and (optionally) transcribe
            fid = voice.get("file_id")
            day = time.strftime("%Y-%m-%d")
            ogg = download(fid, os.path.join(dl_dir, day), f"voice_{uid}.ogg")
            if ogg:
                tr = transcribe(ogg)
                if tr:
                    voice_txt = "[voice] " + tr
                    send_ack("voice transcribed:\n" + tr)
                else:
                    voice_txt = "<voice message — transcription unavailable>"
            else:
                voice_txt = "<voice message — download failed>"

        if saved_path:
            txt = f"<document: {saved_path}>"
            cap = m.get("caption")
            if cap:
                txt = f"{txt} {cap}"
            short = saved_path.replace(os.path.expanduser("~"), "~")
            send_ack(f"received file: {os.path.basename(saved_path)} -> saved to {short}")
        elif voice_txt is not None:
            txt = voice_txt
        else:
            txt = m.get("text") or m.get("caption")
            if txt is None:
                kinds = [k for k in ("photo", "document", "voice", "video", "sticker", "location") if k in m]
                txt = "<" + (kinds[0] if kinds else "non-text") + " message>"

        entry = {"update_id": uid, "from": frm, "text": txt, "ts": time.time()}
        qf.write(json.dumps(entry, ensure_ascii=False) + "\n")
        qf.flush()
        print(f"{entry['from']}: {txt[:120]}", flush=True)

with open(offset_path, "w") as f:
    f.write(str(ups[-1]["update_id"] + 1))
PYEOF

  sleep 2
done
