#!/bin/bash
# Cache publish behavior for workflow/repos.sh.
# A failed or empty gh fetch must not replace a good cache (including the
# historical bug where Python wrote [] and `mv` installed that two-byte file).
# A successful fetch of zero repos is a different outcome and is cached as [].

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/workflow/repos.sh"
ORIG_PATH=$PATH

HOMES=()

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

teardown_home() {
  local home=$1 pid
  local cache_dir="$home/Library/Caches/org.pupazzo.github-alfred"
  local pid_file="$cache_dir/.repos-tester.pid"
  if [ -f "$pid_file" ]; then
    pid=$(tr -cd '0-9' < "$pid_file" || true)
    if [ -n "${pid:-}" ]; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  fi
  if [ -f "$home/direct.pid" ]; then
    pid=$(tr -cd '0-9' < "$home/direct.pid" || true)
    if [ -n "${pid:-}" ]; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  fi
  if [ -f "$home/gh.pids" ]; then
    while read -r pid; do
      [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
    done < "$home/gh.pids"
  fi
}

cleanup_all() {
  local home
  for home in "${HOMES[@]+"${HOMES[@]}"}"; do
    teardown_home "$home"
  done
  wait 2>/dev/null || true
}
trap cleanup_all EXIT

setup_home() {
  HOME=$(mktemp -d)
  HOMES+=("$HOME")
  export HOME
  export PATH="$HOME/bin:$ORIG_PATH"
  unset ALFRED_GH_REFRESH || true

  mkdir -p "$HOME/.config/gh" "$HOME/bin" \
    "$HOME/Library/Caches/org.pupazzo.github-alfred"
  cat > "$HOME/.config/gh/hosts.yml" <<'EOF'
github.com:
    user: tester
    git_protocol: https
    users:
        tester:
EOF

  CACHE_DIR="$HOME/Library/Caches/org.pupazzo.github-alfred"
  CACHE_FILE="$CACHE_DIR/repos-tester.json"
  LOCK_FILE="$CACHE_DIR/.repos-tester.lock"
  PID_FILE="$CACHE_DIR/.repos-tester.pid"
  FAIL_FILE="$CACHE_FILE.failed"

  cat > "$HOME/bin/gh" <<'EOF'
#!/bin/bash
echo start >> "$HOME/gh.log"
echo $$ >> "$HOME/gh.pids"
mode=$(cat "$HOME/gh-mode" 2>/dev/null || echo ok)
case "$mode" in
  ok)
    [ -f "$HOME/gh-repos.ndjson" ] || exit 1
    cat "$HOME/gh-repos.ndjson"
    exit 0
    ;;
  fail-empty)
    # No stdout. The parser would still emit [] if its status were ignored.
    exit 1
    ;;
  fail-partial)
    printf '%s\n' '{"nameWithOwner":"acme/partial","description":"truncated","url":"https://github.com/acme/partial"}'
    exit 1
    ;;
  zero)
    exit 0
    ;;
  slow)
    sleep "${GH_SLEEP:-30}"
    printf '%s\n' '{"nameWithOwner":"acme/new","description":"fresh","url":"https://github.com/acme/new"}'
    exit 0
    ;;
  overlap)
    if ! mkdir "$HOME/gh.slot" 2>/dev/null; then
      echo OVERLAP >> "$HOME/gh.log"
      exit 1
    fi
    sleep "${GH_SLEEP:-3}"
    rmdir "$HOME/gh.slot" 2>/dev/null || true
    printf '%s\n' '{"nameWithOwner":"acme/one","description":"from refresh","url":"https://github.com/acme/one"}'
    exit 0
    ;;
  *)
    echo "unknown mode $mode" >> "$HOME/gh.log"
    exit 1
    ;;
esac
EOF
  chmod +x "$HOME/bin/gh"
  echo ok > "$HOME/gh-mode"
  command -v gh | grep -q "$HOME/bin/gh" || fail "fake gh not first on PATH ($(command -v gh))"
}

set_mode() {
  printf '%s\n' "$1" > "$HOME/gh-mode"
}

