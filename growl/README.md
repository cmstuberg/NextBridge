# Growl.framework for PowerPC (10.4+)

Growl 1.2.2's `Growl.framework` (the `GrowlApplicationBridge` that apps link to)
rebuilt as one fat g3/g4/g5 framework for Mac OS X 10.4 and later, with gcc-4.0 and
the 10.4u SDK. Growl is BSD-licensed (`Resources/License.txt` in the framework).

- **Works with Growl 1.2.x on Leopard and Growl 1.1.x on Tiger.** The wire protocol
  (`GrowlDefines.h`, `GrowlPathway.h`) is identical in 1.1.6 and 1.2.2.
- Only the framework is built (nine upstream files); no installer variant, no Growl
  app. Notes show only when the user has Growl installed.
- `src-ppc/compat.h` supplies the few 10.5 SDK names the sources use
  (`NSMakeCollectable`, `NSInteger`); behaviour is unchanged.
- Version string `1.2.2-ppc.1`, so it can't be mistaken for the stock build.

## Build and test

    make        # fetch (pinned, SHA-256 checked) + build build/Growl.framework
    make test   # test/: GrowlTest.app against FakeGrowl.app, fat + every slice

`FakeGrowl.app` stands in for GrowlHelperApp (same bundle id, Distributed Objects
pathway, registration files, click callbacks) and logs what it receives.

## Using it

Embed `build/Growl.framework` in `Contents/Frameworks`, link with `-framework Growl`
and set a delegate as with stock Growl. Call
`[GrowlApplicationBridge setWillRegisterWhenGrowlIsReady:YES]` before
`setGrowlDelegate:`: without it, a Growl started after your app never learns about
it and drops its notes.

## Growl itself, with bubbles that move up

Stock Growl leaves a gap when a bubble goes away: the ones below stay where they first
appeared. Our builds of Growl itself fix that. When a bubble leaves (timed out or closed),
the remaining ones slide up together into the free space, in order from the corner,
for every style that stacks (Smoke, Bubbles, Brushed, iCal, the WebKit styles).
Single-spot styles (Bezel, Music Video, Nano) are unchanged.

| Build | For | Source | Zip |
|---|---|---|---|
| `make app` | Leopard (G4/G5) | Growl 1.2.2 + `patches/growl/` | `build/Growl-1.2.2-ppc.1.zip` |
| `make app-tiger` | Tiger (G3/G4) | Growl 1.1.6 + `patches/growl116/` | `build/Growl-1.1.6-ppc.1.zip` |

Both are upstream's Xcode project built with Xcode 3.1 on the quad, unsigned, `ppc`.
`fixstrings.py` makes upstream's translation files acceptable to Xcode 3.1 (byte-order
marks, UTF-16, two Russian files mangled upstream), so every language survives.
Growl 1.1.6's source is no longer published; `export-growl116.sh` recreates it from
Growl's Mercurial history in the Google Code Archive (pinned in `versions.sh`; needs
Mercurial) and `fetch-growl116.sh` checks it on the quad. The bundles keep Growl's own
version numbers; `PPCBuild` in their Info.plist marks ours.

Tests: `make stacktest` / `stacktest-tiger` post three Smoke bubbles to the real Growl and
read their positions from the window server: when the first and then the second leave,
the rest must move up. `make stacktest-official` runs it against the official 1.2.2 and
confirms the gap is there.

To install: stop Growl (System Preferences > Growl), replace Growl.prefPane in
/Library/PreferencePanes (or ~/Library/PreferencePanes, wherever it is) with ours, then
start Growl again. Settings are kept.
