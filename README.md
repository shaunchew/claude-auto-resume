# claude-auto-resume

Token-free slash commands for [Claude Code](https://docs.anthropic.com/claude-code) that type into your terminal session for you — without ever calling the API.

```
/auto-resume          → wait for rate limit to clear, then send "continue" + Enter
/auto-resume <msg>    → ...send <msg> + Enter instead
/resume-now           → send "continue" + Enter immediately
/resume-now <msg>     → send <msg> + Enter immediately
```

Both commands cost **zero tokens**. The slash command never reaches the model — it's intercepted locally by a `UserPromptSubmit` hook that blocks the prompt and spawns a detached worker which types into your terminal via tmux or AppleScript.

## Why

When you hit Claude Code's rate limit, you wait, watch the clock, then re-prompt with "continue". `/auto-resume` automates that. `/resume-now` is its sibling for any time you want a quick scripted keystroke into the session (resume early, fire a stock prompt, etc.).

Other approaches you might think of all cost tokens:
- `.claude/commands/*.md` files always send their body to the model
- `/loop` style retries cost tokens per check
- External cron + manual PID lookup costs tokens for each "continue" call

This one doesn't, because the prompt is blocked client-side before the API is called.

## Requirements

| Need | macOS | Linux |
|---|---|---|
| Claude Code | required | required |
| `python3` | usually present | usually present |
| Terminal | iTerm2 **or** Terminal.app **or** tmux | tmux |

The installer checks all of these and tells you exactly what's missing and how to install it.

## Installation

One-liner (recommended):

```bash
curl -fsSL https://raw.githubusercontent.com/shaunchew/claude-auto-resume/main/install.sh | bash
```

Or clone and run locally:

```bash
git clone https://github.com/shaunchew/claude-auto-resume.git
cd claude-auto-resume
./install.sh
```

The installer:
1. Runs preflight checks for missing dependencies
2. Copies scripts to `~/.claude/auto-resume/scripts/`
3. Creates slash command stubs at `~/.claude/commands/{auto-resume,resume-now}.md`
4. Backs up `~/.claude/settings.json` and registers the hook
5. Verifies everything landed correctly

After install: **fully quit and relaunch Claude Code** so it re-scans `~/.claude/commands/` and picks up the new commands. (Just running `/clear` is not enough — slash commands are loaded at startup.)

## First-run permission (macOS only)

The first time the worker types into iTerm2 or Terminal, macOS will pop an Automation permission dialog. Approve it once. To pre-approve:

**System Settings → Privacy & Security → Automation** → grant your terminal app permission to control:
- iTerm2 (if you use it)
- Terminal (if you use it)

If you skip this, the first fire prompts and subsequent fires are silent.

## Usage

Inside a Claude Code session:

```
/auto-resume
```
Arms a worker that waits silently. When the worker sees a rate-limit message in your transcript or terminal pane, it parses the reset time, sleeps until reset + 60 seconds, then types `continue` + Enter.

```
/auto-resume run the failing tests and tell me what broke
```
Same as above but sends your message instead of `continue`.

```
/resume-now
```
Types `continue` + Enter immediately (after a 1-second delay so Claude Code finishes processing the block decision).

```
/resume-now run npm test
```
Types `run npm test` + Enter immediately.

You'll see a confirmation in chat like:
```
auto-resume armed (pid 17153, msg: continue, tty /dev/ttys014)
```

That message comes from the hook itself. **No model call is made.**

### Behaviors worth knowing

- Re-running either command kills any prior worker and arms a new one
- Cancel manually: `kill $(cat ~/.claude/auto-resume/worker.pid)`
- Worker survives parent shell exit (it uses `nohup`) but dies on system reboot
- Each worker captures its own TTY, so multiple Claude sessions don't collide
- Enter is always appended to your message — that's not configurable

## How it works

```
You type /resume-now hello
    ↓
Claude Code recognizes the command (registered via .claude/commands/resume-now.md)
    ↓
The .md body expands to "__AR_NOW__ hello" and submits as a prompt
    ↓
UserPromptSubmit hook fires locally
    ↓
Hook detects the marker, parses mode (now/wait) and message (hello)
    ↓
Hook spawns detached worker with the captured TTY
    ↓
Hook returns {"decision":"block"} → prompt never reaches API → 0 tokens
    ↓
Worker injects "hello\n" via the best available method:
    1. tmux pane matching captured TTY (if running inside tmux)
    2. iTerm2 via osascript (write text)
    3. Terminal.app via osascript (do script ... in tab)
```

## File layout after install

```
~/.claude/
├── settings.json                     # patched to register the hook
├── commands/
│   ├── auto-resume.md                # slash command stub
│   └── resume-now.md                 # slash command stub
└── auto-resume/
    ├── scripts/
    │   ├── auto-resume-hook.sh       # UserPromptSubmit handler
    │   └── auto-resume-worker.sh     # detached injector
    ├── worker.log                    # diagnostic log (tail this if anything's off)
    └── worker.pid                    # currently armed worker (if any)
```

## Troubleshooting

**`Unknown command: /auto-resume`**
Claude Code didn't pick up the command stub. Fully quit and relaunch — slash commands load at startup, not on `/clear`.

**Hook fires but nothing happens in your terminal**
```bash
tail ~/.claude/auto-resume/worker.log
```
- `no injection target available` — TTY wasn't captured. Use a real terminal app (not Warp's AI box, IDE terminals, etc.).
- `fired via Terminal.app` but you saw nothing — AppleScript permission denied. Check Privacy & Security → Automation.
- `fired via tmux` but message went to wrong pane — Should be fixed in this version. Workers match tmux panes by exact TTY now. If you still see this, your tmux pane TTY differs from your shell's `tty` output; report a bug.

**`/resume-now` types into a terminal that isn't focused**
That's expected — AppleScript injects without bringing the window to the front. Cmd-Tab or click into the window to see the message land.

**Worker says "no reset detected within 6h"**
The rate-limit message text didn't match any of the parser's regexes. Inspect the actual message in your transcript and adjust `parse_reset()` in `~/.claude/auto-resume/scripts/auto-resume-worker.sh`.

**Multiple Claude sessions, wrong one fires**
Each `/auto-resume` captures the TTY of the session where it was typed. Re-run it from the session you want.

## Uninstall

```bash
rm -rf ~/.claude/auto-resume
rm -f ~/.claude/commands/auto-resume.md
rm -f ~/.claude/commands/resume-now.md

# Strip hook from settings.json
python3 - <<'PY'
import json, os
p = os.path.expanduser("~/.claude/settings.json")
with open(p) as f: s = json.load(f)
ups = s.get("hooks", {}).get("UserPromptSubmit", [])
ups = [h for h in ups if not any(sh.get("command","").endswith("auto-resume-hook.sh") for sh in h.get("hooks",[]))]
s.setdefault("hooks", {})["UserPromptSubmit"] = ups
with open(p,"w") as f: json.dump(s, f, indent=2)
PY
```

## License

MIT — see LICENSE file. Use freely.
