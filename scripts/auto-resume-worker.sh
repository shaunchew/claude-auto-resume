#!/usr/bin/env bash
# Detached worker.
#   mode=wait  → watch for rate-limit reset, sleep until reset+60s, then fire
#   mode=now   → fire immediately
# Message defaults to "continue". Enter keystroke is always appended.
#
# Args: $1=transcript_path  $2=tty  $3=mode (wait|now)  $4=message
set -uo pipefail

DIR="$HOME/.claude/auto-resume"
LOG="$DIR/worker.log"
log() { echo "[$(date -Iseconds)] $*" >> "$LOG"; }
trap 'rm -f "$DIR/worker.pid"' EXIT

TRANSCRIPT="${1:-}"
TTY="${2:-}"
MODE="${3:-wait}"
MSG="${4:-continue}"

[ -f "$TRANSCRIPT" ] || TRANSCRIPT="$(ls -t "$HOME/.claude/projects/"*/*.jsonl 2>/dev/null | head -1)"
log "mode=$MODE msg=$(printf '%q' "$MSG") tty=${TTY:-none} transcript=${TRANSCRIPT:-none}"

# ────────── Resolve injection target ──────────
# Match tmux pane by exact pane_tty. This avoids picking up unrelated tmux
# sessions on the same machine (e.g., from remote dev tools) that happen to
# have a `claude` process inside them.
TMUX_TARGET=""
if [ -n "$TTY" ] && command -v tmux >/dev/null && tmux list-panes -a >/dev/null 2>&1; then
    TMUX_TARGET="$(tmux list-panes -a -F '#{pane_tty} #{session_name}:#{window_index}.#{pane_index}' 2>/dev/null \
                   | awk -v t="$TTY" '$1==t {print $2; exit}')"
fi

if [ -n "$TMUX_TARGET" ]; then
    log "method=tmux target=$TMUX_TARGET (matched by tty=$TTY)"
elif [ "$(uname)" = "Darwin" ] && [ -n "$TTY" ]; then
    log "method=osascript target=$TTY"
else
    log "no injection target available (need tmux pane matching tty, or macOS + tty)"
    exit 1
fi

# ────────── Reset-time parser (only used in wait mode) ──────────
parse_reset() {
python3 -c "$(cat <<'PY'
import sys, re, time, calendar
t = sys.stdin.read()
c = []
for m in re.finditer(r'"(?:resets_at|reset_at|resetAt|resetsAt)"\s*:\s*"?(\d{10})', t):
    c.append(int(m.group(1)))
for m in re.finditer(r'"(?:resets_at|reset_at|resetAt|resetsAt)"\s*:\s*"([^"]+)"', t):
    s = m.group(1).rstrip("Z").split(".")[0][:19]
    try: c.append(int(calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%S"))))
    except: pass
for m in re.finditer(r'retry[_-]?after["\s:]+(\d{1,6})', t, re.I):
    c.append(int(time.time()) + int(m.group(1)))
for m in re.finditer(r'(?:reset|try again|available)[^\n]{0,40}?(\d{1,2})(?::(\d{2}))?\s*([AaPp][Mm])?', t, re.I):
    h, mi, ap = int(m.group(1)), int(m.group(2) or 0), m.group(3)
    if ap and ap.upper() == "PM" and h < 12: h += 12
    if ap and ap.upper() == "AM" and h == 12: h = 0
    if 0 <= h <= 23 and 0 <= mi <= 59:
        lt = time.localtime()
        e = int(time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, h, mi, 0, 0, 0, -1)))
        if e < time.time(): e += 86400
        c.append(e)
now = int(time.time())
fut = [x for x in c if now < x < now + 86400]
if fut: print(min(fut))
PY
)"
}

# ────────── Wait phase (skipped in `now` mode) ──────────
if [ "$MODE" = "wait" ]; then
    [ -f "$TRANSCRIPT" ] || { log "no transcript found, can't watch for reset"; exit 1; }

    capture_buffer() {
        if [ -n "$TMUX_TARGET" ]; then
            tail -n 200 "$TRANSCRIPT" 2>/dev/null
            tmux capture-pane -t "$TMUX_TARGET" -p -S -200 2>/dev/null
        else
            tail -n 400 "$TRANSCRIPT" 2>/dev/null
        fi
    }

    RESET=""
    WAITED=0
    SCRATCH="$DIR/.scratch"
    while [ -z "$RESET" ] && [ "$WAITED" -lt 21600 ]; do
        capture_buffer > "$SCRATCH" 2>/dev/null
        if grep -qiE 'rate.?limit|usage limit|5.?hour limit|weekly limit|try again' "$SCRATCH"; then
            RESET="$(parse_reset < "$SCRATCH")"
            [ -n "$RESET" ] && break
        fi
        sleep 15
        WAITED=$((WAITED + 15))
    done
    rm -f "$SCRATCH"

    [ -n "$RESET" ] || { log "no reset detected within 6h, exiting"; exit 1; }
    log "reset=$RESET ($(date -d "@$RESET" 2>/dev/null || date -r "$RESET" 2>/dev/null))"

    SLEEP=$(( RESET - $(date +%s) + 90 ))
    [ "$SLEEP" -lt 1 ] && SLEEP=1
    log "sleeping ${SLEEP}s (reset + 90s buffer)"
    sleep "$SLEEP"