write_repos() {
  printf '%s\n' "$1" > "$HOME/gh-repos.ndjson"
}

seed_cache() {
  printf '%s' "$1" > "$CACHE_FILE"
}

age_cache() {
  local hours=${1:-2}
  if touch -d "$hours hours ago" "$CACHE_FILE" 2>/dev/null; then
    return 0
  fi
  touch -t "$(date -v-"${hours}"H +%Y%m%d%H%M.%S)" "$CACHE_FILE"
}

gh_starts() {
  if [ ! -f "$HOME/gh.log" ]; then
    echo 0
    return
  fi
  grep -c '^start$' "$HOME/gh.log" || true
}

wait_until() {
  local fn=$1 i
  for i in $(seq 1 100); do
    if "$fn"; then
      return 0
    fi
    sleep 0.05
  done
  echo "timed out waiting for $fn" >&2
  return 1
}

cache_ready() {
  [ -f "$CACHE_FILE" ] && json_array "$CACHE_FILE" >/dev/null 2>&1
}

json_array() {
  /usr/bin/python3 -c '
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh)
if not isinstance(data, list):
    sys.exit(1)
json.dump(data, sys.stdout)
' "$1"
}

titles_of() {
  printf '%s' "$1" | /usr/bin/python3 -c '
import json, sys
data = json.load(sys.stdin)
print("\n".join(item.get("title", "") for item in data.get("items", [])))
'
}

assert_eq() {
  [ "$1" = "$2" ] || fail "$3: expected [$2] got [$1]"
}

assert_file_unchanged() {
  local before=$1
  local after
  after=$(cksum "$CACHE_FILE")
  [ "$before" = "$after" ] || fail "cache bytes changed: before $before after $after content=$(cat "$CACHE_FILE")"
}

no_temps() {
  local f
  for f in "$CACHE_DIR"/.repos-tester.tmp.*; do
    [ -e "$f" ] || continue
    return 1
  done
  return 0
}

run_filter() {
  FILTER_STATUS=0
  FILTER_OUT=$(timeout 3 "$SCRIPT" "${1:-}" 2>"$HOME/filter.err") || FILTER_STATUS=$?
}

run_refresh() {
  REFRESH_STATUS=0
  ALFRED_GH_REFRESH=1 "$SCRIPT" >"$HOME/refresh.out" 2>"$HOME/refresh.err" || REFRESH_STATUS=$?
  unset ALFRED_GH_REFRESH || true
}

lock_is_free() {
  timeout 2 /usr/bin/python3 -c '
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o644)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(1)
' "$LOCK_FILE" >/dev/null 2>&1
}

test_fresh_cache_served_without_calling_gh() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  set_mode fail-empty
  run_filter ""
  assert_eq "$FILTER_STATUS" 0 "fresh filter status"
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/old" "fresh title"
  assert_eq "$(gh_starts)" 0 "gh calls"
  printf '%s' "$FILTER_OUT" | /usr/bin/python3 -c '
import json, sys
data = json.load(sys.stdin)
assert "rerun" not in data, data
item = data["items"][0]
assert item["arg"] == "https://github.com/acme/old", item
assert item.get("valid", True) is True
'
  pass "fresh cache served without calling gh"
}

test_query_filters_cached_repos() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"},{"nameWithOwner":"other/zeta","description":"tail","url":"https://github.com/other/zeta"}]'
  run_filter "zeta"
  assert_eq "$FILTER_STATUS" 0 "filter status"
  assert_eq "$(titles_of "$FILTER_OUT")" "other/zeta" "filtered title"
  run_filter "nope"
  assert_eq "$(titles_of "$FILTER_OUT")" "" "miss title"
  assert_eq "$(gh_starts)" 0 "gh calls"
  pass "query still filters a fresh cache"
}

