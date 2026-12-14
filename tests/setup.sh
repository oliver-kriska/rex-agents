#!/bin/sh
# HOME alone does not isolate launchctl's GUI domain. Stub BOTH external entrypoints.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/rex-agents-setup.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
mkdir -p "$T/bin" "$T/home & space/.config/rex" "$T/opt" "$T/Cellar/1/libexec"
cp -R "$ROOT/bin" "$ROOT/rex-agents" "$ROOT/examples" "$ROOT/setup.sh" "$T/Cellar/1/libexec/"
ln -s "$T/Cellar/1/libexec" "$T/opt/rex-agents"
cat >"$T/bin/rex" <<'EOF'
#!/bin/sh
[ "$1" = --autostart=false ] && [ "$2" = -S ] && [ "$3" = unix:///test-only.sock ] || exit 99
printf '%s\n' "$@" >>"$HOME/rex-calls"
EOF
cat >"$T/bin/launchctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >>"$HOME/launch-calls"
case $1 in bootstrap) /usr/bin/plutil -lint "$3" ;; esac
EOF
chmod +x "$T/bin/rex" "$T/bin/launchctl"
export HOME="$T/home & space" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  REX_AGENTS_STABLE_ROOT="$T/opt/rex-agents" REX_AGENTS_REX="$T/bin/rex" \
  REX_AGENTS_SERVER=unix:///test-only.sock
unset REX_AGENTS_DIR REX_AGENTS_STATE XDG_STATE_HOME REX_AGENTS_CONFIG REX_AGENTS_AGY_HOOKS
CONF="$HOME/.config/rex"
PLIST="$HOME/Library/LaunchAgents/com.rex-agents.watch.plist"
RA="$ROOT/bin/rex-agents"
fail() { echo "FAIL: $*"; exit 1; }
for option in --dry-run --uninstall --force -h ''; do
  if HOME="$T/invalid" "$RA" setup --server "$option" >"$T/error" 2>&1; then fail "accepted --server '$option'"; fi
  grep -q 'needs an endpoint' "$T/error" || fail 'missing endpoint diagnostic'
done
if HOME="$T/invalid" "$RA" setup --server >"$T/error" 2>&1; then fail 'accepted missing endpoint'; fi
[ ! -e "$T/invalid" ] || fail 'invalid --server mutated HOME'
echo 'ok - missing and option-like server endpoints rejected before mutation'

