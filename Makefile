# mkvplayer — build, run and verify. `make help` lists the targets.
#
#   make run FILE=movie.mkv           # play a movie (FILE is required; there is no default)
#   make run FILE=movie.mkv SUB=4     # also pick a subtitle track (SUB=0 turns subtitles off)

FILE      ?=
SUB       ?=
AT        ?= 39
SWIFTC    ?= swiftc

BUILD_DIR := build
BIN       := $(BUILD_DIR)/mkvplayer
APP       := $(BUILD_DIR)/MKVPlayer.app
RUN_LOG   := $(BUILD_DIR)/mkvplayer.log
SOURCES   := $(wildcard Sources/*.swift)
# Keep in sync with LSMinimumSystemVersion (Resources/Info.plist) and scripts/check-deps.sh. Without an
# explicit target swiftc stamps the host SDK's version, and LaunchServices refuses to open the app.
MACOS_MIN := 14.0
ARCH      := $(shell uname -m)
# The module cache lives in build/: the default one under /var/folders is not always writable.
SWIFTFLAGS := -O -swift-version 5 -target $(ARCH)-apple-macos$(MACOS_MIN) -module-cache-path $(BUILD_DIR)/ModuleCache
PLAYER_ARGS := $(if $(SUB),--sub $(SUB))

.DEFAULT_GOAL := help
.PHONY: help deps setup hooks build run info snapshot test clean check-file

help: ## Show this help
	@echo "Usage: make <target> [FILE=movie.mkv] [SUB=track]   (FILE is required by run/info/snapshot/test)"
	@echo
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2}'

deps: ## Check that the macOS toolchain is installed
	@SWIFTC="$(SWIFTC)" sh scripts/check-deps.sh

setup: deps hooks ## Check dependencies and configure the git repo

hooks: ## Install the repo's git hooks (blocks committing media files)
	@if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
		if [ "$$(git config --get core.hooksPath)" != ".githooks" ]; then \
			git config core.hooksPath .githooks && echo "Installed git hooks from .githooks/"; \
		else \
			echo "Git hooks already installed"; \
		fi; \
		chmod +x .githooks/*; \
	else \
		echo "warning: not a git checkout, skipping hook installation"; \
	fi

build: deps $(APP) ## Compile build/mkvplayer and bundle build/MKVPlayer.app (incremental)

$(BIN): $(SOURCES) Makefile
	@mkdir -p $(BUILD_DIR)
	@echo "Compiling $(words $(SOURCES)) Swift files → $@"
	@$(SWIFTC) $(SWIFTFLAGS) -o $@ $(SOURCES)

# A real .app bundle: LaunchServices gives it focus, a Dock icon and its own menu bar name.
$(APP): $(BIN) Resources/Info.plist
	@echo "Bundling → $@"
	@rm -rf "$@" && mkdir -p "$@/Contents/MacOS"
	@cp Resources/Info.plist "$@/Contents/Info.plist"
	@cp $(BIN) "$@/Contents/MacOS/mkvplayer"
	@codesign --force --sign - "$@" >/dev/null 2>&1

check-file:
	@if [ -z "$(FILE)" ]; then \
		echo "error: no movie given. Usage: make $(MAKECMDGOALS) FILE=/path/to/movie.mkv [SUB=N]" >&2; \
		exit 1; \
	fi
	@if [ ! -f "$(FILE)" ]; then \
		echo "error: movie file '$(FILE)' not found." >&2; \
		exit 1; \
	fi

run: check-file setup build ## Play FILE (optionally SUB=<track number>); logs go to build/mkvplayer.log
	@echo "Playing $(FILE) (log: $(RUN_LOG))"
	@open -W -n "$(APP)" --stdout "$(CURDIR)/$(RUN_LOG)" --stderr "$(CURDIR)/$(RUN_LOG)" \
		--args "$$(cd "$$(dirname "$(FILE)")" && pwd)/$$(basename "$(FILE)")" $(PLAYER_ARGS)

info: check-file build ## Print the tracks of FILE
	@$(BIN) "$(FILE)" --info

snapshot: check-file build ## Save the frame at AT seconds with subtitles to build/snapshot.png
	$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/snapshot.png $(PLAYER_ARGS)

test: check-file build ## Self-test: decode + subtitles snapshot, then live playback/seek check
	$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/test-snapshot.png $(PLAYER_ARGS)
	$(BIN) "$(FILE)" --autotest $(BUILD_DIR)/test-autotest.png $(PLAYER_ARGS)

clean: ## Remove build output
	rm -rf $(BUILD_DIR)
