XCODEPROJ := app/WebSerial.xcodeproj

.PHONY: all ext generate build build-unsigned test clean

all: build

ext:
	cd extension && npm run build

generate: ext
	cd app && xcodegen generate

build: generate
	xcodebuild -project "$(XCODEPROJ)" -scheme WebSerial -configuration Debug build

build-unsigned: generate
	xcodebuild -project "$(XCODEPROJ)" -scheme WebSerial -configuration Debug CODE_SIGNING_ALLOWED=NO build

test:
	cd extension && npm test
	cd app/SerialCore && swift test

clean:
	rm -rf extension/dist "$(XCODEPROJ)"
	cd app/SerialCore && swift package clean
