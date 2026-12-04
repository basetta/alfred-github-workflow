#!/bin/bash

# Alfred script filter: list GitHub repos visible to the active gh account.
# Alfred passes the typed query as $1.
QUERY="${1:-}"

CACHE_DIR="${HOME}/Library/Caches/org.pupazzo.github-alfred"

# Read active gh user for github.com from local config (fast — no network).
# Falls back to "anon" if hosts.yml is missing or unreadable. Used to scope
# the cache per-account so switching gh accounts doesn't serve stale results.
GH_USER=$(awk '
  /^github\.com:/         { in_host=1; next }
  /^[^ \t]/               { in_host=0 }
  in_host && /^[ \t]+user:/ { print $2; exit }
' "${HOME}/.config/gh/hosts.yml" 2>/dev/null)
GH_USER="${GH_USER:-anon}"

CACHE_FILE="${CACHE_DIR}/repos-${GH_USER}.json"
LOCK_FILE="${CACHE_DIR}/.repos-${GH_USER}.lock"
PID_FILE="${CACHE_DIR}/.repos-${GH_USER}.pid"
FAIL_FILE="${CACHE_FILE}.failed"

STALE_SECS=60            # kick a background refresh after this
FAIL_COOLDOWN_SECS=30    # don't hammer gh after a failed fetch
RERUN_SECS=1             # Alfred re-runs the filter while the first cache is built

mkdir -p "$CACHE_DIR"

# Find gh on PATH (covers Intel /usr/local, Apple Silicon /opt/homebrew, custom installs)
GH="$(command -v gh || true)"
if [ -z "$GH" ]; then
  for candidate in /opt/homebrew/bin/gh /usr/local/bin/gh; do
    [ -x "$candidate" ] && GH="$candidate" && break
  done
fi

# mtime in seconds, or empty if the path is missing. BSD stat first, then GNU,
# and only accept a numeric result — GNU `stat -f` prints a filesystem report.
file_mtime() {
  local mtime path="$1"
  [ -e "$path" ] || return 0
  if mtime=$(stat -f %m "$path" 2>/dev/null) && [[ "$mtime" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$mtime"
    return 0
  fi
  if mtime=$(stat -c %Y "$path" 2>/dev/null) && [[ "$mtime" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$mtime"
    return 0
  fi
  echo 0
}

cache_age() {
  local mtime now
  mtime=$(file_mtime "$CACHE_FILE")
  [ -n "$mtime" ] || return 0
  now=$(date +%s)
  echo $(( now - mtime ))
}

# True when the file is a complete JSON array (including []).
# A half-written file fails this and is never turned into Alfred items.
json_array_file() {
  [ -f "$1" ] && [ -s "$1" ] || return 1
  /usr/bin/python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(data, list) else 1)
' "$1" 2>/dev/null
}

cache_is_valid() {
  json_array_file "$CACHE_FILE"
}

recently_failed() {
  local mtime now
  mtime=$(file_mtime "$FAIL_FILE")
  [ -n "$mtime" ] || return 1
  now=$(date +%s)
  [ $(( now - mtime )) -lt "$FAIL_COOLDOWN_SECS" ]
}

# Best-effort: the flock inside refresh_cache is what actually prevents two
# fetches. This only avoids spawning a second process while one is alive.
refresh_in_progress() {
  local pid args
  [ -f "$PID_FILE" ] || return 1
  pid=$(tr -cd '0-9' < "$PID_FILE")
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  args=$(ps -p "$pid" -o args= 2>/dev/null || true)
  case "$args" in
    *repos.sh*) return 0 ;;
    *) return 1 ;;
  esac
}

# Fetch repos into $1. Exit status is gh's, not Python's.
#
# stderr from gh is discarded, and an empty stdin still makes Python emit [].
# That file is two bytes, so a non-empty check treats a failed (or silent) gh
# as success and `mv` would replace a good cache — which also hides the auth
# hint. pipefail keeps gh's status. A genuine zero-repo account is the other
# case: gh exits 0, Python emits [], and the caller publishes that array.
fetch_into() {
  local dest="$1" status
  set -o pipefail
  GH_HOST=github.com "$GH" api --paginate \
    "user/repos?per_page=100&affiliation=owner,collaborator,organization_member" \
    --jq '.[] | {nameWithOwner: .full_name, description: .description, url: .html_url}' \
    2>/dev/null \
    | /usr/bin/python3 -c '
import sys, json
seen = set()
out = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    repo = json.loads(line)
    url = repo.get("url")
    if url in seen:
        continue
    seen.add(url)
    out.append(repo)
json.dump(out, sys.stdout)
' > "$dest"
  status=$?
  set +o pipefail
  return "$status"
}

# Held only for the life of this process. Closing fd 9 releases it, including
# on crash. A second refresh gets LOCK_NB failure and exits without fetching.
acquire_lock() {
  exec 9>"$LOCK_FILE" || return 1
  /usr/bin/python3 -c '
import fcntl, sys
try:
    fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(1)
' 9
}

release_lock() {
  exec 9>&- 2>/dev/null || true
}

# Globals so the EXIT trap can still see them after refresh_cache returns.
tmp=""
writer=""

cleanup_refresh() {
  if [ -n "$writer" ]; then
    kill -TERM -- "-$writer" 2>/dev/null || kill -TERM "$writer" 2>/dev/null || true
    wait "$writer" 2>/dev/null || true
    writer=""
  fi
  if [ -n "$tmp" ]; then
    rm -f "$tmp"
    tmp=""
  fi
  rm -f "$PID_FILE"
  release_lock
}

on_refresh_signal() {
  # Interrupted fetch: drop the temp file, keep the published cache, and do
  # not record a failure (the next query may retry immediately).
  cleanup_refresh
  exit 1
}

cleanup_stale_temps() {
  local f
  for f in "$CACHE_DIR"/.repos-"${GH_USER}".tmp.*; do
    [ -f "$f" ] || continue
    rm -f "$f"
  done
}

refresh_cache() {
  if ! acquire_lock; then
    release_lock
    return 0
  fi

  tmp=""
  writer=""
  trap cleanup_refresh EXIT
  trap on_refresh_signal INT TERM

  printf '%s\n' "$$" > "$PID_FILE"
  # Safe: we hold the lock, so nothing else is writing these.
  cleanup_stale_temps
  # A new attempt supersedes the cooldown marker. It is put back on failure.
  rm -f "$FAIL_FILE"

  tmp=$(mktemp "${CACHE_DIR}/.repos-${GH_USER}.tmp.XXXXXX") || {
    touch "$FAIL_FILE"
    return 1
  }

  # Own process group so a signal can kill gh and Python, not just this shell.
  set -m || true
  ( fetch_into "$tmp" ) &
  writer=$!
  wait "$writer"
  status=$?
  writer=""

  # Non-zero covers gh failure, a killed pipeline, and Python rejecting a
  # line. Python may already have written [] or a short valid array; that
  # file stays a temp and is removed. Never rename it onto the cache.
  if [ "$status" -ne 0 ] || ! json_array_file "$tmp"; then
    touch "$FAIL_FILE"
    return 1
  fi

  # Includes a successful zero-repo fetch, whose body is [].
  mv -f "$tmp" "$CACHE_FILE"
  tmp=""
  rm -f "$FAIL_FILE"
  return 0
}

start_background_refresh() {
  if refresh_in_progress || recently_failed; then
    return 0
  fi
  # Detach so Alfred tearing down the script filter does not kill the fetch.
  # The inner nohup ignores SIGHUP; stdout is closed so Alfred does not wait.
  (
    ALFRED_GH_REFRESH=1 nohup "${BASH:-/bin/bash}" "$0" </dev/null >/dev/null 2>&1 &
  ) </dev/null >/dev/null 2>&1 &
}

emit_building() {
  cat <<JSON
{"rerun":${RERUN_SECS},"skipknowledge":true,"items":[{"title":"Building cache…","subtitle":"Fetching your GitHub repos. Results will appear here when the cache is ready.","valid":false}]}
JSON
}

emit_auth_hint() {
  cat <<'JSON'
{"items":[{"title":"No repos returned","subtitle":"Run: gh auth status --hostname github.com","valid":false}]}
JSON
}

serve_results() {
  /usr/bin/python3 -c '
import sys, json
with open(sys.argv[1]) as f:
    data = json.load(f)

# A successful fetch of zero repos is cached as []. That is not an auth
# failure — those never publish a cache and use a different Alfred item.
if not data:
    print(json.dumps({"items": [{
        "title": "No repositories",
        "subtitle": "The active gh account has no visible repos on github.com",
        "valid": False,
    }]}))
    sys.exit(0)

# Split query into whitespace-separated terms; each term must appear
# somewhere in the haystack (org, repo name, or description).
terms = (sys.argv[2] if len(sys.argv) > 2 else "").lower().split()

def score(name, desc, terms):
    """Lower is better. Boost exact repo-name matches; otherwise just match."""
    haystack = (name + " " + desc).lower()
    for t in terms:
        if t not in haystack:
            return None
    if not terms:
        return (2, name.lower())
    repo = name.split("/", 1)[-1].lower()
    full_query = " ".join(terms)
    if repo == full_query:
        return (0, name.lower())
    if full_query in repo:
        return (1, name.lower())
    return (2, name.lower())

ranked = []
for repo in data:
    name = repo.get("nameWithOwner") or ""
    desc = repo.get("description") or ""
    url  = repo.get("url") or ""
    s = score(name, desc, terms)
    if s is None:
        continue
    ranked.append((s, {
        "uid": url,
        "title": name,
        "subtitle": desc,
        "arg": url,
        "autocomplete": name,
        "icon": {"path": "repo.png"},
    }))

ranked.sort(key=lambda x: x[0])
print(json.dumps({"items": [item for _, item in ranked]}))
' "$CACHE_FILE" "$QUERY"
}

if [ -z "$GH" ]; then
  if [ "${ALFRED_GH_REFRESH:-}" = "1" ]; then
    touch "$FAIL_FILE"
    exit 1
  fi
  cat <<'JSON'
{"items":[{"title":"gh CLI not found","subtitle":"Install with: brew install gh","valid":false}]}
JSON
  exit 0
fi

# Internal entry point used by the detached refresh. No Alfred JSON.
if [ "${ALFRED_GH_REFRESH:-}" = "1" ]; then
  refresh_cache
  exit $?
fi

# A valid cache is served even while a refresh is running, and however old it is.
if cache_is_valid; then
  age=$(cache_age)
  if [ -n "$age" ] && [ "$age" -gt "$STALE_SECS" ]; then
    start_background_refresh
  fi
  serve_results
  exit 0
fi

# Nothing usable (missing, empty, or partial). Never parse it as results.
if refresh_in_progress; then
  emit_building
  exit 0
fi

if recently_failed; then
  emit_auth_hint
  exit 0
fi

start_background_refresh
emit_building
exit 0