else
    # `now` mode: small delay so the hook's block decision finishes propagating
    # and Claude Code is back in input-ready state before we type into it.
    sleep 1
fi

# ────────── Fire MSG + Enter ──────────
fire_tmux() {
    tmux send-keys -t "$TMUX_TARGET" "$MSG" Enter
}

fire_iterm() {
    osascript - "$TTY" "$MSG" <<'AS' 2>/dev/null | grep -q ok
on run argv
    set targetTty to item 1 of argv
    set theMsg to item 2 of argv
    tell application "iTerm"
        repeat with w in windows
            repeat with t in tabs of w
                repeat with s in sessions of t
                    try
                        if tty of s is targetTty then
                            tell s to write text theMsg
                            return "ok"
                        end if
                    end try
                end repeat
            end repeat
        end repeat
    end tell
    return "miss"
end run
AS
}

fire_terminal() {
    osascript - "$TTY" "$MSG" <<'AS' 2>/dev/null | grep -q ok
on run argv
    set targetTty to item 1 of argv
    set theMsg to item 2 of argv
    tell application "Terminal"
        repeat with w in windows
            repeat with t in tabs of w
                try
                    if tty of t is targetTty then
                        do script theMsg in t
                        return "ok"
                    end if
                end try
            end repeat
        end repeat
    end tell
    return "miss"
end run
AS
}

# ────────── Fire MSG + Enter, with auto-retry on rate-limit response ──
fire_once() {
    if [ -n "$TMUX_TARGET" ]; then
        fire_tmux && { log "  → injected via tmux"; return 0; }
    fi
    if [ "$(uname)" = "Darwin" ] && [ -n "$TTY" ]; then
        fire_iterm    && { log "  → injected via iTerm2"; return 0; }
        fire_terminal && { log "  → injected via Terminal.app"; return 0; }
    fi
    return 1
}

# Auto-retry loop. After each fire, watch the transcript for new content.
# If a rate-limit response appeared after our fire, parse the new reset
# time and refire. Up to MAX_ATTEMPTS attempts before giving up.
MAX_ATTEMPTS=5
ATTEMPT=1

while [ "$ATTEMPT" -le "$MAX_ATTEMPTS" ]; do
    OFFSET="$(wc -c < "$TRANSCRIPT" 2>/dev/null | tr -d ' ' || echo 0)"
    log "attempt $ATTEMPT/$MAX_ATTEMPTS: firing msg=$(printf '%q' "$MSG")"
    fire_once || { log "FAIL: no injection method succeeded"; exit 1; }

    # Wait for Claude's response to land in the transcript.
    sleep 25

    if [ ! -f "$TRANSCRIPT" ]; then
        log "no transcript to monitor — assuming success"
        exit 0
    fi

    NEW_CONTENT="$(tail -c +$((OFFSET + 1)) "$TRANSCRIPT" 2>/dev/null || echo '')"
    if ! echo "$NEW_CONTENT" | grep -qiE 'hit your limit|rate.?limit|usage limit|5.?hour limit|weekly limit|try again'; then
        log "attempt $ATTEMPT: success — no rate-limit response detected"
        exit 0
    fi

    log "attempt $ATTEMPT: still rate-limited"
    NEW_RESET="$(echo "$NEW_CONTENT" | parse_reset)"
    NOW="$(date +%s)"

    if [ -n "$NEW_RESET" ] && [ "$NEW_RESET" -gt "$NOW" ]; then
        WAIT=$(( NEW_RESET - NOW + 90 ))
        log "  new reset detected, sleeping ${WAIT}s"
    else
        WAIT=120
        log "  no new reset parseable, sleeping ${WAIT}s before retry"
    fi
    sleep "$WAIT"
    ATTEMPT=$((ATTEMPT + 1))
done

log "FAIL: exhausted $MAX_ATTEMPTS attempts, message did not go through"
exit 1
