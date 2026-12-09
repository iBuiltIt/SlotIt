# Record attendance and add a note

Record who came from Day. If you track payments, SlotIt works out which prepaid session to use when you save attendance.

## Mark Sam as attended

Starting 15 minutes before the scheduled start, right-click Sam’s card in **Day** and choose **Record Attendance…**. Check the name, date, and time. Leave Sam checked and choose **Save Attendance**.

If you track payments and Sam had five prepaid one-hour solo sessions, **Available Sessions** on Sam’s client card now shows four. Open **History** to find Wednesday’s visit. Hover over **Yes** under **Charged** to see which package paid for it.

You can also record attendance from the client card. Choose **History → Needs Attention**, find the finished booking, and choose **Actions → Record Attendance…**. A first repeating appointment that you saved after it ended will be here too. Later dates on the standing schedule appear in this list for missing attendance only if they were booked.

## Record a missed visit

At the scheduled start, you can save a **No-show**. Open **Record Attendance…**, uncheck Sam, and choose **Save Attendance**. The same start-time rule applies to a group with nobody marked present. Find the visit under **Skipped and Cancelled** in Sam’s Session Log.

## Record a group or a drop-in

Open **Record Attendance…** and check who actually came. Expected regulars start checked. Planned drop-ins and people marked away start unchecked. To include someone who joined at the last minute, choose **Add Drop-in…**, then choose their name or **Guest**.

