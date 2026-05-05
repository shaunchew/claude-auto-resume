#!/usr/bin/env bash
# UserPromptSubmit hook. Detects /auto-resume and /resume-now (with optional
# message), spawns worker, blocks the prompt — costs 0 tokens.
set -euo pipefail

PAYLOAD="$(cat)"
PROMPT="$(printf '%s' "$PAYLOAD" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("prompt",""),end="")
except: pass' 2>/dev/null || true)"
TRANSCRIPT="$(printf '%s' "$PAYLOAD" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("transcript_path",""),end="")
except: pass' 2>/dev/null || true)"

TRIMMED="$(printf '%s' "$PROMPT" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

# Detect command, extract mode and trailing message. Match either the literal
# slash form (some Claude Code versions hand it to the hook directly) or the
# expanded marker from the .claude/commands/*.md stubs.
MODE=""
REST=""
case "$TRIMMED" in
    "/auto-resume")              MODE="wait"; REST="" ;;
    "/auto-resume "*)            MODE="wait"; REST="${TRIMMED#/auto-resume }" ;;
    "/resume-now")               MODE="now";  REST="" ;;
    "/resume-now "*)             MODE="now";  REST="${TRIMMED#/resume-now }" ;;
    *"__AR_WAIT__"*)             MODE="wait"; REST="${TRIMMED#*__AR_WAIT__}"; REST="${REST# }" ;;
    *"__AR_NOW__"*)              MODE="now";  REST="${TRIMMED#*__AR_NOW__}";  REST="${REST# }" ;;
    *) exit 0 ;;
esac

MSG="${REST:-continue}"

# Capture the controlling TTY of the parent (Claude Code node process).
TTY="$(ps -o tty= -p $PPID 2>/dev/null | tr -d ' ' || true)"
if [ -n "$TTY" ] && [ "$TTY" != "?" ]; then
    TTY="/dev/$TTY"
else
    TTY=""
fi

DIR="$HOME/.claude/auto-resume"
mkdir -p "$DIR"
PIDFILE="$DIR/worker.pid"

# Replace any prior worker
[ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null || true

WORKER="$DIR/scripts/auto-resume-worker.sh"
nohup "$WORKER" "$TRANSCRIPT" "$TTY" "$MODE" "$MSG" </dev/null >>"$DIR/worker.log" 2>&1 &
echo $! > "$PIDFILE"
disown 2>/dev/null || true

if [ "$MODE" = "now" ]; then
    REASON="resume-now armed (pid $(cat "$PIDFILE"), msg: $MSG) — firing immediately"
else
    REASON="auto-resume armed (pid $(cat "$PIDFILE"), msg: $MSG, tty ${TTY:-none})"
fi

printf '{"decision":"block","reason":"%s"}\n' "$REASON"
