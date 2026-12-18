# Find a visit or change the schedule

## Find a booking again

In **Calendar**, use the date picker to go straight to a date. Choose **Day**, **Week**, **Month**, or **Year** to see that date in context. **Today** returns to the current date.

From Calendar, Clients, or a client’s history, press **⌘1**, **⌘2**, **⌘3**, or **⌘4** to open Calendar in Day, Week, Month, or Year. When you’re in Overview, those keys change the report period.

To enter a date with the keyboard, select the month, day, or year in the date field and type its number.

The arrows move one day, week, month, or year at a time, depending on the view. You can also press **⌥←** or **⌥→**. In Day, the same commands are under **Navigate → Previous Day** and **Navigate → Next Day**.

Choose **Filter by client**, the circle with three lines, in **Day**, **Week**, **Month**, or **Year**. Search by name or nickname among active clients. Click the names you want. They turn blue. Click the filter button again to close the list and apply your choice.

In Day, Week and Month, a group visit appears if you select any member. Selecting a named drop-in shows visits where you’ve included them in the plan or recorded that they came, whoever pays. If you select both the host and the drop-in, the visit appears once.

The choice follows you between Calendar and **Overview** while SlotIt is open. Blackouts stay visible. **Year** keeps the same date grid. Click **Clear client filter** to the right of the filled filter button to see every client again.

Scroll to see the rest of a busy week. Timed blackouts appear among the visits with their start and end times.

In **Day**, **Week**, and **Month**, blue marks a one-time visit and purple marks a repeat. A repeat stays purple if you move it to a different time. Turn on **Differentiate Without Color** in your Mac’s Accessibility settings to add the repeat symbol to purple visits.

In **Day** and **Week**, a red dot and dotted line mark the current time. **Today** in Day brings that line into view. **Week**, **Month**, and **Year** circle today’s date in red.

![Week shows Sam Reed’s purple repeat, blue booking, and the Workshop blackout. The clear button sits to the right of the filled filter button.](images/calendar-week.png "Blackouts stay visible when you filter by client.")

In **Month**, each date shows as many visits as fit. When there are more, the clock shows the total for that date and filter. When today’s visits overflow, the rows show visits in progress and still to come. Other dates show their earliest visits first. Enlarge the window to see more rows.

In **Week** or **Month**, double-click a date to open it in **Day**. Double-click a visit to select it and bring it into view in Day. You can also focus the date or visit and press Return.

**Day** and **Week** show the names of active clients with a birthday on the date you’re viewing, even if they have no visit. A visit with that client, including as a drop-in, also shows a gift. In **Month**, open a date marked with a gift to see whose birthday it is. Birthday marks follow your client filter. In years without February 29, those birthdays appear on March 1.

In **Year**, click a date to select it. With Year focused, press Left or Right to move one day, or Up or Down to move one week. Press Return or double-click the date to open it in **Month**.

![Year view with December 2 circled in red as today and December 1 shaded after selection with an arrow key.](images/calendar-year.png "Press Return to open the shaded date in Month.")

After opening a date or visit, press **⌘[** to go back to the view you came from and **⌘]** to go forward again. If you opened a visit from Week or Month, going forward selects it again. These keys also retrace opening Month from Year and then Day from Month.

## Book and move an appointment

### Add a client

