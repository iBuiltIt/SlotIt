# Handoff — SlotIt proof of concept

**Historical Phase A handoff.** The no-relaunch path below was completed on November 24 and is preserved with the earlier device notes. Build commands are in the [November 7 handoff](PoC-handoff-2026-11-07.md). For active work, see [current project status](status.md).

These runs used the disposable prototype with fake label Stefan in development container `iCloud.dev.slotit.SlotItPoC`, zone `SlotItPoC`.

The Mac stays online. This chat dies when the Mac loses its network. To cut the phone off, turn Wi-Fi off in Settings. Airplane mode on this phone left Wi-Fi connected. The Control Center Wi-Fi button does not keep the radio off.

## Path to a build decision

Status: completed on 2026-11-24 with owner authorization. Both directions passed the no-relaunch check. See `docs/PoC-findings.md` for the result and the foreground and Wi-Fi observations.

The owner’s Go authorized this prototype test path. The instructions below describe that historical run.

The question this path answers: can a change made on one device show up on the other while both apps stay open, as a normal update, after the network returns. Pass means this setup is fit to harden into the app later. Fail means it is not. Either way, stop.

There is no separate backlog. This section is the list.

### Checks excluded from this Phase A run

- A clash between the two devices stays visible. Nothing is silently dropped or double-booked.
- Two attendance marks charge once.
- Restore puts the saved copy back, and the thrown-away edit stays thrown away.
- A fresh phone install can load the current cloud copy.
- iCloud can store a record. That is Apple's job.
- Sign-out, a second Apple ID, killing the app during a send, and a newer data field. Those are ordinary build work, or they are already covered.

### Known incident. Not a step

On 2026-11-08 the old test zone went from 9 records to 1. The cause was never found. That zone was deleted on purpose. The fresh zone did not do this. Do not investigate it. Do not try to make it happen again. Go accepts it as a closed test incident. If the owner does not accept that, the owner says so instead of Go, and this path ends.

### Step 1. Turn on live update

This is the only code change on this path.

Apple's normal live update for iCloud is not switched on. Both harness entitlement files have CloudKit and no push. Add that standard entitlement to `Apps/SlotItPoC.entitlements` and `Apps/SlotItPoCMac.entitlements`. Rebuild both apps from the current source and install them. No other change to sync behavior.

If this needs a switch in the Apple developer account, stop and ask the owner. Do not design a different way to sync.

### Step 2. A phone change reaches the Mac that is already open

Both apps are open and show the same appointments. Do not quit either app after this point. Do not wipe the zone. Do not start restore.

Turn the phone's Wi-Fi off in Settings. On the phone, create one Stefan at 15:00. While the phone is still off Wi-Fi, the Mac must not show it. If the Mac already shows it, the phone was not offline. The step is void. Stop.

Turn the phone's Wi-Fi on. Leave both apps open. Wait up to 10 minutes.

Pass: the Mac shows that same appointment, and the Mac app was never quit.

Fail: it does not appear, or it appears only after a relaunch. Do not add a button, a retry, or another download to force a pass. Write the fail. The setup is not fit. The path ends.

### Step 3. A Mac change reaches the phone that is already open

Run this only after step 2 passes. Same rules, other direction. Create one Stefan at 15:00 on the Mac while the phone's Wi-Fi is off. Confirm the phone does not show it. Turn Wi-Fi on. Leave both apps open. Wait up to 10 minutes.

Pass: the phone shows that same appointment, and the phone app was never quit.

Fail: same as step 2. The path ends. Do not patch it in this session.

### Step 4. Write the decision, then stop

Write the result in `docs/PoC-findings.md`.

- Both steps passed: "Fit to harden later." Stop. The owner decides when the app build starts.
- Either step failed: "Not fit." Stop. Do not propose a replacement unless the owner asks.

## Record of 2026-11-08. Do not resume this work

The two stores do not match. A Mac relaunch leaves them that way. Do not start restore. Restore deletes the zone.

The phone is Stefan's iPhone, iPhone 13, iOS 27.2, UDID `00008110-00022C690E22401E`. The 2026-11-07 note of iOS 27.0.1 is stale. Bundle id `dev.slotit.SlotItPoC` on both devices. Team `G9HR7CMPD5`. The fixed phone install's container is `8ABA9F8F-BCC8-45C8-8ECD-04D54BA27591`. The crashed install before it, `D5D91A63-1809-4FA3-86B7-07BB9E401F47`, was uninstalled.

