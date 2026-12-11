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

- Mac, **Find a visit or change the schedule**. Explain that blue marks a
  one-time visit, purple marks a repeat, and **Differentiate Without Color**
  shows the repeat symbol on tinted visits. Update the move caption to
  identify the moved repeat by its purple card.
  - `calendar-week.png` and `mac-remove-week-visit.png` should show the purple
    repeat without arrows, with the Week filter or removal menu as shown.
  - `calendar-move.png` should show the moved purple 4 p.m. card without
    arrows. `mac-blackout-lock-resumed.png` should show Taylor's purple
    repeat without arrows and Morgan's lock beside the name.
- iPhone, **Find a visit or change the schedule**. Explain the blue and purple
  visit colours and the **Differentiate Without Color** setting.
  - `ios-day-calendar-sample.png` and `ios-day-large-text.png` should show
    Sam's purple card without arrows at their respective text sizes.
  - `ios-blackout-lock-resumed.png` and `ios-skipped-blackout.png` should
    show Taylor's purple card without arrows, with Morgan's lock or the
    restore prompt visible as shown.
- iPhone, **Record attendance and add a note**. In `ios-visit-actions.png`
  and `ios-group-attendance.png`, show Sam's purple card without arrows with
  the visit menu or expanded attendance roster open.
- iPhone, **Follow up on a visit**. In `ios-day-payment-actions.png`, keep
  the payment action visible and show the surrounding purple cards without
  arrows.
- iPhone, **Set up SlotIt**. In `ios-workspace-menu-large-text.png`,
  show the workspace menu over Sam's purple card without arrows.
