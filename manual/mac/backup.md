# Back up and restore your data

A SlotIt backup gives you a copy of your bookings, client cards, visit notes, purchases, and remaining sessions. Save it somewhere you can reach if you lose access to this device. Anyone who can read the file can read the client information in it.

## Save a backup

Let your other devices finish syncing first if you want their latest changes in this copy. Include the date in the file name so it’s easy to find later.

From the main SlotIt window, choose **File → Back Up SlotIt Data…**. If you’ve backed up before, the window shows the date of your last verified backup. Choose a folder, give the file a name and choose **Save**.

While you see **Preparing backup…**, SlotIt gathers the records on your Mac. **Saving and verifying the backup…** means SlotIt is writing the file and checking the saved copy. Wait for **Backup verified** before relying on it. Check the date, client and booking counts, payments, remaining sessions and edits waiting to sync.

Back up linked documents separately. SlotIt saves their labels and links. You’ll need the files themselves to open them again.

## Restore when SlotIt has no saved work

On a new Mac, go online and sign in with the same Apple Account. Choose **Sync Existing SlotIt Data** to open your practice from iCloud. To go back to an earlier copy, choose **Restore Backup…** and [review the backup](#restore-a-shared-icloud-workspace). If you want to back up the current practice first, open it with **Sync Existing SlotIt Data**.

If **Recover Your SlotIt Data** appears, another device started a restore or **Start Over**. Check which one you started before you decide whether to finish it.

**Keep Current Data…** is available while SlotIt can verify the previous iCloud copy and still cancel the replacement. Confirm **Cancel Replacement and Keep Data** to keep that copy on all devices.

**Finish Replacement…** is available once SlotIt can verify the replacement. Read what will happen to unsent edits and drafts. Confirm **Finish Replacement** to use the replacement on every device. If you started over, you’ll open an empty calendar.

![Recover Your SlotIt Data on Mac offers Keep Current Data, Finish Replacement and Check iCloud Again.](images/mac-recovery.png "While both choices are available, you can still keep the practice you had before.")

If another device is still uploading or you’re waiting for a choice to appear, choose **Check iCloud Again**. Once SlotIt says it’s too late to cancel, finish the replacement to reopen your practice.

## Restore a shared iCloud workspace

Go online. You’ll need a backup made from this practice. Restoring replaces the calendar and records on **all your devices**. Changes synced since the backup won’t appear in the restored copy.

Choose **File → Restore Backup…**, then **Choose Backup…**. Wait for **Checking this backup…** to finish. In **Review Replacement Backup**, check the file name, date, clients, bookings, payments and remaining sessions. Use **Choose Another Backup…** if the totals look wrong.

If you opened the backup from your calendar, choose **Back Up Current Data…** to keep a copy of today’s records. Save it under a different name and wait for **Current data backup verified**.

Leave **Discard unsent changes and drafts from before this restore** unchecked to keep that work separately on each device. You can [review it after the restore](#review-work-set-aside-during-a-restore). Selecting it permanently removes unsent work on all devices, including work kept from earlier restores.

![Review Replacement Backup shows the selected backup, its date, record totals and the discard checkbox.](images/mac-shared-restore-preview.png "Check the file and totals before choosing Restore on All Devices.")

Choose **Restore on All Devices**. Your other devices open the restored practice when they reconnect. If asked, choose **Review Sync Issues → Open Restored Data**.

Check a familiar visit in Day and a client’s balance. For each linked document, open the client’s **Edit Profile → Files**, choose **Relink…**, select the document on this Mac and choose **Save Profile**.

### If a restore stops partway through

On the Mac that started the restore, open **Review Sync Issues**. Choose **Continue Replacement…** to finish. If you want to keep the practice you had before, choose **Cancel Replacement…**. You can cancel until iCloud switches to the replacement.

## Review work set aside during a restore

Go online so SlotIt can verify your Apple Account. On this Mac, open **Review Sync Issues → Preserved Work…**. Compare the list with the restored calendar before entering anything again. Check your other device separately.

For a move, check both times. For attendance, check who came and whether you already used a session. Read any unfinished note before saving a new one. Some other edits show only the type of change and an ID.

![Preserved Work on Mac shows Sam’s move from three to noon, attendance and an unfinished note, with export and discard actions.](images/mac-preserved-work.png "Check the new time against your calendar before moving Sam’s visit again.")

To keep a copy of the list, choose **Export as Text…**. Save the file somewhere private. It may contain client names and notes.

When you’ve finished with the whole list, choose **Discard Preserved Work…**, then confirm **Discard Preserved Work**. This permanently removes the listed work from this Mac only. Your current calendar and new edits stay in place.

## Start over on all devices

To erase your practice, go online and choose **File → Start Over…**. If you want to keep a copy, [save a verified backup](#save-a-backup) first. A backup made on this Mac can include only the changes from other devices that have already synced to it.

Choose **Erase SlotIt Data on All Devices** to confirm. SlotIt shows the **Starting over…** sheet while it clears your clients, appointments, payments, and other saved records. Your other devices open an empty calendar the next time they sync and discard unsent changes from the old workspace.

After the erase, check your practice hours and pricing in **Settings**. If the erase was interrupted, open **Review Sync Issues** on that Mac and review the [replacement choices](#if-a-restore-stops-partway-through).

![After Start Over, Mac Settings shows Track payments checked above Currency and an empty Sessions list.](images/mac-start-over-settings.png "Review the default settings before you start using the empty workspace.")

## If SlotIt can’t open the backup

A backup from a different practice won’t open here. Choose a file you saved from this practice. If it can’t verify the file, choose another verified copy. If it asks for an update, install the update and try again.
