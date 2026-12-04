# alfred-github-workflow

An [Alfred](https://www.alfredapp.com/) workflow that lists every GitHub repo your active `gh` account can see and opens them in your default browser — focusing an existing tab if one is already open in Chrome or Safari.

## Features

- 🔍 Fuzzy substring search across `org/repo` and descriptions — every repo you can access (personal, collaborator, org membership), no hardcoded org
- ⚡ Local disk cache keyed per `gh` account — served immediately, refreshed in the background
- 🪟 Focuses an existing Chrome or Safari tab instead of opening duplicates
- 🔁 `gh-switch` keyword to flip the active `gh` account from inside Alfred
- 📑 Full pagination — works with accounts that span thousands of repos

## Install

1. Download the latest `github-alfred.alfredworkflow` from [Releases](../../releases/latest).
2. Double-click to import it into Alfred.

## Requirements

- macOS with [Alfred 5](https://www.alfredapp.com/) and the Powerpack
- [`gh` CLI](https://cli.github.com/) — `brew install gh`
- Authenticated: `gh auth login --hostname github.com`

## Usage

In Alfred, type:

```
gh                  → list every repo the active gh account can see
gh device           → filter by substring
gh foo bar          → match multiple terms (any order)
gh-switch           → list gh accounts; ↵ to switch the active one
gh-switch basetta   → filter the account list
```

Press <kbd>↵</kbd> on a result to open it in your default browser.

## Browser tab focusing

When a result is selected, the workflow checks Chrome and Safari for an existing tab with the same URL. If found, that tab is focused instead of opening a new one.

For **Firefox, Zen, and other Firefox-family browsers**, the workflow just opens the URL through the system default — meaning a new tab is opened even if the URL is already in another tab. This is a Firefox limitation (Firefox does not expose its tabs via AppleScript and has no preference for "switch to existing tab"), not something this workflow can work around without fragile UI scripting.

If you need deduplication for Firefox/Zen, configure a browser-picker like [Choosy](https://www.choosyosx.com/) as your default browser — it can route URLs to the browser that already has them open.

## Cache

Each `gh` account has its own cache file:

```
~/Library/Caches/org.pupazzo.github-alfred/repos-<gh-user>.json
```

- When the file exists and is valid JSON, Alfred serves it immediately — including while a refresh is running, and no matter how old it is
- If it is older than 60s, one refresh runs in the background. The new list is written to a temporary file in the same directory and replaces the cache only after `gh` exits successfully and the file is a JSON array. The replace is an atomic rename, so a reader never sees a half-written file
- A failed or interrupted `gh` fetch does not replace the cache. `gh` exiting non-zero — including when it prints nothing or only part of the list — used to be saved as `[]` (or a short array) and would wipe a good cache. That no longer happens. With no cache yet, Alfred shows the `gh auth status` hint instead of an empty list
- A successful fetch that really returns zero repos is a separate case: it is stored as `[]` and shown as "No repositories", not the auth hint
- The first search for an account with no cache returns a "Building cache…" row immediately. Alfred re-runs the script until the list is ready, instead of blocking on the full `gh` pagination
- Switching accounts via `gh-switch` (or `gh auth switch` in a terminal) picks up the corresponding cache automatically; if there is no cache yet for the new account, that first query shows "Building cache…" and then the repos
- Delete a file to force a rebuild: `rm ~/Library/Caches/org.pupazzo.github-alfred/repos-*.json`

## Development

```
make build      # produces github-alfred.alfredworkflow
make install    # build and open in Alfred
make test       # cache refresh tests
make clean      # remove the built bundle
```

## Releasing

Push a `v*` tag and a GitHub Action builds the workflow and attaches it to a Release:

```bash
git tag v1.2.0
git push origin v1.2.0
```

## License

MIT
