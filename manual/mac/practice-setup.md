# Set up SlotIt

## Open your practice on Mac

Before you open SlotIt for the first time, check which Apple Account you’re using for iCloud on this Mac. If you already use SlotIt on iPhone, use the same account. SlotIt remembers the first account it verifies, even if you quit before choosing **Set Up SlotIt**.

Go online to set up or recover your practice. Choose **Sync Existing SlotIt Data** to open your practice from iCloud. To start your first calendar, choose **Set Up SlotIt**. If you expected to see appointments, [check your Apple Account](#sync-with-icloud) before starting a new calendar.

If you see **Recover Your SlotIt Data**, [check what happened on the other device](backup.md#restore-when-slotit-has-no-saved-work) before deciding which copy to open.

## Open Settings

Open **SlotIt → Settings…** to set your practice hours and choose whether to track payments.

## Choose whether to track payments

SlotIt starts with **Track payments** checked. If you only need the schedule and attendance, clear **Track payments** directly above **Currency**. You can skip pricing setup and [add your first client](add-client-book-visit.md).

The setting applies to new attendance records, including visits you’ve already booked. Turning it back on brings back your saved pricing. You can still [look up earlier payments](client-history.md#check-a-charge-or-come-back-to-an-issue) while tracking is off.

## Set your practice hours

From **Settings**, open **Practice Hours…**. Choose a weekday and set its start and end times. Use **Add Time Range** for a day with a break or **Remove Time Range** for a day you usually take off. Choose **Use Default Hours** to return that day to 8 a.m. to 10 p.m. Select **Save**, then **Done** when you’ve finished editing the week.

The hours set the initial range and available times you see in Day. You can still book or move a visit outside that range, and it will appear on the calendar.

![Mac Practice Hours for Monday, with Start set to 9 a.m., End set to 10 p.m., and Save available.](images/mac-practice-hours.png "Edit the range for one weekday at a time. Use Default Hours brings back 8 a.m. to 10 p.m.")

## Set your first rate

If you track payments, choose the **Currency** you charge in. To sell Sam five one-hour visits, set a price for one person for 60 minutes. With the currency list open, you can type a code and press Return. Under **Sessions**, enter 60 in **Minutes** and choose **Add Duration** or press Return. Add any other lengths you sell the same way. Set **Maximum people per session** to the largest group you price, from 1 to 100. Leave it at 1 for solo visits. If you lower the maximum, saving removes prices for larger groups from every plan.

Under **Pricing Plans**, choose **Add Plan** and give it a name you’ll recognize, such as Standard. Choose the plan you usually use under **Default price plan**. New client cards start with that plan.

Under **Session Prices**, choose the **Plan** you want to price. Find the **60 min** row and enter your price in the one-person column. If you offer a two-person session, enter the price for the whole visit in the two-person column. Leave a box blank if you don’t sell that combination. Enter 0 if you offer it for free.

![Mac Settings with Track payments checked directly above Currency. The Example Rates plan shows a 60-minute solo rate of $88.](images/pricing-setup.png "Choose the plan under Session Prices before entering its rates.")

## Set tax and package discounts

Under **Sales Tax**, enter your **Tax rate (%)**. Leave it at zero if you don’t charge tax. Select **Included in price** if the price you entered already includes tax. Clear it to have SlotIt add tax after any discount.

If you charge the same price per visit whatever the quantity, leave **Package Discounts** at zero. To give a discount starting with five sessions, choose **Add Discount Band**. In the first row, enter 4 under **Through** and 0 under **Discount (%)**. The next row starts at five. Enter your discount percentage there and leave **Through** at **No limit**. When Sam buys five sessions together, SlotIt will suggest that discount for the whole purchase.

Choose **Save Pricing** or press **⌘S**. SlotIt saves the rates on your Mac and queues them for iCloud automatically. Check **Settings → iCloud** for changes waiting to sync. You’re ready to [add a client and book a visit](add-client-book-visit.md) or [record a purchase](purchases.md).

## Change a rate or give someone a different plan

To change what you charge, open **Settings**, select the plan under **Session Prices**, edit the price and choose **Save Pricing**. New quotes use the new rate. Earlier receipts keep the terms you recorded. If you change currency, review each price before saving. The numbers stay as entered.

If another device saved pricing while you were editing, your draft can no longer be saved. Note the changes you still want to make. Choose **Reload Saved Settings**, then review the current rates before entering your changes again.

If some clients pay a different rate, add a second plan and fill in its prices. To give an existing client that plan, open their card in **Clients**, choose **Edit Profile**, set **Price plan** and choose **Save Profile**. Changing the default in Settings affects clients you add from then on. For a single sale, you can choose a different plan when you [record the purchase](purchases.md).

If you change your mind before saving, choose **Revert Changes** to bring back your saved prices. If you try to quit with an unfinished pricing change, choose **Review Changes** to go back and finish it. **Leave Without Saving** discards the unfinished changes listed in the message.

## Sync with iCloud

After the first online check, you can reopen your practice and save changes offline while SlotIt can confirm your Apple Account.

If you’ve signed out or switched accounts, sign back in to iCloud with the Apple Account you first used with SlotIt on this Mac. If SlotIt can’t confirm the account, reconnect to the internet and choose **Verify iCloud Account** when it appears.

Check **Settings → iCloud** for changes waiting to sync. SlotIt retries while the app is active. To try right away, choose **Sync Now**.

Even after iCloud receives a change, your other device needs to sync before you’ll see it there. If a move is waiting for attendance, let the device where you recorded it finish syncing, then try again. If SlotIt asks for an update, install it and reopen the app.

![Connected Mac Settings shows the last sync time and Sync Now under iCloud, with Track payments checked directly above Currency.](images/mac-practice-sync-settings.png "Open Settings and choose Sync Now to check for changes on a connected Mac.")

## Review changes from another device

Choose **Review Sync Issues** beside **Overview**. Choose the item that needs a decision. For disputed calendar settings, choose **Review Calendar Changes…**. Compare the saved hours, availability, preferred time, blackout, repeating appointment or reminder. Choose **Save Choice** to keep the selected change, or **Skip for Now** to come back later.

### Compare plans and rates

When **Review Billing Settings…** or **Review Pricing Conflict…** appears, open it and compare the saved alternatives. Independent pricing edits can come together. If there’s a dispute, check the affected plan, currency, price or discount before choosing. When a currency, session length or maximum number of people changes, check which rates each choice keeps. Saving one choice can leave another issue open.

![The Mac pricing review compares USD and CAD, with a default plan and saved rates shown for each choice.](images/mac-pricing-currency-conflict.png "Check which plan and rates each currency choice keeps.")

If one choice removes a plan, check which plan it leaves under **Default price plan**.

![The price plan review lists the default for keeping Selectable Example and for removing it.](images/mac-pricing-default-plan-conflict.png "Check the default plan under each choice before you save.")

![The pricing review compares removing 45-minute sessions with keeping them and two saved prices.](images/mac-pricing-session-length-conflict.png "Check which rates will remain available for 45-minute sessions.")

![The comparison shows maximum group size, 45- and 75-minute sessions, and the rates affected by each choice.](images/mac-pricing-linked-dimensions-conflict.png "Read the session lengths and maximum people together with their rates.")

### Review package discount bands

For a disputed band, compare the session quantities and rates together. If separate ranges need decisions, SlotIt shows the next range after you save the first.

![A six-session threshold at one percent competes with a five-session threshold at three percent.](images/mac-pricing-discount-band-conflict.png "Check the threshold and its rate together before saving.")

![The pricing review shows two sets of discount bands through 20 sessions.](images/mac-pricing-discount-ranges-conflict.png "Compare the thresholds and percentages for this range. A separate range can still need a choice.")

![After saving the first range, the review compares sets of bands through five sessions.](images/mac-pricing-discount-next-range.png "SlotIt opens the next disputed range after you save the first.")

![The final discount band splits after 12 sessions on one device and 14 sessions on the other.](images/mac-pricing-discount-split-conflict.png "Compare where the next rate starts and what the discount will be.")

### Compare billing for a booked visit

Open **Review Billing Settings…**. Choose the account defaults, a client or a dated booking when those subjects are listed. For a disputed guest price, check the booked visit and both amounts before saving.

![The billing settings menu lists Account defaults, Taylor Example and Taylor’s booked visit.](images/mac-billing-review-subjects.png "Choose the account, client or visit you want to review.")

![Review Billing Conflict shows a booked visit for Taylor with guest prices of $14 and $18.](images/mac-billing-settings-review.png "Check the visit and the guest price you want to keep before using Save Choice.")
