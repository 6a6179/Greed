SHELL := /bin/bash
PKG := Packages/GreedKit

.PHONY: gen test ios-test mac-test ipa mac smoke open clean hev engine-test

gen:
	xcodegen generate --spec project.yml

# The two load tests keep every core busy for most of a minute, and a link test that ran beside one on a small hosted
# machine missed its checks and reported a lost link. So they run by themselves, after everything else.
LOAD_TESTS := fiveHundredConcurrentSessions|streamsLargeTransfersBothWaysWithMatchingSHA256

test:
	swift test --package-path $(PKG) $(SWIFTPM_FLAGS) --skip '$(LOAD_TESTS)'
	swift test --package-path $(PKG) $(SWIFTPM_FLAGS) --filter '$(LOAD_TESTS)'

# The GreedPhoneKit tests (PhoneController, keepalive layers, journal) exist only for iOS, so `test` never runs them.
ios-test:
	scripts/ios-test.sh

# The Mac app's own unit tests are in the Xcode project, so `test` never runs them either.
mac-test:
	scripts/mac-test.sh

ipa:
	scripts/build-ipa.sh

mac:
	scripts/build-mac.sh

hev:
	scripts/build-hev.sh

build/hev/greed-tun: scripts/build-hev.sh Mac/GreedTun/main.c
	scripts/build-hev.sh

engine-test: build/hev/greed-tun
	Mac/GreedTun/tests/run.sh

smoke:
	scripts/smoke-sim.sh

open: gen
	open Greed.xcodeproj

clean:
	rm -rf build Greed.xcodeproj $(PKG)/.build