- Mac app still running at the end of this session: `~/Applications/SlotItPoCMac.app`, binary dated 2026-11-07 17:21, process 50530 started 14:01. That binary is older than the shared-package fix. Quit and replace that copy after the next Mac build. Launching the signed app from `/tmp` can trap.
- Live Mac store: `~/Library/Containers/dev.slotit.SlotItPoC/Data/Library/Application Support/SlotItPoC/practice.sqlite`. Include the `-wal` and `-shm` files. The old `dev.slotit.SlotItPoC.mac` container is not the live practice. At the check: 8 rows, 15 appointment ops, 4 ledger ops, balance −1, conflict count 1, outbox empty, quarantine empty, `has_fetched_zone` 1, `restore_pending` 0, `accepted_generation` NULL. All 19 ops have a `ck_system_field` row.
- Phone store: app data container `dev.slotit.SlotItPoC`, relative path `Library/Application Support/SlotItPoC/`. Copy with `xcrun devicectl device copy from`. At the check: 6 rows, 8 appointment ops, 0 ledger ops, balance 0, conflict count 0, outbox empty, `restore_pending` 0, `has_fetched_zone` 1. The phone is reached over the local network. Wi-Fi off makes the device `unavailable`, and Device Hub goes blank. The iPhone screen is in Device Hub (`Xcode` → Open Developer Tool → Device Hub), not in the main Xcode window.
- `boot-log.txt` beside the sqlite is a prototype diagnostic. `direct begin` / `direct page` / `direct missing` are our zone read. `direct page` is the count of records in that page. One page line and then `direct missing`, with no `direct truncated`, means `moreComing` was false. `engine zone records` is the engine delegate. `fetchChanges done ops=` is the appointment-op count after the engine fetch. On the fixed build the zone read is logged before `engine knowsZone`. On the 2026-11-07 Mac binary it is logged after `fetchChanges done`.
- The Mac window cannot be read from the agent. Screen recording and Accessibility are denied. The Mac proof is the sqlite file.
- Build and install commands are in `docs/PoC-handoff-2026-11-07.md`. They are unchanged. The iOS app was rebuilt into `/tmp/slotit-ios-device` and installed. The Mac app was not.

## Where the code syncs

`HarnessView` calls `startIfNeeded()` from `onAppear`. That function runs once per process. It builds `CloudKitAdapter` and calls `start()`.

On the fixed source, `start()` reads the zone before it creates `CKSyncEngine`. `importRecordsTheEngineMissed()` calls `recordZoneChanges` from a nil token, follows `moreComing` for up to 40 pages, and inserts ops this device does not have. It does not delete local ops the server omitted. Then it creates the engine, registers the zone when the stored engine state does not already contain `SlotItPoC`, sends the outbox, and calls `fetchChanges`. `performEngineTurn` runs one send or fetch at a time.

`sendUnsentNow()` returns immediately when the outbox is empty and `has_fetched_zone` is already 1. A normal fetch with `has_fetched_zone` already set is not a full snapshot, so `applyFetch` calls `importRemote`, which only inserts. Quarantine of ops the server omitted runs for a full snapshot or a zone deletion, and only when a complete generation record is present. This zone has no generation record.

A local button calls `enqueueUnsent()` after the commit. A save that fails with `networkUnavailable` or `networkFailure` calls `noteOffline()` and does not schedule another send or fetch. Sign-in must not call `sendChanges` from inside `handleEvent`. The fixed source sets a flag and sends after the callback returns. Calling `sendChanges` from that callback traps. That was the 14:16 phone crash.

There is no reachability watch, no scene-phase watch, and no Sync now button. Neither entitlements file has a push entitlement. `automaticallySync` is turned on only after the stored engine state contains `SlotItPoC`.

An open process can apply a record the engine hands it. Appointment F arrived on the already-running Mac when that window was brought forward. Our code does not ask again when the network returns. The guaranteed send and the guaranteed full-zone read are still the next process start, and that read does not upload an empty outbox and does not drop local extras.

The bold line "Saved on this device. Not sent yet." is the idle phase. A fetch sets the line under it to "Fetched records." and does not change the phase. An empty outbox means nothing is waiting. Do not read the idle sentence as an unsent edit.

## Screens now

