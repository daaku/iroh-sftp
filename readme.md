# iroh-sftp

iroh-sftp is an iOS application that enables adding one or more ssh-over-iroh based File Provider servers.

- The server/client side can be inspected in ~/workspace/iroh-ssh
- Use the official iOS Swift starting point for iroh: https://docs.iroh.computer/languages/swift
  - Use the pre-built xcframework to avoid rust in the build process
- Use the non-replicated (live server connection required) iOS File Provider: https://developer.apple.com/documentation/fileprovider
- Use the Apple Swift NIO SSH library: https://github.com/apple/swift-nio-ssh
- Allow more than one connection to be configured, each should show as it's own location in the File app
- Each connection should allow for configuring:
  - The iroh endpoint ID
  - The ssh key (allow generating them on the secure enclave, prefer P-384 by default)
  - The user name
  - The starting directory
  - The relay servers
  - More things in the future..
- The application itself should only exist to manage the configuration and test the configuration
- The usage is via the Files application
- Application should be written in Swift
- Application should allow headless builds
- Build automation to have the final signed build ready to be deployed to an iOS device
- Write code in fewer files
- Dont be too verbose in documenting/commenting/coding. Prefer terseness.
- Value simplicity
- Write everything using/requiring the latest version of Swift, iOS and the third party libraries

## Layout

- `Sources/Shared/SFTP.swift`: sftp v3 client over swift-nio-ssh, transport agnostic
- `Sources/Shared/Shared.swift`: connection config, keys, iroh transport, Files locations
- `Sources/App/App.swift`: SwiftUI app to add, edit and test connections
- `Sources/FileProvider/FileProvider.swift`: the non-replicated File Provider extension
- `project.yml`: XcodeGen spec, `Makefile`: headless builds
- `icon.svg`: app icon source, rendered with
  `rsvg-convert -w 1024 icon.svg | magick - -alpha off Sources/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png`

## Build

Needs Xcode 26 and `brew install xcodegen`.

```sh
make build                                  # compile, unsigned
make install TEAM=ABCDE12345 DEVICE=<udid>  # build for and install on a connected device
make ipa TEAM=ABCDE12345                     # signed build/IrohSFTP.ipa
```

Device UDIDs come from `xcrun xctrace list devices`, the team id is the OU of
your Apple Development certificate. A free Apple ID signed in to Xcode works,
with apps expiring after 7 days.

Bundle ids and the app group derive from `PREFIX` (default `org.daaku`). Signing
is automatic, through the Xcode account or an App Store Connect API key passed
as `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`.

## Use

1. Run `iroh-ssh server --persist` on the server and note the endpoint id.
2. In the app, add a connection: endpoint id, user, optionally a directory and relays.
3. Copy its key's public key into the server's `~/.ssh/authorized_keys`. Keys are
   named and shared: new connections use the Default key, and a connection can
   pick another or generate its own.
4. Test the connection, which also pins the ssh host key.
5. Browse it under Locations in the Files app.

Secure Enclave keys are P-256 only, as the Secure Enclave doesn't support P-384.
Files are identified by their server path, and folder listings always come live
from the server.
