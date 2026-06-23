#!/bin/bash
# rewake_monitor.sh — SessionStart hook (layer 4).
#
# Re-arms the Telegram inbox monitor after a compaction / restart — but ONLY if
# the bot was actually active. Liveness is tracked by the flag file below, which
# is created when the user STARTS the orchestrator and removed when it is STOPPED.
#
#   - Fresh session that never set up the orchestrator -> flag absent -> do nothing
#     (the monitor starts only when the user requires it).
#   - Resume / compaction of a session that HAD the orchestrator running ->
#     flag present -> signal Claude to re-arm the tail monitor.
#
# This keeps idle sessions (and projects that don't use this) free of the inbox
# monitor while still surviving compaction/restart where it IS in use.
#
# Install in settings.json as a SessionStart hook (ASK THE USER FIRST — this
# self-modifies startup config). Exit 2 makes the harness inject the echoed text.

STATE_DIR="${STATE_DIR:-$HOME/.cc-orchestrator}"
FLAG="$STATE_DIR/monitor_active"
QUEUE="$STATE_DIR/tg_queue.jsonl"

if [ -f "$FLAG" ]; then
  echo "ORCHESTRATOR SESSION START: Re-arm the Telegram inbox monitor. Check whether a persistent monitor tailing ${QUEUE} is running; if it is missing or stopped, start a new persistent monitor on 'tail -n 0 -f ${QUEUE}'. Do this silently, without a Telegram notification."
  exit 2
fi

exit 0