Rows sort by appointment id. These are two different practices.

The zone, read from the start on the fresh phone (`direct page 8`, `direct missing` of these ids, `moreComing` false):

1. `01D59804-0939-4ECE-A322-F9C81D3A7A96` — sign-out create `ED6CEEE3-04E1-40FE-AF9F-D176480123BB`, 15:00.
2. `01EC988A-DF17-43AD-BECD-A9D59DE02DB5` — appointment E, conflict, 12:00 and 15:00. Create `47856256-06BD-452F-8062-E9270993B6A4`, move `8DF2946E-5685-43EF-B285-C933D660E304`, cancel `0DBD1A3D-5CF4-4E80-8536-F26E57028797`. Each later op names only the create. Do not resolve it.
3. `294E5711-05C8-4EE7-9B4E-47FC74E8EF4C` — create `779EC403-BF60-4CF0-A404-5832B2C6DFFF`, 15:00. The force-quit happened after the outbox was already empty.
4. `439D7804-3170-417F-A36E-17A413491B77` — appointment C at 12:00 via move `8761A660-73BC-4D2D-9EE0-7C99425673FF` only. The create is not in the zone. No ledger line. Balance contribution 0.
5. `8242A9E4-1AEB-4A6F-A131-890A9037243E` — appointment F, create `C69C05B8-9BD0-4514-816F-9A9B29C3115B`, 15:00. Phone offline create. The open Mac received it when the window was brought forward.
6. `CF53F4B3-C37A-4B05-9A9C-0DD43DCF40E9` — appointment D, create `2636A8BE-6826-4487-9BE9-610103299B6F`, 15:00. Mac create while the phone was unreachable.

Phone balance 0. Three or more rows can say Stefan 15:00. A tapped row stays blue and starts with `Selected —`.

The Mac still shows those six plus two rows the zone does not have:

7. `5E4CBDB5-F201-4AAB-8DCB-A998B326F971` — appointment A, 16:00 confirmed, overlap. Create `EB7DE39E`, move to 12:00 `77131C6C`, move to 16:00 `DD9265AB`, cancel `53A58C34`, resolve `472BC040`.
8. `CFC6B023-06D3-48A9-83E3-DC5E1A6636CF` — appointment B, 15:00, overlap. Create `88D8C54C`. Attended `837BAB22` kept, `6D6F3D93` suppressed. Contribution −1.

The Mac also still has C's create `4AECB83A-A166-4F60-9580-E259ACB503FD` and C's ledger conflict: attended `1D8EE658-2B4C-419A-B3DE-46E1D410A6A4`, no-show `67A3B3F5-1F07-482A-B178-049E6D417EB1`. Those three are not in the zone. Mac balance −1 comes from B. The phone has no 16:00 row, no B, and no ledger line.

Those 11 Mac-only ops were saved or fetched once. The outbox is empty, so the next launch does not send them. The zone read inserts records the Mac lacks and leaves these in place.

The zone shrank between two Mac launches the same day. One launch logged `direct page 9` and `direct missing []`. The next logged `direct page 1` and imported only `8761A660`. Later full reads were 2, then 3, then 7, then the phone's 8. After the shrink, the zone only accumulated records saved from that point on. The only code that deletes the zone is Start restore. That button was not part of today's checks, and the boot log does not name a delete. The old phone store had `restore_pending = 1` and `accepted_generation = 1` before the reinstall, which is what `replaceWithSnapshot` writes, and a later Mac read still saw 9 records. That flag does not date the shrink.

## Local screens after appointment E arrived

Both stores matched this list. The server zone had already shrunk by then. The old phone kept the rows because `restore_pending` skipped the full-zone read, and a normal fetch does not delete local ops. This is not the current phone screen.

