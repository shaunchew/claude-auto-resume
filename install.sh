#!/usr/bin/env bash
# claude-auto-resume installer.
# Works in two modes:
#   1. Local:  ./install.sh  (run from a cloned repo)
#   2. Remote: curl -fsSL <raw-url>/install.sh | bash
# Idempotent: safe to re-run.
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/shaunchew/claude-auto-resume/main"
DIR="$HOME/.claude/auto-resume"
SETTINGS="$HOME/.claude/settings.json"
COMMANDS_DIR="$HOME/.claude/commands"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
amber() { printf '\033[33m%s\033[0m\n' "$*"; }
bold()  { printf '\033[1m%s\033[0m\n' "$*"; }

# ─── Determine source: local repo or remote download ──────────────────
SRC=""
LOCAL_SRC="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo '')"
if [ -n "$LOCAL_SRC" ] && [ -f "$LOCAL_SRC/scripts/auto-resume-hook.sh" ]; then
    SRC="$LOCAL_SRC"
    MODE="local"
else
    MODE="remote"
fi

bold "→ Preflight checks"
ABORT=0

# ─── python3 (required) ────────────────────────────────────────────────
if command -v python3 >/dev/null 2>&1; then
    green "  ✓ python3 ($(python3 --version 2>&1))"
else
    red   "  ✗ python3 not found"
    if [ "$(uname)" = "Darwin" ]; then
        echo "    install with: brew install python3"
    else
        echo "    install with: sudo apt install python3   (Ubuntu/Debian)"
        echo "                  sudo dnf install python3   (Fedora/RHEL)"
        echo "                  sudo pacman -S python      (Arch)"
    fi
    ABORT=1
fi

# ─── curl (required only in remote mode) ───────────────────────────────
if [ "$MODE" = "remote" ]; then
    if command -v curl >/dev/null 2>&1; then
        green "  ✓ curl"
    else
        red   "  ✗ curl not found (required for remote install)"
        if [ "$(uname)" = "Darwin" ]; then
            echo "    install with: brew install curl"
        else
            echo "    install with: sudo apt install curl   (Ubuntu/Debian)"
        fi
        ABORT=1
    fi
fi

# ─── claude CLI (informational) ────────────────────────────────────────
if command -v claude >/dev/null 2>&1; then
    green "  ✓ claude CLI ($(claude --version 2>/dev/null | head -1 || echo 'installed'))"
else
    amber "  ⚠ 'claude' CLI not found in PATH"
    echo  "    install: https://docs.anthropic.com/claude-code"
    echo  "    (continuing — install will still complete)"
fi

# ─── terminal capability ───────────────────────────────────────────────
HAS_TMUX=false
HAS_ITERM=false
HAS_TERMINAL=false
command -v tmux >/dev/null 2>&1 && HAS_TMUX=true

if [ "$(uname)" = "Darwin" ]; then
    osascript -e 'tell application "iTerm" to get version' >/dev/null 2>&1 && HAS_ITERM=true
    osascript -e 'tell application "Terminal" to get version' >/dev/null 2>&1 && HAS_TERMINAL=true

    if $HAS_ITERM    ; then green "  ✓ iTerm2 detected"; fi
    if $HAS_TERMINAL ; then green "  ✓ Terminal.app detected"; fi
    if $HAS_TMUX     ; then green "  ✓ tmux detected ($(tmux -V))"; fi

    if ! $HAS_ITERM && ! $HAS_TERMINAL && ! $HAS_TMUX; then
        red   "  ✗ no supported terminal found"
        echo  "    install one of:"
        echo  "      - iTerm2:    https://iterm2.com (recommended)"
        echo  "      - tmux:      brew install tmux"
        echo  "      - or use the built-in Terminal.app"
        ABORT=1
    fi
else
    if $HAS_TMUX; then
        green "  ✓ tmux detected ($(tmux -V))"
    else
        red   "  ✗ tmux not found (required on Linux)"
        echo  "    install with: sudo apt install tmux   (Ubuntu/Debian)"
        echo  "                  sudo dnf install tmux   (Fedora/RHEL)"
        echo  "                  sudo pacman -S tmux     (Arch)"
        ABORT=1
    fi
fi

if [ "$ABORT" = "1" ]; then
    echo
    red "Preflight failed — install the missing dependencies above and re-run."
    exit 1
fi

