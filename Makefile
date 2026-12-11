# mkvplayer — build, run and verify. `make help` lists the targets.
#
#   make run                          # play $(FILE) (default: shin-godzilla.mkv)
#   make run FILE=other.mkv SUB=4     # pick a file and subtitle track (SUB=0 turns subtitles off)

FILE      ?= shin-godzilla.mkv
SUB       ?=
AT        ?= 39
SWIFTC    ?= swiftc

BUILD_DIR := build
BIN       := $(BUILD_DIR)/mkvplayer
SOURCES   := $(wildcard Sources/*.swift)
# The module cache lives in build/: the default one under /var/folders is not always writable.
SWIFTFLAGS := -O -swift-version 5 -module-cache-path $(BUILD_DIR)/ModuleCache
PLAYER_ARGS := $(if $(SUB),--sub $(SUB))

.DEFAULT_GOAL := help
.PHONY: help deps setup hooks build run info snapshot test clean check-file

help: ## Show this help
	@echo "Usage: make <target> [FILE=movie.mkv] [SUB=track]"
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

build: deps $(BIN) ## Compile build/mkvplayer (incremental)

$(BIN): $(SOURCES) Makefile
	@mkdir -p $(BUILD_DIR)
	@echo "Compiling $(words $(SOURCES)) Swift files → $@"
	@$(SWIFTC) $(SWIFTFLAGS) -o $@ $(SOURCES)

check-file:
	@if [ ! -f "$(FILE)" ]; then \
		echo "error: movie file '$(FILE)' not found. Pass one with: make run FILE=/path/to/movie.mkv" >&2; \
		exit 1; \
	fi

run: setup build check-file ## Play FILE (optionally SUB=<track number>)
	$(BIN) "$(FILE)" $(PLAYER_ARGS)

info: build check-file ## Print the tracks of FILE
	@$(BIN) "$(FILE)" --info

snapshot: build check-file ## Save the frame at AT seconds with subtitles to build/snapshot.png
	$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/snapshot.png $(PLAYER_ARGS)

test: build check-file ## Self-test: decode + subtitles snapshot, then live playback/seek check
	$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/test-snapshot.png $(PLAYER_ARGS)
	$(BIN) "$(FILE)" --autotest $(BUILD_DIR)/test-autotest.png $(PLAYER_ARGS)

clean: ## Remove build output
	rm -rf $(BUILD_DIR)