1. `01EC988A-DF17-43AD-BECD-A9D59DE02DB5` — appointment E, 15:00 for 90 minutes, confirmed, overlap. Create `47856256-06BD-452F-8062-E9270993B6A4` only. Made on the phone with Wi-Fi off. This is the clean row. Use it for the conflict discovery. Do not mark attendance on it before that.
2. `439D7804-3170-417F-A36E-17A413491B77` — appointment C, now 12:00 confirmed, no overlap. Create `4AECB83A-A166-4F60-9580-E259ACB503FD` at 15:00. Move to 12:00 `8761A660-73BC-4D2D-9EE0-7C99425673FF`. The Mac imported that move on 2026-11-08 from a full-zone read: `direct missing` contained `8761A660` and the engine fetch had not raised the op count. Ledger conflict: Mac attended `1D8EE658-2B4C-419A-B3DE-46E1D410A6A4`, phone no-show `67A3B3F5-1F07-482A-B178-049E6D417EB1`. C adds 0.
3. `5E4CBDB5-F201-4AAB-8DCB-A998B326F971` — appointment A, 16:00 confirmed, overlap. Create `EB7DE39E`, move to 12:00 `77131C6C`, move to 16:00 `DD9265AB`, cancel `53A58C34`, resolve `472BC040`. The resolve chooses the 16:00 move.
4. `CF53F4B3-C37A-4B05-9A9C-0DD43DCF40E9` — appointment D, 15:00 confirmed, overlap. Create `2636A8BE-6826-4487-9BE9-610103299B6F`. Made on the Mac while the phone was unreachable. A later phone `start()` stored that one op. Appointment-op count went from 8 to 9 on the engine fetch that named `2636A8BE`.
5. `CFC6B023-06D3-48A9-83E3-DC5E1A6636CF` — appointment B, 15:00 confirmed, overlap. Create `88D8C54C`. Two attended marks with the same key. Kept `837BAB22`. Suppressed `6D6F3D93`. Contribution −1. The harness does not draw the suppressed id.

Three rows say Stefan 15:00 confirmed overlap. The top one is E. A tapped row stays blue and starts with `Selected —`. On a fresh launch the first row is selected. Do not tap a lower 15:00 row by mistake.

Balance −1 on both. Quarantine none. Outboxes empty. 10 appointment ops and 4 ledger ops, same ids on both sides, after E arrived.

## Already observed

Do not repeat these as discoveries.

| What happened | What it says about our code |
| --- | --- |
| 2026-11-07 steps 1 and 2. Mac create, phone move. | Our zone registration now runs before automatic sync. The first phone fetches had learned only `_defaultZone_` and then refused the custom zone. |
| 2026-11-07 steps 3–5. Conflict, double attendance, contradictory attendance. | Our reducer held the conflict, counted one debit, and left the contradictory pair unresolved. The predecessor lists say each edit was saved before that device had the other edit. The phone's Wi-Fi was still up, so this was not an unreachable-device run. |
| 2026-11-08 appointment D, Mac to phone, phone unreachable during the create. | After Wi-Fi returned, one phone `start()` stored one create. Same op id. No duplicate. |
| 2026-11-08 appointment E, phone to Mac. Wi-Fi off, then a Mac `start()` while the phone was still unreachable. | Our full-zone read found nothing new: 4 rows, 9 appointment ops, `direct missing []`. After Wi-Fi returned, both stores had one new create, `47856256`. The open Mac process logged that record name before the later relaunch. The later relaunch's full-zone read was empty. |

## Checks asked on 2026-11-08

These five checks were run. The scripts below are the record of what was asked. The stores no longer match the screen order those scripts assume. Do not run them again against the current zone. Results are under "Ran on 2026-11-08".

### 1. The process stays up when the network returns

This was the adapter question. The result is item 1 under "Ran on 2026-11-08".

Leave both apps running. Do not relaunch either one during the wait. Turn the phone's Wi-Fi off. On the phone, tap **Create Stefan 15:00** once. That is appointment F. Do not use E. The phone should show six rows, and the status should say the edit is offline or not sent yet.

Confirm the phone is `unavailable` from this Mac. Leave the Mac process running. Wait a few minutes. The Mac sqlite must stay at five rows. If a sixth row appears while the phone is still unreachable, the phone was not off the network, and this discovery is void.

Turn the phone's Wi-Fi on. Do not relaunch the phone. Do not relaunch the Mac. Wait several minutes with both processes still up.

Read the phone outbox and the Mac `appointment_op` table.

- Our send path works while the process stays up if the phone outbox becomes empty and the new op id is the only new id on the Mac, with the Mac process never having been restarted.
- Our send path does nothing until the next `start()` if the phone outbox still holds F's create. That is a result, not a cue to keep waiting past several minutes. Write the phase text and the outbox op id. Then relaunch the phone once so F drains before discovery 2. A relaunch that drains it only repeats what D and E already showed.
- Our catch-up is launch-only if the Mac process, still running, does not gain F, and a later Mac `start()` logs that op id in `direct missing` or `engine zone records`. The full-zone repair did not run while the app was open.

