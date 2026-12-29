# rex-agents

Park Claude Code, Amp and Antigravity CLI (`agy`) projects in [Rex](https://www.superlogical.com/rex/), then reopen their layouts and conversations. After a server restart, press **⌘⇧B** to recover programs not handled by Rex's native resume support.

Rex restores sessions, tabs, splits, pane labels and working directories. Newer Rex servers also restore supported programs through native resume hooks and trust rules. rex-agents keeps **Amp and agy fallback and project parking**: save a project's layout and conversations, close the session, and reopen it later. Older Rex servers still use the extension to recover Claude Code.

Runs as a Lua extension inside Rex. No hub, Python, Node or separate Lua installation required.

https://github.com/user-attachments/assets/59f85a04-6293-4381-8673-1e98ec55dafc

*Reopen a parked project with its tabs, panes and Claude conversation, then park it again.*

## Concepts

- **Revive / picker:** restore saved programs in their original panes; the picker lets you choose which.
- **Park / template:** save a session as a reusable layout with commands, then optionally close it.
- **Watcher:** a macOS launchd background job that saves at startup, every two minutes, and shortly after pane changes. It never types.
- **Labelled programs:** opt-in fixed commands matched by pane label and working directory.
- **Services:** opt-in pane labels whose restart is delegated to your Rex action.
- **Viewers:** opt-in programs restarted with their recorded arguments, without conversation discovery.
- **Hub:** optional names for agents that communicate through a message hub. Off by default.

## Requirements

- macOS and Rex **0.1.0-preview.18 or newer**; legacy recovery tested on preview.18 (API 13), preview.20 (API 16), preview.21 (API 18) and preview.23 (API 19). Native coexistence tested on preview.25 (API 24).
- Native prompts need **Rex server preview.21+** and a compatible connected app. Older servers use floating terminal pickers.
- **fzf** for terminal/fallback pickers; Homebrew installs it with rex-agents. Clone users: `brew install fzf`.
- Claude Code, Amp and/or the Antigravity CLI (`agy`) installed and available to your shell for agent recovery.
- macOS tools `ps`, `lsof`, `osascript`, `/usr/bin/sqlite3` and `/usr/bin/nc` (normally already present).

This README describes `main`. Homebrew installs the version pinned in the [tap formula](Formula/rex-agents.rb). See the [changelog](CHANGELOG.md) for changes by version.

## Native resume and fallback

On native-capable Rex servers, **Claude restart recovery belongs to Rex**. Configure its [program resume support](https://www.superlogical.com/rex/docs/build/program-resume). `rex-agents status` shows native reports, read failures, and why recovery was withheld. Ordinary panes with no record have no extra line. `status --json` keeps the full native state and saved observations. An older server without the records method is `unsupported` and keeps legacy recovery.

An empty record list does **not** prove that a hook is missing or that native startup finished. Rex can also return an empty list after declining a restore. Ordinary Revive therefore excludes Claude on native-capable servers, including no-hook Claude; `--only` cannot override this. Previously native-reporting panes remain excluded after a server downgrade. There is no timed or force-rescue option: during slow shell startup, recovery commands can otherwise land in the native-restored agent's input box.

One case is different: an upgrade from a server without native resume (preview.24 or older). That server recorded nothing for its Claude panes, so the new server has nothing to restore. Revive brings back Claude panes last seen running there, once the new server reads an empty record list for the pane; `status` marks them "last ran on a Rex server without native resume". An unreadable list or any reported record still withholds the pane. Set `revive_pre_native_claude = false` to withhold these as well.

If Claude does not return, `rex-agents status` and `rex-agents revive` print the saved command for each withheld pane (`run it yourself: cd … && claude --resume …`); paste it into the pane if you want that conversation back. They never type it. Also check Rex's resume configuration and server logs. For deliberate reopening, use a template saved while the conversation was running. Do not assume a post-restart empty shell still contains enough information to capture that conversation into a new template. Amp's non-reporting configuration continues to use explicit Revive.

An observed native report also excludes configured viewers or labelled programs from Revive. If a configured service pane reports native recovery, the extension blocks the whole session's services action, because that action may touch other panes too. `status` shows the report source and program path when available. An `unmatched` record has no confirmed process owner, so Revive withholds that pane too.

**Park, Open Project Template, Continue and Fresh are unchanged.** They create new panes from commands you explicitly saved; they do not execute commands imported from native reports. Native observations contain metadata only, never a copy of the reported command.

The watcher still publishes hub names and new process IDs after native restart. Rex does not apply the extension's `HUB_NAME` injection or `resume_prompt` rejoin text; those remain features of extension-launched recovery and templates. Native trust rules for viewers and agy are opt-in.

## Install

### Homebrew

Run these in a **Rex terminal pane**:

```sh
brew tap oliver-kriska/rex-agents https://github.com/oliver-kriska/rex-agents
brew install oliver-kriska/rex-agents/rex-agents
rex-agents setup --dry-run
rex-agents setup
rex --autostart=false -S "$REX_SERVER" config reload
```

If Homebrew refuses an untrusted tap, run `brew trust oliver-kriska/rex-agents`, then retry the install. Older Homebrew versions may not have `brew trust`.

Setup prints its plan before making changes. You should see this final line:

```text
Setup finished. Reload Rex config to activate the keys; ⌘⇧B brings back saved panes.
```

It links the extension, adds its actions to `init.lua`, and loads the **watcher** (launchd job `com.rex-agents.watch`). Its first save may not exist yet; run `rex-agents save` once a session is open. [Full setup details](#setup-internals-and-uninstall).

**What is ENDPOINT?** Run `echo "$REX_SERVER"` in a pane on the intended Rex server. That value identifies the server. Outside Rex, use `rex-agents setup --server ENDPOINT` with that value; use it with `-S` for the reload command too.

### From a clone

```sh
git clone https://github.com/oliver-kriska/rex-agents.git
cd rex-agents
./install.sh --dry-run
./install.sh
export PATH="$HOME/.config/rex/bin:$PATH"
rex --autostart=false -S "$REX_SERVER" config reload
```

Put that PATH line in your shell startup file too. Setup does not change PATH, and Rex does not automatically add this directory. Keep the checkout: the installed files link to it. Outside Rex, pass `--server ENDPOINT` to `install.sh`.

## Quick start

1. Install, reload config, and run Claude Code, Amp or `agy` normally in a tiled pane.
2. Run `rex-agents save`, then `rex-agents status` and `rex-agents verify`.
3. After a Rex server restart, let Rex restore native-supported programs. Run `rex-agents status` if a pane stays empty.
4. Press **⌘⇧B** for eligible fallback programs. All offered rows start selected; toggle the programs you want, then **⌘Return** confirms the native picker. **Esc** cancels.
5. Results appear briefly in a floating pane. In the terminal fallback, **Tab** toggles, **Enter** confirms, and any key dismisses results.

For one recognised agent, output looks like this (captured on a private test server with a fake agent; save age varies):

```text
$ rex-agents save
saved 1 panes
$ rex-agents status
SESSION            TAB            PANE         KIND       STATE
Demo               Work           shell        claude     running

last save 0 s ago
$ rex-agents verify
1 entries, 1 live agents, last save 0 s ago
ok
```

A normal installation also shows watcher health: `watcher: running (pid N)` in status and `watcher com.rex-agents.watch running, pid N` in verify. The isolated example disables launchd inspection, so it omits those lines.

## Daily use

### Bring programs back after a restart

**⌘⇧B** lists eligible programs from the last watcher save, with their session, pane/tab, directory and kind. It rechecks each selected pane before typing. Confirming an empty selection does nothing. Services have one selectable **whole-session action** each, not per-pane control. Older servers, unavailable clients and failed prompts fall back to the floating fzf picker, which saves first; cancellation and timeout never open a fallback.

Use `rex-agents revive --dry-run` to inspect the plan, or `revive --pick` for fzf in your terminal. **Plain `revive` starts all eligible commands without asking.** `revive --only ID,ID` selects only those block IDs; `services:SESSION_ID` explicitly selects a whole-session service action. [Picker/output details](docs/advanced.md#picker-output).

After a server restart, the watcher can send **“N panes can be brought back — press ⌘⇧B”** once. Set `notify = false` to disable it. Starting shells and labelled programs running elsewhere may be excluded; the count is a plan, not a promise. First install is not a restart.

### Park a project, then continue it later

1. In a project session named **Demo**, use the palette action **Agents: Park Session (close, reopen later)**.
2. **Keep open** saves without closing. If Claude is working, the other choice is **Stop Claude turn and close**. The CLI asks `[y/N]`. Both recheck before closing: if a new pane, foreground program or busy Claude conversation appeared, the session stays open. Run Park again to save and confirm the new state.
3. Later, choose **Agents: Open Project Template** in the palette, select `demo`, then **Continue conversations**. The native picker shows the tab count and saved time. The terminal fallback combines template and mode in one list.
4. Switch to the new session with Rex's **⌘K**. Tabs, splits and directories return, and agents with saved resume commands continue their conversations.

If a pane of the template went on in a newer conversation after the template was saved (same project, tab, pane label, folder and program, in a tab you have since closed), the picker offers **Continue newest conversations** first. Ambiguous matches keep the original conversation.

Choose **Fresh agents** instead to start new conversations. Without a saved resume command, “Continue” uses the fresh command too; fzf omits its “continue” row in that case. The last successfully opened template comes first. Opening creates a session but does not select it in the app, and refuses a duplicate session name.

**Save Session as Template** shows the tab count and saves all tiled layouts. **Save Tab as Template** saves only the current tab. Both suggest a name; older servers use the default immediately. An explicit `name` action argument skips the name prompt. Filenames use lowercase slugs in `~/.config/rex/templates/`.

Saving fewer tabs, switching between tab and session scope, or using a different name that maps to the same file requires confirmation. Without a native prompt, choose another name or pass `--replace` to `template-save` or `park`. Each overwrite keeps the previous version as `NAME.json.bak`. [Template JSON, held commands and copying tabs](docs/advanced.md#templates-and-copying-tabs).

### Reopen a tab you closed

For a recent close, use **Rex Undo Close (⌘⇧T)** first. It restores the original running programs. Setup frees this shortcut on new installs and migrates the unchanged previous managed binding on rerun. If you have custom bindings, set `open = false` yourself and reload Rex config.

After Undo expires, **Agents: Reopen Closed Agents** lists saved conversations by tab, newest first (kept for `keep_missing`, a week by default). It starts them in a new tab in the old session, creating the session if needed. Reopen and Continue newest skip conversations still running or held for Undo. Older saves without process IDs wait ten minutes after the watcher first sees the tab missing.

From a terminal, run `rex-agents closed` and `rex-agents reopen KEY`. If only some commands start, run `closed` again for the remaining entries and their current keys.

**Agents: Move Tab to Session** moves the current tab, with its programs still running, to a session you name, creating it if needed (Rex 1.0+).

### Inspect what can be restored

Use **Agents: Explain Withheld Programs** to see why Bring Back withheld a pane or a whole-session services action. Choosing a row only dismisses the list. Saved commands and recovery IDs aren't shown; run `rex-agents status` in your terminal for those details.

`status` covers recognised and saved panes, not every program on your machine. It includes missing panes and reasons an agent cannot resume. `verify` checks saved state and watcher health; `verify --against FILE` compares with an earlier `panes.json`.

| KIND in status | Recovery |
| --- | --- |
| `claude` | Supported launch flags plus the saved Claude session ID; unavailable without an ID. |
| `amp` | Continue the discovered thread; otherwise start a new thread. |
| `amp-runner` | Restart `amp --no-tui …` with its recorded arguments. |
| `amp-orb` | Restart `amp orb provider …`; no generated hub name. |
| `agy` | Antigravity CLI: its flags plus `--conversation ID` for the open conversation; otherwise start a new one. |
| `labelled` | Use the current configured command for that pane label. |
| `services` | Run your action once per selected Rex session. |
| Viewer basename, e.g. `btop` | Replay its saved arguments using PATH. |

Amp one-shot `-x` / `--execute` jobs and agy print mode (`-p` / `--print`) and subcommands are excluded (`--execute=…` also on `main`). Codex has no built-in conversation recovery. [Recognition limits and status states](docs/advanced.md#recognition-and-status).

### Keys, palette actions and CLI

| Default key | Palette action | Internal action name |
| --- | --- | --- |
| ⌘⇧B | Agents: Bring Back After Restart | `revive_agents` |
| None | Agents: Explain Withheld Programs | `explain_withheld` |
| None | Agents: Open Project Template | `open_project` |
| None | Agents: Save Session as Template | `save_session_template` |
| None | Agents: Save Tab as Template | `save_tab_template` |
| None | Agents: Park Session (close, reopen later) | `park_session` |
| None | Agents: Reopen Closed Agents | `reopen_closed` |
| None | Agents: Move Tab to Session | `move_tab` |
| None | Agents: Go to PR Session | `go_to_pr_session` |

To rebind, first remove the two `rex-agents:begin` / `rex-agents:end` marker comments from the setup-added block in `~/.config/rex/init.lua`, keeping its require line. Then edit it, for example:

```lua
require("rex-agents.actions"){ keys = { revive = "cmd+shift+r", open = false } }
```

`false` disables only that binding, not the action. Reload config afterward. `rex --autostart=false -S "$REX_SERVER" keymap` lists config bindings; check duplicate keys and your app's shortcut settings too. Without a client request it cannot show every client-side clash. [Action options](docs/advanced.md#action-options).

**Server targeting:** the CLI pins `REX_SERVER` with `-S`; `REX_AGENTS_SERVER` overrides it. With neither set, commands target Rex's **default server**. Outside Rex, explicitly set `REX_AGENTS_SERVER=ENDPOINT`. Even `--help` needs a reachable server; `setup --help` does not.

| `rex-agents` command | Effect |
| --- | --- |
| `setup [--dry-run] [--force] [--server ENDPOINT]` | Install integration; see setup rules below. |
| `setup --uninstall [--dry-run]` | Remove integration, retain user settings/state. |
| `save` | Record recognised tiled panes now. |
| `revive [--pick\|--dry-run\|--only IDS] [--save-first] [--pause]` | Restore selected commands; `--pause` waits for a key afterward. |
| `status [--json]` | Pane states, reasons, watcher health and warnings. |
| `verify [--against FILE]` | Check state; errors cause failure, warnings do not. |
| `template-list` | List template filename slugs. |
| `template-save SESSION_ID [NAME] [--window WINDOW_ID] [--replace]` | Save a session or one tab. `--replace` approves a conflicting overwrite. |
| `template-open [NAME\|--pick] [--fresh\|--newest]` | Open a template; no name opens the picker. `--newest` continues conversations its panes went on to after it was saved. |
| `park SESSION_ID [NAME] [--replace]` | Save, then ask to close. `--replace` only approves the overwrite. |
| `closed [--json]` | Agents whose tab was closed, with saved conversations, by session and tab. |
| `reopen [KEY\|--pick]` | Reopen one closed tab's agents as a new tab. |
| `pr NUMBER\|LINK [--session ID] [--reopen\|--old-pane] [--client CLIENT_ID]` | Go to the Claude session that made a GitHub PR; see below. |
| `move-tab SESSION_ID WINDOW_ID NAME` | Move a tab, programs still running, to session NAME (made if needed). Rex 1.0+. |
| `agy-hook [install\|uninstall\|status]` | The optional agy hook for Rex native resume; see `agy_native_resume`. |
| `tab-to-session SESSION_ID WINDOW_ID NAME` | Copy a tab and stage commands; leave the original open. |
| `start-pending NAME` | Start staged commands; keep failed entries for retry. |
| `--help` | CLI usage. |

For **Rex** IDs, run `rex --autostart=false -S "$REX_SERVER" ls --json`, then `rex --autostart=false -S "$REX_SERVER" window ls -s SESSION_ID --json`. Read `.sessions[].session_id` and `.windows[].window_id`. A Rex “window” is a tab; these are not Claude conversation IDs or macOS window IDs.

### Go to the session that made a PR

Give **Agents: Go to PR Session** a number (`123`, `#123`) or a GitHub pull request link, with anything after the number. In a terminal, use `rex-agents pr 123` or `rex-agents pr '#123'` (quoted). It shows the tab of the Claude Code session that most likely made the PR.

- Claude Code also records PRs that a session only looked at. The likely maker is the one session that first mentions the PR from 30 seconds before to a minute after its creation, which `gh` looks up. Without exactly one such session, without `gh`, or when some session files cannot be read, you get the list and choose.
- A number used in several repositories asks which one; a link is exact.
- The list says where each session is. One that runs in a pane is shown at once. For one that does not run, you choose: resume it in a new tab, or in its old pane if rex-agents still remembers that pane and it is an empty shell. It forgets the pane about two minutes after you quit Claude yourself. A pane that runs something else is never typed into; clear unfinished text in an empty shell first.
- A new tab opens in the conversation's last known Rex session if that is still open, otherwise in the current one.
- Without a terminal to ask in (a script or an agent), `pr` prints the list instead. Use `--session` with a Claude session ID from the list, then `--reopen` for a new tab or `--old-pane`.
- From a terminal, the Rex app switches only when exactly one is connected, or when you name it with `--client`. Otherwise the tab is selected and you open the session yourself.
- Claude Code only. [ripgrep](https://github.com/BurntSushi/ripgrep) keeps it fast with many saved sessions.

## Optional features

Edit `~/.config/rex/rex-agents.local.lua`, a Lua file returning a table. [Example config](examples/rex-agents.local.lua). Rerun setup to restart the watcher after editing settings, and reload Rex config for already-loaded actions.

### Labelled programs

Use a fixed command for a specifically named pane. An ordinary pane label alone does **not** enable this feature.

```lua
return {
  labelled = {
    worker = { cwd_suffix = "/my-app", cmd = { "/usr/local/bin/my-worker", "start" },
      running = { socket = "~/Library/Application Support/my-worker/worker.sock" }, ready = true },
  },
}
```

`worker` must be the pane label. Without `running.socket`, duplicate detection matches a machine-wide argv prefix; wrappers need the socket check. The socket must accept a connection, not just exist. `ready = true` waits up to 30 s after launch; a timeout warns and continues. Labelled commands start before selected services, then agents/viewers. These are best-effort guards, not singleton enforcement. [Running/readiness details](docs/advanced.md#labelled-programs).

### Services and viewers

Use `services = { labels = { server = "docker compose up" }, action = "start_services" }` to delegate revive to a custom action. A selected action runs once per session, not once per pane. Template-open runs the label's command directly instead. The action is **not built in**: add the [minimal init.lua example](docs/advanced.md#service-action-example), then invoke it with `rex --autostart=false -S "$REX_SERVER" do -s SESSION_ID start_services` or select its service row in revive.

Use `viewers = { "btop", "lazygit" }` to replay those programs by basename and saved argv. Their KIND is the basename, not `viewer`. Viewers do not discover conversation IDs or receive generated hub names.

To let Rex restore `btop` automatically, use `native_viewers = { "btop" }` and reload Rex config. Only list programs you trust to restart automatically. The [native detection rule](https://www.superlogical.com/rex/docs/customize/resume-rules) trusts the bare command without arguments. If Rex detects a command with flags but declines to trust it, Revive leaves it alone. Use `status` for the saved command. Older servers without detection still get the viewer fallback.

### Hub names

Set `hub = true` to assign stable agent names through `names.json`, without a `HUB_NAME` launch prefix. Set `hub_env = true` too only for the old prefix-based behavior.
This is optional; it does not install a hub. chief is a separate message-hub tool whose client can read the map.
Already-running agents keep their environment; status adds a hub-name column.
Saves and confirmed agent launches publish private `names.json`; disabling the feature removes it on the next successful save.
See the [names.json contract and chief client rules](docs/names-json.md).

## Configuration reference

Missing keys keep their defaults; lists extend defaults and maps merge by key.
Config edits apply on the watcher's next save and the next palette action, without restarting either. Invalid edits keep the last good config and log a warning; one-shot CLI commands still reject a broken config.

| Local config key | Default | Meaning |
| --- | --- | --- |
| `hub` | `false` | Only literal `true` enables hub integration. |
| `hub_env` | `false` | With hub enabled, opt into the old `HUB_NAME=` launch prefix. Otherwise clients resolve names through `names.json`; nested agents do not inherit a generated environment name. |
| `resume_prompt` | `nil` (off) | With hub enabled, send one initial prompt on eligible Claude conversation restores. Costs one turn per restored session; [temporary waiter workaround](docs/names-json.md#optional-resume-prompt). |
| `notify` | `true` | Notifications after a restart and after 10 minutes without a save; `false` disables both. |
| `pr_not_found_hint` | none | Text shown when `pr` finds no session or is not sure which one, such as where to look next. |
| `keep_missing` | `604800` | Seconds to retain missing panes (one week). |
| `agy` | `true` | Record and revive the Antigravity CLI (`agy`) like Amp. `false` ignores agy panes. |
| `agy_native_resume` | `false` | Experimental. With `rex-agents agy-hook install`, add a Rex trust rule so Rex itself restores agy conversations after a server restart (Rex 1.0+); Revive then leaves those panes to Rex. Reload Rex config after changing it. |
| `amp_flags` | `true` | Keep interactive Amp options (`--mode`, `--model`, `--effort`, …) when Amp is started again. `false` restores plain `amp`. |
| `revive_pre_native_claude` | `true` | After an upgrade from a server without native resume, Revive brings back Claude panes last seen running there. `false` leaves them withheld with a printed command. |
| `shells` | `{"zsh","-zsh","bash","-bash","sh","fish","login"}` | Add foreground names treated as shells. |
| `viewers` | `{}` | Basenames restarted with saved arguments. |
| `native_viewers` | `{}` | Viewer names to trust for automatic Rex detection without arguments. Reload Rex config after changes. |
| `labelled` | `{}` | Label → entry below. |
| `services.labels` | `{}` | Label → template command string; `true` captures the running argv. |
| `services.action` | `nil` | Your Rex action name; required to revive services. |
| `labelled.LABEL.cmd` | Required | Nonempty argv array, not shell text. |
| `labelled.LABEL.cwd_suffix` | `""` | Literal cwd suffix; empty matches anywhere. |
| `labelled.LABEL.running` | `nil` | Default: machine-wide argv-prefix detection. |
| `labelled.LABEL.running.socket` | Required with `running` | Unix stream socket accepting connections; replaces argv detection. |
| `labelled.LABEL.ready` | `nil` | No extra readiness wait; `true` waits for running, table waits for path. |
| `labelled.LABEL.ready.path` | Required with table | Existence check, or connection check when equal to `running.socket`; `~/` expands. |
| `labelled.LABEL.ready.timeout` | `30` | Seconds; also 30 for `ready = true`. |

## Upgrading

```sh
brew upgrade oliver-kriska/rex-agents/rex-agents
rex-agents setup
rex --autostart=false -S "$REX_SERVER" config reload
```

Setup links use Homebrew's stable `opt` path. Rerunning it restarts the watcher with the new code, not Rex. Clone users update their checkout instead of running `brew upgrade`, then run setup and reload. Homebrew upgrades only when the formula points to a new release.

## Troubleshooting

- **⌘⇧B does nothing:** reload config, check `keymap` and app shortcuts, try the palette action, and confirm `fzf` is on PATH.
- **Nothing to bring back:** inspect `status` and `revive --dry-run`. A program may already be running, unrecognised, missing or unresumable. Saving cannot recover an ID already lost.
- **No first save:** open a session and run `save`. On `main`, verify reports this as information; a missing/stopped watcher or invalid state remains a problem.
- **Watcher missing, stale save or “Sessions not saved” notification:** run `rex-agents verify`, then `rex-agents setup` from the intended Rex pane, which restarts the watcher; inspect `~/Library/Logs/rex-agents.log`. Empty session lists deliberately skip saves.
- **No notification:** check `notify`, macOS permissions and watcher logs. A failed notification is not retried for that server instance.
- **Cannot resume / already running:** read the reason in `status`; wrappers often need `running.socket`. [More diagnostic details](docs/advanced.md#recognition-and-status).
- **Closed a session:** try Rex Undo Close first, then Reopen Closed Agents for saved conversations. A template also restores the saved layout.

## Setup internals and uninstall

Setup backs up changed `init.lua`, prior watcher plist and existing saved panes; it copies example settings only when absent. It keeps an existing require line. It refuses unrelated links/files or edited managed blocks before changes. Remove the block's marker comments before customising its require line. If saved state exists without settings, restore the settings or explicitly accept defaults with `setup --force`.

Before changing between a clone and Homebrew install, uninstall the old integration. If you installed the agy hook, run `rex-agents agy-hook uninstall` first. Setup refuses to remove a link that hook still uses. Before deleting a checkout or running `brew uninstall rex-agents`:

```sh
rex-agents setup --uninstall --dry-run
rex-agents setup --uninstall
rex --autostart=false -S "$REX_SERVER" config reload
```

Uninstall removes its unchanged init block, links and watcher. It keeps settings, templates, logs, backups and state. If you supplied your own require line, remove it **before** reloading. [Paths and backup details](docs/advanced.md#files-and-setup).

## How it works and safety

The watcher saves at startup, every 120 s and 20 s after the first event in a burst of pane/process changes. It records exact argv and discovers Claude session IDs and Amp thread logs. These agent internals can change upstream. Saves are atomic, with a previous-snapshot backup.

- **No automatic typing by the watcher.** Rex can restore trusted programs itself. The extension starts programs only on explicit revive, template-open, reopen or start-pending commands. Copying a tab stages text.
- Direct restoration checks for idle shells before typing and skips busy/nested shells. Leave prompts empty: it cannot detect partially typed input. Floating panes are excluded.
- Parking closes programs, not just their UI. It preserves supported conversations, **not in-memory program state**; its busy warning covers detected Claude turns only.
- Settings/templates are executable input. Review files from others; keep local commands, paths and agent IDs private. There is no argv secret-redaction layer.
- All CLI calls use `--autostart=false`; rex-agents never stops or restarts the Rex server. Service actions remain responsible for their own safety and duplicate prevention.

State lives in `~/.local/state/rex-agents/` (or `$XDG_STATE_HOME/rex-agents`): snapshots, pending commands, notification decisions, last-used template and optional hub names. Templates live in `~/.config/rex/templates/`. [File purposes and locks](docs/advanced.md#files-and-setup).

## Contributing and tests

On macOS, install mise, Xcode Command Line Tools and Homebrew, then run `mise install` and `make check`. CI runs the same command. Use throwaway Rex servers for e2e, never work sessions. See [development tools, test commands and isolation rules](docs/contributing.md), [releasing](RELEASING.md) and the [changelog](CHANGELOG.md).

## License

[MIT](LICENSE), copyright Oliver Kriska.
