<p align="center">
  <img src="docs/images/sloth.png" alt="Sloth" width="250">
</p>

# <p align="center">Unlazier</p>

<p align="center">
  <b>English</b> | <a href="README.pt-BR.md">Português (Brasil)</a> | <a href="README.es.md">Español</a>
</p>

AI coding assistants are powerful, but they often cut corners. They guess what you meant instead of asking, write more code than needed, change things you did not ask them to touch, and leave unfinished work behind.

Unlazier is a set of rules that makes these assistants work more carefully. You install it once, and every AI coding tool you use follows the same rules in every project.

- **One install, nine tools:** Claude Code, Codex CLI, Gemini CLI, Devin, Kiro, Cline, OpenCode, Amp, and GitHub Copilot CLI, on Linux, macOS, and Windows.
- **Rules that stay in force:** in every tool that allows it, a short reminder repeats them with each message, so long sessions do not drift. In Claude Code, it comes once per session, and some rules come back at the step they govern.
- **Paced by your usage limits:** the assistant works in parallel when there is room and slows down as your 5-hour and weekly windows fill. In Claude Code, it then waits for the reset on its own and picks the work back up, and hooks enforce each step.
- **Sound alerts:** three beeps when the assistant needs you or finishes its turn.
- **Safe to try:** it adds to your settings instead of replacing them, and the uninstaller removes only what it added.

## Table of Contents

