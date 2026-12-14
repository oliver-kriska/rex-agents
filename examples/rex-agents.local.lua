-- ~/.config/rex/rex-agents.local.lua: rex-agents settings for this machine.
-- Every key is optional; lists add to the defaults.
return {
  -- Optional agent names for a message hub (off by default).
  -- hub = true,
  -- Opt into the old HUB_NAME launch prefix instead of names.json-only discovery.
  -- hub_env = true,

  -- Additional shell names (extends zsh, -zsh, bash, -bash, sh, fish, login).
  -- shells = { "my-shell" },

  -- Programs restarted by basename on PATH with their saved arguments (empty by default).
  -- This replays commands; it does not discover conversation IDs for unsupported agents.
  viewers = {
    -- "glow", "btop", "htop", "lazygit", "ngrok",
  },

  -- Trust Rex to detect and automatically restore these viewers without arguments.
  -- Includes viewer fallback on older servers. Reload Rex config after changing.
  -- native_viewers = { "btop" },

  -- Panes recognised by their label and the end of their working directory, restarted with a
  -- fixed command once the pane is idle. Existing matching processes anywhere on the machine
  -- prevent another launch, even when running in an unlabelled pane. This is a best-effort
  -- duplicate check, not singleton enforcement; use running.socket for runtime wrappers.
  labelled = {
    -- api = { cwd_suffix = "/my-app", cmd = { "mix", "phx.server" } },
    -- worker = { cwd_suffix = "/my-app", cmd = { "/usr/local/bin/my-worker", "start" },
    --   running = { socket = "~/Library/Application Support/my-worker/worker.sock" }, ready = true },
    -- running.socket overrides argv matching for wrappers that exec another runtime. The socket
    -- must accept a connection; a stale file is not running. No payload is sent.
    -- ready = true waits for the running check (30 s). Alternatively use
    -- ready = { path = "~/Library/Application Support/my-worker/worker.sock", timeout = 30 }:
    -- that same socket must answer; other paths only need to exist. Timeout warns and continues.
    -- An already-running program is considered ready without waiting.
  },

  -- Service panes recognised by label. When one of them is an idle shell after a restart,
  -- revive runs the init.lua action named here once for that session
  -- (`rex do -s SESSION <action>`). In templates, each label gets the command given, or the
  -- running program's own arguments when the value is `true`.
  -- The picker has one service-action row per session; deselect it to skip services there.
  -- Plain revive runs all eligible actions. The action must check its own pane safety.
  services = {
    labels = {
      -- server = "mix phx.server",
      -- tunnel = true,
    },
    -- action = "start_services",
  },

  -- Seconds a saved pane whose block has disappeared is kept (default one week).
  -- keep_missing = 7 * 86400,

  -- After a Rex server restart the watcher shows one macOS notification saying how many panes
  -- ⌘⇧B can bring back (default on). It never types into panes.
  -- notify = false,

  -- After an upgrade from a Rex server without native resume (preview.24 or older), Revive brings
  -- back Claude panes last seen running there: that server recorded nothing for Rex to restore.
  -- false keeps them withheld and prints their command instead (default true).
  -- revive_pre_native_claude = false,
  -- Record and revive the Antigravity CLI (agy) with its open conversation (default true).
  -- agy = false,
  -- Experimental: let Rex restore agy itself (after: rex-agents agy-hook install; Rex 1.0+).
  -- agy_native_resume = true,
  -- Keep Amp's interactive options (--mode, --model, …) when it is started again (default true).
  -- amp_flags = false,
}
