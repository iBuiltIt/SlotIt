# Back up and restore your data

A SlotIt backup gives you a copy of your bookings, client cards, visit notes, purchases, and remaining sessions. Save it somewhere you can reach if you lose access to this device. Anyone who can read the file can read the client information in it.

## Save a backup

From the main SlotIt window, choose **File → Back Up SlotIt Data…**. If you’ve backed up before, the window shows the date of your last verified backup. Choose a folder and a name. Including the date in the name makes it easier to keep several copies. Choose **Save**.

Look for **Backup verified**. Check the date, number of clients and bookings, net payments, remaining session credit, and saved edits waiting to sync. If SlotIt lists linked files, copy those documents to your backup location too. The backup keeps their names and links. You’ll need the documents themselves to open them again.

## Restore when SlotIt has no saved work

On the Mac where you want to recover your work, open SlotIt. If this is the first launch and Settings opens, close it without saving. From the empty calendar, choose **File → Restore Backup…**. Select your backup file and choose **Preview Backup**.

At **Restore this backup?**, compare the date and totals with the records you want to recover. Payments are listed by currency. The session credit is the number of prepaid sessions left across all clients and groups. Check the linked file names so you know which documents to bring over.

If the date or totals don’t look familiar, choose **Cancel** and preview another backup.

Choose **Restore** to open the recovered calendar. After restoring, open a familiar booking and check a client’s balance. For a linked document, open the client’s **Edit Profile → Files**, choose **Relink…**, select the document on this Mac, and choose **Save Profile**.

## Restore a shared iCloud workspace

On the connected Mac, choose **File → Restore Backup…** and preview the backup. Check its date and totals before choosing **Restore on All Devices**. If SlotIt asks you to verify a backup of the current data first, save that copy and wait for verification before continuing.

![Review Replacement Backup shows the selected fake backup, its date, record totals and the discard checkbox.](images/mac-shared-restore-preview.png "Check the selected backup and totals before choosing Restore on All Devices.")

Leave **Discard unsent changes and drafts from before this restore** cleared to keep that work separately. Select the discard option only when you want those unsent edits and drafts discarded on all devices.

If the replacement was interrupted, open **Review Sync Issues** on the Mac to continue it.

## Start over on all devices

To erase a connected workspace, go online and choose **File → Start Over…**. If you want to keep a copy, [save a verified backup](#save-a-backup) first. A backup made on this Mac can include only the changes from other devices that have already synced to it.

Choose **Erase SlotIt Data on All Devices** to confirm. SlotIt shows the **Starting over…** sheet while it clears your clients, appointments, payments, and other saved records. Your other devices open an empty calendar the next time they sync and discard unsent changes from the old workspace.

The Mac that started the erase opens its regular **Settings**, with **Track payments** checked directly above **Currency**. If the erase was interrupted, open **Review Sync Issues** on the Mac to review the unfinished erase.

![After Start Over, Mac Settings shows Track payments checked above Currency and an empty Sessions list.](images/mac-start-over-settings.png "Review the default settings before you start using the empty workspace.")

## If SlotIt can’t open the backup

If SlotIt already has saved work on this device, keep that copy. To recover a local backup, open it in an empty copy of SlotIt.

If SlotIt couldn’t verify the backup, choose another verified copy. If it says the backup format is too new, update SlotIt and try again. If you see **Update SlotIt to open your data** when launching the app, install the update and reopen SlotIt.
