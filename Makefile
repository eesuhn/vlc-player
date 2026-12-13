# vlc-player — build, run and verify. `make help` lists the targets.
#
#   make run                          # choose a movie from movies/ (resumes where you left off)
#   make run SUB=4                    # also pick a subtitle track (SUB=0 turns subtitles off)
#   make info movie.mkv               # info/snapshot/test take a movie: a path, or a name in movies/
#   make info FILE="odd  name.mkv"    # FILE= still works, e.g. for names with repeated spaces

FILE      ?=
MOVIE_GOALS := info snapshot test
MOVIES_DIR := movies
# Per-movie resume position and subtitle choice, written by the player.
HISTORY   := $(MOVIES_DIR)/.history.json
EMPTY :=
SPACE := $(EMPTY) $(EMPTY)

# Accept the movie as a plain argument: in `make run movie.mkv` everything after the first goal is
# taken as the path (rejoined with single spaces, so quoted names with spaces work) and turned into a
# silent phony goal so make doesn't try to build it.
ifneq ($(filter $(MOVIE_GOALS),$(firstword $(MAKECMDGOALS))),)
  MOVIE_ARGS := $(wordlist 2,$(words $(MAKECMDGOALS)),$(MAKECMDGOALS))
  ifneq ($(MOVIE_ARGS),)
    ifeq ($(origin FILE),command line)
      $(error give the movie either as an argument or as FILE=, not both)
    endif
    FILE := $(MOVIE_ARGS)
    .PHONY: $(MOVIE_ARGS)
    $(eval $(MOVIE_ARGS):;@:)
    ifneq ($(words $(MOVIE_ARGS)),1)
      # A quoted name with spaces arrives as a single goal; it can only be named with escaped spaces.
      MOVIE_GOAL := $(subst $(SPACE),\$(SPACE),$(MOVIE_ARGS))
      .PHONY: $(MOVIE_GOAL)
      $(eval $(MOVIE_GOAL):;@:)
    endif
  endif
endif
# A bare name that isn't in the current directory is looked up in the movie folder.
ifneq ($(FILE),)
  ifeq ($(shell [ ! -e "$(FILE)" ] && [ -f "$(MOVIES_DIR)/$(FILE)" ] && echo y),y)
    FILE := $(MOVIES_DIR)/$(FILE)
  endif
endif
SUB       ?=
AT        ?= 39
SWIFTC    ?= swiftc