If this is someone’s first visit, [add their client card](add-client-book-visit.md#add-a-client).

### Book an appointment

In Calendar, press **⌘N** to start a booking on the selected date. If you can see the time you want in **Day**, right-click it and choose **New Appointment…** to fill in the start time to the nearest quarter hour. [Choose the client or group and set the repeat pattern](add-client-book-visit.md#book-an-appointment).

Enter a start time such as **3 pm** or **15:00**. For a single-digit hour with no **am** or **pm**, SlotIt uses the first matching time within your **Practice Hours** for the selected date. If your hours are 8 a.m. to 10 p.m. that day, **7:30** means 7:30 p.m. If both times fit, SlotIt uses the morning time. Press **Tab** to check the result. Add **am** or **pm** when neither time fits or when booking outside your usual hours. When the rest of the form is ready, press **Return**.

A visit stays at the time you booked, even when you travel.

You can book outside [Practice Hours](practice-setup.md#set-your-practice-hours). Check that the time works for each participant.

A visit that runs past midnight appears on both dates, even when it repeats. For example, the same one-hour visit appears on Monday when it starts at 11:30 p.m. and on Tuesday when it ends at 12:30 a.m. A visit that ends at midnight appears only on the day it starts.

A standing visit appears on each date it’s due. Looking at the calendar leaves it on the standing schedule. To book one of those dates in advance, open the client’s **History**, choose **Scheduled**, then **… → Book This Visit**. To promise a particular time, right-click the Day card and choose **Lock Time**. This also books that date if needed.

Right-click a Day visit and choose **Open Client** to open the solo client or the group owner. Choose **Back** or press **⌘[** to return to that visit.

Use the circle at the far right of the card to [record or review attendance](attendance.md#mark-sam-as-attended). Right-click a visit for **Attendees**, schedule changes, and any review the visit needs. Look for **$!** beside the visit name when a payment is due.

After you save attendance, look under **Drop-in:** on the visit card to see which extra attendees came.

### When the clocks change

If the clocks move forward past a repeat’s usual start, you’ll see **Needs a new time**. In Day, find the repeat under **Needs a new time**. Choose **Edit Appointment…** to give that date another time, or **Skip This Visit…** if you won’t meet. Later repeats keep their usual time. If you restore the skipped visit, you’ll see the same choice again.

## Move an appointment

To move a visit to another time on the same day, drag its card up or down in **Day**. For example, drag Sam’s Thursday visit from 3 p.m. to 4 p.m. The start time moves in 15-minute steps. Release the card at 4 p.m. to change just that Thursday. Next Thursday still shows 3 p.m.

![Day calendar with Sam Reed’s purple card lined up with 4 p.m.](images/calendar-move.png "Sam’s card stays purple after the move because the visit is part of a repeating schedule.")

If the time you want is out of view, hold the card near the top or bottom of the calendar to scroll. Press Escape before you release it if you change your mind. If moving the visit would shift other bookings, SlotIt shows their old and new times. Choose **Save moves** to accept them or **Cancel** to keep the original times. A locked visit stays put. If it’s in the way, choose another time.

To change the date, duration, or exact start time, double-click the card. You can also select it and press Return, or right-click it and choose **Edit Appointment…**. For a repeating appointment, leave **Apply Changes To** on **This Visit** to change one date. Enter the new date, time, or duration and choose **Save Changes**.

If there’s a padlock beside the visit name, right-click it and choose **Unlock Time** before moving it. If a blackout paused the visit, you can move it through **Edit Appointment…** while it is still locked. Moving it clears the old time lock.

If SlotIt shows another standing visit on the new date, review both times. Choose **Move and Keep Both Visits** to keep both appointments, or **Cancel** to leave the booking where it was.

## Change the repeating schedule

To start a series from an upcoming one-time booking, right-click it and choose **Edit Appointment…**. Choose a pattern under **Repeats**, then choose **Start Repeating**. The first visit keeps its booked date, time, duration, and any time lock.

To change an existing series, start on the first date you want to change. Open **Edit Appointment…**, then choose **This and Future Repeats**. Change the start date, time, duration, or **Repeats**. If Sam will now come every other Wednesday, choose **Biweekly**.

For **Monthly**, use **Repeat by** to choose **Date of the Month** or **Weekday of the Month**. A visit on the 31st skips shorter months. A visit on the fifth Wednesday skips months with only four Wednesdays.

For **Weekdays**, choose a first date from Monday through Friday. For **Weekends**, start on Saturday or Sunday. For **Custom…**, set the number of weeks between repeats and choose the days under **Repeat on**. The first date must fall on a selected day. For example, [start a Monday and Wednesday pattern on Wednesday](add-client-book-visit.md#if-the-visit-repeats) to skip the earlier Monday in that first week.

Choose **Review Changes**. Compare the old and new patterns and check the new first date. Look through any booked visits listed. A time that moves may also unlock. Visits that have already ended keep their booked times. Choose **Save Changes** when the review matches what you agreed.

To keep an upcoming visit and end its series after that date, open **Edit Appointment… → This and Future Repeats** and set **Repeats** to **Never**. Choose **Review Changes**. Check the visit under **Keep** and any later bookings listed for cancellation. Those bookings are cancelled without charge, and their notes stay in History. Choose **Keep Visit and End Repeats** to confirm. Earlier dates stay in place.

![The Mac review shows the visit being kept and a later locked booking with a session note.](images/mac-keep-visit-end-repeats.png "Check the date under Keep and the bookings listed for cancellation before you confirm.")

## Skip one visit or end the series

Select the card in Day and press Delete, or right-click it and choose **Delete…**. Check the name, date, and time. Choose **Delete This Visit** to remove only that date. Later repeats keep their usual time.

In **Week**, right-click an eligible future visit and choose **Remove This Visit…**. Confirm **Remove This Visit**. To put it back from Week, press **⌘Z**.

![The right-click menu on a future visit in Mac Week offers Remove This Visit.](images/mac-remove-week-visit.png "Check the name and time in the confirmation before removing the visit.")

To bring one back from History, open the client’s **History** and choose **Skipped and Cancelled**. Open **…** beside the date. **Restore Visit** brings back a skipped standing visit. **Restore Booking** brings back an individually cancelled booking if the time is available.

If the client is giving up their usual time, start on the first visit they’ll miss. Choose **Delete…**, then **End Series From This Date…**. Check which booked visits will be cancelled, including any locked visits, and which will be kept because attendance is recorded. Earlier dates stay in place. Choose **End Series**.

If you just moved or deleted the wrong visit, or ended a series by mistake, open **Edit** and check the name beside **Undo**. Press **⌘Z** to undo that change or **⇧⌘Z** to redo it.

## Block time for the practice

For a day off, choose **Block Time…** in Calendar, enter an optional title, and turn on **All Day**. For a holiday spanning several days, leave **Repeats** at **Never**, turn on **Multiple days**, and choose the **Last date** you’ll be away.

For a regular break, right-click its start time in Day and choose **Block Time…**. Enter the start and end times, then choose how often it repeats. To block Monday and Wednesday every three weeks, choose **Repeats → Custom…**, set **Every 3 weeks**, and select **Mon** and **Wed** under **Repeat on**. Start on one of those days. To give the break a last date, select **End on a date**.

Choose **Review Blackout**. Check the affected bookings and standing repeats before you choose **Save Blackout**. The list looks ahead 90 days for unbooked repeats. Timed blackouts appear as shaded bands in Day. All-day blackouts appear above the timeline.

![The Mac blackout review lists Morgan’s 9 a.m. booking and Taylor’s 9:30 a.m. standing repeat.](images/blackout-review.png "The review shows both visits that the Workshop blackout will pause.")

An overlapping visit shows **Paused by blackout**, even if you already confirmed it. Choose **Edit Appointment…** to move it. Choose **Cancel Without Charge…** for a booked visit or **Skip This Visit…** for an unbooked repeat if the client won’t come. Shortening or removing the blackout resumes eligible visits at their previous times and restores their time locks.

![Mac Day shows Morgan and Taylor marked Paused by blackout in the Workshop time block.](images/mac-paused-blackout.png "The blackout shades the blocked time and keeps both visits in place.")

![Mac Day shows Morgan back at 9 a.m. with a padlock beside the name, and Taylor’s repeat back at 9:30 a.m.](images/mac-blackout-lock-resumed.png "Removing the blackout returns both visits to their times.")

To skip a single break, open the blackout on that date, choose **Actions → Skip This Blackout…**, then confirm. Later dates keep their usual times. Use **Edit This and Future Repeats…** to change the pattern from that date or **End This and Future Repeats…** to stop it. You can also edit or remove a one-time blackout. Any visits you already moved or cancelled keep those changes.

To bring back a skipped break, open that date in Day. Use **Skipped Blackouts** in the Calendar toolbar. Choose the break and confirm **Restore Blackout**. Any booking that still overlaps the break is paused again.

![The Mac confirmation asks whether to restore the blackout and offers Restore Blackout and Cancel.](images/mac-skipped-blackout.png "The blackout returns to the calendar, and booked visits stay in place.")

## Review a time held for a booking conflict

If Day shows **Time held for review**, open that row or choose **Review Booking Conflict…** from the visit’s actions. You can also choose the affected booking in **Review Sync Issues**. Compare the saved times before deciding where the visit should go. If you need to review a disputed calendar rule instead, open [Review Calendar Changes](practice-setup.md#review-changes-from-another-device).

![Mac Day shows red dots beside Clients and Review Sync Issues, with Taylor’s disputed booking below.](images/mac-sync-issues.png "Open Review Sync Issues or choose Review Conflict beside the booking.")

If SlotIt lists two versions of one booking, select a time under **Competing Changes**, then choose **Use Selected Change → Save Change**. Close the review to see the saved time in Day. To leave the competing times on hold while you check with the client, choose **Done** before saving.

![The Mac booking review lists Taylor Example’s earlier booking and both revised times under Competing Changes and Times on Hold.](images/mac-booking-conflict.png "Select the time you agreed to, then choose Use Selected Change.")

![The recurring drop-in review compares plans for six or four visits, both using regular visit billing.](images/mac-schedule-conflict.png "Choose a saved plan, or use Skip for Now to come back to the decision.")
