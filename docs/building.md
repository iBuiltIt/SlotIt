# Build and test

## SlotIt for Mac

Open `SlotIt.xcodeproj` in Xcode and run the **SlotIt** scheme, or run the
following from the workspace root on a Mac with Xcode selected:

```sh
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' -derivedDataPath .build/mac build
touch -cm .build/mac/Build/Products/Debug/SlotIt.app
open .build/mac/Build/Products/Debug/SlotIt.app
```

Run `./run.sh` to build and launch the regular Mac app with its current
data. The launcher updates the bundle timestamp so macOS rereads the icon
after an in-place build. Run `./run.sh --clean` to build and launch the
verification app with an empty practice. After the verification build
succeeds and is copied into place, the launcher permanently deletes that
app’s disposable practice and its migration backups.

The app targets macOS 14 and uses an ad-hoc signature for local development.
The SlotIt target compiles `Apps/SlotItMac/AppIcon.icon` into the app bundle.
The Icon Composer document uses the supplied 1024-pixel light and dark PNGs.
Its crop keeps the original outer border out of the system mask, and its
white backing fills transparent areas of the calendar and lettering. Xcode
generates the light icon fallback for older macOS versions.

**Help > SlotIt Help** opens the bundled manual. Xcode runs
`python3 tools/validate_manual.py` before bundling the source. Run it from
the workspace root to check manual edits on their own.

Run `swift test` for the calendar and proof-of-concept packages. The calendar
tests use temporary SQLite stores and fake clients. The Mac slice is local
and uses an independent app container.

### Isolated Mac walkthroughs

Keep the regular Mac app at `dev.slotit.SlotIt` and always build the
verification app with `dev.slotit.KeyboardVerification`. These bundle
identifiers stay fixed across features and rebuilds. The verification
sandbox keeps fake client data separate and the fixed identifier preserves
the app identity for Computer Use approvals.

Before replacing or relaunching SlotIt, terminate any running instance
with the same bundle identifier without warning or confirmation. Open the
rebuilt verification copy from the established test path so Launch
Services can resolve the same app on each run.

```sh
mkdir -p /private/tmp/slotit-keyboard-verification &&
  xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' \
    -derivedDataPath .build/mac-verification PRODUCT_BUNDLE_IDENTIFIER=dev.slotit.KeyboardVerification build &&
  ditto .build/mac-verification/Build/Products/Debug/SlotIt.app /private/tmp/slotit-keyboard-verification/SlotIt.app &&
  open /private/tmp/slotit-keyboard-verification/SlotIt.app
```

Use temporary fake stores for automated scenarios that need a fresh
practice. If Computer Use asks for approval while the owner is away,
continue independent implementation and automated checks and record
the native walkthrough as pending.

## Representative practice verification

Run the opt-in end-to-end SQLite scenario in Release for performance
measurements. It creates temporary fake practice stores and removes them
after the run.

```sh
SLOTIT_VERIFY_PRACTICE=1 swift test -c release --filter verifyRepresentativePractice
```

Run without `--filter` to include the full package suite. Keep Release and
Debug timings separate. The benchmark prints warm read times, record counts,
and the size of the recovered SQLite file.

## Sync proof of concept

The disposable prototype declares macOS 14 and iOS 17 as minimum targets.

- Open `SlotItPoCMac.xcodeproj` with scheme `SlotItPoCMac` or
  `SlotItPoCIOS.xcodeproj` with scheme `SlotItPoCIOS` in Xcode. For CloudKit
  checks, use signed development builds on a Mac and physical iPhone with the
  appropriate iCloud and push capabilities and the same test account.
- Use the current destination and development signing team. Ensure both
  signed apps have the development push entitlement before testing
  automatic delivery. Follow the [signed acceptance cases](Phase-B-design.md#signed-mac-and-iphone-cases)
  for product work and consult the [prototype findings](PoC-findings.md)
  for the delivery conditions already observed.
