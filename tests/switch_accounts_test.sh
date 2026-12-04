#!/bin/bash
# gh-switch must list github.com logins only.
# Nested hosts.yml keys (oauth_token, git_protocol, ...) are not accounts,
# and token values must never appear in the script filter output.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/workflow/switch_list.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SECRETS="gho_DoNotPrintThisToken ghp_AlsoDoNotPrint github_pat_DoNotPrintEither gho_EnterpriseSecret oauth_token"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
}

AWKS=""
for candidate in awk gawk original-awk; do
  if command -v "$candidate" >/dev/null 2>&1; then
    AWKS="$AWKS $(command -v "$candidate")"
  fi
done
AWKS=${AWKS# }
[ -n "$AWKS" ] || fail "no awk found"

/usr/bin/python3 - "$ROOT" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])

def programs(path):
    text = path.read_text()
    return re.findall(r"awk '\n(.*?)\n'", text, re.S)

switch = programs(root / "workflow/switch_list.sh")
repos = programs(root / "workflow/repos.sh")
if not switch or not repos:
    sys.exit("could not find the active-user awk program")
if switch[0] != repos[0]:
    sys.exit(
        "active-user awk in switch_list.sh and repos.sh diverged\n"
        "--- switch_list.sh\n%s\n--- repos.sh\n%s" % (switch[0], repos[0])
    )
PY
pass "active-user awk matches repos.sh"

assert_clean() {
  local secret
  for secret in $SECRETS; do
    if grep -F -q -- "$secret" "$TMP/stdout"; then
      printf 'stdout:\n%s\n' "$(cat "$TMP/stdout")" >&2
      fail "$LABEL leaked $secret"
    fi
  done
}

run_filter() {
  local awkbin=$1 query=$2
  local home="$TMP/home"
  rm -rf "$home"
  mkdir -p "$home/.config/gh" "$home/bin"
  if [ -f "$TMP/hosts" ]; then
    cp "$TMP/hosts" "$home/.config/gh/hosts.yml"
  fi
  cat > "$home/bin/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/gh.calls"
exit 0
EOF
  chmod +x "$home/bin/gh"
  ln -sf "$awkbin" "$home/bin/awk"
  HOME="$home" PATH="$home/bin:$PATH" "$SCRIPT" "$query" > "$TMP/stdout"
  if [ -e "$home/gh.calls" ]; then
    fail "$LABEL invoked gh: $(cat "$home/gh.calls")"
  fi
  assert_clean
}

expect_accounts() {
  if ! /usr/bin/python3 - "$TMP/stdout" "$EXPECT_ACTIVE" "$EXPECT_LOGINS" <<'PY'
import json, sys
path, active, logins = sys.argv[1:]
want = [part for part in logins.split("\n") if part]
data = json.load(open(path))
items = data["items"]
got = [item.get("arg") for item in items]
if got != want:
    sys.exit("logins %r != %r" % (got, want))
for item, login in zip(items, want):
    is_active = login == active
    title = login + (" (active)" if is_active else "")
    if item.get("title") != title:
        sys.exit("title %r != %r" % (item.get("title"), title))
    if bool(item.get("valid", True)) != (not is_active):
        sys.exit("valid flag for %s: %r" % (login, item.get("valid")))
    subtitle = "Already active" if is_active else "Switch to %s on github.com" % login
    if item.get("subtitle") != subtitle:
        sys.exit("subtitle %r != %r" % (item.get("subtitle"), subtitle))
    if item.get("uid") != login or item.get("autocomplete") != login:
        sys.exit("uid/autocomplete %r" % (item,))
PY
  then
    printf 'stdout:\n%s\n' "$(cat "$TMP/stdout")" >&2
    fail "$LABEL"
  fi
}

expect_message() {
  local title=$1
  if ! /usr/bin/python3 - "$TMP/stdout" "$title" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
items = data["items"]
if len(items) != 1:
    sys.exit("expected one item, got %r" % items)
item = items[0]
if item.get("title") != sys.argv[2] or item.get("valid") is not False:
    sys.exit("item %r" % item)
if "arg" in item:
    sys.exit("message item is selectable: %r" % item)
PY
  then
    printf 'stdout:\n%s\n' "$(cat "$TMP/stdout")" >&2
    fail "$LABEL"
  fi
}

