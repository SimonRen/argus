# Argus — a macOS menubar app for Claude Code, Codex and Antigravity CLI logins and allowances.
#
#   make build                   app bundle in build/ (argus-cli inside it), ad-hoc signed (the dev build)
#   make dev                     build, quit a running Argus, open the fresh one
#   make test                    swift test
#   make check                   version check + sandbox guards + build + test: the gate CI runs
#   make install                 copy the build to ~/Applications (Launch at login needs it there)
#   make run                     install, then open the installed copy
#   make bump VERSION=x.y.z      set VERSION and roll CHANGELOG.md's [Unreleased] into [x.y.z]
#   make release VERSION=x.y.z   Developer ID signed, notarized, stapled DMG → releases/   (human-run)
#   make publish VERSION=x.y.z   attach that DMG to a GitHub release v<x.y.z>              (human-run)
#   make clean                   delete build products (releases/ is kept)

SCRATCH ?= .build
OUT ?= build
# Signing identity; "-" is ad-hoc. The release passes the Developer ID.
SIGN ?= -
# Extra codesign flags; the release adds the hardened runtime and a secure timestamp.
CODESIGN_FLAGS ?=
# Extra swift build flags; the release pins the Apple-silicon slice.
SWIFT_FLAGS ?=
# The Swift driver links through `clang --sysroot`, which records the deployment target as the SDK version; -isysroot
# makes clang record the real SDK, so macOS 26 does not run Argus in its old-SDK compatibility mode.
SDK_FLAGS := -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$(shell xcrun --show-sdk-path)"

APP := $(OUT)/Argus.app
SPARKLE = $(APP)/Contents/Frameworks/Sparkle.framework
INSTALLED := $(HOME)/Applications/Argus.app
PLIST := Resources/Info.plist
# The version lives in VERSION (Semantic Versioning); the build number is the commit count, so it only grows on main.
APP_VERSION := $(shell cat VERSION)
BUILD_NUMBER := $(shell git rev-list --count HEAD 2>/dev/null || echo 0)
BIN = $$(swift build -c release $(SWIFT_FLAGS) $(SDK_FLAGS) --scratch-path "$(SCRATCH)" --show-bin-path)

.PHONY: build dev test check version-check guard install run bump release publish clean

build:
	swift build -c release $(SWIFT_FLAGS) $(SDK_FLAGS) --scratch-path "$(SCRATCH)" --product Argus
	swift build -c release $(SWIFT_FLAGS) $(SDK_FLAGS) --scratch-path "$(SCRATCH)" --product argus-cli
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp "$(BIN)/Argus" "$(APP)/Contents/MacOS/Argus"
	# The command-line companion ships in the bundle, so Sparkle updates it with the app. Not "argus": APFS is
	# case-insensitive, and that would be the app's own executable.
	cp "$(BIN)/argus-cli" "$(APP)/Contents/MacOS/argus-cli"
	cp Resources/AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	cp Resources/ToolIcons/* "$(APP)/Contents/Resources/"
	cp "$(PLIST)" "$(APP)/Contents/Info.plist"
	plutil -replace CFBundleShortVersionString -string "$(APP_VERSION)" "$(APP)/Contents/Info.plist"
	plutil -replace CFBundleVersion -string "$(BUILD_NUMBER)" "$(APP)/Contents/Info.plist"
	# Sparkle, the updater. Argus is not sandboxed, so the framework's XPC services are left out; its helpers are
	# signed inside out, each with the app's identity and flags, before the app itself.
	ditto "$(BIN)/Sparkle.framework" "$(SPARKLE)"
	rm -rf "$(SPARKLE)/XPCServices" "$(SPARKLE)/Versions/B/XPCServices"
	xattr -cr "$(APP)"
	codesign --force --sign "$(SIGN)" $(CODESIGN_FLAGS) "$(SPARKLE)/Versions/B/Autoupdate"
	codesign --force --sign "$(SIGN)" $(CODESIGN_FLAGS) "$(SPARKLE)/Versions/B/Updater.app"
	codesign --force --sign "$(SIGN)" $(CODESIGN_FLAGS) "$(SPARKLE)"
	codesign --force --sign "$(SIGN)" $(CODESIGN_FLAGS) "$(APP)/Contents/MacOS/argus-cli"
	codesign --force --sign "$(SIGN)" $(CODESIGN_FLAGS) "$(APP)"
	codesign --verify --deep --strict "$(APP)"

# The single-instance lock would otherwise keep the stale copy and quit the fresh one.
dev: build
	@killall Argus 2>/dev/null || true
	@open "$(APP)"
	@echo "▶ launched $(APP)"

test:
	swift test

check: version-check guard build test

version-check:
	@echo "$(APP_VERSION)" | grep -qEx '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' || { echo "VERSION must hold one x.y.z version (Semantic Versioning), not \"$(APP_VERSION)\"" >&2; exit 1; }
	@grep -q '^## \[Unreleased\]$$' CHANGELOG.md || { echo "CHANGELOG.md needs a '## [Unreleased]' heading" >&2; exit 1; }

# The core and the tests never reach the owner's home folder, login keychain, Application Support, standard defaults or
# shared URL session; only the app target (Sources/Argus) builds the live environment. Tests run the real `security`
# only through TestGuardedSecurity: given a keychain path that doesn't exist, `security` writes the login keychain.
guard:
	@! grep -rnE 'homeDirectoryForCurrentUser|NSHomeDirectory|URL\.homeDirectory|\.homeDirectory\b|applicationSupportDirectory|expandingTildeInPath|getenv\(|ProcessInfo\.processInfo\.environment|getpwuid|UserDefaults\.standard|URLSession\.shared|NSUserName' Sources/ArgusCore Tests || { echo "guard: the lines above reach the owner's real environment from the core or the tests" >&2; exit 1; }
	@! grep -rnE '\.login\b|login\.keychain|Library/Keychains' Tests || { echo "guard: the lines above name the login keychain in the tests" >&2; exit 1; }
	@! grep -rn 'SecurityCLI(' Tests | grep -v '^Tests/ArgusCoreTests/Support/' || { echo "guard: the lines above run the real security tool outside Tests/ArgusCoreTests/Support/ (use TestGuardedSecurity)" >&2; exit 1; }

install: build
	mkdir -p "$(HOME)/Applications"
	rm -rf "$(INSTALLED)"
	cp -R "$(APP)" "$(INSTALLED)"

run: install
	@killall Argus 2>/dev/null || true
	open "$(INSTALLED)"

bump:
	scripts/bump.sh $(VERSION)

# HUMAN-RUN ONLY: needs the Developer ID in the login keychain and a notarytool profile (see scripts/release.sh).
release:
	scripts/release.sh $(VERSION)

# HUMAN-RUN ONLY: pushes the release tag and creates the release on GitHub.
publish:
	scripts/publish.sh $(VERSION)

clean:
	rm -rf .build .build-bundle-test build build_release