BUILD_DIR := build
BIN       := $(BUILD_DIR)/vlc-player
APP       := $(BUILD_DIR)/vlc-player.app
RUN_LOG   := $(BUILD_DIR)/vlc-player.log
# Touched after a successful toolchain check, so routine builds skip it. `make deps` forces a re-check;
# editing the check script or `make clean` invalidates it.
DEPS_STAMP := $(BUILD_DIR)/.deps-ok
SOURCES   := $(wildcard Sources/*.swift)
# Make only notices sources that changed, not ones that were deleted or renamed. Record the file list;
# when the set differs, drop the binary so it is rebuilt (mtimes alone can tie: make 3.81 has 1 s resolution).
SOURCES_LIST := $(BUILD_DIR)/.sources
_ := $(shell mkdir -p $(BUILD_DIR) && echo '$(SOURCES)' | cmp -s - $(SOURCES_LIST) \
       || { echo '$(SOURCES)' > $(SOURCES_LIST); rm -f $(BIN); })
# Keep in sync with LSMinimumSystemVersion (Resources/Info.plist) and scripts/check-deps.sh. Without an
# explicit target swiftc stamps the host SDK's version, and LaunchServices refuses to open the app.
MACOS_MIN := 14.0
ARCH      := $(shell uname -m)
# The module cache lives in build/: the default one under /var/folders is not always writable.
SWIFTFLAGS := -O -swift-version 5 -target $(ARCH)-apple-macos$(MACOS_MIN) -module-cache-path $(BUILD_DIR)/ModuleCache
PLAYER_ARGS := $(if $(SUB),--sub $(SUB))
# Quiet by default: a rebuild prints one line, compiler diagnostics always show. V=1 echoes every command.
V ?= 0
Q := $(if $(filter 1,$(V)),,@)

.DEFAULT_GOAL := help
.PHONY: help deps setup hooks build run info snapshot test clean check-file

help: ## Show this help
	@echo "Usage: make <target> [movie.mkv] [SUB=track]   (info/snapshot/test need a movie; run picks one from $(MOVIES_DIR)/)"
	@echo
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2}'

deps: ## Check that the macOS toolchain is installed (always re-checks)
	@SWIFTC="$(SWIFTC)" sh scripts/check-deps.sh
	@mkdir -p $(BUILD_DIR) && touch $(DEPS_STAMP)

$(DEPS_STAMP): scripts/check-deps.sh
	@SWIFTC="$(SWIFTC)" sh scripts/check-deps.sh
	@mkdir -p $(BUILD_DIR) && touch $@

setup: deps hooks ## Check dependencies and configure the git repo

hooks: ## Install the repo's git hooks (blocks committing media files)
	@if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
		if [ "$$(git config --get core.hooksPath)" != ".githooks" ]; then \
			git config core.hooksPath .githooks && echo "Installed git hooks from .githooks/"; \
		fi; \
		chmod +x .githooks/*; \
	else \
		echo "warning: not a git checkout, skipping hook installation"; \
	fi

build: $(DEPS_STAMP) $(APP) ## Compile build/vlc-player and bundle build/vlc-player.app (incremental; V=1 for commands)
	@:

$(BIN): $(SOURCES) Makefile
	$(Q)mkdir -p $(BUILD_DIR)
	@echo "Building vlc-player…"
	$(Q)$(SWIFTC) $(SWIFTFLAGS) -o $@ $(SOURCES)

# A real .app bundle: LaunchServices gives it focus, a Dock icon and its own menu bar name.
$(APP): $(BIN) Resources/Info.plist
	$(Q)rm -rf "$@" && mkdir -p "$@/Contents/MacOS"
	$(Q)cp Resources/Info.plist "$@/Contents/Info.plist"
	$(Q)cp $(BIN) "$@/Contents/MacOS/vlc-player"
	$(Q)codesign --force --sign - "$@" >/dev/null 2>&1 || { echo "error: codesign failed for $@" >&2; exit 1; }

check-file:
	@if [ -z "$(FILE)" ]; then \
		echo "error: no movie given. Usage: make $(firstword $(MAKECMDGOALS)) /path/to/movie.mkv [SUB=N]" >&2; \
		exit 1; \
	fi
	@if [ ! -f "$(FILE)" ]; then \
		echo "error: movie file '$(FILE)' not found." >&2; \
		exit 1; \
	fi

run: $(DEPS_STAMP) hooks build ## Choose a movie from movies/ and play it [SUB=N]; logs go to build/vlc-player.log
	$(Q)sel=$$($(BIN) --pick $(MOVIES_DIR) --state "$(HISTORY)") || exit 1; [ -n "$$sel" ] || exit 0; \
	movie=$$(printf '%s\n' "$$sel" | sed -n 1p); start=$$(printf '%s\n' "$$sel" | sed -n 2p); \
	open -W -n "$(APP)" --stdout "$(CURDIR)/$(RUN_LOG)" --stderr "$(CURDIR)/$(RUN_LOG)" \
		--args "$$movie" --start "$$start" --state "$(CURDIR)/$(HISTORY)" $(PLAYER_ARGS)

info: check-file build ## Print the tracks: make info movie.mkv
	@$(BIN) "$(FILE)" --info

snapshot: check-file build ## Frame at AT seconds + subtitles → build/snapshot.png: make snapshot movie.mkv AT=120
	$(Q)$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/snapshot.png $(PLAYER_ARGS)

test: check-file build ## Self-test on a movie: snapshot, then live playback/seek/input/resume checks
	$(Q)$(BIN) "$(FILE)" --snapshot $(AT) $(BUILD_DIR)/test-snapshot.png $(PLAYER_ARGS)
	$(Q)rm -f $(BUILD_DIR)/test-history.json
	$(Q)$(BIN) "$(FILE)" --autotest $(BUILD_DIR)/test-autotest.png --start 30 --state $(BUILD_DIR)/test-history.json $(PLAYER_ARGS)

clean: ## Remove build output
	$(Q)rm -rf $(BUILD_DIR)