test_stale_cache_served_while_refresh_runs() {
  setup_home
  export GH_SLEEP=30
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  age_cache 3
  local before
  before=$(cksum "$CACHE_FILE")
  set_mode slow
  run_filter "old"
  assert_eq "$FILTER_STATUS" 0 "stale filter status"
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/old" "served stale title"
  # A second keystroke must not start another gh while the first refresh lives.
  run_filter "old"
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/old" "second serve"
  gh_once() { [ "$(gh_starts)" -ge 1 ]; }
  wait_until gh_once || fail "background refresh never called gh"
  assert_eq "$(gh_starts)" 1 "concurrent gh calls from the filter"
  assert_file_unchanged "$before"
  case "$(cat "$CACHE_FILE")" in
    *acme/new*) fail "in-progress refresh was published" ;;
  esac
  pass "stale cache served immediately while one refresh runs"
}

test_successful_refresh_swaps_complete_cache() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  write_repos '{"nameWithOwner":"acme/new","description":"fresh","url":"https://github.com/acme/new"}
{"nameWithOwner":"acme/new","description":"dup","url":"https://github.com/acme/new"}
{"nameWithOwner":"other/two","description":null,"url":"https://github.com/other/two"}'
  set_mode ok
  run_refresh
  assert_eq "$REFRESH_STATUS" 0 "refresh status"
  /usr/bin/python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
assert [r["url"] for r in data] == [
    "https://github.com/acme/new",
    "https://github.com/other/two",
], data
assert data[1]["description"] is None
' "$CACHE_FILE"
  no_temps || fail "temp files left after success: $(ls -a "$CACHE_DIR")"
  [ ! -f "$FAIL_FILE" ] || fail "failure marker left after success"
  [ ! -f "$PID_FILE" ] || fail "pid file left after success"
  lock_is_free || fail "lock still held after success"
  run_filter ""
  assert_eq "$(titles_of "$FILTER_OUT")" "$(printf '%s\n' "acme/new" "other/two")" "served new cache"
  pass "successful refresh atomically swaps a complete cache"
}

test_failed_empty_fetch_does_not_replace_cache() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  local before
  before=$(cksum "$CACHE_FILE")
  set_mode fail-empty
  run_refresh
  [ "$REFRESH_STATUS" -ne 0 ] || fail "failed empty fetch reported success"
  assert_file_unchanged "$before"
  # The buggy pipeline wrote [] (two bytes, so [ -s ] passed) and mv'd it.
  [ "$(wc -c < "$CACHE_FILE" | tr -d ' ')" -ne 2 ] || fail "cache replaced with []"
  no_temps || fail "partial temp left after failed empty fetch"
  [ -f "$FAIL_FILE" ] || fail "expected failure marker"
  run_filter ""
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/old" "still serving old cache"
  case "$FILTER_OUT" in
    *gh\ auth\ status*) fail "auth hint shown instead of cached repos" ;;
  esac
  assert_eq "$(gh_starts)" 1 "cooldown did not suppress a second fetch"
  pass "failed empty fetch does not replace the cache with []"
}

test_failed_empty_fetch_without_cache_is_auth_hint() {
  setup_home
  set_mode fail-empty
  run_refresh
  [ "$REFRESH_STATUS" -ne 0 ] || fail "failed fetch reported success"
  [ ! -e "$CACHE_FILE" ] || fail "failed fetch created $(cat "$CACHE_FILE")"
  no_temps || fail "temp left behind"
  run_filter ""
  assert_eq "$FILTER_STATUS" 0 "filter status"
  /usr/bin/python3 - "$FILTER_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert "rerun" not in data, data
item = data["items"][0]
assert item["title"] == "No repos returned", item
assert item["subtitle"] == "Run: gh auth status --hostname github.com", item
assert item["valid"] is False
PY
  assert_eq "$(gh_starts)" 1 "auth hint retried gh immediately"
  pass "failed empty fetch with no cache shows the auth hint and does not write []"
}

test_failed_partial_fetch_does_not_replace_cache() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  local before
  before=$(cksum "$CACHE_FILE")
  set_mode fail-partial
  run_refresh
  [ "$REFRESH_STATUS" -ne 0 ] || fail "partial fetch reported success"
  assert_file_unchanged "$before"
  case "$(cat "$CACHE_FILE")" in
    *acme/partial*) fail "partial gh output was published" ;;
  esac
  no_temps || fail "partial temp published or left behind"
  pass "gh non-zero with valid NDJSON does not replace the cache"
}

