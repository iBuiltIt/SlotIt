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

- In Follow up on [Mac](../manual/mac/follow-up.md) and
  [iPhone](../manual/ios/follow-up.md), explain why **Review Payment**
  can show a different charged length after a move. **Available to apply**
  means the session has not yet been used for this visit. **Record Purchase**
  tries to apply a matching session automatically. If the purchase saved
  but the visit still needs payment, check **Purchase History** and use
  **Apply Prepaid Session** when available. In both Purchases chapters,
  explain the message when a released visit cannot accept payment.
- In [Mac](../manual/mac/backup.md) and [iPhone](../manual/ios/backup.md)
  Back up and restore, explain the progress messages during preparation,
  file verification and restore preview. Wait for **Backup verified** on
  Mac or **Backup Verified** on iPhone before relying on the saved file.
- In [iPhone Day](../manual/ios/day-calendar.md), explain **Try Again**
  when attendance or planned attendees cannot load. The schedule
  stays visible. A missing count differs from **0 left**, which still
  lets you record attendance.
- In [iPhone Client History](../manual/ios/client-history.md#update-a-profile-or-link-to-a-file),
  cover **Edit Profile → Add File…**, changing the label, **Remove Link**
  and opening a saved file from the card. Explain **Locate File…** on a
  new device or from the file’s **…** menu. In both editions, including
  [Mac Client History](../manual/mac/client-history.md#update-a-profile-or-link-to-a-file),
  explain that either device can add the link. Choose the document on
  each device (**Relink…** on Mac) and back it up separately. In
  [iPhone Back up and restore](../manual/ios/backup.md), mention
  **Locate File…** after restoring a backup.

- In iPhone [Groups](../manual/ios/groups.md) and
  [Purchases](../manual/ios/purchases.md), cover **Group Purchase History**
  from **Groups** and **Past Groups**, correcting a receipt, reviewing
  disputed purchases, and where to find personal receipts. Explain
  choosing visits in **Review Overage…**, applying prepaid sessions,
  waiving overages and checking **Past Adjustments** in **Overage History…**.

- In [Mac](../manual/mac/day-calendar.md) and [iPhone](../manual/ios/day-calendar.md)
  Calendar, explain how overnight repeats appear on both dates. For
  **Needs a new time** when clocks change, show **Edit Appointment…**
  and **Skip This Visit…** in Day, using **…** on iPhone. Mention that
  restoring the skip brings back the choice.
- In [iPhone Day](../manual/ios/day-calendar.md), explain how to use **…**
  on an unbooked repeat. **Book This Visit** saves that date at the same
  time. **Lock Time** also confirms it. Cover Undo and Redo for both.
- In both Back up and restore chapters, explain **Review Sync Issues →
  Preserved Work…**, online Apple Account verification, inspecting
  changes before entering them again, **Export as Text…** and confirmed
  **Discard Preserved Work…** on this device. Explain how to protect the
  exported file and that new edits stay in place. Replace iPhone
  `ios-preserved-work.png` and add a Mac picture showing the actions,
  a move with both times, attendance and a draft with fake text.
- In [Mac](../manual/mac/backup.md) and [iPhone](../manual/ios/backup.md)
  Back up and restore, cover **Recover Your SlotIt Data** on a new device
  using the same Apple Account. Explain when **Keep Current Data…** and
  **Finish Replacement…** are available, what each does to other devices,
  and when to use **Check iCloud Again**. Link from both Set up SlotIt
  chapters. Add a picture of each platform’s recovery choices before
  cancellation becomes unavailable.
- In iPhone [Back up and restore](../manual/ios/backup.md), replace the
  Mac-only instruction for a shared restore. Cover **Choose Backup to
  Restore**, selecting the file in Files, the matching workspace requirement, **Back Up
  Current Data**, keeping or discarding unsent work, and **Restore on All
  Devices**. Explain **Review Interrupted Restore…**, **Continue Restore**
  and when **Cancel Restore and Keep Data** is available. Add a shared
  preview picture with **Discard unsent edits and drafts** off. In both
  editions, remove the local-only restore steps. Replace
  `ios-backup-restore.png` and `ios-files-restore-preview.png` with the
  connected backup controls and shared preview. Check `ios-restored-practice.png`
  against Day after a shared restore.
- In iPhone [Attendance](../manual/ios/attendance.md), explain how a resumed
  note follows a moved booking and how **Book & Save Note** commits one
  repeat. Cover **Copy Draft**, **Discard Draft**, and returning with
  **Review Draft** after **Done**. Explain when another note or profile
  can be saved.
- In iPhone Client History, explain that **Available Sessions** below
  **Show sessions** lists the current balance for each package and any
  **Earlier sessions**. Replace `ios-clients-history.png` with **Needs
  Attention** showing the new section and a visit needing payment. Replace
  `ios-client-history-charged.png` with **History** showing remaining
  package credit and a charged visit with its note and charge buttons.
- In both Attendance chapters, replace the **Clear Attendance…** menu
  instruction with **Resolve Overlapping Attendance…**, then **Clear
  Attendance** and **Review Booking Conflict…**. Cover **Review Attendance
  Conflict…** for competing rosters and **Review Payment…** for a disputed
  payment or a balance due. Include the Day menu, VoiceOver actions and
  expanded iPhone details. Choosing a recorded roster or payer saves it.
- In both Attendance chapters, explain how to reach **Review Moved Visit…**
  from a solo or group visit marked **Moved visit needs review** in Day.
  Right-click on Mac. On iPhone use **…** or tap the card to open details.
  Review the move before editing attendance again.
- In both editions of Attendance and Client History, explain when the Day
  circle records everyone and when it opens the roster. Cover planned
  absences, guests, separate payers, matching credit and reopening a saved
  mark. Use **Save** in Mac **Attendees** or either History sheet and the
  circle in the iPhone Day panel. On Mac, refresh Attendance
  `mac-attendees-correction.png` to show a planned absence, a checked
  drop-in, the payer controls and matching session counts.
- In both editions of Attendance and Client History, explain **Review
  Changes** when a visit changes while **Attendees** is open. Compare the
  saved attendance and charge with the draft, including a proposed clear.
  **Use Saved Version** and **Keep My Changes** return to editing. Only
  **Save** records a change.
- In both editions of Day Calendar and Overview, explain that **Filter by
  client** includes named drop-ins on the plan or saved attendance, whoever
  pays. Selecting the host and a drop-in counts the visit once.
- In iPhone [Find a visit or change the schedule](../manual/ios/day-calendar.md)
  and [Add a client and book a visit](../manual/ios/add-client-book-visit.md), explain
  that choosing a client fills in **Duration** for new visits and standing
  appointments. It starts at 60 minutes if the client has no default.
  You can change it before saving.
- iPhone Day Calendar and Purchases: explain that tapping a filled number
  field selects the whole value for replacement.
- In both editions of **Your first week with SlotIt** and **Set up SlotIt**,
  explain that setup and recovery need iCloud, even on one device. Use one
  Apple Account per device and the same account on both. Explain how to
  return to the original account after sign-out. Replace the local setup
  and later connection instructions. In iPhone **Set up SlotIt**, replace
  `ios-practice-setup.png` with first setup after iCloud verification and
  remove `ios-connect-practice.png` with the old connection choices.
- In both editions of **Set up SlotIt**, explain how to reopen a verified
  practice offline and check for changes waiting under **Settings → iCloud**.
  SlotIt retries while active. Use **Sync Now** to try immediately. If
  SlotIt cannot confirm the Apple Account, reconnect before reopening.
- In both editions of **Set up SlotIt**, give the 1 to 100 range for
  **Maximum people per session** on Mac and **Maximum people** on iPhone.
  Explain that lowering the maximum removes prices for larger groups
  across all plans when you save.
- In Mac **Set up SlotIt**, explain that **Save Pricing** saves on the
  Mac and queues the change automatically when connected. Check the
  iCloud status in Settings for any changes still waiting to sync.
- In iPhone **Set up SlotIt**, explain how to enter the total session price
  beside each group size and tap a duration to show or hide its prices.
  Replace `ios-pricing-plan-navigation.png` with Example Rates showing the
  duration, currency, editable prices by group size, and Back and Forward.