Do not add a reachability watch or a foreground fetch as part of this discovery. Record which of the three results happened.

### 2. Two edits to one appointment, phone unreachable

This is our predecessor list and our reducer. CloudKit storing both records is not the question.

Use E, the top row, `01EC988A`, whose only op is `47856256`. Leave the Mac online. Turn the phone's Wi-Fi off. On the phone, with the top row selected, tap **Move to 12:00**. While the phone is still unreachable, the Mac sqlite for E must still be the single create at 15:00. If the Mac already has the move, the phone was not unreachable.

On the Mac, with that same top row selected, tap **Cancel**.

Turn the phone's Wi-Fi on. If discovery 1 showed that a live process syncs, leave both apps running and wait. If discovery 1 showed that only `start()` syncs, relaunch both. That relaunch is then our only path, and the thing under test is the projection after both ops exist.

Pass: E is still one row. The title names a conflict and both 12:00 and 15:00. The appointment id is unchanged. The move's predecessors are only `47856256`. The cancel's predecessors are only `47856256`. Neither op names the other. Balance is still −1. C's ledger line is still there.

Fail: the row is gone, the row is a plain 12:00 confirmed, or the row is cancelled with no conflict. Also fail if either new op lists the other new op as a predecessor. That means our commit saw the other device's edit, and the unreachable condition did not happen.

Do not tap **Resolve appointment**. Do not mark attendance on E.

Steps 4 and 5 from 2026-11-07 do not need another device day if this pass holds. Those reducers already fired on device, and the fixtures cover them. Run them again only if this conflict's predecessors are wrong or the ledger line on C disappears.

### 3. Kill the Mac process during send

This is our outbox and our stable op id.

On the Mac, tap **Create Stefan 15:00** once. While the status says **Sending.**, kill the Mac process. Do not cut the Mac network. Relaunch `~/Applications/SlotItPoCMac.app`.

Pass: one new appointment id, one new create op id, and a later phone `start()` has that same op id once. If the first relaunch still has that op id in the outbox, relaunch again. A retry of the same id is a pass.

Fail: two appointments that were not there before the kill, or two create ops for one new appointment. That means our code minted a second id for one tap.

### 4. Sign out with an unsent edit

This is our `signOut()` and the owner decision. Do not sign the phone out of iCloud. Do not use Settings.

Turn the phone's Wi-Fi off. Tap **Create Stefan 15:00** once. Confirm the outbox has that op. Tap **Sign out**.

Pass: the phase says an unsent edit is only on this device, and the sqlite still has that appointment. Tap **Discard unsent**. The appointment is gone from the phone store, and it never appears on the Mac after the phone's Wi-Fi is back.

Fail: Sign out hides the practice or deletes the row while the outbox is non-empty. Also fail if Discard removes the row and a later sync still uploads it.

### 5. Delete the phone app and install it again

This is our fresh store, our saved engine state, and our launch import. Ask before deleting the app. Do not sign the phone out of iCloud.

Install the same signed build. Launch once. Copy the phone store.

Pass: the same appointment ids, the same op ids, balance −1, C's ledger conflict, empty quarantine, empty outbox, and no second copy of any op. `boot-log.txt` on that launch should show a `startIfNeeded` and either an engine fetch that reaches the full op count or a `direct missing` list that our import then inserts.

Fail: a missing row whose op is on the Mac, a duplicated op id, a balance other than −1, or a `direct missing` list that is still missing on the next launch. A short engine fetch that the full-zone read then fills is the workaround working, not a pass by itself. Write both lines.

### 6. Restore, last, and only after an explicit yes

This is our adoption code. It deletes the development zone. The fixtures already pass, including the reconnect that never sees a deletion event. The device session has not watched our second device do it.

Do not start this on the way into a session. The practice above is the only device history we have.

When it is started, follow device steps 11 and 12 in the ADR. The Mac restores a snapshot that does not include one later move. The phone is unreachable from before the zone delete until the Mac has acknowledged the generation record. The phone also holds one unsent edit made against the pre-restore log.

Pass: both devices end on the snapshot. The later move is not in the practice. The phone's unsent edit is in quarantine and is not uploaded. The phone does not show an empty schedule while the generation record is absent.

