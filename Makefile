SHELL := /bin/bash
.DEFAULT_GOAL := app

VERSION ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' | grep . || echo 1.0.0)
DIST_DIR ?= dist
APP_BUNDLE := $(DIST_DIR)/TubeGuide.app
INSTALL_DIR ?= /Applications

UNIVERSAL ?= 0
OAUTH_CLIENT_ID ?=
ENTITLEMENTS ?=
PROVISIONING_PROFILE ?=
SKIP_NOTARIZE ?= 0
TEST_ARGS ?=

BUILD_APP_FLAGS := --version "$(VERSION)" --output-dir "$(DIST_DIR)"
ifeq ($(UNIVERSAL),1)
BUILD_APP_FLAGS += --universal
endif
ifneq ($(strip $(OAUTH_CLIENT_ID)),)
BUILD_APP_FLAGS += --oauth-client-id "$(OAUTH_CLIENT_ID)"
endif
ifneq ($(strip $(ENTITLEMENTS)),)
BUILD_APP_FLAGS += --entitlements "$(ENTITLEMENTS)"
endif
ifneq ($(strip $(PROVISIONING_PROFILE)),)
BUILD_APP_FLAGS += --provisioning-profile "$(PROVISIONING_PROFILE)"
endif

PACKAGE_DMG_FLAGS := --version "$(VERSION)" --app "$(APP_BUNDLE)" --output-dir "$(DIST_DIR)"
ifeq ($(SKIP_NOTARIZE),1)
PACKAGE_DMG_FLAGS += --skip-notarize
endif

.PHONY: app build release run open install dmg test test-parallel lint clean help

app: ## Build release TubeGuideMac and package dist/TubeGuide.app
	./Scripts/Release/build_app_bundle.sh $(BUILD_APP_FLAGS)

build: ## Build all Swift targets (debug)
	swift build

release: ## Build release TubeGuideMac binary only
	swift build -c release --product TubeGuideMac

run: ## Build and run TubeGuideMac (debug)
	swift run TubeGuideMac

open: app ## Build and launch dist/TubeGuide.app
	open "$(APP_BUNDLE)"

install: app ## Build and install TubeGuide.app into $(INSTALL_DIR) without Gatekeeper quarantine
	rm -rf "$(INSTALL_DIR)/TubeGuide.app"
	ditto "$(APP_BUNDLE)" "$(INSTALL_DIR)/TubeGuide.app"
	xattr -cr "$(INSTALL_DIR)/TubeGuide.app"
	@echo "Installed $(INSTALL_DIR)/TubeGuide.app (quarantine cleared)"

dmg: app ## Build TubeGuide.app and package DMG, SHA-256, and Homebrew Cask
	./Scripts/Release/package_dmg.sh $(PACKAGE_DMG_FLAGS)

test: ## Run offline Swift Testing suite (use TEST_ARGS="--filter ..." to narrow)
	./Scripts/test.sh $(TEST_ARGS)

test-parallel: ## Run offline Swift Testing suite in parallel
	./Scripts/test.sh --parallel $(TEST_ARGS)

lint: ## Run SwiftLint if installed
	@if command -v swiftlint >/dev/null 2>&1; then \
		swiftlint; \
	else \
		echo "swiftlint is not installed. Install with: brew install swiftlint"; \
	fi

clean: ## Clean Swift build cache and dist/ artifacts
	swift package clean
	rm -rf "$(DIST_DIR)"

help: ## Show available targets and configurable variables
	@echo "TubeGuide Makefile"
	@echo ""
	@echo "Usage: make [target] [VARIABLE=value]"
	@echo ""
	@echo "Targets:"
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z0-9_-]+:.*?## / {printf "  %-15s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo ""
	@echo "Variables:"
	@echo "  VERSION               App version (default: latest git tag or 1.0.0; current: $(VERSION))"
	@echo "  DIST_DIR              Output directory for .app/.dmg (default: dist)"
	@echo "  INSTALL_DIR           Install target directory (default: /Applications)"
	@echo "  UNIVERSAL=1           Build universal arm64 + x86_64 binary"
	@echo "  OAUTH_CLIENT_ID=...   Embed Google Desktop OAuth Client ID into Info.plist"
	@echo "  ENTITLEMENTS=...      Entitlements plist path for signed builds"
	@echo "  PROVISIONING_PROFILE= Developer ID provisioning profile path"
	@echo "  SKIP_NOTARIZE=1       Skip Apple notarization when packaging DMG"
	@echo "  TEST_ARGS=...         Extra flags forwarded to ./Scripts/test.sh"
