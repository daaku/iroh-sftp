# iroh-sftp

iroh-sftp is an iOS application that enables adding one or more ssh-over-iroh based File Provider servers.

- The server/client side can be inspected in ~/workspace/iroh-ssh
- The network stack is Rust, built as part of the app build: iroh used directly, ssh with
  [russh](https://crates.io/crates/russh) and sftp with russh-sftp, exposed to Swift through a small,
  purpose-built [UniFFI](https://github.com/mozilla/uniffi-rs) interface
- All ssh is post-quantum: mlkem768x25519-sha256 key exchange, ssh-mldsa44-ed25519 host and user keys
- Use the non-replicated (live server connection required) iOS File Provider: https://developer.apple.com/documentation/fileprovider
- Allow more than one connection to be configured, each should show as it's own location in the File app
- Each connection should allow for configuring:
  - The iroh endpoint ID
  - The ssh key (ssh-mldsa44-ed25519, named and shared between connections)
  - The user name
  - The starting directory
  - The relay servers
  - More things in the future..
- The application itself should only exist to manage the configuration and test the configuration
- The usage is via the Files application
- Application should be written in Swift, with Rust only for the network stack
- Application should allow headless builds
- Build automation to have the final signed build ready to be deployed to an iOS device
- Write code in fewer files
- Dont be too verbose in documenting/commenting/coding. Prefer terseness.
- Value simplicity
- Write everything using/requiring the latest version of Swift, iOS and the third party libraries

## Layout

- `Core/src/lib.rs`: the Rust core, sftp over ssh over iroh, and everything Swift sees of it
- `Core/bindgen`: the UniFFI binding generator, run by `make core`
- `Sources/Shared/Shared.swift`: connection config, keys, Files locations
- `Sources/App/App.swift`: SwiftUI app to add, edit and test connections
- `Sources/FileProvider/FileProvider.swift`: the non-replicated File Provider extension
- `project.yml`: XcodeGen spec, `Makefile`: headless builds
- `icon.svg`: app icon source, rendered with
  `rsvg-convert -w 1024 icon.svg | magick - -alpha off Sources/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png`

## Build

Needs Xcode 26, `brew install xcodegen` and [rustup](https://rustup.rs), which installs
the Rust toolchain and iOS target named in `Core/rust-toolchain.toml` on first use.
`make core` builds the Rust static library and Swift bindings into `Generated/`, and
every other target runs it first; run it yourself before building in Xcode.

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

1. Give the server's sshd a post-quantum host key, which needs OpenSSH with
   `ssh-mldsa44-ed25519` in `ssh -Q key`:
   `ssh-keygen -t mldsa44-ed25519 -N "" -f /etc/ssh/ssh_host_mldsa44_ed25519_key`, then add
   `HostKey /etc/ssh/ssh_host_mldsa44_ed25519_key` to `sshd_config` and reload sshd.
   Run `iroh-ssh server --persist` and note the endpoint id.
2. In the app, add a connection: endpoint id, user, optionally a directory and relays.
3. Copy its key's public key into the server's `~/.ssh/authorized_keys`. Keys are
   named and shared: new connections use the Default key, and a connection can
   pick another or generate its own.
4. Test the connection, which also pins the ssh host key.
5. Browse it under Locations in the Files app.

The Secure Enclave can't hold ML-DSA keys, so keys live in the keychain. Host keys
pinned before the switch to post-quantum are ignored and replaced on the next test.
The only C in the build is ring and blake3's NEON code, both through iroh.
Files are identified by their server path, and folder listings always come live
from the server.
