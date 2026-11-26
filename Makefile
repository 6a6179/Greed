SHELL := /bin/bash
PKG := Packages/GreedKit

.PHONY: gen test ipa mac smoke open clean

gen:
	xcodegen generate --spec project.yml

test:
	swift test --package-path $(PKG)

ipa:
	scripts/build-ipa.sh

mac:
	scripts/build-mac.sh

smoke:
	scripts/smoke-sim.sh

open: gen
	open Greed.xcodeproj

clean:
	rm -rf build Greed.xcodeproj $(PKG)/.build
