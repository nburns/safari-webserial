XCODEPROJ := app/WebSerial.xcodeproj
NOTARY_PROFILE ?= hister-safari-notary
DERIVED_DATA ?= build/DerivedData
RELEASE_APP = $(DERIVED_DATA)/Build/Products/Release/WebSerial.app
# WEBSERIAL_DEV=1 also compiles the app's dev-only hooks (chooser auto-select; docs/protocol.md, "Dev hooks").
SWIFT_DEV := $(if $(filter 1,$(WEBSERIAL_DEV)),SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) WEBSERIAL_DEV')

.PHONY: all ext generate build build-unsigned release release-app release-dmg notarize notarize-app install install-app test clean

all: build

ext:
	cd extension && npm run build

generate: ext
	cd app && xcodegen generate

build: generate
	xcodebuild -project "$(XCODEPROJ)" -scheme WebSerial -configuration Debug $(SWIFT_DEV) build

build-unsigned: generate
	xcodebuild -project "$(XCODEPROJ)" -scheme WebSerial -configuration Debug CODE_SIGNING_ALLOWED=NO $(SWIFT_DEV) build

release: generate
	$(MAKE) release-app

# Builds from whatever is in extension/dist; spike/install-variant.sh overlays it first.
release-app:
	xcodebuild -project "$(XCODEPROJ)" -scheme WebSerial -configuration Release -derivedDataPath "$(DERIVED_DATA)" OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO $(SWIFT_DEV) build

notarize: release
	$(MAKE) notarize-app

notarize-app:
	NOTARY_PROFILE="$(NOTARY_PROFILE)" ./scripts/notarize.sh "$(RELEASE_APP)"

# Notarize, then point Safari at the result. WEBSERIAL_DEV=1 builds the extension with page-visible dev hooks.
install: notarize
	$(MAKE) install-app

install-app:
	./scripts/install-safari.sh "$(RELEASE_APP)"

# Signed, notarized, stapled DMG of a hookless Release build (refuses WEBSERIAL_DEV); output in build/release/.
release-dmg:
	NOTARY_PROFILE="$(NOTARY_PROFILE)" ./scripts/release.sh

# swift test --no-parallel: LatencyActivity is process-wide and the fuzz suite uses tight chooser
# deadlines, so cross-suite parallel execution races (green locally, red on higher-core CI runners).
test:
	cd extension && npm test
	cd app/SerialCore && swift test --no-parallel

clean:
	rm -rf extension/dist "$(XCODEPROJ)"
	cd app/SerialCore && swift package clean
