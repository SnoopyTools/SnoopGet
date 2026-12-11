# SnoopGet

On-device iOS app that signs in to your Apple ID and downloads the **encrypted** IPAs
you own (free or purchased), including older versions. Pairs with IPAedit.

v2 drops the hand-written store client and embeds **[ipatool](https://github.com/majd/ipatool)**
itself, compiled for iOS. Apple now requires signed store requests; ipatool produces those
by running Apple's own signing code in the Unicorn CPU emulator, so SnoopGet gets the same
working login, 2FA, purchase-free-app, version-list and download logic as the desktop tool.

It does **not** decrypt FairPlay.

## Needs JIT
Unicorn generates code at runtime, which a sideloaded app can only do while JIT is
enabled. Launch SnoopGet with JIT from StikJIT, SideStore or LiveContainer
("Launch with JIT"). The app shows a banner when JIT is off and blocks store actions
(there's a "try anyway" switch, but without JIT it will crash).

First sign-in downloads ~80 MB of Apple signing files from Apple's CDN once
(cached in Library/Caches).

## Layout
- `core/bridge.go` – small C-callable bridge over ipatool's `pkg/appstore` (JSON in/out).
- `core/build-core.sh` – CI script: checks out ipatool at a pinned commit, builds patched
  Unicorn for iOS, builds the bridge as a Go `c-archive` → `build/core/`.
- `Sources/` – SwiftUI app (`Core.swift` wraps the C calls; `AppModel.swift`; views).
- IPAs are saved to Documents/IPAs (Files → On My iPhone → SnoopGet).

## Build
GitHub Actions (macOS): builds the core, runs XcodeGen, archives an unsigned IPA and
publishes it to GitHub Releases (`build-<run#>`). To update ipatool, change
`IPATOOL_REF` in `core/build-core.sh`.

## Notes
- The account record (including the password ipatool needs to refresh sessions) is stored
  in the app's sandbox, not the iOS keychain, because LiveContainer guests often can't use
  the keychain.
- A random device MAC is generated once (sandboxed apps can't read the real one) and
  reused so Apple sees a consistent device.
- Uses Apple's unofficial store API with your own account.
