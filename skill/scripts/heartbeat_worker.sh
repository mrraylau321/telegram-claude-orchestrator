#!/bin/sh
# heartbeat_worker.sh — cheap-model heartbeat (layer 3).
#
# Runs every few minutes via a LaunchAgent.
#   1. Writes a liveness timestamp (no model).
#   2. ONLY if messages have sat unprocessed for > STALE_SECS (i.e. the main
#      session is offline) does it invoke a CHEAP model to acknowledge & hold.
#
# When the main session is online, its Stop hook keeps the processed-counter
# current, so this never double-acks. Idle cost of this job by itself = $0.
#
# Config (override via the launchd EnvironmentVariables or your shell):
#   CONF        credentials file (used indirectly via send_tg.sh)
#   STATE_DIR   where the queue / counters live
#   SCRIPT_DIR  where send_tg.sh lives
#   CHEAP_MODEL the model id for the offline fallback (a cheap, fast model)
#   CLAUDE_BIN  path to the claude CLI
#   STALE_SECS  seconds a message must sit unhandled before we ack (default 600)

STATE_DIR="${STATE_DIR:-$HOME/.cc-orchestrator}"
SCRIPT_DIR="${SCRIPT_DIR:-$HOME/.cc-orchestrator}"
CHEAP_MODEL="${CHEAP_MODEL:-<CHEAP_MODEL_ID>}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
STALE_SECS="${STALE_SECS:-600}"

QUEUE="$STATE_DIR/tg_queue.jsonl"
PROC_FILE="$STATE_DIR/tg_processed_count"
HB_FILE="$STATE_DIR/last_heartbeat"
LOCK="$STATE_DIR/heartbeat.lock"

mkdir -p "$STATE_DIR"

# Liveness stamp
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$HB_FILE"

# Prevent concurrent runs
if [ -f "$LOCK" ]; then
  OLD_PID=$(cat "$LOCK" 2>/dev/null)
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    echo "$(date -u): heartbeat already running (PID $OLD_PID), skipping"
    exit 0
  fi
fi
echo $$ > "$LOCK"
trap 'rm -f "$LOCK"' EXIT INT TERM

# Find stale unprocessed messages (those past index = processed-count and older than STALE_SECS)
STALE=$(/usr/bin/env python3 - "$QUEUE" "$PROC_FILE" "$STALE_SECS" 2>/dev/null <<'PYEOF'
import json, sys, time, os

queue_path, proc_path, stale_str = sys.argv[1], sys.argv[2], sys.argv[3]
stale_secs = int(stale_str)
now = time.time()

try:
    processed = int(open(proc_path).read().strip())
except Exception:
    processed = 0

stale_msgs = []
if os.path.exists(queue_path):
    with open(queue_path) as f:
        for i, line in enumerate(f):
            if i < processed:
                continue
            try:
                msg = json.loads(line.strip())
                if now - msg.get("ts", now) > stale_secs:
                    stale_msgs.append(msg)
            except Exception:
                pass

if stale_msgs:
    print(json.dumps(stale_msgs))
PYEOF
)

if [ -z "$STALE" ]; then
  echo "$(date -u): heartbeat OK — no stale messages"
  exit 0
fi

echo "$(date -u): stale messages found, invoking cheap model"

# Self-contained prompt for the cheap model.
PROMPT="You are the offline heartbeat for a Claude Code orchestrator. The main session appears to be OFFLINE.

Stale unprocessed Telegram messages (older than the threshold) from the user:
${STALE}

Your tasks:
1. Send the user ONE brief Telegram acknowledgement using:
     sh ${SCRIPT_DIR}/send_tg.sh text \"message\"
   - Lead with a clear 'heartbeat' marker so it's obvious this is the fallback, not the main session.
   - Keep it short (it's a phone notification).
   - For a simple ping/status: reply with a brief status line.
   - For a complex task: say 'noted, will handle when the main session resumes'.
2. After sending, set the processed-counter to the queue line count:
     wc -l < ${QUEUE} | tr -d ' ' > ${PROC_FILE}
3. Print: done"

"$CLAUDE_BIN" --print "$PROMPT" --model "$CHEAP_MODEL" \
  && echo "$(date -u): heartbeat complete" \
  || echo "$(date -u): cheap-model invocation failed" >&2
