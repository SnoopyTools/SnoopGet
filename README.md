# SnoopGet

An on-device iOS app that signs in to your Apple ID and downloads the **encrypted**
IPAs you're entitled to (free or purchased) straight to the phone — an ipatool-style
"pull my apps" tool, native in SwiftUI. Pairs with IPAedit / an IPA-diff workflow.

It does **not** decrypt FairPlay. The main binary stays encrypted; everything else in
the IPA (Info.plist, entitlements, Assets.car, nibs, framework list, resource strings)
is already in the clear and ready to inspect/diff.

## How it works
Plain HTTPS to Apple's private `MZFinance` store endpoints (same protocol as ipatool /
Apple Configurator): authenticate → `volumeStoreDownloadProduct` → download → optionally
splice the `sinf` + `iTunesMetadata.plist` into the zip so it's a valid purchased IPA.
No private entitlements, no JIT, no sandbox escape — all sandbox-legal.

## Build (Windows → GitHub Actions, no Mac)
1. Push these files to a repo (e.g. `SnoopyTools/SnoopGet`).
2. The workflow installs XcodeGen, runs `xcodegen generate`, builds an **unsigned**
   IPA and publishes it to **GitHub Releases** (tag `build-<run#>`).
3. Grab the IPA from Releases and sideload via LiveContainer/SideStore as usual.

Local project generation (if you ever want it): `xcodegen generate` then open in Xcode.

## Dependencies
- [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) (SPM) — used to splice the
  sinf/metadata into the IPA. Resolved automatically by CI.

## ⚠️ Honest caveats (where you'll spend debugging time)
These Apple endpoints are undocumented and drift. The brittle bits, all isolated in
`StoreClient.swift`:

- **Auth wire format** — header strings (`User-Agent`), the plist body fields, and the
  `authenticate` host/redirect. I couldn't test against Apple's live servers, so expect
  to tune these against a real response.
- **2FA detection** — Apple signals "need a code" via an empty `failureType` + a
  `customerMessage`. The heuristic in `needsTwoFactor(...)` may need adjusting to the
  exact message your account gets. The code is **appended to the password** on retry.
- **Storefront host** — download requests must hit the same regional `p##-buy` host the
  auth landed on; captured from the redirect, but verify.
- **License required (9610)** — you can only download apps already in your purchase
  history. "Get" a free app once in the real App Store, then it's downloadable here.

## Security
Credentials are sent **only** to Apple hosts, held in memory for the session, cleared
after sign-in, and never logged or persisted. The only thing saved locally is a random
device GUID (not sensitive) in UserDefaults. Add Keychain storage yourself if you want
to stay signed in across launches.

Uses Apple's unofficial store API with your own account — small risk of Apple flagging
automated logins. Your account, your purchases.