# ─── In remote mode, download scripts to a temp dir ────────────────────
if [ "$MODE" = "remote" ]; then
    echo
    bold "→ Downloading from GitHub"
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    mkdir -p "$TMP/scripts"
    for f in scripts/auto-resume-hook.sh scripts/auto-resume-worker.sh; do
        if curl -fsSL "$REPO_RAW/$f" -o "$TMP/$f"; then
            green "  ✓ $f"
        else
            red   "  ✗ failed to download $f"
            exit 1
        fi
    done
    SRC="$TMP"
fi

# ─── Install ───────────────────────────────────────────────────────────
echo
bold "→ Installing"

mkdir -p "$DIR/scripts" "$COMMANDS_DIR"
cp "$SRC/scripts/auto-resume-hook.sh"   "$DIR/scripts/auto-resume-hook.sh"
cp "$SRC/scripts/auto-resume-worker.sh" "$DIR/scripts/auto-resume-worker.sh"
chmod +x "$DIR/scripts/"*.sh
green "  ✓ scripts copied to $DIR/scripts/"

cat > "$COMMANDS_DIR/auto-resume.md" <<'CMD'
---
description: Arm worker to fire continue (or custom msg) 1min after rate limit clears
argument-hint: [optional message]
---
__AR_WAIT__ $ARGUMENTS
CMD

cat > "$COMMANDS_DIR/resume-now.md" <<'CMD'
---
description: Immediately fire continue (or custom msg) + Enter into the current session
argument-hint: [optional message]
---
__AR_NOW__ $ARGUMENTS
CMD
green "  ✓ slash commands registered at $COMMANDS_DIR/{auto-resume,resume-now}.md"

[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"

python3 - "$SETTINGS" "$DIR/scripts/auto-resume-hook.sh" <<'PY'
import json, sys, shutil, time
p, hook = sys.argv[1], sys.argv[2]
with open(p) as f:
    try: s = json.load(f)
    except json.JSONDecodeError:
        print(f"  ✗ {p} is not valid JSON. Aborting.", file=sys.stderr)
        sys.exit(1)
shutil.copy2(p, f"{p}.bak.{int(time.time())}")
hooks = s.setdefault("hooks", {})
ups = hooks.setdefault("UserPromptSubmit", [])
ups = [h for h in ups if not any(sh.get("command","").endswith("auto-resume-hook.sh") for sh in h.get("hooks",[]))]
ups.append({"hooks":[{"type":"command","command":hook}]})
hooks["UserPromptSubmit"] = ups
with open(p,"w") as f: json.dump(s, f, indent=2)
PY
green "  ✓ hook registered in $SETTINGS (backup saved)"

# ─── Verify ────────────────────────────────────────────────────────────
echo
bold "→ Verifying"

VERIFY_OK=true
[ -x "$DIR/scripts/auto-resume-hook.sh" ]   || { red "  ✗ hook script not executable";   VERIFY_OK=false; }
[ -x "$DIR/scripts/auto-resume-worker.sh" ] || { red "  ✗ worker script not executable"; VERIFY_OK=false; }
[ -f "$COMMANDS_DIR/auto-resume.md" ]       || { red "  ✗ auto-resume.md missing";       VERIFY_OK=false; }
[ -f "$COMMANDS_DIR/resume-now.md" ]        || { red "  ✗ resume-now.md missing";        VERIFY_OK=false; }

HOOK_OK="$(python3 -c "
import json
s = json.load(open('$SETTINGS'))
h = s.get('hooks',{}).get('UserPromptSubmit',[])
ok = any(any(sh.get('command','').endswith('auto-resume-hook.sh') for sh in e.get('hooks',[])) for e in h)
print('yes' if ok else 'no')
")"
[ "$HOOK_OK" = "yes" ] || { red "  ✗ hook not in settings.json"; VERIFY_OK=false; }

if $VERIFY_OK; then
    green "  ✓ all components installed correctly"
else
    red "  installation incomplete — see errors above"
    exit 1
fi

# ─── Done ──────────────────────────────────────────────────────────────
echo
bold "✓ Installed."
echo
echo "Available commands inside Claude Code:"
echo "  /auto-resume [msg]   — arm worker, fire after rate-limit + 90s"
echo "  /resume-now  [msg]   — fire immediately"
echo "  (msg defaults to 'continue'; Enter is always appended)"
echo
amber "IMPORTANT: fully quit and relaunch Claude Code so it picks up the new commands."
if [ "$(uname)" = "Darwin" ] && ! $HAS_TMUX; then
    echo
    echo "On first fire, macOS will prompt for Automation permission to control your terminal."
    echo "Approve once and subsequent fires are silent."
fi
echo
echo "Logs: $DIR/worker.log"