test_zero_repo_success_replaces_cache_and_is_not_auth_error() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  set_mode zero
  run_refresh
  assert_eq "$REFRESH_STATUS" 0 "zero-repo refresh status"
  /usr/bin/python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == []' "$CACHE_FILE"
  [ ! -f "$FAIL_FILE" ] || fail "zero-repo success recorded a failure"
  run_filter ""
  /usr/bin/python3 - "$FILTER_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert "rerun" not in data, data
item = data["items"][0]
assert item["title"] == "No repositories", item
assert "gh auth status" not in item.get("subtitle", ""), item
assert item["valid"] is False
PY
  case "$FILTER_OUT" in
    *acme/old*) fail "old repos still served after a real empty account" ;;
  esac
  pass "zero-repo success is cached and is not the auth hint"
}

test_zero_repo_success_with_no_prior_cache() {
  setup_home
  set_mode zero
  run_refresh
  assert_eq "$REFRESH_STATUS" 0 "zero-repo status"
  /usr/bin/python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == []' "$CACHE_FILE"
  run_filter ""
  assert_eq "$(titles_of "$FILTER_OUT")" "No repositories" "zero-repo title"
  case "$FILTER_OUT" in
    *No\ repos\ returned*) fail "auth hint used for a successful empty account" ;;
  esac
  pass "first successful zero-repo fetch is not an auth error"
}

test_interrupted_refresh_leaves_cache() {
  setup_home
  export GH_SLEEP=30
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  local before pid
  before=$(cksum "$CACHE_FILE")
  set_mode slow
  ALFRED_GH_REFRESH=1 "$SCRIPT" >"$HOME/refresh.out" 2>"$HOME/refresh.err" &
  echo $! > "$HOME/direct.pid"
  pid=$!
  gh_running() { [ -s "$HOME/gh.pids" ]; }
  wait_until gh_running || fail "gh never started: $(cat "$HOME/refresh.err" 2>/dev/null)"
  kill -TERM "$pid"
  local i
  for i in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  kill -0 "$pid" 2>/dev/null && fail "refresh survived SIGTERM"
  wait "$pid" 2>/dev/null || true
  assert_file_unchanged "$before"
  no_temps || fail "interrupted refresh left $(ls -a "$CACHE_DIR")"
  lock_is_free || fail "lock stuck after interrupt"
  case "$(cat "$CACHE_FILE")" in
    *acme/new*) fail "interrupted refresh published new data" ;;
  esac
  pass "interrupted refresh leaves the old cache and no partial file"
}

test_concurrent_refreshes_single_flight() {
  setup_home
  export GH_SLEEP=3
  set_mode overlap
  ALFRED_GH_REFRESH=1 "$SCRIPT" >"$HOME/r1.out" 2>"$HOME/r1.err" &
  local p1=$!
  echo "$p1" > "$HOME/direct.pid"
  pid_written() { [ -s "$PID_FILE" ]; }
  wait_until pid_written || fail "first refresh never took the lock: $(cat "$HOME/r1.err" 2>/dev/null)"
  local start_ns end_ns elapsed_ms status2
  start_ns=$(date +%s%N)
  set +e
  ALFRED_GH_REFRESH=1 "$SCRIPT" >"$HOME/r2.out" 2>"$HOME/r2.err"
  status2=$?
  set -e
  end_ns=$(date +%s%N)
  elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
  [ "$status2" -eq 0 ] || fail "second refresh status $status2"
  [ "$elapsed_ms" -lt 1500 ] || fail "second refresh blocked for ${elapsed_ms}ms"
  gh_running() { [ "$(gh_starts)" -ge 1 ]; }
  wait_until gh_running || fail "gh never started"
  assert_eq "$(gh_starts)" 1 "gh invocations"
  if [ -f "$HOME/gh.log" ] && grep -q OVERLAP "$HOME/gh.log"; then
    fail "two gh processes overlapped"
  fi
  local i
  for i in $(seq 1 80); do
    kill -0 "$p1" 2>/dev/null || break
    sleep 0.05
  done
  kill -0 "$p1" 2>/dev/null && fail "first refresh hung"
  wait "$p1" || fail "first refresh failed"
  /usr/bin/python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
assert [r["nameWithOwner"] for r in data] == ["acme/one"], data
' "$CACHE_FILE"
  pass "only one refresh runs at a time"
}

