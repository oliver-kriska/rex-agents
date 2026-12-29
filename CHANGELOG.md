# Changelog

## v0.5.2 (2026-12-29)

- Fixed: an Antigravity CLI (`agy`) pane that had used a subagent could be saved, and later resumed, with the subagent's conversation instead of the main one.

## v0.5.1 (2026-12-28)

- Fixed: `pr_not_found_hint` in `rex-agents.local.lua` had no effect.
- That hint is now also shown when it is not clear which session made the PR.
- `pr` no longer starts a second copy when the session was resumed elsewhere while the question was open, or is just starting.
- `pr` lets you choose instead of jumping when some Claude session files could not be read.
- Resuming in the old pane publishes the hub name at once and warns about unfinished text there.
- CI now uses mise 2026.12.20 and mise-action 5.7.1.

## v0.5.0 (2026-12-28)

- New: **Agents: Go to PR Session** and `rex-agents pr NUMBER|LINK` show the Claude Code session that made a GitHub pull request. If it is not clear which session that was, you choose from a list. A session that is not running resumes only when you say so, in its old pane if that is free or in a new tab.
- It needs a signed-in `gh`, and [ripgrep](https://github.com/BurntSushi/ripgrep) to be fast with many saved sessions. Reload your Rex config after upgrading to get the palette action.

## v0.4.2 (2026-12-22)

**The watcher could stop saving without telling you.** If removing its own lock failed once, every later save was skipped until the watcher restarted, and Revive would have used old data. This affects v0.4.1 and earlier. After upgrading, run `rex-agents setup` from a Rex pane to restart the watcher with the new code.

- Releasing a lock no longer runs outside commands that can time out. If a release still fails, the watcher logs it, then retries or lets the lock expire after two minutes.
- Two processes can no longer clear the same abandoned lock at once and both go on.
- A watcher that died while taking a lock could leave one that never expired. Such a lock now expires after two minutes, and any unknown files in it are kept in a `.stale-*` directory beside it.
- You get one notification after 10 minutes without a successful save, not counting sleep (`notify = false` turns it off).
- `rex-agents verify` now fails, instead of warning, when sessions are open and the watcher's last save is more than 10 minutes old.
- CI now uses mise 2026.12.15 and mise-action 5.6.2.

## v0.4.1 (2026-12-14)

This patch updates development tools and CI only. The installed extension is identical to v0.4.0. If you're already running v0.4.0, you can skip this upgrade.

- CI now uses mise 2026.12.7 and mise-action 5.6.1. Local checks and CI use ShellCheck 0.12.0, argparse 0.7.2-1, LuaFileSystem 1.9.0-1 and dkjson 2.11-1.
- Lua stays at 5.4.9 because [Luacheck 1.2.0 fails to start on Lua 5.5](https://github.com/lunarmodules/luacheck/issues/140). If you develop rex-agents, run `mise install` and then `mise install --force http:luacheck` to refresh the pinned Lua packages.

## v0.4.0 (2026-12-14)

**Closed a tab by mistake? Press ⌘⇧T.** Rex Undo Close brings back the original processes. Once Undo expires, use **Agents: Reopen Closed Agents** (`rex-agents closed`, `rex-agents reopen KEY`) to continue saved conversations in a new tab. If only one of three agents fails to start, you can retry just that one.

### Sessions and templates

- Save Session as Template shows the tab count. Saving one tab over a whole session asks for confirmation (`--replace` on the CLI) and keeps the previous file as `NAME.json.bak`. Two tabs can each have a `logs` pane with a different command.
- Open Project Template shows when you saved each template. **Continue newest conversations** (`template-open --newest`) picks up later conversations from closed panes in the same project. Both pickers scan once and recheck before launch.
- **Move Tab to Session** (`move-tab`) moves the running programs and scrollback with the tab on Rex 1.0+. It creates the destination session if needed.
- Park warns before stopping a busy Claude turn and keeps the session open if the panes change or it can't confirm that a program exited.

### Agent recovery

- Revive, Park and templates support Antigravity CLI (`agy`) conversations and hub names. Set `agy = false` to opt out. For experimental native recovery, run `rex-agents agy-hook install` and set `agy_native_resume = true`. Hook edits preserve other hooks' JSON types.
- Amp keeps interactive options like `--mode`, `--model`, `--effort` and `--fast`. Set `amp_flags = false` for plain `amp`. Claude keeps `--add-dir` paths with spaces.
- After upgrading from Rex preview.24 or earlier, Revive can bring back Claude panes last seen on the older server if the new server returns an empty record list. Set `revive_pre_native_claude = false` to disable this. **Explain Withheld Programs** shows why Revive skipped a pane without exposing the command.
- Set `native_viewers = { "btop" }` to let Rex detect and restore bare `btop` automatically. `status` shows the native report source and program path when available. Rex handles paste and Enter in one request on supported servers.
- Recovery skips live conversations and tabs Rex still holds for Undo. The watcher keeps the last good command during uncertain reads, retries stale scans and schedules a save when native records change.
- Revive rejects unknown arguments before saving or starting anything and accepts `--only=IDS`. Setup rejects missing server endpoints. Uninstall checks whether the agy hook still needs the managed link.

**After upgrading**, run `rex-agents setup` from a Rex pane and reload Rex config. Setup frees ⌘⇧T if you still have the original managed binding. For custom bindings, set `open = false` yourself. Open Project Template stays in the palette.

## v0.3.0 — 2026-11-30

**Revive now leaves Claude Code to Rex on servers with native program resume.** This applies even when no hook reported a session: a pane that looks empty can still be waiting for Rex to restore Claude. Amp fallback, Claude recovery on older servers, and Park, Continue and Fresh remain available.

- If Claude doesn’t return, run `rex-agents status`. For a withheld pane with a saved resume command, `status` and `revive` print `run it yourself: …` rather than typing into the pane. Scripts can read `resume_command` from `status --json`.
- Text status shows native reports, failed reads and reasons for withholding recovery. Panes with no record and nothing blocked get no extra line. JSON keeps the full native state.
- A session-wide services action checks only its target session. If a service pane reported native resume or its native records can’t be read, the action does not run.

**After `brew upgrade`:** run `rex-agents setup` from a pane on the intended Rex server to restart the watcher, then reload Rex config. No server restart is needed.

Legacy recovery passed end-to-end tests on Rex preview.20 and preview.23; native recovery rules were tested on preview.25. We haven’t verified native owner detection for a real Claude child process relaunched by `/restart`.

## v0.2.2 — 2026-11-25

- The watcher tries to publish each hand-started agent once. A failed try was repeated whenever the agent's pane switched back to it, for example after a long Claude Code tool call, blocking the watcher for up to 3 s each time. Failures are left to the regular saves, and the warning states the real time limit.
- Tested with Rex preview.23.

## v0.2.1 — 2026-11-23

- Publish agents started by hand (typed into a pane) to names.json as soon as the watcher sees them, instead of at its next save 20 s later. Hub clients that wait 12 s for a pane name now get it.

## v0.2.0 — 2026-11-20

Native Rex prompts, launch-time hub name publishing and live config reload.

Upgrading with `hub = true`: launches no longer get a `HUB_NAME=` prefix; hub clients read
names from `names.json` (chief v0.1.0-pre.11 or newer). Set `hub_env = true` to keep the prefix.

- Agents started from inside an agent pane (nested claude/amp, teammates) no longer inherit the pane's hub name; they get chief's folder name (`<folder>-<harness>`). Set `hub_env = true` to keep the old prefix. This applies to newly launched, prefix-free panes; existing or manually supplied environments are unchanged.
- Check published names and live agent PIDs in status/verify when `hub_env` is off; show publication failures as readable warnings in the floating CLI.
- Apply config edits on the next watcher save and palette action without restarting; invalid edits retain the last good config and warn once per bad text.
- Save templates from the current session/tab after the name prompt, rejecting sessions or tabs closed while the prompt was open.
- Protect expired names and labelled-launch locks while their owner is alive; compare PID and process start time before reclaiming them.
- Scan outside `names.lock` and merge concurrent startup publications at commit time, retaining
  newer live names, PIDs and restore commands. Native revive uses the last save without a full scan first.
- Add opt-in `resume_prompt` for hub-enabled Claude conversation restores, a temporary waiter
  recovery request costing one turn per restored session. Never retain the prompt in saved commands.
- Use native Rex prompts for action-launched revive, template selection/mode, park confirmation
  and template names on server preview.21+. Preserve legacy fallbacks; cancellation never starts work.
- Add `revive --only` for explicit selections and remember the last opened template privately.
- Publish agent PIDs to names.json immediately after managed launches, with bounded polling,
  relaunched-child detection and serialization against concurrent saves.
- Cancel revive when Enter is pressed with no selected rows. Make service actions selectable,
  including services-only plans, instead of starting them implicitly.
- Exclude Amp `--execute=…` one-shot jobs from recovery.
- Treat a missing first snapshot as informational while still reporting watcher failures;
  point missing-watcher guidance at `rex-agents setup`.
- Reorganise the README around installation and daily use, with output examples and linked
  references for templates, setup, hub clients and contributor checks.

## v0.1.0 — 2026-11-17

First public release of rex-agents, a macOS Lua extension for Rex.

- Record Claude Code session IDs and supported launch flags, including relaunched children;
  resume Amp threads (or start plain Amp when no thread is found), and preserve non-TUI runner
  and orb-provider arguments after a Rex server restart.
- Restore selected commands with ⌘⇧B and show an opt-out notification when the first
  successful save after a server restart finds panes to bring back.
- Save project layouts as templates, open fresh or continued conversations, park sessions,
  and copy tabs into sessions with commands staged for later startup.
- Configure viewers, labelled programs and per-session service actions. Start labelled
  programs first, check for existing instances by argv or Unix socket, and optionally wait
  for readiness before agents start.
- Inspect all recognised pane kinds with `status` and validate saved state with `verify`.
- Make hub naming opt-in, preserving the version-1 private names.json contract and child PIDs.
- Add Homebrew packaging and shared setup with dry-run, backups, stable opt links and
  uninstall that preserves user settings and state.
- Test on Rex 0.1.0-preview.18 and preview.20; run standalone unit/setup tests and shell,
  Lua, workflow and formula checks in macOS CI.
