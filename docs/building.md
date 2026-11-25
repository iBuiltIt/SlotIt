# Build and test

## SlotIt for Mac

Open `SlotIt.xcodeproj` in Xcode and run the **SlotIt** scheme, or run the
following from the workspace root on a Mac with Xcode selected:

```sh
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' -derivedDataPath .build/mac build
open .build/mac/Build/Products/Debug/SlotIt.app
```

The app targets macOS 14 and uses an ad-hoc signature for local development.
**Help > SlotIt Help** opens the bundled manual. Xcode runs
`python3 tools/validate_manual.py` before bundling the source. Run it from
the workspace root to check manual edits on their own.

Run `swift test` for the calendar and proof-of-concept packages. The calendar
tests use temporary SQLite stores and fake clients. The Mac slice is local
and uses an independent app container.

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
- The [first handoff](PoC-handoff-2026-11-07.md#builds-and-commands) records
  commands for the original hardware. Use the destination and signing team
  for the current setup. The [findings](PoC-findings.md) describe the evidence
  and limits of those runs.