- [What You Get](#what-you-get)
- [Supported Tools](#supported-tools)
- [Install](#install)
- [What Changes on Your Computer](#what-changes-on-your-computer)
- [Usage Limits and Parallel Work](#usage-limits-and-parallel-work)
- [Sound Alerts](#sound-alerts)
- [Uninstall](#uninstall)
- [Upgrading from Version 1](#upgrading-from-version-1)
- [Notes for Each Tool](#notes-for-each-tool)
- [The Rules](#the-rules)
- [Customization](#customization)
- [For Contributors](#for-contributors)
- [License](#license)

## What You Get

Unlazier adds four layers to each tool. Every tool gets the same four layers; only the place where the tool keeps its settings is different.

| Layer | What it does | Why it matters |
|-------|--------------|----------------|
| **1. Rules** | Adds the rules to the tool's rules folder, one small file per rule, or to its global instructions file when the tool has no rules folder. The assistant reads them at the start of every session. | The assistant knows what is expected from the first message. |
| **2. Reminder** | Sends a short summary of the rules again with each of your messages, and the core principles again after the conversation is compacted. Claude Code gets the summary with the first message of a session and after a compaction (it reloads the rule files itself), and one short line with later messages. When the project has its own rules file (`CLAUDE.md`, `AGENTS.md` or `GEMINI.md`), it also names that file and its sections. | In long sessions, instructions from the start lose weight as the conversation grows. The reminder keeps them fresh. |
| **3. Usage** | Adds a line to the reminder saying how much of your 5-hour and weekly usage limits is used, and which usage band applies. | The assistant can run tasks in parallel when there is room, slow down before you hit a limit, and in Claude Code wait for the reset and continue. |
| **4. Alerts** | Plays three short beeps when the assistant asks for your permission, asks you a question, or finishes its turn. | You can look away while it works and come back when it needs you. |

## Supported Tools

| Tool | 1. Rules | 2. Reminder | 3. Usage | 4. Alerts |
|------|:--------:|:-----------:|:--------:|:---------:|
| Claude Code | Yes | Yes | Yes, through the status line | Yes |
| Codex CLI | Yes | Yes (needs one approval, see [notes](#codex-cli)) | Yes, read from Codex's own session log | Yes (same approval) |
| Gemini CLI | Yes | Yes | Not available | Yes |
| Devin Desktop (formerly Windsurf) | Yes | Yes | Not available | Yes |
| Kiro | Yes | Yes | Not available | End of turn only |
| Cline | Yes | Yes on Linux and macOS (needs a setting, see [notes](#cline)) | Not available | Questions and end of turn, on Linux and macOS |
| OpenCode | Yes | Yes | Not available | Yes |
| Amp | Yes | Yes | Not available | End of turn only |
| GitHub Copilot CLI | Yes | Not available | Not available | Yes |

"Not available" or a partial entry always means the tool itself offers no way to do it: Copilot CLI ignores what a prompt hook prints, only Claude Code and Codex expose usage limits in a form a program can read, Kiro and Amp signal only the end of a turn, and Cline signals no permission prompts. Cursor is not supported because it keeps its global rules in its own settings, not in a file.

## Install

### Linux and macOS

Open a terminal and run:

```bash
curl -fsSL https://github.com/fco3lho/unlazier/releases/latest/download/install.sh | bash
```

The reminder and usage layers need **jq**, a small JSON tool. If it is missing, the installer still installs the rules and tells you the exact command to install jq for your system (for example `brew install jq` on macOS or `sudo apt-get install -y jq` on Ubuntu). Install it and run the installer again.

### Windows

Open **PowerShell** and run:

```powershell
irm https://github.com/fco3lho/unlazier/releases/latest/download/install.ps1 | iex
```

Nothing else is needed on Windows.

### Checking the script first

Each release publishes its scripts with a `SHA256SUMS` file. To check a script before it runs, download it together with `SHA256SUMS`, verify it, and run your checked copy:

```bash
# Linux and macOS (if sha256sum is missing, use shasum -a 256)
curl -fsSLO https://github.com/fco3lho/unlazier/releases/latest/download/install.sh
curl -fsSLO https://github.com/fco3lho/unlazier/releases/latest/download/SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS && bash install.sh
```

```powershell
# Windows
$base = 'https://github.com/fco3lho/unlazier/releases/latest/download'
Invoke-WebRequest "$base/install.ps1" -OutFile install.ps1 -UseBasicParsing
Invoke-WebRequest "$base/SHA256SUMS" -OutFile SHA256SUMS -UseBasicParsing
$expected = (Select-String -Path SHA256SUMS -Pattern ' install\.ps1$').Line.Split(' ')[0]
if ((Get-FileHash install.ps1).Hash -eq $expected) { & ([scriptblock]::Create((Get-Content -Raw install.ps1))) } else { Write-Error 'install.ps1 does not match SHA256SUMS' }
```

Options such as `--harness claude` or `--uninstall` go after `bash install.sh` (Windows: `-Harness claude` or `-Uninstall`, right after `)))`).

### Choosing your tools

The installer shows a numbered list of all supported tools and marks with `*` the ones it found on your computer:

```
Choose the tools to install Unlazier for (* = found on this computer):
  1) * Claude Code
  2)   OpenCode
  3) * Codex CLI
  ...
Type numbers separated by spaces, "all", or press Enter for the tools marked with *:
```

Press **Enter** to install for the tools marked with `*`, or type the numbers you want (for example `1 3`).

### Without the menu

To pick tools in the command itself, which is useful for scripts:

```bash
# Linux and macOS, from a downloaded copy of this repository
./install.sh --harness claude,codex

# Linux and macOS, without downloading
curl -fsSL https://github.com/fco3lho/unlazier/releases/latest/download/install.sh | bash -s -- --harness claude,codex
```

```powershell
# Windows
& ([scriptblock]::Create((irm https://github.com/fco3lho/unlazier/releases/latest/download/install.ps1))) -Harness claude,codex
```

Tool names: `claude`, `opencode`, `codex`, `copilot`, `gemini`, `amp`, `kiro`, `cline`, `devin`, or `all`. Add `--yes` (Windows: `-Yes`) to answer "yes" to questions automatically.

After installing, **restart your tools** so they load the changes.

## What Changes on Your Computer

The installer never replaces your own settings and never creates backup copies.

- **Your files stay yours.** Tools that read a rules folder (Claude Code, Devin, Kiro, Cline) get their own files there, all named `unlazier-*.md`, and your instructions file is not touched. The other tools read a single instructions file, so the rules go inside a marked block that starts with `<!-- unlazier:start -->` and ends with `<!-- unlazier:end -->`; anything you wrote outside that block is never touched. Installing again only updates these files and blocks.
- **Settings files are added to, not replaced.** Hooks are added next to the ones you already have. A settings file that cannot be read safely (for example, one with comments) is left unchanged, and the installer tells you.
- **Everything else lives in one folder per tool**, called `unlazier`, next to the tool's own settings.

On Windows, `~` means your user folder (`C:\Users\<you>`).

| Tool | Rules | Reminder and alerts | Folder |
|------|-------|----------|--------|
| Claude Code | `~/.claude/rules/unlazier-*.md` | hooks in `~/.claude/settings.json`; status line if you have none | `~/.claude/unlazier/` |
| Codex CLI | `~/.codex/AGENTS.md` | `~/.codex/hooks.json` | `~/.codex/unlazier/` |
| Gemini CLI | `~/.gemini/GEMINI.md` | hook in `~/.gemini/settings.json` | `~/.gemini/unlazier/` |
| Devin Desktop | `~/.devin/rules/unlazier-*.md` | hook in `~/.config/devin/config.json` (Windows: `%APPDATA%\devin\config.json`) | `~/.devin/unlazier/` |
| Kiro | `~/.kiro/steering/unlazier-*.md` | `~/.kiro/hooks/unlazier.json` and `unlazier-alert.json` | `~/.kiro/unlazier/` |
| Cline | `~/Documents/Cline/Rules/unlazier-*.md` | `UserPromptSubmit`, `PreToolUse`, and `TaskComplete` in `~/Documents/Cline/Hooks/` | `~/Documents/Cline/unlazier/` |
| OpenCode | `~/.config/opencode/AGENTS.md` | `~/.config/opencode/plugins/unlazier.ts` | `~/.config/opencode/unlazier/` |
| Amp | `~/.config/amp/AGENTS.md` | `~/.config/amp/plugins/unlazier.ts` | `~/.config/amp/unlazier/` |
| GitHub Copilot CLI | `~/.copilot/copilot-instructions.md` | `~/.copilot/hooks/unlazier.json` (alerts only) | `~/.copilot/unlazier/` |

If you moved a tool's settings with its own environment variable (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `COPILOT_HOME`, `GEMINI_CLI_HOME`, `KIRO_HOME`), the installer uses that location.

One of the Claude Code hooks is a `PreToolUse` hook that runs before every tool call. It enforces the [project gates](#project-gates) a project declares, and does nothing in a project that has none.

## Usage Limits and Parallel Work

Subscriptions such as Claude and ChatGPT limit how much you can use in a 5-hour window and in a week. Unlazier places each window in one of four bands, and the stricter of the two sets how the assistant works:

| Band | 5-hour window | Weekly window | What the assistant does |
|------|---------------|---------------|-------------------------|
| 1 | up to 70% | up to 90% | Runs as much work in parallel as it can |
| 2 | up to 85% | up to 95% | Starts a new helper agent only while fewer than 2 are running |
| 3 | up to 95% | up to 98% | Works on its own, without helper agents |
| 4 | above 95% | above 98% | Starts nothing new; helper agents still running wrap up at a consistent point and report; then it waits for the reset |

Helper agents started in an earlier band keep running until they finish. Without a usage reading, band 2 applies. In bands 1 to 3, usage is never a reason for the assistant to end its turn.

**Waiting for the reset (Claude Code):** in band 4, the assistant starts the Unlazier waiter in the background and ends its turn. The waiter works out when the full window resets, sleeps once until 3 minutes after that, and then wakes the session, which picks the plan back up. It needs no Claude Code setting (Unlazier does not use `autoContinueAtUsageLimit` or `/rate-limit-options`), but the session must stay open and the computer awake: a suspended computer wakes the session late, and closing the terminal ends the wait. In `claude -p` runs, Claude Code stops background commands after 30 minutes by default, so the wait does not work there. The other tools cannot wake a session, so there the assistant finishes the current step, tells you, and waits for you.

**Enforced, not only asked for (Claude Code):** hooks keep the bands without relying on the assistant's memory.

- A hook on helper agents blocks the ones the band does not allow, counting the ones still running.
- A hook after every tool call, in the assistant and in its helper agents, adds the usage line when the band changes, or when the last one is 10 minutes old or more, and tells helper agents to wrap up in band 4. On most tool calls it prints nothing and costs no tokens.
- In band 1, the same hook adds one line after the assistant launches a helper agent in the background and that leaves exactly one running. The line asks whether there is independent work for another helper agent, or for the session itself, while that one runs. It never blocks.
- A hook at the end of the turn keeps band 4 from ending without the waiter, and holds the turn once when the assistant tries to end it over usage in bands 2 and 3. In bands 1 to 3, it also holds the turn once when helper agents are still running, so the assistant looks for independent work before waiting, and its message then carries the rule "Usage Is Not a Reason to Stop"; the same helper agents never hold it twice. It also forgets the helper agents that Claude Code no longer lists as running, such as one stopped by an API error, which never reports its end.

In Codex CLI, the hook on helper agents blocks them in bands 3 and 4.

When it parallelizes, it prefers, in this order and only between tasks that do not conflict: helper agents for parts of the same task, then different tasks of the same request, then different requests.

**Where the numbers come from:**

- **Claude Code** sends usage only to the status line (the bar at the bottom of the screen). If you have no status line, the installer adds one that shows both windows and saves them for the reminder. It refreshes every minute, not only when you send a message:

    ```
    Session 5h: [██░░░░░░░░] 24% · resets in 2h 2m
    Weekly    : [████░░░░░░] 38% · resets in 3d 11h 30m
    ```

    If you already have your own, it is kept. To feed the reminder, make your status line save the `rate_limits` part of what Claude Code sends it to `~/.claude/state/rate_limits.json`, in this form:

    ```json
    {"captured_at": 1794668291, "five_hour": {"used_percentage": 24, "resets_at": 1794683400}, "seven_day": {"used_percentage": 60, "resets_at": 1794978000}}
    ```

    `captured_at` is the current time in seconds. Usage data is available only on Claude subscription plans, not with an API key. The usage line also follows any tool call that changes the band, or that comes 10 minutes or more after the last usage line, so the assistant sees usage climb during a long turn, inside a band too.
- **Codex CLI** writes usage into its own session log, which the reminder reads. Nothing to set up. The usage line also follows each subagent call.
- **Other tools** do not expose usage, so the reminder says `Usage: unknown`, and band 2 applies.

A reading older than 15 minutes counts as unknown. A window whose reset time has passed counts as 0% until the next reading. Right after a window resets, Claude Code can leave that window out for a moment; the Unlazier status line keeps the window that just reset, which counts as 0%, for up to 15 minutes or until a new reading arrives, so the reading does not turn unknown.

## Sound Alerts

Unlazier plays three short beeps when the assistant needs you: when it asks for permission to do something, when it asks you a question, and when it finishes its turn. You can work on something else and come back when you hear it.

- **Windows and WSL:** the beep comes from Windows.
- **macOS:** the system sound "Tink".
- **Linux:** the desktop's "button pressed" sound, or the terminal bell when there is no sound player.

Some tools signal fewer moments; see the Alerts column in [Supported Tools](#supported-tools).

## Uninstall

Linux and macOS:

```bash
curl -fsSL https://github.com/fco3lho/unlazier/releases/latest/download/uninstall.sh | bash
```

Windows (PowerShell):

```powershell
irm https://github.com/fco3lho/unlazier/releases/latest/download/uninstall.ps1 | iex
```

The uninstaller shows the same menu and removes only what Unlazier added: the `unlazier-*.md` rule files, the marked blocks, its hooks, its plugins, its status line (only if it is the one Unlazier installed), and the `unlazier` folders. A file that becomes empty after the block is removed is deleted. Your own settings, history, and credentials stay.

## Upgrading from Version 1

Version 1 copied its files over your configuration in `~/.claude` and `~/.config/opencode`. When you install version 2, the installer looks for those old files, lists them, and asks before removing them. Old rule and skill files are offered for removal only if they are exactly as version 1 left them; a file you edited is kept.

The old `~/.claude/CLAUDE.md` (or `~/.config/opencode/AGENTS.md`) is recognized only while it is exactly the file version 1 wrote. If you added your own notes to it, the installer does not offer to remove it: version 1 replaced that whole file, so move your notes to another file and delete the old rules yourself.

Version 2.0 was called Unlazier AI and used `unlazier-ai` in its file and folder names. Installing again removes those and writes the new `unlazier` names in their place.

> **Do not run the version 1 uninstaller.** It deleted the entire `~/.claude` and `~/.config/opencode` folders, including your settings and credentials. The version 2 uninstaller removes only what Unlazier added.

## Notes for Each Tool

### Claude Code

The rules go to `~/.claude/rules/` rather than `~/.claude/CLAUDE.md`: Anthropic recommends keeping each CLAUDE.md under 200 lines, and each rule file counts as a separate, short file. Rules in that folder load at the start of every session, like CLAUDE.md. Version 2.0 put the rules in a block inside CLAUDE.md; installing again moves them and removes that block.

Claude Code asks you to trust a folder before running hooks in it; the reminder starts working after you accept. Usage data needs a Claude subscription and a status line (see [Usage Limits](#usage-limits-and-parallel-work)).

The reminder comes with the first message of a session and again after a compaction. Later messages, and the results that helper agents hand back, which Claude Code also treats as messages, get one line that points to the rules, plus the usage line. In long sessions, repeating the summary with every message added a steady cost to the context. The other tools still get the reminder with every message.

Some rules also arrive with the step they govern, each at most once per turn:

- "Delegate by Criteria", together with the usage line, after the first helper agent call of a turn.
- The "Commit Messages" section after a `git commit` command. It arrives with the command's result, so it serves to check and correct the commit, not to prevent it.
- "Usage Is Not a Reason to Stop" when the hook at the end of the turn holds it while helper agents run.

The hook reads the text from the installed rule files at that moment.

A project can also declare rules that a hook enforces; see [Project Gates](#project-gates).

### Codex CLI

Codex runs a new hook only after you approve it. Open Codex, type `/hooks`, and approve the Unlazier hooks once. If a file named `AGENTS.override.md` exists in `~/.codex`, Codex ignores `AGENTS.md`, and the installer warns you. Codex reads at most 32 KiB of instructions in total by default; the Unlazier rules use about 18 KiB, so very long project instructions may be cut. You can raise the limit with `project_doc_max_bytes` in `~/.codex/config.toml`.

### Gemini CLI

Gemini sends its instructions file again with every message, so it needs no extra step after compaction. Google replaced Gemini CLI with Antigravity CLI for free and Google One users on June 18, 2026; Antigravity CLI is not supported yet.

### Devin Desktop (formerly Windsurf)

Devin limits each rules file to 12,000 characters; every Unlazier rule file is far below that. Devin also runs the hooks it finds in `~/.claude/settings.json`; turning that off would also turn off your Claude Code rules inside Devin, so Unlazier leaves it as is. With both tools installed, you may hear the end-of-turn beep twice in Devin. Devin documents no way to add text after compaction, so only the per-message reminder is used.

### Kiro

The reminder after compaction needs Kiro CLI 3.1.0 or later. Kiro offers no event for permission prompts or questions, so it beeps only at the end of a turn.

### Cline

Hooks are off by default. Turn on **Enable Hooks** in Cline's Feature Settings. Cline supports hooks only on Linux and macOS, so on Windows Cline gets the rules without the reminder and alerts. Cline does not signal permission prompts to hooks, so it beeps for questions and at the end of a task.

### OpenCode

The plugin works with OpenCode 1.18.29 or later, including version 2. OpenCode reloads its instruction files after compaction on its own. Once `~/.config/opencode/AGENTS.md` exists, OpenCode stops reading `~/.claude/CLAUDE.md` as a fallback; the installer warns you when this applies.

### Amp

The plugin loads in new threads. In a running thread, reload plugins with `Ctrl+O`, then `plugins: reload`. Amp offers no event for permission prompts or questions, so it beeps only at the end of a turn.

### GitHub Copilot CLI

Copilot ignores what a prompt hook prints, so it gets the rules and alerts without the reminder. The VS Code Copilot extension can also read `~/.claude/CLAUDE.md` when its `chat.useClaudeMdFile` setting is on, which would load the rules twice if you use both.

## The Rules

The principles in [`AGENTS.md`](AGENTS.md) shape how the assistant works:

1. **Think Before Coding**: state assumptions, ask when something is unclear (one question at a time, with a recommended answer; independent decisions can go together when you ask for it).
2. **Simplicity First**: the smallest change that solves the problem, without speculative abstractions.
3. **Surgical Changes**: touch only what the request needs and match the existing style.
4. **Goal-Driven Execution**: define how success is checked, and verify before reporting done.
5. **Commit Messages**: follow the Conventional Commits format.
6. **Communication Brevity**: short, direct answers without filler.

> **Attribution:** The first four principles come from [Andrej Karpathy's observations](https://x.com/karpathy/status/2015883857489522876) on LLM coding pitfalls, popularized by the [andrej-karpathy-skills](https://github.com/multica-ai/andrej-karpathy-skills) repository.

The topic rules in [`rules/`](rules/) add detail, each with a bad and a good example:

| Rule | Focus |
|------|-------|
| [`structure.md`](rules/structure.md) | Readable code, one job per function, small functions |
| [`correctness.md`](rules/correctness.md) | Error handling, edge cases, security |
| [`style.md`](rules/style.md) | Formatting, consistency, professional tone |
| [`completeness.md`](rules/completeness.md) | No placeholders, dead code, or debug leftovers |
| [`performance.md`](rules/performance.md) | Avoiding wasteful queries and computation |
| [`testability.md`](rules/testability.md) | Code that is easy to test, tests that check behavior |
| [`async.md`](rules/async.md) | Handling asynchronous work and cleanup |
| [`naming.md`](rules/naming.md) | Clear names that follow each language's conventions |
| [`documentation.md`](rules/documentation.md) | Comments that explain why, plus run instructions |
| [`parallelism.md`](rules/parallelism.md) | Pacing parallel work by usage limits, and what to delegate |

The reminder is in [`reminder.md`](reminder.md).

## Customization

- **Your own global rules:** write them in your tool's instructions file (for example `~/.claude/CLAUDE.md`), outside any Unlazier block, or in your own files in the rules folder with names that do not start with `unlazier`. They survive updates and uninstalls.
- **Changing the Unlazier rules:** edit the files in a copy of this repository and run `./install.sh` (or `.\install.ps1`) from that copy. Edits made directly to the installed `unlazier-*.md` files or inside the installed block are replaced on the next install.
- **Project rules:** each tool also reads instructions from your project folder (for example `AGENTS.md` or `CLAUDE.md`); those apply on top of the global rules.

### Project Gates

In Claude Code, a project can declare rules that a hook enforces. They go in `.unlazier/gates.json` at the root of the project. Unlazier's hook before every tool call denies a call that matches a gate and tells the assistant why. Gates apply to the assistant and to its helper agents.

```json
{
  "gates": [
    {"tool": "Bash", "command_matches": "^(cat|sed|head|tail) ", "paths": ["src/**"],
     "deny": "Read files under src/ with the Read tool."},
    {"tool": "Bash", "command_matches": "gh pr create", "requires_skill": "review",
     "deny": "Run the review skill for this branch before opening the pull request."}
  ]
}
```

Here, the first gate denies a `cat`, `sed`, `head`, or `tail` command that names a file under `src/`, and the second denies `gh pr create` until the `review` skill was invoked in the session.

| Field | Required | What it means |
|-------|:--------:|---------------|
| `tool` | Yes | The exact name of the tool. |
| `deny` | Yes | The message the assistant gets when the gate denies a call. |
| `command_matches` | No | A regular expression tested against the command of the call. |
| `paths` | No | Glob patterns relative to the project root: `**` crosses folders, `*` and `?` do not. They are matched against the file of a file tool, or against each word of a command. |
| `requires_skill` | No | The name of a skill. The gate stops denying once that skill was invoked in the session through the Skill tool; `plugin:skill` satisfies `skill`. |

A gate denies a call when the tool matches, every condition the gate has matches, and its required skill was not invoked. The first gate that denies wins.

Limits:

- The file is read up to 64 KB and 50 gates. The message is cut to 300 characters, and control characters are removed from it.
- A missing or invalid file, or an invalid gate, never blocks anything.
- Regular expressions follow jq (Oniguruma) on Linux and macOS and .NET on Windows, so stay within what the two have in common.
- A skill started by typing its slash command is not seen.
- The gates file is repository content that can deny tool calls and speak to the assistant. Review it as you would a `CLAUDE.md` in a repository you do not trust.

## For Contributors

Repository layout:

| Path | Purpose |
|------|---------|
| `AGENTS.md`, `rules/` | The rules (layer 1). `CLAUDE.md` links to `AGENTS.md`. |
| `reminder.md` | The short reminder (layer 2). |
| `hooks/inject.sh`, `hooks/inject.ps1` | Prints the reminder and the usage line (layers 2 and 3) in the format each tool expects; in Claude Code and Codex CLI, also blocks helper agents the usage band does not allow, and in Claude Code keeps the band hooks and runs the waiter. |
| `hooks/alert.sh`, `hooks/alert.ps1` | Plays the alert beeps (layer 4). |
| `statusline/` | Claude Code status line that saves usage for the reminder. |
| `plugins/` | OpenCode and Amp plugins, which call the same hook script. |
| `install.sh`, `install.ps1` | Installers; each tool is an adapter in one table. `uninstall.*` call them in uninstall mode. |
| `scripts/` | `build-release-assets.sh` pins the installers and uninstallers to a release tag and writes `SHA256SUMS`; `.github/workflows/release.yml` runs it and uploads the result when a release is published. `measure-parallelism.sh --since <date> [--until <date>]` totals, from the Claude Code transcripts, the work the assistant ran in band 1 and how much of it ran in parallel; run it for the periods before and after a change to compare them. |
| `tests/` | Installer, hook, release asset, and measurement tests; `tests/fixtures/v1/` holds version 1 files for the upgrade tests. |

Run the tests:

```bash
bash tests/install_test.sh        # Linux and macOS, needs jq
bash tests/release_assets_test.sh # Linux and macOS
bash tests/measure_parallelism_test.sh # Linux and macOS, needs jq
```

```powershell
./tests/install_test.ps1          # Windows PowerShell 5.1 or PowerShell 7
```

The tests use a temporary home folder and never touch your real configuration. GitHub Actions runs them on Ubuntu, macOS, and Windows, plus `shellcheck` on the shell scripts.

This README is the official version. [`README.pt-BR.md`](README.pt-BR.md) and [`README.es.md`](README.es.md) are translations of it; when you change this file, update them in the same change.

## License

MIT
