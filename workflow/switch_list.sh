#!/bin/bash

# Script Filter for `gh-switch`: lists gh accounts on github.com.
# Selecting an item runs switch_do.sh with the chosen username.

QUERY="${1:-}"

GH="$(command -v gh || true)"
if [ -z "$GH" ]; then
  for candidate in /opt/homebrew/bin/gh /usr/local/bin/gh; do
    [ -x "$candidate" ] && GH="$candidate" && break
  done
fi

if [ -z "$GH" ]; then
  cat <<'JSON'
{"items":[{"title":"gh CLI not found","subtitle":"Install with: brew install gh","valid":false}]}
JSON
  exit 0
fi

# Active user on github.com (fast — read from local config, no network).
# This awk is duplicated in repos.sh. Keep the two copies identical.
ACTIVE=$(awk '
  /^github\.com:/         { in_host=1; next }
  /^[^ \t]/               { in_host=0 }
  in_host && /^[ \t]+user:/ { print $2; exit }
' "${HOME}/.config/gh/hosts.yml" 2>/dev/null)

# Logins directly under github.com's `users:` map, one per line.
# gh writes two layouts:
#   keyring:  the login's value is null (`alice:`)
#   insecure: the login maps to settings, including `oauth_token: <secret>`
# Only keys at the indent directly under `users:` are accounts. Nested keys
# and every value are ignored, so a token never becomes a switch target.
USERS=$(awk '
  function indent_of(s) {
    match(s, /^[ \t]*/)
    return RLENGTH
  }

  function is_login(s) {
    if (length(s) < 1 || length(s) > 39) return 0
    if (s ~ /[^A-Za-z0-9-]/) return 0
    if (s ~ /^-/ || s ~ /-$/ || s ~ /--/) return 0
    return 1
  }

  /^github\.com:/ { in_host = 1; in_users = 0; next }
  /^[^ \t]/       { in_host = 0; in_users = 0; next }

  in_host && /^[ \t]+users:[ \t]*(#.*)?$/ {
    users_indent = indent_of($0)
    in_users = 1
    user_indent = -1
    next
  }

  in_users {
    if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) next
    indent = indent_of($0)
    if (indent <= users_indent) { in_users = 0; next }
    if (user_indent < 0) user_indent = indent
    if (indent != user_indent) next

    line = $0
    sub(/^[ \t]+/, "", line)
    sub(/[ \t]+#.*$/, "", line)
    colon = index(line, ":")
    if (colon <= 1) next
    key = substr(line, 1, colon - 1)
    if (is_login(key)) print key
  }
' "${HOME}/.config/gh/hosts.yml" 2>/dev/null)

if [ -z "$USERS" ]; then
  cat <<'JSON'
{"items":[{"title":"No gh accounts found","subtitle":"Run: gh auth login --hostname github.com","valid":false}]}
JSON
  exit 0
fi

# Filter by query (case-insensitive substring) and emit JSON.
echo "$USERS" | /usr/bin/python3 -c '
import sys, json
query = (sys.argv[1] if len(sys.argv) > 1 else "").lower().strip()
active = sys.argv[2] if len(sys.argv) > 2 else ""
items = []
for line in sys.stdin:
    user = line.strip()
    if not user: continue
    if query and query not in user.lower(): continue
    is_active = (user == active)
    items.append({
        "uid": user,
        "title": user + (" (active)" if is_active else ""),
        "subtitle": "Already active" if is_active else f"Switch to {user} on github.com",
        "arg": user,
        "autocomplete": user,
        "valid": not is_active,
        "icon": {"path": "repo.png"},
    })
print(json.dumps({"items": items}))
' "$QUERY" "$ACTIVE"
