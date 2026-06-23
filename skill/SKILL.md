---
name: cc-orchestrator
description: Set up and run an efficient Telegram-driven orchestrator / control bot for a Claude Code session. The premium main model is woken ONLY by real incoming messages via a free `tail` (no LLM polling); a cheap launchd + cheap-model heartbeat covers offline gaps; hooks auto-rearm the monitor and sync state. Use to spin up a remote control bot in a session, re-establish the monitor after compaction, or replicate the cost-efficient architecture. Includes the orchestrator operating rules and the cardinal cost rule.
---

# Telegram Claude Orchestrator — efficient Telegram control bot for a session

Drive a Claude Code session remotely from Telegram (send tasks, get reports) **without wasting
the premium model on monitoring**. Single-user, full-trust, runs on your own machine.

> Paths below assume a state dir of `$HOME/.cc-orchestrator`, scripts in the same dir, and a
> credentials file at `$HOME/.config/cc-orchestrator/telegram.conf`. Adjust to taste, but keep
> them consistent across the scripts and the launchd plists.

## CARDINAL RULE (the whole point)
**NEVER use the premium main model for polling or "is it alive" health-checks.** Each such check
is a full-context turn just to run a `pgrep` — pure waste. Monitoring and the offline fallback
run on **OS-level (launchd)** plus a **cheap model**. The premium model wakes **only for a real
incoming message**. Idle cost = $0.

## Architecture — 4 layers

1. **Poller daemon (OS, no LLM).** A launchd-managed loop long-polls Telegram `getUpdates` and
   appends each incoming message as one JSON line to a queue file
   (`$HOME/.cc-orchestrator/tg_queue.jsonl`); persists the read offset
   (`$HOME/.cc-orchestrator/tg_offset`). Survives compaction/restart. Script:
   `tg_listen_daemon.sh`; LaunchAgent label `com.example.cc-orchestrator.poller`. (Optional:
   a voice branch that downloads `.ogg` and transcribes locally.)

2. **Free tail monitor (no LLM).** The session arms a persistent monitor running
   `tail -n 0 -f <queue>`. Each new line is delivered to the session as an event — so the
   session wakes **only on a real message**, and costs nothing while idle. This is the fast path.

3. **Cheap-model heartbeat (OS-scheduled).** A launchd job every 5 min (no LLM by itself) writes
   a liveness stamp and — ONLY if a message has sat unprocessed > 10 min (i.e. the main session
   is offline) — invokes a cheap model (`claude --print --model <CHEAP_MODEL_ID>`) to
   acknowledge the user and hold ("noted, will handle when the main session resumes"). Script:
   `heartbeat_worker.sh`; LaunchAgent `com.example.cc-orchestrator.heartbeat` (StartInterval
   300). It decides "unprocessed" by comparing the queue line-index against
   `$HOME/.cc-orchestrator/tg_processed_count`.

4. **Hooks (in `settings.json` — installing these self-modifies startup config, so ASK the user first).**
   - `SessionStart` -> re-arm the tail monitor after a compaction/restart
     (`rewake_monitor.sh`). It re-arms **only when the flag file
     `$HOME/.cc-orchestrator/monitor_active` exists** (i.e. the bot was actually running): then
     it `echo`s a re-arm instruction and `exit 2` so the harness injects it; otherwise it
     `exit 0` silently. A fresh session — or any project not using the orchestrator — does NOT
     auto-arm; the monitor starts only when the user requires it (and thereby sets the flag).
   - `Stop` -> after each turn, sync the counter to the queue length:
     `wc -l < $HOME/.cc-orchestrator/tg_queue.jsonl | tr -d ' ' > $HOME/.cc-orchestrator/tg_processed_count`.
     This keeps the counter current so the cheap heartbeat fires **only** when the session is
     genuinely offline (no double-acks, no manual upkeep).

## Anti-patterns (lessons learned the hard way)
- **Do NOT create a recurring cron/loop that prompts the main model to "check the monitor."**
  That is the exact waste this pattern eliminates (a 7-min cron = a full premium-model turn every
  7 min for a `pgrep`). The tail monitor + heartbeat already cover liveness for free.
- **Do NOT let `tg_processed_count` drift.** If it holds a wrong value (e.g. an `update_id`
  instead of a line count) it silently DISABLES the cheap fallback; if it lags, the heartbeat
  double-acks handled messages. The `Stop` hook keeps it correct.
- **Do NOT print the Telegram token.** Source it from a chmod-600 conf
  (`$HOME/.config/cc-orchestrator/telegram.conf` -> `TG_TOKEN` / `TG_CHAT_ID`); send via
  `curl --data-urlencode` to `sendMessage`/`sendDocument`/`sendPhoto`. Pass it to child
  processes as argv, never echo it.

## Setup / instantiate one bot
1. **Config:** put a Telegram bot token + chat id in
   `$HOME/.config/cc-orchestrator/telegram.conf` (chmod 600). For a SEPARATE independent bot per
   session, use a distinct token, a distinct queue file, and distinct launchd labels/paths.
2. **Daemon:** `launchctl load $HOME/Library/LaunchAgents/com.example.cc-orchestrator.poller.plist`
   so the poller writes incoming TG -> queue.
3. **Monitor:** arm a persistent monitor on `tail -n 0 -f <queue>` (this is what wakes the
   session on real messages) **and `touch $HOME/.cc-orchestrator/monitor_active`** so the
   SessionStart hook knows to re-arm after a compaction/restart. When you stop the bot,
   `rm -f $HOME/.cc-orchestrator/monitor_active` so it does NOT auto-re-arm. Verify liveness by
   `pgrep -f "tail -n 0 -f <queue>"` — NOT by an LLM turn.
4. **Heartbeat:** `launchctl load $HOME/Library/LaunchAgents/com.example.cc-orchestrator.heartbeat.plist`
   (cheap fallback). Baseline `tg_processed_count` to the current queue line count.
5. **Hooks:** install the `SessionStart` + `Stop` hooks in `settings.json` — **ASK the user
   first** (self-modification of startup config).
6. **Outbound:** use `send_tg.sh` (or curl) to message the user.

## Operating rules (how the session BEHAVES as orchestrator)
- **Reply to the user promptly; never block a reply on a long subagent.** Dispatch heavy work to
  a background subagent and reply that it's running. This is "delegate-and-forget", not
  "remote-control".
- **The orchestrator routes + reports; subagents do the heavy lifting.** Keep a running state
  file (a small dashboard JSON) and update it before status replies.
- **Selective-language frontend (frontend-only localization).** You may reply to the user in
  THEIR language while your internal reasoning stays in English. Write the user-facing reply
  yourself, directly in their language — that is both more token-efficient and higher-quality
  than routing your own freshly-generated text through a separate translator. Only use a cheap
  translation pass for long PRE-EXISTING external content you did NOT author (e.g. a big English
  document the user wants translated) — there the cheap model genuinely saves you from
  generating the whole translation. Make the reply language configurable per user.
- **Customize per user:** report language/format, security constraints, the dashboard schema,
  and the model tier per task. Timed reminders should use OS-level `sleep`+`curl` (or launchd)
  so they survive compaction — not in-session memory.

## Why it's cheap
Idle = $0 (tail + launchd run no model). The premium model runs ONLY to handle a real message.
The only model cost when the session is offline is the cheap heartbeat, and only for genuinely
stale messages.
