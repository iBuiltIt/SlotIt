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

- iPhone History chapter. Update `ios-clients-history.png` so **Needs
  Attention** for Avery’s December 3 visit does not show **Show Later
  Repeats**. Keep the search field, **Sessions left**, the visit, and Back
  and Forward.
- Mac and iPhone Day Calendar and Overview chapters. Explain the filter
  button on Day, Week, Month, Year, and Overview. Choosing clients turns
  their names blue, search narrows the list by name or nickname, and closing
  the list applies the choice. Clear removes it. A group visit stays when a
  selected client is in the group. Blackouts stay visible. Year does not
  list visits. The Mac Day Calendar chapter currently tells the reader to
  type a name in Week or Month. Update Mac `calendar-week.png` to show the
  filled filter button with its clear control on the right, and a week
  limited to Sam Reed, with the blackout still visible and the old search
  field gone. On iPhone the clear control sits to the left of the filter
  button. Add the filter button beside **Today** on Mac `overview-live.png`,
  `mac-overview-payments-off.png`, and `overview-month.png`, and in the
  iPhone toolbar on `ios-overview.png`, `ios-overview-payments-off.png`,
  `ios-overview-visit.png`, and `ios-calendar-periods.png`. Keep each
  picture’s current visits and totals.
- Mac and iPhone Day Calendar chapters. Show **Remove This Visit…** in the
  Mac Week right-click menu and the minus button on future iPhone Week and
  Month cards. Explain how to confirm one occurrence and undo from the same
  view. Update `ios-calendar-periods.png` where it shows a future visit.
- Mac and iPhone Day Calendar and Attendance chapters. Show the far-right
  circle for recording expected attendees, opening the panel to check who
  came and who pays, and reopening saved attendance to correct it. Explain
  the count for multiple people including guests and the payment-due icon.
  Add a Day panel picture in each Attendance chapter showing a partial
  group and the `$!` or `$` payer control with the matching count beside the
  drop-in’s name. Explain the two payer states and show `7×1` for seven
  sessions that cover one person and `0×2` for none that cover a pair.
  Update iPhone Day Calendar `ios-day-calendar-sample.png` and
  `ios-day-large-text.png` to show the circle on an eligible and a recorded
  visit and the available sessions beside the visit time. In the iPhone
  Attendance chapter, show how to open a previous note with the clock icon
  on the Day card. Show that icon on a visit in `ios-day-calendar-sample.png`.
  In both Follow-up chapters, show how to open **Review Payment…** from the
  visit’s Day actions.
- Mac and iPhone Day Calendar, Attendance, and Groups chapters. Open the card
  and use **Attendees** to add a drop-in or to plan a future roster. Show corrections
  by unchecking names and saving with the circle. Explain that Day scrolls
  to show the opened panel. For a flagged visit, open its details and use
  the review action shown there. Replace Mac Groups
  `planned-attendees.png` with the **Attendees** editor showing an unchecked
  regular and an added guest. In iPhone Groups, show how to find or choose a
  client or **Guest** under **Other Attendees** and save from the fixed header.
  Show the payer symbol on the same row as an added client. Update
  `ios-planned-attendees-large-text.png` to show the inline search and choices
  and `ios-synced-recurring-guest.png` to show the saved recurring guest in
  **Attendees**. Replace `ios-group-attendance.png` with the Day panel showing
  a drop-in and payer.
- Mac and iPhone Day Calendar chapters. Describe the padlock beside the
  visit name and the **Unlock Time** action. Update Mac
  `mac-blackout-lock-resumed.png` and iPhone `ios-calendar-periods.png`,
  `ios-day-calendar-sample.png`, `ios-blackout-lock-resumed.png`, and
  `ios-skipped-blackout.png` to show Morgan’s padlock beside the name.
  Keep the blackout status or restore prompt where it applies. On iPhone,
  tell the reader to tap an open time range or its **+** to book. Show the
  time and **+** together wherever those pictures include an opening. In
  `ios-day-large-text.png`, keep the practice clock note and show the opening
  at the enlarged text size.
- Mac and iPhone Client History chapters. Explain the repeat and lock icons
  beside the date, the payment-due icon, and the **$** that opens the charge
  breakdown for a recorded charge or a scheduled forecast. The visit menu no
  longer contains **Charge Details** or **Show in Calendar**. On iPhone,
  tapping the row opens the day. On Mac, double-clicking the row does.
  Describe the short recorded charge and the note button on iPhone. Update
  `client-history.png` on Mac to show the ellipsis, the **$** beside a charged
  visit, readable timing columns, and an unpaid visit with a payment icon and
  a blank Charged cell. Update `ios-clients-history.png` to show a compact
  payment-due entry with its date, start time, duration, ellipsis, and **$**
  when a charge or forecast is visible. Keep the Back and Forward controls
  that illustrate returning from Calendar.
- Mac and iPhone Day, Client History, and Attendance chapters. **Attendees**
  stays available after attendance is saved. The booked person is a toggle.
  **Attendance recorded** clears the outcome and hides **Other Attendees**
  until attendance is recorded again. Saving a different roster fixes that
  date’s sessions. Update the attendance pictures that show a saved visit.
- Mac and iPhone Client History, Attendance, and Follow-up chapters. The
  session menu uses one order: **Attendance**, **Review Payment**, conflict
  reviews, schedule actions, **Add Note** or **Edit Note**, then **Sleep
  Until** or **Wake Now**. **Attendance** opens a dialog titled
  **Attendance**. Unchecking everyone records a no-show. **Clear recorded
  attendance** stays inside that dialog. Replace steps that say **Record
  Attendance…**, **Edit Attendance…**, or **Clear attendance** in the
  session menu.
- Mac Client History, Day Calendar, Attendance, and Follow-up chapters.
  Refer to the History visit menu as the ellipsis wherever the steps refer
  to **Actions**. Keep the separate blackout editor’s **Actions** wording.
- Mac and iPhone Attendance chapters. Explain that saving the note makes it
  available from the next eligible visit immediately. Update the steps for
  **Compare Note Versions** to start in **Review Sync Issues** and choose the
  affected client and visit date.
- iPhone Day Calendar and Client History chapters. Explain **Open Client**
  and **Web Links** in a visit’s actions, **Back** to the visit, and
  **Menu → Clients** to the client list from a card or History. Update the
  caption for `ios-client-profile-navigation.png` to reflect that Back
  returns to the previous screen.
- iPhone Attendance chapter, `ios-visit-actions.png`. Show the current
  visit action menu with **Edit Visit…**, **Open Client**, and **Web Links**
  for a fake solo client with a saved link.
- iPhone Day Calendar chapter. Explain how to hold a visit, drag to a
  15-minute start, release to move, and use **Undo Move Visit**. Keep
  **Edit Visit…** as the route for precise times and VoiceOver. Add
  `ios-press-and-drag-visit.png` showing a lifted fake visit and its
  proposed time on the temporary grid.
