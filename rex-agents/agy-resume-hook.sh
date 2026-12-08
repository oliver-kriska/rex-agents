#!/bin/sh
# rex-agents: an agy (Antigravity CLI) PreInvocation hook that tells Rex how to bring this agy
# conversation back after a Rex server restart (Program Resume Protocol, OSC 7577).
# Install with: rex-agents agy-hook install. Rex restores it only with agy_native_resume = true,
# which adds the trust rule. It prints {} for agy, reads only the conversation IDs from the
# hook's JSON, and quietly reports nothing when anything it needs is missing.
input=$(head -c 1048576)
printf '{}\n'
[ -n "${OSC7577_TOKEN:-}" ] || exit 0
flat=$(printf '%s' "$input" | tr -d '\n\r')
uuid='[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}'
id=$(printf '%s' "$flat" | sed -n "s/.*\"conversationId\"[[:space:]]*:[[:space:]]*\"\($uuid\)\".*/\1/p")
root=$(printf '%s' "$flat" | sed -n "s/.*\"rootConversationId\"[[:space:]]*:[[:space:]]*\"\($uuid\)\".*/\1/p")
[ -n "$id" ] || exit 0
# a child conversation (a subagent) is not the one the pane shows
[ -z "$root" ] || [ "$root" = "$id" ] || exit 0
# the agy process: the nearest ancestor named agy
pid=$PPID; n=0; name=
while [ "$n" -lt 6 ] && [ "${pid:-0}" -gt 1 ]; do
  name=$(ps -o comm= -p "$pid" 2>/dev/null); name=${name##*/}
  [ "$name" = agy ] && break
  pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' '); n=$((n + 1))
done
[ "$name" = agy ] || exit 0
tty=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')
case "$tty" in ''|'?'|'??') exit 0 ;; /dev/*) ;; *) tty=/dev/$tty ;; esac
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
body="pid=$pid:time=$(date +%s):argv=$(b64 agy),$(b64 --conversation),$(b64 "$id")"
case "$cwd" in /*) body="$body:cwd=$(b64 "$cwd")" ;; esac
# printf is a shell builtin, so the token never shows in the process list
mac=$(printf '%s:%s' "$body" "$OSC7577_TOKEN" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-64)
printf '\033]7577;%s:mac=%s\033\134' "$body" "$mac" > "$tty" 2>/dev/null
exit 0
