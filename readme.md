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