test_first_run_returns_building_quickly() {
  setup_home
  export GH_SLEEP=30
  set_mode slow
  run_filter ""
  assert_eq "$FILTER_STATUS" 0 "first-run status (124 means it blocked)"
  [ ! -e "$CACHE_FILE" ] || fail "first run wrote a cache before gh finished: $(cat "$CACHE_FILE")"
  /usr/bin/python3 - "$FILTER_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
rerun = data.get("rerun")
assert isinstance(rerun, (int, float)) and 0.1 <= float(rerun) <= 5, data
item = data["items"][0]
assert item["title"] == "Building cache…", item
assert item["valid"] is False
assert "acme/new" not in json.dumps(data)
PY
  pass "first run returns Building cache… instead of blocking"
}

test_partial_cache_file_is_not_served() {
  setup_home
  export GH_SLEEP=30
  printf '%s' '[{"nameWithOwner":' > "$CACHE_FILE"
  set_mode slow
  run_filter ""
  assert_eq "$FILTER_STATUS" 0 "partial filter status"
  /usr/bin/python3 - "$FILTER_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["items"][0]["title"] == "Building cache…", data
assert "Traceback" not in sys.argv[1]
PY
  assert_eq "$(head -c 18 "$CACHE_FILE")" '[{"nameWithOwner":' "partial cache was overwritten or parsed"
  pass "partial cache file is not read as results"
}

test_temp_file_is_not_served() {
  setup_home
  seed_cache '[{"nameWithOwner":"acme/old","description":"kept","url":"https://github.com/acme/old"}]'
  printf '%s' '[{"nameWithOwner":"evil/partial","description":"nope","url":"https://github.com/evil/partial"}]' \
    > "$CACHE_DIR/.repos-tester.tmp.fake"
  run_filter ""
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/old" "served title"
  case "$FILTER_OUT" in
    *evil/partial*) fail "temp file was served" ;;
  esac
  pass "a temp file sitting next to the cache is never served"
}

test_background_refresh_then_results() {
  setup_home
  write_repos '{"nameWithOwner":"acme/ready","description":"ship it","url":"https://github.com/acme/ready"}'
  set_mode ok
  run_filter ""
  assert_eq "$FILTER_STATUS" 0 "building status"
  assert_eq "$(titles_of "$FILTER_OUT")" "Building cache…" "first response"
  wait_until cache_ready || fail "background refresh did not publish: err=$(cat "$HOME/filter.err" 2>/dev/null) refresh log missing"
  run_filter "ready"
  assert_eq "$(titles_of "$FILTER_OUT")" "acme/ready" "results after ready"
  printf '%s' "$FILTER_OUT" | /usr/bin/python3 -c '
import json, sys
data = json.load(sys.stdin)
assert "rerun" not in data
assert data["items"][0]["arg"] == "https://github.com/acme/ready"
'
  assert_eq "$(gh_starts)" 1 "extra gh calls"
  pass "background build publishes, then the filter serves it"
}

test_fresh_cache_served_without_calling_gh
test_query_filters_cached_repos
test_stale_cache_served_while_refresh_runs
test_successful_refresh_swaps_complete_cache
test_failed_empty_fetch_does_not_replace_cache
test_failed_empty_fetch_without_cache_is_auth_hint
test_failed_partial_fetch_does_not_replace_cache
test_zero_repo_success_replaces_cache_and_is_not_auth_error
test_zero_repo_success_with_no_prior_cache
test_interrupted_refresh_leaves_cache
test_concurrent_refreshes_single_flight
test_first_run_returns_building_quickly
test_partial_cache_file_is_not_served
test_temp_file_is_not_served
test_background_refresh_then_results

teardown_home "$HOME" || true
echo "all cache refresh tests passed"
