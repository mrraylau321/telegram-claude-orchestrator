# Telegram Claude Orchestrator

> Long-running [Claude Code](https://docs.anthropic.com/en/docs/claude-code) sessions you drive from Telegram, at **$0 idle LLM cost by architecture** — they survive context compaction and keep going. Delegate-and-forget, not remote-control.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Shell: bash](https://img.shields.io/badge/shell-bash%2Fsh-1f425f.svg)](skill/scripts)
[![Python: optional](https://img.shields.io/badge/python-optional-3776ab.svg)](#requirements)
[![Platform: macOS launchd](https://img.shields.io/badge/platform-macOS%20launchd-000000.svg)](launchd)

A Claude Code **skill** (plus a couple of OS-level helpers) that turns one Claude Code
session into a remote-controllable, autonomous orchestrator you talk to from your phone over
Telegram. Send it tasks; it dispatches the heavy work to background subagents and reports back
proactively. The expensive model is woken **only by a real incoming message** — never to poll.

This is the open-source, fully-generic distillation of a personal "control bot" pattern. No
server, no domain ties, no vendor lock-in beyond Claude Code itself.

---

## Table of contents

- [How this is different](#how-this-is-different)
- [Architecture](#architecture)
- [Quick start](#quick-start)
- [Security](#security)
- [Features](#features)
- [How it stays cheap](#how-it-stays-cheap)
- [Configuration](#configuration)
- [Troubleshooting](#troubleshooting)
- [Requirements](#requirements)
- [License](#license)

---

## How this is different

There are good multi-user Telegram → Claude **bot apps** out there (a server process that
accepts commands from many users inside a sandbox). This project is a different shape on purpose:

| | Standard sandboxed bot app | **This skill** |
|---|---|---|
| Shape | A server you deploy & keep running | A Claude Code **skill** + OS launchd jobs — **no server to deploy** |
| Users | Multi-user, per-user sandbox & quotas | **Single-user, full-trust** (your own machine) |
| Idle cost | A process polls; some designs also wake the model on a timer | **$0 idle LLM cost** — the premium model is never woken to poll. A lightweight poller + a 5-min heartbeat run continuously, but spend no model tokens unless a message goes stale while you're offline |
| Interaction model | "Remote control" — issue a command, get a reply | **"Delegate-and-forget"** — long-running unattended sessions that survive context compaction, dispatch heavy work to background subagents, and report back proactively |
| Lifetime of a task | Usually request/response | Long-running, autonomous, multi-step orchestration |
| Capabilities | A fixed set of bot commands / allowlisted tools | The **full Claude Code agent** — fan out parallel subagents, run multi-step workflows, use any tool, all from one message |

If you want a hardened, multi-tenant bot for a team, use a sandboxed bot app. If you want to
hand **your own** machine a task from your phone and have it grind on it autonomously for the
next hour, this is that.

---

## Architecture

Four layers, each chosen so that the **expensive model never runs just to check for messages**.

```
                    ┌─────────────────────────────────────────────────────┐
   Telegram  ──────▶│  (1) Poller daemon          launchd, NO LLM          │
   (your phone)     │      long-polls getUpdates, appends each message     │
                    │      as one JSON line to a queue file                │
                    └───────────────────────┬─────────────────────────────┘
                                            │ append
                                            ▼
                              ~/<state-dir>/tg_queue.jsonl
                                            │
                    ┌───────────────────────┴─────────────────────────────┐
                    │  (2) tail monitor           in-session, NO LLM       │
                    │      `tail -n 0 -f <queue>` wakes the session ONLY   │
                    │      on a real new message  ── the fast path         │
                    └───────────────────────┬─────────────────────────────┘
                                            │ wakes
                                            ▼
                    ┌─────────────────────────────────────────────────────┐
                    │      MAIN SESSION (premium model)                    │
                    │      orchestrates · dispatches subagents · replies   │
                    └─────────────────────────────────────────────────────┘

                    ┌─────────────────────────────────────────────────────┐
   when the main    │  (3) Heartbeat              launchd, CHEAP model     │
   session is       │      every 5 min writes a liveness stamp; ONLY if a  │
   OFFLINE  ───────▶│      message has sat unprocessed > 10 min, invokes a │
                    │      cheap model (e.g. Haiku) to acknowledge & hold  │
                    └─────────────────────────────────────────────────────┘

                    ┌─────────────────────────────────────────────────────┐
                    │  (4) SessionStart / Stop hooks                       │
                    │      re-arm the tail monitor across compaction;      │
                    │      keep the processed-counter in sync              │
                    └─────────────────────────────────────────────────────┘
```

1. **Poller daemon (OS, no LLM).** A launchd-managed loop long-polls the Telegram
   `getUpdates` API and appends each incoming message as one JSON line to a queue file. The
   read offset is persisted to a file, so it survives session compaction and machine restart.
   Optionally downloads document/photo/voice attachments (voice can be transcribed locally).

2. **Free tail monitor (no LLM).** The session arms a persistent monitor running
   `tail -n 0 -f <queue>`. Each new line is delivered to the session as an event, so the
   premium model wakes **only on a real message** and costs nothing while idle. This is the
   fast path.

3. **Cheap-model heartbeat (OS-scheduled).** A launchd job every 5 minutes writes a liveness
   stamp (itself no LLM) and — **only if** a message has sat unprocessed for more than 10
   minutes (i.e. the main session is offline) — invokes a cheap model to acknowledge the user
   and hold ("noted, will handle when the main session resumes"). It decides "unprocessed" by
   comparing the queue length against a processed-count file.

4. **SessionStart / Stop hooks.** A `SessionStart` hook re-arms the tail monitor after a
   compaction or restart — but **only when a flag file says the bot was actually running**, so
   fresh sessions and unrelated projects are never auto-armed. A `Stop` hook syncs the
   processed-count to the queue length after each turn, so the heartbeat fires only when the
   session is genuinely offline (no double-acks, no manual upkeep).

---

## Quick start

> Tested on macOS (launchd). The scripts are POSIX `sh`/`bash`; the daemon uses the system
> `python3`. Adapt the launchd plists to systemd if you're on Linux.

**1. Open a NEW Claude Code session first.**
This skill instruments *the session it runs in*. Start a fresh Claude Code session in the
directory you want the orchestrator to work from, then ask it to set up the bot (it will read
[`skill/SKILL.md`](skill/SKILL.md)). Doing this in a brand-new session keeps the orchestrator
isolated from your other work.

**2. Create a Telegram bot and get your IDs.**
- In Telegram, message [@BotFather](https://t.me/BotFather), send `/newbot`, and follow the
  prompts. Copy the **bot token** it gives you.
- Send your new bot any message, then open
  `https://api.telegram.org/bot<YOUR_BOT_TOKEN>/getUpdates` in a browser and copy your numeric
  **chat id** from the JSON (`message.chat.id`).

**3. Put the credentials in the config file (and lock it down).**
```bash
mkdir -p "$HOME/.config/cc-orchestrator"
cp config/telegram.conf.example "$HOME/.config/cc-orchestrator/telegram.conf"
# edit the file, replace the placeholders with your real token + chat id
chmod 600 "$HOME/.config/cc-orchestrator/telegram.conf"
```
The config holds `TG_TOKEN=...` and `TG_CHAT_ID=...`. It is `chmod 600`, never committed
(see [`.gitignore`](.gitignore)), and the token is never printed by any script.

**4. Install the scripts and load the poller daemon.**
```bash
# put the helper scripts where the launchd jobs and skill expect them
mkdir -p "$HOME/.cc-orchestrator"
cp skill/scripts/*.sh "$HOME/.cc-orchestrator/"
chmod +x "$HOME/.cc-orchestrator/"*.sh

# install + load the launchd jobs
# IMPORTANT: launchd does NOT expand $HOME inside plists — open each plist and
# replace every $HOME with your absolute home path (run `echo $HOME`) before loading.
cp launchd/com.example.cc-orchestrator.*.plist "$HOME/Library/LaunchAgents/"
launchctl load "$HOME/Library/LaunchAgents/com.example.cc-orchestrator.poller.plist"
launchctl load "$HOME/Library/LaunchAgents/com.example.cc-orchestrator.heartbeat.plist"
```

**5. Arm the monitor.**
Back in your Claude Code session, ask it to arm the orchestrator (per
[`skill/SKILL.md`](skill/SKILL.md)). It will start a persistent monitor on
`tail -n 0 -f <queue>` and `touch` the flag file so the `SessionStart` hook re-arms it across
compaction. Optionally install the `SessionStart` / `Stop` hooks (the skill will **ask first**,
since that self-modifies your Claude Code settings).

Now message your bot from your phone. The session wakes, does the work, and replies.

---

## Security

> **This is single-user, full-trust software BY DESIGN.**

- It gives the agent **full filesystem access on your own machine** so it can actually do the
  work you delegate. It is **not** a multi-tenant bot: there is no sandbox, no per-user quota,
  and no privilege separation. Anyone who can message your bot can, in effect, drive your
  machine through the agent.
- **Run it only on a machine you control and trust, with a bot only you can message.** Treat the
  bot token like a password. When `TG_CHAT_ID` is set, the poller drops inbound messages from any
  other chat id, so only your messages are processed — but anyone who learns the token could still
  message the bot, so keep the token private and don't share the bot.
- The bot **token is stored in a `chmod 600` config file**, is **`.gitignore`'d** so it can
  never be committed, and is **never printed** to logs or stdout by any script (the daemon
  passes it as an argv to a child process, never echoes it).
- Installing the `SessionStart` / `Stop` hooks modifies your Claude Code settings. The skill
  **asks before** doing this.
- If your token is ever exposed, revoke it immediately via @BotFather (`/revoke`) and issue a
  new one.

This design is deliberate: it trades multi-tenant safety for a frictionless "it's my machine,
just do the thing" experience. If that trade-off isn't right for you, use a sandboxed
multi-user bot app instead.

---

## Features

- **No server to deploy.** It's a Claude Code skill plus two small launchd jobs.
- **$0 idle LLM cost** — the premium model is never woken to poll; see [below](#how-it-stays-cheap).
- **Long-running & unattended.** Hand it a task and walk away — it grinds through long, multi-step jobs and reports back (subject to your Claude Code usage limits).
- **One independent bot per session.** Run several orchestrators side by side: give each session its own bot token, its own queue file, and its own launchd labels/paths, and they stay fully isolated — one bot per project, all on the same machine.
- **Delegate-and-forget orchestration.** The session routes and reports; background subagents do
  the heavy lifting. Replies never block on a long job.
- **Full Claude Code power, remotely.** Because it runs *inside* a real Claude Code session, a
  single Telegram message can fan out **parallel subagents**, run multi-step workflows, and use
  any tool — you drive the whole agent, not a fixed command set.
- **Survives context compaction.** Hooks re-arm the monitor and keep state in sync across
  compaction and restart.
- **Attachments.** The poller downloads documents and photos sent to the bot. Voice transcription
  is **bring-your-own**: point `STT_BIN` at a local speech-to-text CLI and voice notes are
  transcribed locally; left unset, they queue as a placeholder.
- **Selective-language frontend (frontend-only localization).** User-facing replies can be in
  **your own language** while the agent's **internal reasoning stays in English**. This is purely
  a presentation choice and is configurable — set your preferred reply language in the skill's
  operating rules; the agent thinks in English and answers in your language.

---

## How it stays cheap

The **cardinal rule**: *never use the premium model to poll or to run "is it alive" health
checks.* Each such check would be a full-context model turn just to run a `pgrep` — pure waste.

- **Idle = $0 in model cost.** The `tail` monitor and the launchd poller run **no model at all**
  (a lightweight process + network, but zero model tokens). While no message is arriving, no
  tokens are spent.
- The **premium model runs only to handle a real message.**
- The **only** model cost while the session is offline is the cheap-model heartbeat, and only
  for messages that are genuinely stale (older than the threshold). When you're online, the
  `Stop` hook keeps the processed-counter current so the heartbeat stays silent.

**Anti-pattern to avoid:** do *not* set up a recurring cron/loop that prompts the premium model
to "check the monitor." That single mistake re-introduces exactly the cost this architecture
eliminates. The tail monitor plus the cheap heartbeat already cover liveness for free.

---

## Configuration

| Setting | Where | Notes |
|---|---|---|
| `TG_TOKEN` | `telegram.conf` | Bot token from @BotFather. `chmod 600`, never committed. |
| `TG_CHAT_ID` | `telegram.conf` | Your chat id — outbound replies go here, and inbound is filtered to it. |
| State directory | scripts | Default `$HOME/.cc-orchestrator`; holds the queue, offset, counters, logs. |
| Queue file | scripts | `<state-dir>/tg_queue.jsonl` — one JSON message per line. |
| Heartbeat interval | `*.heartbeat.plist` | `StartInterval` seconds (default 300 = 5 min). |
| Stale threshold | `heartbeat_worker.sh` | `STALE_SECS` (default 600 = 10 min) before the cheap model acks. |
| Cheap model id | `heartbeat_worker.sh` | The offline-fallback model (e.g. a Haiku-class model). |
| Reply language | `skill/SKILL.md` | Frontend localization — your language out, English reasoning in. |

Paths, launchd **labels** (`com.example.cc-orchestrator.*`), and the state directory are all
yours to rename — just keep them consistent across the scripts and plists.

---

## Troubleshooting

**The bot doesn't react to my messages.**
- Is the poller loaded? `launchctl list | grep cc-orchestrator`. Check
  `<state-dir>/logs/poller.err.log`.
- Is the monitor armed? In the session, list running monitors; you should see a
  `tail -n 0 -f <queue>`. Re-arm it if missing.
- Is the queue growing? `tail -f <state-dir>/tg_queue.jsonl` while you send a test message.

**Messages get acknowledged twice / the heartbeat fires when I'm online.**
- The processed-counter has drifted. The `Stop` hook should set it to the queue line count
  after each turn — make sure that hook is installed. As a one-off fix, set the counter to the
  current queue length: count the lines in the queue and write that number to the
  processed-count file.

**The cheap-model fallback never fires when I'm offline.**
- Check the processed-count file holds a small **line count**, not a giant `update_id`. A wrong
  value silently disables the fallback.
- Confirm the heartbeat job is loaded and its log shows runs every 5 minutes.

**`getUpdates` returns a 409 / "Conflict".**
- Two pollers are running against the same token. Keep **exactly one** poller. Don't also call
  `getUpdates` yourself by hand while the daemon runs.

**The token leaked into a log.**
- It shouldn't (no script prints it). If it did, revoke via @BotFather and rotate. Then check
  which script echoed it.

---

## Requirements

- **macOS** with `launchd` (Linux: port the two plists to systemd units).
- **Claude Code** (this installs as a skill in a Claude Code session).
- **`bash`/`sh`**, `curl`, and the system **`python3`** (the poller uses it for JSON handling).
- **Optional:** a local speech-to-text tool if you want voice-note transcription.

---

## License

[MIT](LICENSE).

---

> This project is an independent, generic tool. It is not affiliated with or endorsed by
> Anthropic or Telegram. "Claude Code" and "Telegram" are trademarks of their respective owners.
