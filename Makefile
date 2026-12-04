BUNDLE := github-alfred.alfredworkflow
SRC_DIR := workflow
SRC_FILES := info.plist repos.sh open_repo.applescript switch_list.sh switch_do.sh icon.png repo.png

.PHONY: build clean install test stamp-version

build: $(BUNDLE)

$(BUNDLE): $(addprefix $(SRC_DIR)/,$(SRC_FILES))
	cd $(SRC_DIR) && zip -r ../$(BUNDLE) $(SRC_FILES) -x "*.DS_Store"

clean:
	rm -f $(BUNDLE)

install: build
	open $(BUNDLE)

test:
	bash tests/cache_refresh_test.sh
	bash tests/switch_accounts_test.sh
	bash tests/stamp_version_test.sh

# VERSION is the tag without a leading v (v1.2.0 -> 1.2.0). Release calls this
# before `make build` so the zipped workflow carries the tag's version.
stamp-version:
	@test -n "$(VERSION)" || { echo "VERSION is required, without a leading v (e.g. 1.2.0)" >&2; exit 1; }
	python3 scripts/stamp_plist_version.py "$(SRC_DIR)/info.plist" "$(VERSION)"