With [payment tracking off](practice-setup.md#choose-whether-to-track-payments), check each person and guest who came, then choose **Save Attendance**. The visit uses zero prepaid sessions. Named drop-ins can find the visit in their own **History**. An unnamed guest counts toward the visit’s headcount.

![The Mac Record Attendance editor for Demo Partners shows Avery and Blair checked, one guest, and Save Attendance.](images/mac-attendance-payments-off.png "Check who came, include any guests, then save attendance.")

### If you track payments

Say a regular pair brings a guest. If the owner is covering all three, leave them together on the owner’s bill. If a guest with a client card is using their own session, select **Charge Self** beside their name. The owner then covers the pair. The owner can still pay when they’re away. On a solo visit, the booked client usually covers their guest.

Mark a person with **No Charge** on their profile as present if they came. Their place won’t use anyone’s credit.

Before you choose **Save Attendance**, check whose session SlotIt will use. For three people coming for an hour, it looks for a one-hour session for three. If the payer has only larger packages of that length, it uses the smallest that fits. When two purchases fit equally well, it uses the older one first.

If nothing covers the visit, you can still save who came. The unpaid amount appears as **Needs Payment**. If you want to use a smaller session now, select **Use 1 session** from the package shown **and record overage**. You can settle the extra places later. [Follow up on the payment](follow-up.md#apply-a-session-to-an-unpaid-visit) when you’re ready.

## Correct attendance

Open the visit’s menu in Day or its **Actions** menu in the Session Log. For a simple solo visit, **Change to Attended** corrects a no-show. To change an attended solo visit to a no-show, choose **Clear attendance**, then record it again with the client unchecked. The menu tells you how many sessions the correction will use or return.

For a group or a visit recorded with drop-ins, choose **Edit Attendance…**. Check the people who came and uncheck anyone recorded by mistake. Read which session will be kept, returned, or used, then choose **Save Attendance**. To start over, select **Clear recorded attendance** and save. You can find a finished booking with cleared attendance in **Needs Attention**.

## Keep a note for next time

Right-click the visit in Day and choose **Add Note…**. You can also use **Actions → Add Note…** in the Session Log. Write a reminder for your next meeting and choose **Save** or press **⌘S**. If the date is still an unbooked repeat, choose **Book Visit & Save Note** to save that date and its note together.

![The Session Note form for Sam’s Wednesday visit at noon, with a reminder to repeat today’s warm-up.](images/attendance-note.png "Check the name and visit date above your note, then choose Save.")

Hover over the note icon on a Day card to read **This Session’s Note**, or click it to edit. The clock icon shows **Previous Session’s Note** and its date. Click the clock to keep that preview open. To read an older note, open the original visit in the Session Log and look for the note icon beside **Status**.

A note moves with its visit, and members of a group share the same visit note. To remove it, choose **Edit Note…**, clear the text, and save.

## Compare saved notes or attendance

When two devices saved different notes, open the visit’s actions in Day and choose **Compare Note Versions…**. Choose a version, including **Cleared note** if one device removed the note. To write a new version, scroll to **Write a Combined Note**, enter the text, and choose **Save**. Choose **Done** to leave the versions open for later.

![The Mac note comparison shows an edited note, a cleared note and Write a Combined Note.](images/mac-note-comparison.png "Choose a saved version or write a note that includes what you need from both.")

For two different results on a solo visit, choose **Review Attendance Conflict…** from Day. For a group, choose **Edit Attendance…** and compare the choices above the attendee list. Compare the outcome and which session or receipt, if any, it uses. If a **Linked receipt** is shown alongside a transferred session, check the transfer’s source and date. For a group visit, also compare who attended and who pays. Save the result you want to keep. The booked time stays the same.

![The attendance review compares Attended with one prepaid session and No-show with no charge. Both show the same booked time.](images/mac-solo-attendance-conflict.png "Check the session effect of the outcome you select before saving.")

![One attendance choice uses a linked receipt and the other uses a session transferred from Taylor.](images/mac-attendance-funding-conflict.png "Compare the receipt date with the transfer’s source and date.")

![The group attendance editor compares keeping Taylor and Robin’s attendance with clearing it and returning the session.](images/mac-group-attendance-conflict.png "Choose the recorded outcome you want to keep and check the session effect before saving.")

If you see **Review Moved Visit…**, compare the original and new time with the recorded outcome. Check the payment change before choosing **Keep Outcome** or **Clear Attendance…**. Clearing keeps the moved booking and returns any prepaid session used for the visit. If attendance was already cleared and a later move still needs review, choose **Keep Attendance Cleared** to keep that outcome.

![The Mac moved visit review shows a new 10 a.m. booking, the 9 a.m. time that was scheduled when attendance was recorded, and one session charged.](images/mac-moved-visit-review.png "Compare both times and the charge before choosing Keep Outcome or Clear Attendance.")

![The Mac clear-attendance confirmation says the recorded session charge returns to the original balance.](images/mac-clear-moved-visit-attendance.png "Check which balance will receive the session before choosing Clear Attendance.")

![The moved visit review compares the new booked time with the time whose attendance was cleared.](images/mac-keep-attendance-cleared.png "Keep Attendance Cleared leaves the new time booked and the attendance cleared.")

![The moved group visit is booked at 11 a.m. The review shows the original 9 a.m. time, three attendees, and one prepaid session charged.](images/mac-moved-group-attendance-review.png "Keep Outcome keeps the attendance and charge with the new time. Clear Attendance returns the session to the balance that paid for it.")

When **Review Billing Conflict…** appears in the attendance editor, compare the saved rates or charging policies before recording the outcome. If **Review Payment…** opens with competing payment decisions, compare which receipt, payer or no-charge choice belongs to this visit before saving.

![Review Billing Conflict shows two visit rates under Account defaults.](images/mac-billing-policy-conflict.png "Choose which value to keep. If another setting needs review, SlotIt opens it after you save.")

For a cancellation saved on one device and a move saved on another, open the moved visit’s menu in Day. Check the session change beside **Clear cancellation outcome** before choosing it.

![Taylor’s moved 11 a.m. booking has a Day menu with Clear cancellation outcome and a one-session return.](images/mac-clear-cancellation-outcome.png "Check the return before clearing the cancellation. The visit keeps its booked time.")

If an overlapping group booking offers **Clear Attendance…**, review the returned session and clear attendance first. Then reopen the schedule review to move or cancel that booking.

![Clear Attendance offers to return one session to Cameron’s two-person package before the overlapping visit can move.](images/mac-clear-recorded-group-overlap.png "Check where the session returns. After clearing attendance, reopen the schedule review.")

## Compare competing payments

Open **Review Payment…** for the visit. Check the amount, date and number of sessions beside each purchase. Choosing a different payment can release the session held from a purchase.

![Review Payment compares a $30 upgrade with a $220 purchase of two sessions.](images/mac-group-payment-choice.png "Check the purchase date and quantity beside Buy & Apply.")

If the choices show two separate Buy & Apply receipts, both payments stay recorded. Choose which receipt supplies the session. If the choices show two paid upgrades, both amounts stay recorded and the chosen upgrade applies to the visit.

![Two Buy & Apply options show a $250 two-session purchase and a $110 one-session purchase on different dates.](images/mac-distinct-application-receipts.png "Check which receipt will supply the session.")

![Review Payment shows two paid upgrades for $30 and $47.](images/mac-distinct-upgrade-payments.png "Both payments stay recorded after you choose the upgrade for this visit.")

![Review Payment compares Cameron Example and Robin Example as the payer.](images/mac-group-payer-choice.png "Choose the payer whose account should cover the visit.")

For a drop-in, compare **Keep No Charge** with **Keep Upgrade** and check the additional amount before choosing.

![Review Payment compares Keep No Charge with Keep Upgrade for $30.](images/mac-drop-in-payment-conflict.png "Read the extra charge before choosing the upgrade.")

![Review Payment offers a complimentary place for Cameron Example or one unnamed guest.](images/mac-complimentary-place-choice.png "Choose who receives the complimentary place.")