printf '%s\n' '-- user config' 'local user_setting = true' >"$CONF/init.lua"
cp "$CONF/init.lua" "$T/original"
"$RA" setup --dry-run >/dev/null
cmp "$T/original" "$CONF/init.lua"
[ ! -e "$PLIST" ] && [ ! -e "$HOME/launch-calls" ] || fail 'dry-run mutated state'
REX_AGENTS_SERVER=unix:///other.sock "$RA" setup --server unix:///test-only.sock >"$T/setup-log"
[ "$(readlink "$CONF/rex-agents")" = "$T/opt/rex-agents/rex-agents" ] || fail 'not an opt link'
grep -Fq 'keys = { revive = "cmd+shift+b", open = false }' "$CONF/init.lua" || fail 'default keys override native Rex'
grep -q 'verify' "$T/setup-log" || fail 'verify not announced'
grep -q cli.lua "$HOME/rex-calls" || fail 'verify not run'
[ "$(plutil -extract ProgramArguments.3 raw "$PLIST")" = unix:///test-only.sock ] || fail 'watcher not pinned'
[ "$(plutil -extract EnvironmentVariables.HOME raw "$PLIST")" = "$HOME" ] || fail 'XML escaping'
cmp "$T/original" "$CONF"/init.lua.bak-*
cp "$CONF/init.lua" "$T/installed"
echo '-- keep this setting' >>"$CONF/rex-agents.local.lua"
"$RA" setup >/dev/null
cmp "$T/installed" "$CONF/init.lua"
grep -q 'keep this setting' "$CONF/rex-agents.local.lua" || fail 'settings overwritten'
echo 'ok - setup dry-run, pinned watcher, backups, idempotency, config preservation'

# Simulate brew upgrade without Homebrew or any real launchd job.
mkdir -p "$T/Cellar/2"
cp -R "$T/Cellar/1/libexec" "$T/Cellar/2/libexec"
ln -sfn "$T/Cellar/2/libexec" "$T/opt/rex-agents"
rm -rf "$T/Cellar/1"
[ -f "$CONF/rex-agents/core.lua" ] || fail 'upgrade broke Lua link'
"$CONF/bin/rex-agents" setup >/dev/null
"$RA" setup --uninstall --dry-run >/dev/null
[ -L "$CONF/rex-agents" ] && [ -e "$PLIST" ] || fail 'uninstall dry-run changed files'

HOOKS="$HOME/.gemini/config/hooks.json"
mkdir -p "$HOME/.gemini/config"
printf '{"rex-agents":{"PreInvocation":[{"type":"command","command":"%s","timeout":5}]}}\n' \
  "$CONF/rex-agents/agy-resume-hook.sh" >"$HOOKS"
cp "$HOOKS" "$T/hooks-original"
cp "$HOME/launch-calls" "$T/launch-before"
if "$RA" setup --uninstall --force >"$T/error" 2>&1; then fail 'uninstalled with linked hook'; fi
grep -q 'rex-agents agy-hook uninstall' "$T/error" || fail 'missing hook removal instructions'
cmp "$T/hooks-original" "$HOOKS"
mv "$HOOKS" "$T/custom-hooks.json"
if REX_AGENTS_AGY_HOOKS="$T/custom-hooks.json" "$RA" setup --uninstall --dry-run >"$T/error" 2>&1; then
  fail 'ignored hook path override'
fi
cmp "$T/launch-before" "$HOME/launch-calls"
cmp "$T/installed" "$CONF/init.lua"
[ -L "$CONF/rex-agents" ] && [ -L "$CONF/bin/rex-agents" ] && [ -e "$PLIST" ] || fail 'hook guard partially uninstalled'
echo '{"rex-agents":{"PreInvocation":[{"command":"/other/agy-resume-hook.sh"}]}}' >"$HOOKS"
cp "$HOOKS" "$T/other-hook"
"$RA" setup --uninstall >/dev/null
cmp "$T/other-hook" "$HOOKS"
[ ! -L "$CONF/rex-agents" ] && [ ! -e "$PLIST" ] || fail 'uninstall left integration'
grep -q 'local user_setting = true' "$CONF/init.lua" || fail 'uninstall lost user config'
if grep -q rex-agents.actions "$CONF/init.lua"; then fail 'uninstall left managed actions'; fi
[ -f "$CONF/rex-agents.local.lua" ] || fail 'uninstall removed settings'
"$RA" setup --uninstall >/dev/null
echo 'ok - opt upgrade, agy hook guard, uninstall dry-run, uninstall and repeated uninstall'

# Recreate the former setup block with user text on either side, no final newline.
old_body='require("rex-agents.actions"){ keys = { revive = "cmd+shift+b", open = "cmd+shift+t" } }'
old_digest=$(printf '%s' "$old_body" | shasum -a 256 | cut -c1-12)
cp "$T/original" "$T/legacy"
printf '\n-- rex-agents:begin sha256:%s\n%s\n-- rex-agents:end\n-- user suffix' "$old_digest" "$old_body" >>"$T/legacy"
cp "$T/legacy" "$CONF/init.lua"
"$RA" setup --dry-run >"$T/plan"
grep -q 'migrate' "$T/plan" || fail 'dry-run omitted key migration'
cmp "$T/legacy" "$CONF/init.lua"
"$RA" setup >/dev/null
printf '%s' '-- user suffix' >>"$T/installed"
cmp "$T/installed" "$CONF/init.lua"
grep -Fq 'open = "cmd+shift+t"' "$CONF"/init.lua.bak-* || fail 'no backup of legacy keys'
"$RA" setup >/dev/null
cmp "$T/installed" "$CONF/init.lua"
sed 's/sha256:.*/sha256:000000000000/' "$T/legacy" >"$CONF/init.lua"
if "$RA" setup >"$T/error" 2>&1; then fail 'accepted wrong legacy digest'; fi
sed 's/cmd+shift+t/cmd+shift+x/' "$T/legacy" >"$T/custom-legacy"
cp "$T/custom-legacy" "$CONF/init.lua"
if "$RA" setup --force >"$T/error" 2>&1; then fail 'migrated customized legacy keys'; fi
cmp "$T/custom-legacy" "$CONF/init.lua"
cp "$T/legacy" "$CONF/init.lua"
"$RA" setup --uninstall >/dev/null
printf '\n%s' '-- user suffix' >>"$T/original"
cmp "$T/original" "$CONF/init.lua"
echo 'ok - exact legacy block migrates or uninstalls without touching custom keys or surrounding text'

# A prior install.sh generated an unmarked plist with this exact script path.
cat >"$PLIST" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.rex-agents.watch</string>
<key>ProgramArguments</key><array><string>$T/bin/rex</string><string>--autostart=false</string>
<string>do</string><string>$(printf '%s' "$CONF/rex-agents/watch.lua" | sed 's/\&/\&amp;/g')</string><string>--all</string>
</array></dict></plist>
EOF
printf '%s\n' 'require("rex-agents.actions"){ keys = { open = "cmd+shift+t" } }' >"$CONF/init.lua"
cp "$CONF/init.lua" "$T/custom"
"$RA" setup >/dev/null
grep -q 'Managed by rex-agents setup' "$PLIST" || fail 'legacy watcher not upgraded'
cmp "$T/custom" "$CONF/init.lua"
"$RA" setup --uninstall >/dev/null
cmp "$T/custom" "$CONF/init.lua"
: >"$CONF/init.lua"
"$RA" setup >/dev/null
sed 's/cmd+shift+b/cmd+shift+r/' "$CONF/init.lua" >"$T/edited"
cp "$T/edited" "$CONF/init.lua"
if "$RA" setup --uninstall >"$T/error" 2>&1; then fail 'edited managed block accepted'; fi
cmp "$T/edited" "$CONF/init.lua"
[ -e "$PLIST" ] || fail 'refusal partially uninstalled'
echo 'ok - existing require preserved; modified managed block refuses before mutation'

# A fresh HOME with unrelated destinations must not lose them or load anything.
export HOME="$T/conflict"
mkdir -p "$HOME/.config/rex/rex-agents"
if /bin/sh "$ROOT/install.sh" >"$T/error" 2>&1; then fail 'foreign directory overwritten'; fi
[ ! -e "$HOME/launch-calls" ] || fail 'loaded watcher on conflict'
export HOME="$T/no-settings"
mkdir -p "$HOME/.local/state/rex-agents"
echo '{"panes":{}}' >"$HOME/.local/state/rex-agents/panes.json"
if "$RA" setup >"$T/error" 2>&1; then fail 'state without settings accepted'; fi
[ ! -e "$HOME/.config/rex" ] || fail 'missing-settings guard mutated config'
"$RA" setup --force >/dev/null
test -f "$HOME/.local/state/rex-agents/"panes.before-install-*.json
echo 'ok - foreign destinations and saved state protected; force backs up state'
