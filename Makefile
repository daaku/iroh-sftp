# make install TEAM=ABCDE12345 DEVICE=<udid>  build for and install on a connected device
# make ipa TEAM=ABCDE12345                     signed build/IrohSFTP.ipa (needs devices already registered)
# Device UDIDs: xcrun xctrace list devices. Team id: the OU of your Apple Development certificate.
# Signing uses the Xcode account, or an App Store Connect API key given as
# ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID.

TEAM ?=
PREFIX ?= org.daaku
DEVICE ?=
METHOD ?= debugging
OUT := build

ifdef ASC_KEY_PATH
AUTH := -authenticationKeyPath $(ASC_KEY_PATH) -authenticationKeyID $(ASC_KEY_ID) -authenticationKeyIssuerID $(ASC_ISSUER_ID)
endif
XCB := xcodebuild -project IrohSFTP.xcodeproj -scheme IrohSFTP -destination generic/platform=iOS BUNDLE_PREFIX=$(PREFIX)

.PHONY: build ipa install clean core IrohSFTP.xcodeproj

# The Rust core as a static library, and its Swift bindings. Cargo skips the work when nothing
# changed, and files are only replaced when they differ, so Xcode doesn't rebuild needlessly.
core:
	cd Core && IPHONEOS_DEPLOYMENT_TARGET=26.0 cargo build --release --target aarch64-apple-ios
	cd Core && cargo run -q -p uniffi-bindgen -- generate --language swift --no-format --out-dir ../$(OUT)/core \
		target/aarch64-apple-ios/release/libirohsftp.a
	mkdir -p Generated/core/include
	cmp -s $(OUT)/core/irohsftp.swift Generated/core/irohsftp.swift || cp $(OUT)/core/irohsftp.swift Generated/core/
	cmp -s $(OUT)/core/irohsftpFFI.h Generated/core/include/irohsftpFFI.h || cp $(OUT)/core/irohsftpFFI.h Generated/core/include/
	cmp -s $(OUT)/core/irohsftpFFI.modulemap Generated/core/include/module.modulemap || \
		cp $(OUT)/core/irohsftpFFI.modulemap Generated/core/include/module.modulemap

# Always regenerated, as it lists the source files; the cache skips it when nothing changed.
IrohSFTP.xcodeproj: core
	xcodegen generate --use-cache

# Compile without signing.
build: IrohSFTP.xcodeproj
	$(XCB) CODE_SIGNING_ALLOWED=NO build

ipa: IrohSFTP.xcodeproj
	@test -n "$(TEAM)" || (echo "set TEAM to your Apple developer team id" && exit 1)
	$(XCB) DEVELOPMENT_TEAM=$(TEAM) -allowProvisioningUpdates $(AUTH) -archivePath $(OUT)/IrohSFTP.xcarchive archive
	plutil -create xml1 $(OUT)/export.plist
	plutil -insert method -string $(METHOD) $(OUT)/export.plist
	plutil -insert teamID -string $(TEAM) $(OUT)/export.plist
	xcodebuild -exportArchive -archivePath $(OUT)/IrohSFTP.xcarchive -exportPath $(OUT) \
		-exportOptionsPlist $(OUT)/export.plist -allowProvisioningUpdates $(AUTH)

# Building for the device itself registers it with the team, which free accounts need.
install: IrohSFTP.xcodeproj
	@test -n "$(TEAM)" -a -n "$(DEVICE)" || (echo "set TEAM and DEVICE" && exit 1)
	xcodebuild -project IrohSFTP.xcodeproj -scheme IrohSFTP -destination id=$(DEVICE) BUNDLE_PREFIX=$(PREFIX) \
		DEVELOPMENT_TEAM=$(TEAM) -allowProvisioningUpdates $(AUTH) -derivedDataPath $(OUT)/dd build
	xcrun devicectl device install app --device $(DEVICE) $(OUT)/dd/Build/Products/Debug-iphoneos/IrohSFTP.app

clean:
	rm -rf $(OUT) IrohSFTP.xcodeproj Generated Core/target
