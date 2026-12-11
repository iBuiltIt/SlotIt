# Help and the user manual

[Mac Help](../manual/mac/index.md) and [iPhone Help](../manual/ios/index.md)
have separate chapters and illustrations. Both are available offline.

## Generate Help

A manual pass covers writing, screenshot preparation, and Help generation.
Run zero tests. File connected workflow checks with the app work they verify.

1. Read the UI and behavior code for the steps you’re documenting. Edit the
   affected chapters under `manual/mac/` or `manual/ios/`. Use the controls
   and labels for that platform. Keep chapter filenames and section targets
   stable. Use local links and put each picture in its own paragraph with
   alt text and a caption. Use the form
   `![Description](images/file.png "Caption")` and name iPhone pictures with
   the `ios-` prefix.
2. [Prepare the pictures](#prepare-screenshots) for the screens that need
   new or replacement illustrations.
3. Generate each affected edition from the workspace root.

   ```sh
   python3 tools/validate_manual.py --platform mac --bundle-resources .build/help/mac
   python3 tools/validate_manual.py --platform ios --bundle-resources .build/help/ios
   ```

The generator writes `HelpTopics.json` and the referenced PNGs. The Mac and
iPhone Xcode targets use the same generator to package their own copies
during an app build. Close a [backlog entry](#open-help-work) when
its revised text and pictures are in the generated edition.

## Prepare screenshots

Stage the requested state directly with fake data in a disposable workspace.
Use an existing build that shows the current interface. The
[Mac verification app](building.md#isolated-mac-walkthroughs) and the
[iPhone Simulator sample](building.md#slotit-for-iphone) provide isolated
workspaces. Open just the views that need pictures and leave them ready to
capture. Build a disposable app only if the capture needs changed UI.

Move the pointer out of the capture and keep the menus, headings, and
buttons the reader needs. Compare the caption and alt text with the picture.

### Mac

Capture the window or sheet without its desktop background or drop shadow.
If it has a window ID, start with:

```sh
screencapture -x -a -o -l <id> <file.png>
```

Inspect the result. If a menu or alert loses its normal colors when
captured by itself, capture it in place and mask it to its actual outline.
Leave the native edge inside the outline and set pixels outside it,
including shadow and fringe pixels, to zero alpha. An image cropped
straight through the content ends at the crop. It needs no added border.

### iPhone

Capture the Simulator screen or crop a Device Hub capture to the phone
viewport. Keep system indicators that are visible in the viewport.
If you’re illustrating a sheet on its own, remove its dimmed surround
along the sides as well as in the corners.

For a light capture that needs a mask, run the preparation tool with
separate input and output paths.

```sh
swift tools/prepare_help_phone_png.swift sheet raw.png trimmed.png
```

Use `sheet` for a light modal over a dimmed backdrop, `device` for a light
screen with a dark surround, and `screen` for a rectangular viewport that
needs rounded corners. If the tool can’t trace the actual outline, use
an editor that preserves PNG transparency.

For either app, check the staged PNG over light and dark backgrounds at
reading size. Inspect all sides for a solid border, shadow or fringe and
verify that no control is clipped. Check the alpha of pixels outside the
outline. A PNG can have an alpha channel and still have an opaque frame.

## Open Help work

Track pending chapters, wording, and pictures here. For a picture, record
the edition, chapter, image filename, and state it should show. Remove the
entry after the revised material is in the generated edition.

- Mac client details (`manual/mac/client-history.md`) should explain
  **Choose Date…**, selecting or changing a date in the macOS picker, and
  the **Clear** button. Mention Page Up and Page Down for moving by year.
  Recapture `images/mac-client-profile-dates.png` with **Choose Date…**
  beside one field and a saved date with **Clear** beside the other.
- Mac and iPhone Day (`manual/mac/day-calendar.md`, `manual/ios/day-calendar.md`)
  and client details (`manual/mac/client-history.md`, `manual/ios/client-history.md`)
  should say that Day and Week name a client’s birthday on that date whenever
  you open it. A visit that includes them also shows a gift. Month shows the
  gift on the date, and opening the day shows the names. The Clients list
  shows the gift on their row only on the birthday, including when they also
  need attention. It is not part of Needs Attention. No current picture shows
  a birthday, so no screenshot is waiting.
- Mac Day (`manual/mac/day-calendar.md` and `manual/mac/attendance.md`) and
  iPhone Day (`manual/ios/day-calendar.md` and `manual/ios/attendance.md`)
  should say that a saved visit still names the drop-ins who came. Mac uses
  **Drop-in:**. iPhone uses **Other attendees:**. The circle still shows the
  headcount. No current picture shows a saved drop-in name, so no screenshot
  is waiting.
- Mac Day (`manual/mac/day-calendar.md`): `images/practice-time.png` only
  showed **Times in Eastern Time**. The chapter no longer uses it. Delete
  the picture. No replacement is needed. The unused iPhone picture
  `manual/ios/images/ios-recurring-guest-day.png` also shows **Times in
  Greenwich Mean Time** and is not in a chapter. Delete it.
- Recapture these calendar pictures without the time-zone line. Keep the
  same visits, menus, and prompts.
  - iPhone Day (`manual/ios/day-calendar.md`):
    `images/ios-calendar-periods.png`,
    `images/ios-day-calendar-sample.png`,
    `images/ios-press-and-drag-visit.png`,
    `images/ios-blackout-lock-resumed.png`, and
    `images/ios-skipped-blackout.png`. Each shows **Times in Eastern Time**.
    Also recapture `images/ios-day-large-text.png` at enlarged text, with
    an empty attendance circle, a saved check, and a noon opening with a
    plus. The chapter omits that picture until then.
  - iPhone follow-up (`manual/ios/follow-up.md`):
    `images/ios-day-payment-actions.png` shows **Times in Eastern Time**
    beside the visit menu.
  - Mac Day (`manual/mac/day-calendar.md`):
    `images/calendar-week.png`, `images/mac-remove-week-visit.png`, and
    `images/mac-blackout-lock-resumed.png` show **Times in Eastern Time**.
    `images/mac-sync-issues.png` shows **Calendar time (GMT)**.