expect_empty() {
  if ! /usr/bin/python3 - "$TMP/stdout" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
if data.get("items") != []:
    sys.exit("expected no matches, got %r" % data)
PY
  then
    printf 'stdout:\n%s\n' "$(cat "$TMP/stdout")" >&2
    fail "$LABEL"
  fi
}

run_all() {
  local mode=$1 query=$2 awkbin
  for awkbin in $AWKS; do
    LABEL="$(basename "$awkbin"): $CASE"
    run_filter "$awkbin" "$query"
    case "$mode" in
      accounts) expect_accounts ;;
      message) expect_message "$EXPECT_TITLE" ;;
      empty) expect_empty ;;
      *) fail "unknown mode $mode" ;;
    esac
  done
  pass "$CASE"
}

CASE="token nested under a user is not an account"
EXPECT_ACTIVE=""
EXPECT_LOGINS="alice"
cat > "$TMP/hosts" <<'EOF'
github.com:
  users:
    alice:
      oauth_token: gho_DoNotPrintThisToken
EOF
run_all accounts ""

CASE="keyring-style empty user map"
EXPECT_ACTIVE="alice"
EXPECT_LOGINS="alice
bob
my-bot
q"
cat > "$TMP/hosts" <<'EOF'
github.com:
    git_protocol: https
    users:
        # personal
        alice:

        bob:
        my-bot:
        q:
    user: alice
EOF
run_all accounts ""

CASE="keyring list filters without dropping the active user"
EXPECT_ACTIVE="alice"
EXPECT_LOGINS="alice"
run_all accounts "ALICE"

CASE="insecure hosts.yml keeps tokens out of the list"
EXPECT_ACTIVE="bob"
EXPECT_LOGINS="alice
bob
carol"
cat > "$TMP/hosts" <<'EOF'
github.com:
    user: bob
    git_protocol: https
    oauth_token: ghp_AlsoDoNotPrint
    users:
        alice:
            oauth_token: gho_DoNotPrintThisToken
            git_protocol: ssh
            editor: vim
        bob:
            oauth_token: github_pat_DoNotPrintEither
        carol:
    editor: vim
ghe.example.com:
    user: corp
    oauth_token: gho_EnterpriseSecret
    users:
        corp:
            oauth_token: gho_EnterpriseSecret
        contractor:
EOF
run_all accounts ""

CASE="query does not match token keys or values"
EXPECT_ACTIVE="bob"
EXPECT_LOGINS=""
run_all empty "oauth"

CASE="empty user values use every official spelling"
EXPECT_ACTIVE="dave"
EXPECT_LOGINS="alice
bob
carol
dave
eve
frank"
cat > "$TMP/hosts" <<'EOF'
github.com:
    users:
        alice: {}
        bob: null
        carol: ~
        dave: ""
        eve: ''
        frank:
    user: dave
EOF
run_all accounts ""

CASE="tab-indented users map"
EXPECT_ACTIVE="bob"
EXPECT_LOGINS="alice
bob"
# Real tabs, as some hand-edited configs use them. Values stay unprinted.
printf 'github.com:\n\tusers:\n\t\talice:\n\t\t\toauth_token: gho_DoNotPrintThisToken\n\t\tbob:\n\tuser: bob\n' > "$TMP/hosts"
run_all accounts ""

CASE="legacy host-level token is not an account"
EXPECT_TITLE="No gh accounts found"
rm -f "$TMP/hosts"
cat > "$TMP/hosts" <<'EOF'
github.com:
    user: alice
    oauth_token: gho_DoNotPrintThisToken
    git_protocol: https
EOF
run_all message ""

CASE="other hosts are ignored"
EXPECT_TITLE="No gh accounts found"
cat > "$TMP/hosts" <<'EOF'
ghe.example.com:
    users:
        corp:
            oauth_token: gho_EnterpriseSecret
EOF
run_all message ""

CASE="missing hosts.yml"
EXPECT_TITLE="No gh accounts found"
rm -f "$TMP/hosts"
run_all message ""

pass "gh-switch account parser"
