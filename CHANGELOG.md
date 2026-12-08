# Changelog

## Unreleased

- **Agents: Reopen Closed Agents** (`rex-agents closed`, `reopen`). Lists tabs you closed whose agents still have saved conversations, and reopens one as a new tab with its conversations continuing: in its session when that is open, otherwise in a new session with the old name. A conversation running elsewhere is not offered, and one saved in several closed panes is offered once.
- **Newer conversations than the template.** When a template's pane went on in a newer conversation (same tab, pane label, folder and program, in a tab since closed), the template picker says so and offers **Continue newest conversations** (`template-open --newest`).
- **Agents: Move Tab to Session** (`rex-agents move-tab`) moves a tab with its programs still running to a named session, creating it if needed, through Rex 1.0's `session.transfer_window`. Older servers refuse and no empty session is left.
- Amp keeps its interactive launch options (`--mode`, `--model`, `--effort`, `--fast`, …) when Revive, Park or templates start it again. `amp_flags = false` restores plain `amp`.
- **Experimental agy native resume.** `rex-agents agy-hook install` adds an agy hook that reports the open conversation to Rex; with `agy_native_resume = true` Rex trusts it and restores agy itself after a server restart, and Revive leaves those panes to Rex. Off by default; untrusted reports do not change Revive.
- The template picker's filter field shows "Filter templates".
- **Antigravity CLI (`agy`) support.** The watcher records `agy` panes with the conversation they have open (the `brain/<id>` folder) and their launch flags, and Revive, Park and templates start them again with `agy … --conversation ID`. agy panes get hub names like Claude and Amp, so the hub's `antigravity` harness finds them in `names.json`. Print mode and subcommands are skipped. Set `agy = false` to ignore agy.
- **Claude comes back after upgrading from a server without native resume.** Rex servers before preview.25 recorded nothing for Claude, so after an upgrade Rex had nothing to restore, and Revive withheld every Claude pane anyway. Revive now brings back Claude panes last seen running on such a server, once the new server reads an empty record list for the pane. `panes.json` keeps that server's answer in `native.alive_state`; saves from v0.3.0 are migrated on the first save after the upgrade. `status` marks these panes. Set `revive_pre_native_claude = false` to keep them withheld.
- Park warns about stopping Claude in the close choice itself. If the final check finds a new tiled pane, a changed foreground program or a newly busy Claude conversation, Park keeps the session open.
- The native template picker shows tab counts and saved times. **Agents: Explain Withheld Programs** lists reasons from Bring Back without showing saved commands or starting anything.
- On Rex preview.25+, a change to a native resume record schedules a watcher save using the existing 20-second debounce. Recovery ownership is unchanged.
- If a pane that was running a program when Park saved now shows only a shell, Park keeps the session open unless it can confirm that the program exited, for example when Claude was suspended. A slow or interrupted process check no longer counts as proof that a program exited.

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