Fail: the later move comes back, the balance doubles, the phone shows an empty practice, or the phone's unsent edit appears in the restored zone.

## Do not spend a device session on these

- Another create whose only question is whether the other device eventually shows the row. D and E answered that.
- Relaunching the Mac so the phone gains appointment A, appointment B, or the ledger. The outbox is empty and the zone does not contain those operations.
- A real iCloud sign-out on this phone. Our harness button is discovery 4. Signing the daily phone out of iCloud is how the earlier session loses the account.
- The optional note field on device. The local migration test passed, and both installed builds are the migrated build.
- A separate day for an appointment conflict and an attendance conflict on the same row. Fixtures F9 and F10 passed. C's ledger conflict stayed in place through discovery 2. It is still on the Mac. It is not in the zone, so the fresh phone does not show it.
- Provoking `serverRecordChanged` by hand. Our handler quarantines and does not copy fields. The unit test covers that. A device proof would be a fault we inject on purpose, not a button in the harness.

## Ran on 2026-11-08

Discoveries 1 through 5 were run. Restore was not started.

1. A phone create with Wi-Fi off stayed off the Mac. After Wi-Fi returned, the same two processes synced it once the Mac window was brought forward. Appointment F is `8242A9E4-1AEB-4A6F-A131-890A9037243E`, op `C69C05B8-9BD0-4514-816F-9A9B29C3115B`. Our code does not watch the network. The engine delivered the record into the already-open Mac process. There is still no push.
2. Appointment E, `01EC988A-DF17-43AD-BECD-A9D59DE02DB5`, was moved to 12:00 on the phone while unreachable and cancelled on the Mac. Move `8DF2946E-5685-43EF-B285-C933D660E304` and cancel `0DBD1A3D-5CF4-4E80-8536-F26E57028797` each name only the create `47856256`. Both devices showed one conflict row, 12:00 and 15:00. Balance stayed −1. Do not resolve it.
3. A human force-quit cannot land inside a send. The quit that was attempted happened after the outbox was already empty. Relaunch kept one appointment, `294E5711-05C8-4EE7-9B4E-47FC74E8EF4C`, op `779EC403-BF60-4CF0-A404-5832B2C6DFFF`. That does not show a kill in the middle of an upload.
4. Harness Sign out with an unsent create refused to hide the practice and showed "An unsent edit is only on this device. Discard or export before it can be dropped." The row stayed. After Wi-Fi returned it uploaded once: `01D59804-0939-4ECE-A322-F9C81D3A7A96`, op `ED6CEEE3-04E1-40FE-AF9F-D176480123BB`. Discard was not tapped.
5. The phone app was deleted and the 2026-11-07 signed build was installed again. Container `D5D91A63-1809-4FA3-86B7-07BB9E401F47`. The first open crashed at 14:16 (`SlotItPoCIOS-2026-11-08-141636.ips`). `EXC_BREAKPOINT` in CloudKit, reached from `CloudKitAdapter.enqueueUnsent()` via the sign-in task in `handleAccount`. The boot log from that process stops at `engine knowsZone=false`. The second open stayed up. The engine named eight records and the log stops at `fetchChanges done ops=8`. No `direct page` and no `direct missing` line was written. The phone then had 6 rows, 8 appointment ops, 0 ledger ops, balance 0, conflict count 0. The Mac still had 8 rows, 15 appointment ops, 4 ledger ops, balance −1. The phone is missing appointment A (`5E4CBDB5`, the 16:00 row), appointment B (`CFC6B023`, the −1 attendance), and every ledger op, including both sides of C's ledger conflict. C's move is present and its create is not.

Before that reinstall, the old phone store had `restore_pending = 1` all day, so `importRecordsTheEngineMissed()` was returning immediately on the phone. The fresh store has `restore_pending = 0` and the repair still did not log a page.

A second install, after the launch fix, did not crash. The zone read ran before the engine existed: `direct begin`, `direct page 8`, `direct missing` of the eight ids in "Screens now", then `engine knowsZone=false`, then `fetchChanges done ops=8`. The phone store matches that read. The current Mac and phone stores, and why a relaunch leaves the 11 Mac-only operations in place, are under "Resume here".

## Findings

The paragraph above is the pre-reset record. The fresh-zone reinstall passed. The first restore attempt failed, and the later unsent-create retest passed. The [Phase A findings](PoC-findings.md) preserve both results and the separate November 24 verdict.
