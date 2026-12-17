import XCTest

final class PhoneBookingTests: XCTestCase {
    @MainActor
    func testClockGapAppearsInAllPeriodsAndCanBeSkippedAndUndone() {
        let app = launchSamplePractice(boundaryDate: "2026-03-08")
        let gap = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "day.standing.", "Needs a new time")).firstMatch
        XCTAssertTrue(gap.waitForExistence(timeout: 12), app.debugDescription)
        let id = String(gap.identifier.dropFirst("day.standing.".count))
        for period in ["Week", "Month"] {
            labelled(period, in: app).tap()
            let row = labelledVisit("calendar.visit.\(id)", containing: "Needs a new time", in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
            row.tap()
            XCTAssertTrue(gap.waitForExistence(timeout: 8))
        }
        let menu = element("visit-actions-\(id)", in: app)
        menu.tap()
        XCTAssertTrue(labelled("Edit Appointment…", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(labelled("Book This Visit", in: app).exists)
        XCTAssertFalse(labelled("Lock Time", in: app).exists)
        labelled("Edit Appointment…", in: app).tap()
        XCTAssertTrue(element("standing.time", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("standing.scope", in: app).exists)
        element("standing.cancel", in: app).tap()
        menu.tap()
        labelled("Skip This Visit…", in: app).tap()
        element("standing.skip.save", in: app).tap()
        XCTAssertTrue(gap.waitForNonExistence(timeout: 8), app.debugDescription)
        openDayScheduleActions(in: app)
        labelled("Undo Skip This Visit", in: app).tap()
        XCTAssertTrue(gap.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testOvernightRepeatAndAttendeesUseThePracticeDate() {
        let app = launchSamplePractice(deviceTimeZoneID: "Pacific/Auckland", boundaryDate: "2026-03-01")
        let previous = element("day.previous", in: app)
        XCTAssertTrue(previous.waitForExistence(timeout: 12))
        previous.tap()
        let start = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "day.standing.", "midnight")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 12), app.debugDescription)
        let id = String(start.identifier.dropFirst("day.standing.".count))
        element("day.next", in: app).tap()
        XCTAssertTrue(labelledVisit("day.standing.\(id)", containing: "12:30", in: app).waitForExistence(timeout: 8))
        for period in ["Week", "Month"] {
            labelled(period, in: app).tap()
            let row = labelledVisit("calendar.visit.\(id)", containing: "12:30", in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
            row.tap()
        }
        let early = visits(in: app).firstMatch
        XCTAssertTrue(early.waitForExistence(timeout: 8))
        XCTAssertTrue(early.label.contains("12:45"))
        let bookingID = String(early.identifier.dropFirst("day.visit.".count))
        element("visit-actions-\(bookingID)", in: app).tap()
        labelled("Attendees", in: app).tap()
        let heading = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "March 1", "12:45")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Cancel"].tap()
        openExampleHistory(in: app, expectedFilter: "Needs Attention")
        let history = element("history-visit-\(bookingID)", in: app)
        XCTAssertTrue(history.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(history.label.contains("12:45"), history.label)
    }

    @MainActor
    func testBookedVisitKeepsItsTimeWhenTheDeviceZoneChanges() {
        let app = launchSamplePractice(deviceTimeZoneID: "Pacific/Auckland")
        XCTAssertTrue(app.buttons["day.today"].waitForExistence(timeout: 8), app.debugDescription)
        assertNoTimeZoneLabel(in: app)

        for period in ["Week", "Month", "Year", "Day"] {
            labelled(period, in: app).tap()
            assertNoTimeZoneLabel(in: app)
        }

        element("day.next", in: app).tap()
        app.buttons["day.today"].tap()
        XCTAssertEqual(element("day.weekday", in: app).label, "Thursday")
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        XCTAssertTrue(app.buttons["booking.save"].waitForExistence(timeout: 5))
        assertNoTimeZoneLabel(in: app)
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 8), app.debugDescription)
        let bookedLabel = booked.label
        assertNoTimeZoneLabel(in: app)

        app.terminate()
        app.launchEnvironment["TZ"] = "America/New_York"
        app.launch()
        XCTAssertTrue(booked.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(booked.label, bookedLabel)
        assertNoTimeZoneLabel(in: app)
    }

    @MainActor
    func testAttendanceOpensBeforeTheVisitAndNoShowStartsAtTheBookedTime() {
        let app = launchSamplePractice(minute: 524)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 8))
        let id = String(booked.identifier.dropFirst("day.visit.".count))
        let actions = element("visit-actions-\(id)", in: app)
        let attendance = labelled("Attendance…", in: app)
        let outcome = element("attendance.outcome", in: app)
        let save = element("save-attendance", in: app)

        actions.tap()
        XCTAssertTrue(labelled("Attendees…", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(attendance.exists)

        func relaunch(at minute: Int) {
            app.terminate()
            app.launchArguments = Array(app.launchArguments.dropLast(2)) + ["--verification-minute", String(minute)]
            app.launch()
            XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        }

        relaunch(at: 525)
        actions.tap()
        XCTAssertTrue(attendance.waitForExistence(timeout: 5))
        attendance.tap()
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        outcome.tap()
        XCTAssertTrue(labelled("Attended", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(labelled("No-show", in: app).exists)
        labelled("Attended", in: app).tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, Attended for Avery Example", timeout: 8))

        relaunch(at: 540)
        actions.tap()
        attendance.tap()
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        saveNoShow(in: app)
        let missed = visits(in: app).matching(NSPredicate(format: "label CONTAINS %@", "No-show")).firstMatch
        XCTAssertTrue(missed.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testPurchaseFundsAttendanceAndCorrectingToNoShowReturnsTheSession() {
        let app = launchSamplePractice(priced: true)
        openWorkspacePage("Clients", in: app)
        labelled("Avery Example", in: app).tap()
        let buy = element("buy-sessions", in: app)
        XCTAssertTrue(buy.waitForExistence(timeout: 5))
        buy.tap()
        let purchase = element("save-purchase", in: app)
        XCTAssertTrue(purchase.wait(for: \.isEnabled, toEqual: true, timeout: 10), app.debugDescription)
        purchase.tap()
        XCTAssertTrue(purchase.waitForNonExistence(timeout: 8))
        element("open-purchase-history", in: app).tap()
        let receipt = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "purchase-receipt-")).firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 8), app.debugDescription)
        openWorkspacePage("Calendar", in: app)

        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 8))
        let id = String(booked.identifier.dropFirst("day.visit.".count))
        let actions = element("visit-actions-\(id)", in: app)
        let save = element("save-attendance", in: app)

        actions.tap()
        labelled("Attendance…", in: app).tap()
        let outcome = element("attendance.outcome", in: app)
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        outcome.tap()
        labelled("Attended", in: app).tap()
        let effect = element("attendance-effect", in: app)
        XCTAssertTrue(effect.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(effect.label.contains("Uses 1 session"), effect.label)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)

        actions.tap()
        labelled("Attendance…", in: app).tap()
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        outcome.tap()
        XCTAssertFalse(labelled("Clear attendance", in: app).exists)
        labelled("No-show", in: app).tap()
        XCTAssertTrue(effect.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(effect.label.contains("Returns 1 session"), effect.label)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(booked.exists)
    }

    @MainActor
    func testHistoryDistinguishesAvailableCreditFromApplyingIt() {
        let app = launchSamplePractice(priced: true, minute: 540)
        let id = bookMorningVisit(at: 540, in: app)
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        circle.tap()
        XCTAssertTrue(labelledVisit("day.visit.\(id)", containing: "Needs Payment", in: app).waitForExistence(timeout: 8))

        // A separate purchase leaves the credit available for review.
        buyAveryReceipt(in: app)
        element("open-client-history", in: app).tap()
        let visit = element("history-visit-\(id)", in: app)
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(visit.label.contains("Needs Payment"), visit.label)
        element("history-visit-actions-\(id)", in: app).tap()
        labelled("Review Payment", in: app).tap()
        let apply = labelled("Apply Prepaid Session for Avery Example", in: app)
        XCTAssertTrue(apply.waitForExistence(timeout: 8), app.debugDescription)
        let available = app.staticTexts["Available to apply · 1 session from 60 min · 1 person."]
        XCTAssertTrue(available.waitForExistence(timeout: 5), app.debugDescription)
        apply.tap()
        let prompt = app.alerts["Apply prepaid session?"]
        XCTAssertTrue(prompt.staticTexts["Use 1 session from 60 min · 1 person."].waitForExistence(timeout: 5),
                      app.debugDescription)
        prompt.buttons["Cancel"].tap()
        XCTAssertTrue(available.waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["Review Payment"].buttons["Done"].tap()
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        XCTAssertTrue(visit.label.contains("Needs Payment"), visit.label)
    }

    @MainActor
    func testCanUndoAStandalonePurchaseFromHistoryPaymentReview() {
        checkUndoingPurchaseFromHistoryPaymentReview(needsAttention: false)
    }

    @MainActor
    func testCanUndoAStandalonePurchaseFromNeedsAttentionPaymentReview() {
        checkUndoingPurchaseFromHistoryPaymentReview(needsAttention: true)
    }

    @MainActor
    private func checkUndoingPurchaseFromHistoryPaymentReview(needsAttention: Bool) {
        let app = launchSamplePractice(priced: true)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        let id = String(visit.identifier.dropFirst("day.visit.".count))
        element("visit-actions-\(id)", in: app).tap()
        labelled("Attendance…", in: app).tap()
        let outcome = element("attendance.outcome", in: app)
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        outcome.tap()
        labelled("Attended", in: app).tap()
        let saveAttendance = element("save-attendance", in: app)
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 8))

        openWorkspacePage("Clients", in: app)
        labelled("Avery Example", in: app).tap()
        element("open-client-history", in: app).tap()
        let filter = element("session-log-filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.label.contains("Needs Attention"), filter.label)
        if !needsAttention {
            filter.tap()
            app.buttons["History"].tap()
            XCTAssertTrue(filter.label.contains("History"), filter.label)
        }
        let paymentDue = element("history-visit-\(id)", in: app)
        XCTAssertTrue(paymentDue.waitForExistence(timeout: 8))
        XCTAssertTrue(paymentDue.label.contains("Needs Payment"), paymentDue.label)
        XCTAssertFalse(paymentDue.label.contains("Charged · No"), paymentDue.label)
        XCTAssertTrue(paymentDue.label.contains("60 min"), paymentDue.label)
        if needsAttention { keepScreenshot(app, named: "Payment due in Needs Attention") }
        let actions = element("history-visit-actions-\(id)", in: app)
        XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        actions.tap()
        let reviewPayment = labelled("Review Payment", in: app)
        XCTAssertTrue(reviewPayment.waitForExistence(timeout: 8), app.debugDescription)
        reviewPayment.tap()
        let record = labelled("Record Purchase for Avery Example", in: app)
        XCTAssertTrue(record.waitForExistence(timeout: 8), app.debugDescription)
        record.tap()
        let savePurchase = element("save-payment-purchase", in: app)
        XCTAssertTrue(savePurchase.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        savePurchase.tap()
        XCTAssertTrue(savePurchase.waitForNonExistence(timeout: 8))
        let apply = labelled("Apply Prepaid Session for Avery Example", in: app)
        XCTAssertTrue(apply.waitForExistence(timeout: 8), app.debugDescription)
        app.navigationBars["Review Payment"].buttons["Done"].tap()

        goBack(from: "History", to: "Avery Example", in: app)
        element("open-purchase-history", in: app).tap()
        let receipts = purchaseReceipts(in: app)
        XCTAssertTrue(receipts.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(receipts.count, 1)
        let receiptID = receipts.firstMatch.identifier

        openWorkspacePage("Calendar", in: app)
        openDayScheduleActions(in: app)
        let undo = labelled("Undo Purchase", in: app)
        XCTAssertTrue(undo.waitForExistence(timeout: 5), app.debugDescription)
        undo.tap()
        XCTAssertTrue(element("day.visit.\(id)", in: app).exists)

        func reopenPurchases() {
            openWorkspacePage("Clients", in: app)
            let client = labelled("Avery Example", in: app)
            XCTAssertTrue(client.waitForExistence(timeout: 8), app.debugDescription)
            client.tap()
            let history = element("open-purchase-history", in: app)
            XCTAssertTrue(history.waitForExistence(timeout: 8), app.debugDescription)
            history.tap()
            XCTAssertTrue(app.navigationBars["Purchases"].waitForExistence(timeout: 8), app.debugDescription)
        }

        reopenPurchases()
        XCTAssertTrue(element(receiptID, in: app).waitForNonExistence(timeout: 8))

        openWorkspacePage("Calendar", in: app)
        openDayScheduleActions(in: app)
        XCTAssertFalse(undo.exists, app.debugDescription)
        labelled("Redo Purchase", in: app).tap()

        reopenPurchases()
        XCTAssertTrue(element(receiptID, in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(receipts.count, 1)
    }

    @MainActor
    private func openPastGroupFinances() -> XCUIApplication {
        let app = launchSamplePractice(priced: true, groupFinances: true)
        openWorkspacePage("Clients", in: app)
        let avery = labelled("Avery Example", in: app)
        XCTAssertTrue(avery.waitForExistence(timeout: 8), app.debugDescription)
        avery.tap()
        let pair = labelled("Example Pair", in: app)
        XCTAssertTrue(pair.waitForExistence(timeout: 8), app.debugDescription)
        pair.tap()
        XCTAssertTrue(labelled("Disbanded group", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(labelled("Assign Existing Group Sessions…", in: app).exists)
        return app
    }

    @MainActor
    func testPastGroupKeepsAssignedReceiptSeparateAndAllowsPriceCorrection() {
        let app = openPastGroupFinances()
        element("group-purchase-history", in: app).tap()
        let receipts = purchaseReceipts(in: app)
        let row = receipts.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(receipts.count, 1)
        let receiptID = row.identifier
        XCTAssertTrue(row.label.contains("3 sessions"), app.debugDescription)
        row.tap()
        let edit = element("edit-purchase", in: app)
        XCTAssertTrue(app.navigationBars["Purchase Details"].waitForExistence(timeout: 8))
        for _ in 0..<3 where !edit.isHittable { app.swipeUp() }
        XCTAssertTrue(edit.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(edit.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        XCTAssertFalse(element("delete-purchase", in: app).exists)
        edit.tap()
        let count = app.textFields["purchase-session-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        count.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        count.typeText("2")
        XCTAssertEqual(count.value as? String, "2")
        let save = element("save-purchase", in: app)
        save.tap()
        let alert = app.alerts["Couldn’t save the purchase"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8), app.debugDescription)
        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        revealPurchaseControl(count, in: app, towardStart: true).coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        count.typeText(XCUIKeyboardKey.delete.rawValue + "3")
        XCTAssertEqual(count.value as? String, "3", app.debugDescription)
        let price = revealPurchaseControl(app.textFields["purchase-session-price"], in: app)
        price.tap()
        let keypad = app.keyboards.firstMatch
        for key in ["8", "0"] { keypad.keys[key].tap() }
        XCTAssertEqual(price.value as? String, "80", app.debugDescription)
        XCTAssertTrue(save.isHittable, app.debugDescription)
        XCTAssertTrue(save.waitForExistence(timeout: 8), app.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        goBack(from: "Purchase Details", to: "Group Purchase History", in: app)
        let corrected = receipts.matching(identifier: receiptID).matching(NSPredicate(format: "label CONTAINS %@", "240")).firstMatch
        XCTAssertTrue(corrected.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(receipts.count, 1)
    }

    @MainActor
    func testPastGroupSettlesAndWaivesOveragesWithTrackingOff() {
        let app = openPastGroupFinances()
        let overages = element("group-overages", in: app)
        let visits = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "overage-visit-"))
        let save = element("save-group-overages", in: app)
        for waive in [false, true] {
            XCTAssertTrue(overages.waitForExistence(timeout: 8))
            overages.tap()
            XCTAssertTrue(visits.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertEqual(visits.count, waive ? 1 : 2)
            if waive {
                labelled("Action", in: app).tap()
                labelled("Waive Overage", in: app).tap()
            }
            visits.firstMatch.tap()
            if !save.waitForExistence(timeout: 2) { app.swipeUp() }
            XCTAssertTrue(save.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertEqual(save.label, waive ? "Waive 1 Overage" : "Settle 1 Visit")
            if !save.isHittable { app.swipeUp() }
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        }
        XCTAssertTrue(overages.wait(for: \.label, toEqual: "Overage History…", timeout: 8), app.debugDescription)
        overages.tap()
        for text in ["Overage waived", "Returned 1 session"] {
            let adjustment = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(adjustment.waitForExistence(timeout: 8), app.debugDescription)
        }
        XCTAssertFalse(save.exists)
    }

    @MainActor
    func testCorrectedPurchaseKeepsItsReceiptAndTransfersToBothHistories() {
        let app = launchSamplePractice(priced: true)
        buyAveryReceipt(in: app)
        let savePurchase = element("save-purchase", in: app)

        element("open-purchase-history", in: app).tap()
        let receipts = purchaseReceipts(in: app)
        let original = receipts.firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8), app.debugDescription)
        let receiptID = original.identifier
        original.tap()
        let edit = element("edit-purchase", in: app)
        XCTAssertTrue(app.navigationBars["Purchase Details"].waitForExistence(timeout: 8), app.debugDescription)
        for _ in 0..<3 where !edit.isHittable { app.swipeUp() }
        XCTAssertTrue(edit.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(edit.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        edit.tap()
        let purchaseCount = app.textFields["purchase-session-count"]
        XCTAssertTrue(purchaseCount.waitForExistence(timeout: 8))
        purchaseCount.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        purchaseCount.typeText("3")
        XCTAssertEqual(purchaseCount.value as? String, "3", app.debugDescription)
        XCTAssertTrue(savePurchase.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        savePurchase.tap()
        XCTAssertTrue(savePurchase.waitForNonExistence(timeout: 8))
        goBack(from: "Purchase Details", to: "Purchases", in: app)
        let revised = receipts.matching(identifier: receiptID)
            .matching(NSPredicate(format: "label CONTAINS %@", "3 sessions")).firstMatch
        XCTAssertTrue(revised.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(receipts.count, 1)

        goBack(from: "Purchases", to: "Avery Example", in: app)
        let transfer = element("transfer-sessions", in: app)
        for _ in 0..<3 where !transfer.isHittable { app.swipeUp() }
        XCTAssertTrue(transfer.waitForExistence(timeout: 8), app.debugDescription)
        transfer.tap()
        labelled("Transfer to", in: app).tap()
        let robin = labelled("Robin Example", in: app)
        XCTAssertTrue(robin.waitForExistence(timeout: 8), app.debugDescription)
        robin.tap()
        let transferCount = app.textFields["transfer-session-count"]
        XCTAssertTrue(transferCount.waitForExistence(timeout: 8))
        transferCount.tap()
        transferCount.typeText("2")
        let confirm = element("confirm-transfer-sessions", in: app)
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        let history = element("open-purchase-history", in: app)
        if !history.isHittable { app.swipeDown() }
        history.tap()
        let sent = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Transfer to Robin Example")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 8), app.debugDescription)

        let transferredReceipt = receipts.matching(identifier: receiptID).firstMatch
        XCTAssertTrue(transferredReceipt.waitForExistence(timeout: 8), app.debugDescription)
        transferredReceipt.tap()
        let deletion = openPurchaseDeletion(in: app)
        deletion.buttons["Delete Purchase"].tap()
        let refusal = app.alerts["Couldn’t delete the purchase"]
        XCTAssertTrue(refusal.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(refusal.staticTexts["Sessions from this purchase have already been used or transferred."].exists,
                      app.debugDescription)
        keepScreenshot(app, named: "Transferred purchase deletion refused")
        refusal.buttons["OK"].tap()
        goBack(from: "Purchase Details", to: "Purchases", in: app)
        XCTAssertTrue(revised.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(sent.waitForExistence(timeout: 8), app.debugDescription)

        goBack(from: "Purchases", to: "Avery Example", in: app)
        goBack(from: "Avery Example", to: "Clients", in: app)
        XCTAssertTrue(robin.waitForExistence(timeout: 8))
        robin.tap()
        element("open-purchase-history", in: app).tap()
        let received = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Transfer from Avery Example")).firstMatch
        XCTAssertTrue(received.waitForExistence(timeout: 8), app.debugDescription)
        keepScreenshot(app, named: "Incoming session transfer in Purchase History")
    }

    @MainActor
    func testDeletesUntouchedPurchaseAfterConfirmation() {
        let app = launchSamplePractice(priced: true)
        buyAveryReceipt(in: app)
        element("open-purchase-history", in: app).tap()
        let receipts = purchaseReceipts(in: app)
        let original = receipts.firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8), app.debugDescription)
        let receipt = receipts.matching(identifier: original.identifier).firstMatch
        receipt.tap()

        let initialPrompt = openPurchaseDeletion(in: app)
        let message = initialPrompt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "purchase of 1 session")).firstMatch
        XCTAssertTrue(message.exists, app.debugDescription)
        keepScreenshot(app, named: "Untouched purchase deletion confirmation")
        initialPrompt.buttons["Cancel"].tap()
        XCTAssertTrue(initialPrompt.waitForNonExistence(timeout: 8))
        goBack(from: "Purchase Details", to: "Purchases", in: app)
        XCTAssertTrue(receipt.waitForExistence(timeout: 8), app.debugDescription)

        receipt.tap()
        let confirmation = openPurchaseDeletion(in: app)
        confirmation.buttons["Delete Purchase"].tap()
        XCTAssertTrue(app.navigationBars["Purchases"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(labelled("No purchases recorded", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(receipt.exists)
        keepScreenshot(app, named: "Purchase history after deletion")

        goBack(from: "Purchases", to: "Avery Example", in: app)
        let balance = labelled("No available sessions", in: app)
        for _ in 0..<3 where !balance.isHittable { app.swipeUp() }
        XCTAssertTrue(balance.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testDayBooksAndLocksOneUnchangedRepeat() {
        checkRepeatBooking(group: false)
    }

    @MainActor
    func testDayBooksAndLocksOneUnchangedGroupRepeat() {
        checkRepeatBooking(group: true)
    }

    @MainActor
    private func checkRepeatBooking(group: Bool) {
        let app = launchSamplePractice(priced: group, minute: 480)
        if group {
            createExamplePair(in: app)
            openWorkspacePage("Calendar", in: app)
        }
        let name = group ? "Example Pair" : "Avery Example"
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient(name, in: app)
        element("standing.repeat", in: app).tap()
        labelled("Daily", in: app).tap()
        app.buttons["booking.save"].tap()
        XCTAssertTrue(visits(in: app).firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        let next = element("day.next", in: app)
        next.tap()
        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 8), app.debugDescription)
        let id = String(proposal.identifier.dropFirst("day.standing.".count))
        let original = element("day.standing.\(id)", in: app)
        let booked = element("day.visit.\(id)", in: app)

        func checkBooking(locked: Bool) {
            XCTAssertTrue(booked.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertFalse(original.exists)
            XCTAssertTrue(booked.label.contains(name))
            XCTAssertTrue(booked.label.contains("9:00"))
            XCTAssertEqual(booked.label.contains("Time locked"), locked)
        }
        for lock in [false, true] {
            let title = lock ? "Lock Time" : "Book Visit"
            element("visit-actions-\(id)", in: app).tap()
            labelled(lock ? "Lock Time" : "Book This Visit", in: app).tap()
            checkBooking(locked: lock)
            openDayScheduleActions(in: app)
            labelled("Undo \(title)", in: app).tap()
            XCTAssertTrue(original.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertFalse(booked.exists)
            openDayScheduleActions(in: app)
            labelled("Redo \(title)", in: app).tap()
            checkBooking(locked: lock)
            if !lock {
                openDayScheduleActions(in: app)
                labelled("Undo Book Visit", in: app).tap()
                XCTAssertTrue(original.waitForExistence(timeout: 8))
            }
        }
        next.tap()
        XCTAssertTrue(proposal.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertNotEqual(proposal.identifier, "day.standing.\(id)")
        XCTAssertTrue(proposal.label.contains(name))
        XCTAssertTrue(proposal.label.contains("9:00"))
        XCTAssertFalse(proposal.label.contains("Time locked"))
        XCTAssertFalse(visits(in: app).firstMatch.exists)
    }

    @MainActor
    func testRestoresTheSameSkippedRepeat() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        element("standing.repeat", in: app).tap()
        labelled("Weekly", in: app).tap()
        app.buttons["booking.save"].tap()
        XCTAssertTrue(visits(in: app).firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        labelled("Week", in: app).tap()
        let repeating = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "calendar.visit.", "Repeating appointment"
        )).firstMatch
        XCTAssertTrue(repeating.waitForExistence(timeout: 8), app.debugDescription)
        keepScreenshot(app, named: "Week repeating visit row")
        element("calendar.next", in: app).tap()
        let nextWeek = element("calendar.week.day.2026-12-10", in: app)
        XCTAssertTrue(nextWeek.waitForExistence(timeout: 8), app.debugDescription)
        nextWeek.tap()

        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 8))
        let identity = String(proposal.identifier.dropFirst("day.standing.".count))
        element("visit-actions-\(identity)", in: app).tap()
        labelled("Skip This Visit…", in: app).tap()
        element("standing.skip.save", in: app).tap()
        XCTAssertTrue(proposal.waitForNonExistence(timeout: 8), app.debugDescription)

        openDayScheduleActions(in: app)
        labelled("Skipped Repeats…", in: app).tap()
        let skipped = element("standing.skipped.\(identity)", in: app)
        XCTAssertTrue(skipped.waitForExistence(timeout: 8), app.debugDescription)
        skipped.tap()
        element("standing.skip.save", in: app).tap()
        XCTAssertTrue(skipped.waitForNonExistence(timeout: 8), app.debugDescription)
        element("standing.skipped.done", in: app).tap()
        XCTAssertTrue(element("day.standing.\(identity)", in: app).waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testWeekAndMonthRemoveOnlyTheChosenVisitAndUndoInPlace() {
        let app = launchSamplePractice(minute: 510)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let oneOff = visits(in: app).firstMatch
        XCTAssertTrue(oneOff.waitForExistence(timeout: 8))
        let oneOffID = String(oneOff.identifier.dropFirst("day.visit.".count))

        element("day.open.600", in: app).tap()
        chooseClient("Robin Example", in: app)
        element("standing.repeat", in: app).tap()
        labelled("Weekly", in: app).tap()
        app.buttons["booking.save"].tap()
        let bookedRepeat = visits(in: app).matching(NSPredicate(format: "label CONTAINS %@", "Robin Example")).firstMatch
        XCTAssertTrue(bookedRepeat.waitForExistence(timeout: 8), app.debugDescription)
        let bookedRepeatID = String(bookedRepeat.identifier.dropFirst("day.visit.".count))
        XCTAssertTrue(bookedRepeat.label.contains("Repeating appointment"))
        XCTAssertFalse(oneOff.label.contains("Repeating appointment"))
        keepScreenshot(app, named: "Day one-time and repeating visits")

        labelled("Week", in: app).tap()
        let weekRepeat = element("calendar.visit.\(bookedRepeatID)", in: app)
        XCTAssertTrue(weekRepeat.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(weekRepeat.label.contains("Repeating appointment"))
        keepScreenshot(app, named: "Week one-time and repeating visits")
        removeAndUndoCalendarVisit(oneOffID, name: "Avery Example", period: "Week", in: app)
        removeAndUndoCalendarVisit(bookedRepeatID, name: "Robin Example", period: "Week", in: app)

        labelled("Month", in: app).tap()
        let tenth = element("calendar.month.day.2026-12-10", in: app)
        XCTAssertTrue(tenth.waitForExistence(timeout: 8))
        tenth.tap()
        let projected = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "calendar.visit.", "Robin Example"
        )).firstMatch
        XCTAssertTrue(projected.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(projected.label.contains("Repeating appointment"))
        keepScreenshot(app, named: "Month projected repeating visit")
        let projectedID = String(projected.identifier.dropFirst("calendar.visit.".count))
        removeAndUndoCalendarVisit(projectedID, name: "Robin Example", period: "Month", in: app)
        XCTAssertTrue(tenth.isSelected)

        element("calendar.month.day.2026-12-17", in: app).tap()
        XCTAssertTrue(projected.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertNotEqual(projected.identifier, "calendar.visit.\(projectedID)")
    }

    @MainActor
    private func removeAndUndoCalendarVisit(_ id: String, name: String, period: String, in app: XCUIApplication) {
        let remove = element("calendar.remove.\(id)", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 8), app.debugDescription)
        remove.tap()
        let confirmation = app.alerts["Remove this visit?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(confirmation.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        confirmation.buttons["Remove This Visit"].tap()

        let visit = element("calendar.visit.\(id)", in: app)
        XCTAssertTrue(visit.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.navigationBars[period].exists)
        openDayScheduleActions(in: app, identifier: "calendar.schedule-actions")
        labelled("Undo Remove Visit", in: app).tap()
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.navigationBars[period].exists)
    }

    @MainActor
    func testCreatesAndBooksAGroupFromTheClientProfile() {
        let app = launchSamplePractice(priced: true)
        createExamplePair(in: app)
        keepScreenshot(app, named: "Client with group and purchase actions")
        openWorkspacePage("Calendar", in: app)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        element("booking.client", in: app).tap()
        let search = app.searchFields["Search names"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("PAI")
        let group = bookingOption("Example Pair", in: app)
        XCTAssertTrue(group.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(bookingOption("Robin Example", in: app).exists)
        group.tap()
        let saveBooking = app.buttons["booking.save"]
        saveBooking.tap()
        XCTAssertTrue(saveBooking.waitForNonExistence(timeout: 8), app.debugDescription)
        let groupVisit = visits(in: app)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Example Pair")).firstMatch
        XCTAssertTrue(groupVisit.waitForExistence(timeout: 10), app.debugDescription)
        keepScreenshot(app, named: "Booked pair in Day")
        let id = String(groupVisit.identifier.dropFirst("day.visit.".count))
        element("visit-actions-\(id)", in: app).tap()
        labelled("Open Client", in: app).tap()
        goBack(from: "Avery Example", to: "Day", in: app)
        XCTAssertTrue(groupVisit.isHittable)
        XCTAssertFalse(groupVisit.isSelected)
        openNeedsAttention(in: app)
        let actions = element("history-visit-actions-\(id)", in: app)
        XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        actions.tap()
        let attendance = labelled("Attendees", in: app)
        XCTAssertTrue(attendance.waitForExistence(timeout: 5), app.debugDescription)
        attendance.tap()
        app.switches["Attendance recorded"].tap()
        let saveAttendance = app.buttons["Save"]
        XCTAssertTrue(saveAttendance.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 10), app.debugDescription)
        keepScreenshot(app, named: "Pair attendance and charges")
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 10), app.debugDescription)
        actions.tap()
        XCTAssertTrue(labelled("Review Payment", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(labelled("Attendees", in: app).exists)
        XCTAssertFalse(labelled("Attendance", in: app).exists)
    }

    @MainActor
    func testHistoryShowsRemainingPackagesAfterAttendanceAndCorrection() {
        let app = launchSamplePractice(priced: true)
        buyAveryReceipt(in: app)
        element("buy-sessions", in: app).tap()
        let save = element("save-purchase", in: app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "People per session")).firstMatch.tap()
        labelled("2 people", in: app).tap()
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)

        openWorkspacePage("Calendar", in: app)
        let id = bookMorningVisit(at: 540, in: app)
        let attendance = app.buttons["day.attendance.\(id)"]
        let both = labelledVisit("day.visit.\(id)", containing: "2 sessions remaining", in: app)
        XCTAssertTrue(both.waitForExistence(timeout: 8), app.debugDescription)
        attendance.tap()
        XCTAssertTrue(attendance.wait(for: \.label, toEqual: "Edit attendance, Attended for Avery Example", timeout: 8),
                      app.debugDescription)
        XCTAssertTrue(labelledVisit("day.visit.\(id)", containing: "1 session remaining", in: app).waitForExistence(timeout: 8))
        openExampleHistory(in: app, expectedFilter: "History")
        let pair = labelled("60 min · 2 people, 1", in: app)
        let solo = labelled("60 min · 1 person, 1", in: app)
        XCTAssertTrue(pair.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(solo.exists)
        element("history-visit-actions-\(id)", in: app).tap()
        labelled("Attendees", in: app).tap()
        let recorded = app.switches["Attendance recorded"]
        XCTAssertTrue(recorded.waitForExistence(timeout: 8))
        recorded.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(recorded.value as? String, "0", app.debugDescription)
        let saveAttendance = app.buttons["Save"]
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(solo.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(pair.exists)
        openWorkspacePage("Calendar", in: app)
        XCTAssertTrue(both.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testDayKeepsAttendanceAndHidesCreditWithTrackingOff() {
        let app = launchSamplePractice(priced: true)
        buyAveryReceipt(in: app)
        openWorkspacePage("Calendar", in: app)
        let id = bookMorningVisit(at: 540, in: app)
        let credit = labelledVisit("day.visit.\(id)", containing: "1 session remaining", in: app)
        XCTAssertTrue(credit.waitForExistence(timeout: 8))
        openWorkspacePage("Settings", in: app)
        let tracking = app.switches["track-payments"]
        XCTAssertTrue(tracking.waitForExistence(timeout: 5))
        tracking.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Pricing"].waitForNonExistence(timeout: 8))
        openWorkspacePage("Calendar", in: app)
        let visit = element("day.visit.\(id)", in: app)
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.waitForExistence(timeout: 8))
        XCTAssertFalse(visit.label.contains("remaining"), visit.label)
        circle.tap()
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, Attended for Avery Example", timeout: 8))
        XCTAssertFalse(visit.label.contains("remaining"), visit.label)
        XCTAssertFalse(visit.label.contains("Needs Payment"), visit.label)
    }

    @MainActor
    func testCanSettleGroupPaymentBeforeTheVisitEnds() {
        let app = launchSamplePractice(priced: true, minute: 535)
        createExamplePair(in: app)
        openWorkspacePage("Calendar", in: app)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Example Pair", in: app)
        app.buttons["booking.save"].tap()

        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        let id = String(visit.identifier.dropFirst("day.visit.".count))
        let dayActions = element("visit-actions-\(id)", in: app)
        XCTAssertFalse(visit.label.contains("Needs Payment"), visit.label)
        dayActions.tap()
        XCTAssertFalse(labelled("Review Payment…", in: app).exists)
        labelled("Attendees", in: app).tap()
        XCTAssertTrue(app.navigationBars["Attendees"].waitForExistence(timeout: 8), app.debugDescription)
        let saveAttendance = app.buttons["Save"]
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 8), app.debugDescription)
        let unpaid = visits(in: app).matching(NSPredicate(format: "label CONTAINS %@", "Needs Payment")).firstMatch
        XCTAssertTrue(unpaid.waitForExistence(timeout: 8), visit.label)

        visit.tap()
        let detailsReview = app.buttons["Review Payment…"]
        XCTAssertTrue(detailsReview.waitForExistence(timeout: 8), app.debugDescription)
        detailsReview.tap()
        let paymentReview = app.navigationBars["Review Payment"]
        XCTAssertTrue(paymentReview.waitForExistence(timeout: 8), app.debugDescription)
        paymentReview.buttons["Done"].tap()
        if detailsReview.waitForExistence(timeout: 2) { visit.tap() }
        dayActions.tap()
        let dayReview = labelled("Review Payment…", in: app)
        XCTAssertTrue(dayReview.waitForExistence(timeout: 8), app.debugDescription)
        dayReview.tap()
        XCTAssertTrue(paymentReview.waitForExistence(timeout: 8), app.debugDescription)
        let recordPurchase = labelled("Record Purchase for Avery Example", in: app)
        XCTAssertTrue(recordPurchase.waitForExistence(timeout: 8), app.debugDescription)
        recordPurchase.tap()
        let record = element("save-payment-purchase", in: app)
        XCTAssertTrue(record.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        record.tap()

        XCTAssertTrue(paymentReview.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(unpaid.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(visit.label.contains("0 sessions remaining"), visit.label)
        openExampleHistory(in: app, expectedFilter: "History")
        let settled = element("history-visit-\(id)", in: app)
        XCTAssertTrue(settled.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(settled.label.contains("Charged 1 session"), settled.label)
        XCTAssertFalse(settled.label.contains("Needs Payment"), settled.label)
        XCTAssertTrue(labelled("No available sessions", in: app).exists, app.debugDescription)
    }

    @MainActor
    private func createExamplePair(in app: XCUIApplication) {
        openWorkspacePage("Clients", in: app)
        let owner = labelled("Avery Example", in: app)
        XCTAssertTrue(owner.waitForExistence(timeout: 10))
        owner.tap()
        let create = element("create-group", in: app)
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let member = element("add-group-member", in: app)
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        let robin = labelled("Robin Example", in: app)
        XCTAssertTrue(robin.waitForExistence(timeout: 5))
        robin.tap()
        let name = app.textFields["Group name (optional)"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Example Pair")
        app.buttons["save-group"].tap()
        XCTAssertTrue(labelled("Example Pair", in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    @MainActor
    func testDayCircleRecordsSoloAndAppliesTheCheckedCorrection() {
        let app = launchSamplePractice(minute: 540)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        let id = String(visit.identifier.dropFirst("day.visit.".count))
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        circle.tap()
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, Attended for Avery Example", timeout: 8))
        circle.tap()
        let attending = dayAttending("Avery Example", in: app)
        XCTAssertTrue(attending.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(labelled("Clear recorded attendance", in: app).exists)
        attending.tap()
        XCTAssertTrue(circle.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Save Attendance"].exists)
        circle.tap()
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, no-show for Avery Example", timeout: 8))
    }

    @MainActor
    func testDayCircleSavesTheCheckedGroupAndSelfPayingDropIn() {
        let app = launchSamplePractice(priced: true, minute: 540)
        createExamplePair(in: app)
        openWorkspacePage("Calendar", in: app)
        element("day.open.540", in: app).tap()
        chooseClient("Example Pair", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        let id = String(visit.identifier.dropFirst("day.visit.".count))
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        circle.tap()
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, 2 people attended for Example Pair", timeout: 8))
        circle.tap()
        let absent = dayAttending("Robin Example", in: app)
        XCTAssertTrue(absent.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(labelled("0 matching sessions available for 2 people", in: app).exists)
        absent.tap()
        XCTAssertTrue(labelled("0 matching sessions available for 1 person", in: app).exists)
        let attendees = app.buttons["day.attendees"]
        XCTAssertTrue(attendees.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "day.attendees").count, 1)
        XCTAssertFalse(labelled("Add Drop-in…", in: app).exists)
        XCTAssertFalse(labelled("Clear recorded attendance", in: app).exists)
        attendees.tap()
        let dropIn = labelled("Sam Example", in: app)
        XCTAssertTrue(dropIn.waitForExistence(timeout: 5), app.debugDescription)
        dropIn.tap()
        let charge = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "day.charge-self.", "Charge Self for Sam")).firstMatch
        XCTAssertTrue(charge.waitForExistence(timeout: 5), app.debugDescription)
        let attendee = dayAttending("Sam Example", in: app)
        XCTAssertLessThan(abs(charge.frame.midY - attendee.frame.midY), attendee.frame.height / 2)
        XCTAssertEqual(charge.value as? String, "Uses visit payer")
        XCTAssertTrue(charge.label.contains("0 matching sessions available for 1 person"), charge.label)
        charge.tap()
        XCTAssertEqual(charge.value as? String, "Uses own sessions")
        XCTAssertFalse(labelled("Sam Example · Needs payment", in: app).exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Save attendance")).firstMatch.exists)
        XCTAssertTrue(visit.label.contains("0 sessions remaining"), visit.label)
        circle.tap()
        XCTAssertTrue(absent.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, 2 people attended for Example Pair", timeout: 8))
        circle.tap()
        XCTAssertTrue(absent.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(absent.value as? String, "0")
        XCTAssertEqual(charge.value as? String, "Uses own sessions")

        app.buttons["View Robin Example"].tap()
        XCTAssertTrue(app.navigationBars["Robin Example"].waitForExistence(timeout: 8), app.debugDescription)
        goBack(from: "Robin Example", to: "Day", in: app)
        app.buttons["View Sam Example"].tap()
        XCTAssertTrue(app.navigationBars["Sam Example"].waitForExistence(timeout: 8), app.debugDescription)
        goBack(from: "Sam Example", to: "Day", in: app)
        XCTAssertTrue(visit.isHittable)
    }

    @MainActor
    private func dayAttending(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "day.attending.", name))
            .firstMatch
    }

    @MainActor
    func testDayAndHistoryReviewPlannedPeopleAndPayers() {
        let app = launchSamplePractice(priced: true, minute: 510)
        let id = bookMorningVisit(at: 540, in: app)
        let visit = element("day.visit.\(id)", in: app)
        visit.tap()
        app.buttons["day.attendees"].tap()
        app.buttons["choose-drop-in-guest"].tap()
        app.buttons["Sam Example"].tap()
        app.buttons["Charge Self for Sam Example"].tap()
        app.buttons["save-planned-attendees"].tap()
        XCTAssertTrue(app.buttons["save-planned-attendees"].waitForNonExistence(timeout: 8))

        func relaunch(at minute: Int) {
            app.terminate()
            app.launchArguments = Array(app.launchArguments.dropLast(2)) + ["--verification-minute", String(minute)]
            app.launch()
        }

        relaunch(at: 525)
        let circle = app.buttons["day.attendance.\(id)"]
        XCTAssertTrue(circle.waitForExistence(timeout: 10))
        XCTAssertTrue(circle.label.contains("Review attendance"), circle.label)
        circle.tap()
        let guest = dayAttending("Guest", in: app)
        let sam = dayAttending("Sam Example", in: app)
        let payer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                    "day.charge-self.", "Sam Example")).firstMatch
        XCTAssertTrue(guest.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(guest.value as? String, "1")
        XCTAssertEqual(sam.value as? String, "1")
        XCTAssertEqual(payer.value as? String, "Uses own sessions")
        guest.tap()
        sam.tap()
        let host = dayAttending("Avery Example", in: app)
        host.tap()
        XCTAssertFalse(circle.isEnabled)
        XCTAssertTrue(labelled("You can record a no-show once the visit starts.", in: app).exists)
        host.tap()
        sam.tap()
        XCTAssertEqual(payer.value as? String, "Uses own sessions")
        circle.tap()
        XCTAssertTrue(circle.wait(for: \.label, toEqual: "Edit attendance, 2 people attended for Avery Example", timeout: 8))

        relaunch(at: 720)
        XCTAssertTrue(circle.waitForExistence(timeout: 10))
        openNeedsAttention(in: app)
        element("history-visit-actions-\(id)", in: app).tap()
        labelled("Attendees", in: app).tap()
        XCTAssertTrue(app.switches["Attendance recorded"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(app.switches["Guest"].value as? String, "0")
        XCTAssertEqual(app.switches["Sam Example"].value as? String, "1")
        XCTAssertEqual(payer.value as? String, "Uses own sessions")
        payer.tap()
        XCTAssertEqual(payer.value as? String, "Uses visit payer")
        XCTAssertTrue(labelled("0 matching sessions available for 2 people", in: app).exists, app.debugDescription)
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Save"].waitForNonExistence(timeout: 8))
        element("history-visit-actions-\(id)", in: app).tap()
        labelled("Attendees", in: app).tap()
        XCTAssertTrue(payer.waitForExistence(timeout: 6))
        XCTAssertEqual(payer.value as? String, "Uses visit payer")
        app.buttons["Cancel"].tap()
    }

    @MainActor
    func testFilterIncludesPlannedDropInAcrossCalendarViews() {
        let app = launchSamplePractice(priced: true, minute: 510)
        let id = bookMorningVisit(at: 540, in: app)
        let other = bookMorningVisit(at: 600, in: app)
        let visit = element("day.visit.\(id)", in: app)
        visit.tap()
        app.buttons["day.attendees"].tap()
        app.buttons["Sam Example"].tap()
        app.buttons["save-planned-attendees"].tap()
        XCTAssertTrue(app.buttons["save-planned-attendees"].waitForNonExistence(timeout: 8))

        func toggleFilter() {
            let filter = element("client-filter", in: app)
            if !filter.exists || !filter.isHittable { app.buttons["More"].tap() }
            let action = filter.exists ? filter : labelled("Filter by client", in: app)
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            action.tap()
        }
        toggleFilter()
        let sam = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@",
                                                   "client-filter.client.", "Sam Example")).firstMatch
        XCTAssertTrue(sam.waitForExistence(timeout: 5))
        sam.tap()
        toggleFilter()
        XCTAssertTrue(element("day.visit.\(other)", in: app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(visit.exists)
        for period in ["Week", "Month"] {
            labelled(period, in: app).tap()
            XCTAssertTrue(element("calendar.visit.\(id)", in: app).waitForExistence(timeout: 8))
            XCTAssertFalse(element("calendar.visit.\(other)", in: app).exists)
        }
    }

    @MainActor
    func testAttendeesAddsAGuestAndAClientInline() {
        let app = launchSamplePractice(priced: true, minute: 510)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()

        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        visit.tap()
        let attendees = app.buttons["day.attendees"]
        XCTAssertTrue(attendees.waitForExistence(timeout: 5))
        attendees.tap()

        let search = app.textFields["find-visit-attendee"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add for This Visit"].exists)
        let guest = app.buttons["choose-drop-in-guest"]
        XCTAssertTrue(guest.exists)
        guest.tap()

        let cancel = app.buttons["cancel-planned-attendees"]
        let save = app.buttons["save-planned-attendees"]
        search.tap()
        search.typeText("Sam")
        XCTAssertTrue(cancel.isHittable)
        XCTAssertTrue(save.isHittable)
        XCTAssertFalse(guest.exists)
        XCTAssertFalse(app.buttons["Robin Example"].exists)
        let sam = app.buttons["Sam Example"]
        XCTAssertTrue(sam.waitForExistence(timeout: 5))
        sam.tap()
        let samActions = app.buttons["Actions for Sam Example"]
        let payer = app.buttons["Charge Self for Sam Example"]
        XCTAssertTrue(samActions.exists)
        XCTAssertTrue(payer.exists)
        XCTAssertEqual(payer.frame.midY, samActions.frame.midY, accuracy: 1)
        XCTAssertEqual(payer.frame.midY, app.staticTexts["Sam Example"].frame.midY, accuracy: 1)
        XCTAssertEqual(payer.value as? String, "Uses visit payer")
        payer.tap()
        XCTAssertEqual(payer.value as? String, "Uses own sessions")

        let form = app.collectionViews.containing(.textField, identifier: "find-visit-attendee").firstMatch
        form.swipeUp()
        XCTAssertTrue(cancel.isHittable)
        XCTAssertTrue(save.isHittable)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        if !attendees.isHittable { visit.tap() }
        attendees.tap()
        XCTAssertTrue(app.buttons["Actions for Sam Example"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Actions for Guest"].exists)
        XCTAssertEqual(payer.value as? String, "Uses own sessions")
    }

    @MainActor
    func testTracksGroupAttendanceWithAGuestWithoutPricing() {
        let app = launchSamplePractice()
        openWorkspacePage("Settings", in: app)
        let tracking = app.switches["track-payments"]
        XCTAssertTrue(tracking.waitForExistence(timeout: 5))
        tracking.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Pricing"].waitForNonExistence(timeout: 8), app.debugDescription)

        openWorkspacePage("Clients", in: app)
        labelled("Avery Example", in: app).tap()
        element("create-group", in: app).tap()
        let addMember = element("add-group-member", in: app)
        XCTAssertTrue(addMember.waitForExistence(timeout: 5))
        addMember.tap()
        labelled("Robin Example", in: app).tap()
        let name = app.textFields["Group name (optional)"]
        name.tap()
        name.typeText("Example Pair")
        let saveGroup = app.buttons["save-group"]
        XCTAssertTrue(saveGroup.isEnabled, app.debugDescription)
        saveGroup.tap()
        XCTAssertTrue(labelled("Example Pair", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(element("buy-sessions", in: app).exists)

        openWorkspacePage("Calendar", in: app)
        element("day.open.540", in: app).tap()
        chooseClient("Example Pair", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        let actions = element("visit-actions-\(visit.identifier.dropFirst("day.visit.".count))", in: app)
        actions.tap()
        labelled("Attendance…", in: app).tap()
        let addGuest = element("add-attendance-drop-in", in: app)
        XCTAssertTrue(addGuest.waitForExistence(timeout: 8), app.debugDescription)
        addGuest.tap()
        XCTAssertTrue(app.buttons["Guest"].waitForExistence(timeout: 5))
        app.buttons["Guest"].tap()
        let saveAttendance = element("save-group-attendance", in: app)
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertFalse(labelled("Charge Self", in: app).exists)
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 8))
        XCTAssertTrue(visit.label.localizedCaseInsensitiveContains("3 people attended"), visit.label)
        keepScreenshot(app, named: "Day attendance count with a guest")
        actions.tap()
        XCTAssertFalse(labelled("Review Payment…", in: app).exists)
    }

    @MainActor
    func testAnIntentionallyEmptyLocalPracticeStaysOpenAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--local-verification-workspace", UUID().uuidString]
        if app.state != .notRunning { app.terminate() }
        app.launch()
        let create = element("practiceSetup.create", in: app)
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        keepScreenshot(app, named: "Fresh iPhone practice setup")
        create.tap()
        let menu = app.buttons["workspace-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        let today = app.buttons["day.today"]
        XCTAssertTrue(today.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
        menu.tap()
        XCTAssertFalse(labelled("Review Sync Issues", in: app).exists)
        labelled("Clients", in: app).tap()
        XCTAssertTrue(labelled("No active clients", in: app).waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        XCTAssertFalse(create.exists)
        XCTAssertTrue(today.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
    }

    @MainActor
    func testOverviewReturnsToTheExpandedVisit() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        let saveBooking = app.buttons["booking.save"]
        saveBooking.tap()
        XCTAssertTrue(saveBooking.waitForNonExistence(timeout: 8), app.debugDescription)
        let dayVisit = visits(in: app).firstMatch
        XCTAssertTrue(dayVisit.waitForExistence(timeout: 5))
        let dayVisitID = dayVisit.identifier
        openWorkspacePage("Overview", in: app)
        let subtotal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "overview.subject.")).firstMatch
        XCTAssertTrue(subtotal.waitForExistence(timeout: 10), app.debugDescription)
        subtotal.tap()
        let visit = element(dayVisitID.replacingOccurrences(of: "day.visit.", with: "overview.visit."), in: app)
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Overview with expanded visit")
        visit.tap()
        XCTAssertTrue(element(dayVisitID, in: app).waitForExistence(timeout: 5))
        element("calendar.back", in: app).tap()
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        tapCalendarForward(in: app)
        XCTAssertTrue(element(dayVisitID, in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element(dayVisitID, in: app).isHittable)
        XCTAssertFalse(element(dayVisitID, in: app).isSelected)
    }

    #if !targetEnvironment(simulator)
    @MainActor
    func testSignedNewClientNameFieldsShowTheKeyboard() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.slotit.SlotIt.iOS.Test")
        if app.state != .notRunning { app.terminate() }
        app.launch()
        openWorkspacePage("Clients", in: app)
        let newClient = element("new-client", in: app)
        XCTAssertTrue(newClient.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        newClient.tap()

        let first = app.textFields["First name"]
        let last = app.textFields["Last name"]
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        first.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "First name keyboard")
        first.typeText("Avery")
        last.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Last name keyboard")
        last.typeText("Keyboard Check")
        XCTAssertEqual(first.value as? String, "Avery")
        XCTAssertEqual(last.value as? String, "Keyboard Check")
        app.buttons["Cancel"].tap()
        app.alerts.buttons["Discard Changes"].tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testSignedProfileDraftCanBeReopenedAndSaved() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.slotit.SlotIt.iOS.Test")
        if app.state != .notRunning { app.terminate() }
        app.launch()

        let first = app.textFields["First name"]
        let name: String
        if first.waitForExistence(timeout: 12) {
            let existing = first.value as? String ?? ""
            XCTAssertTrue(existing == "Aaa" || existing.hasPrefix("Aaa Draft Check "), app.debugDescription)
            name = existing
        } else {
            openWorkspacePage("Clients", in: app)
            let newClient = element("new-client", in: app)
            XCTAssertTrue(newClient.wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
            newClient.tap()
            XCTAssertTrue(first.waitForExistence(timeout: 8))
            name = "Aaa Draft Check \(UUID().uuidString.prefix(6))"
            first.tap()
            first.typeText(name)
        }
        app.terminate()
        app.launch()

        XCTAssertTrue(first.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(first.value as? String, name)
        let save = app.buttons["save-client-profile"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        XCTAssertTrue(labelled(name, in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    @MainActor
    func testSignedTestWorkspaceMenu() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.slotit.SlotIt.iOS.Test")
        if app.state != .notRunning { app.terminate() }
        app.launch()

        let menu = app.buttons["workspace-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 25), app.debugDescription)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["Sync Now"].exists)
        openWorkspacePage("Clients", in: app)
        XCTAssertTrue(app.navigationBars["Clients"].waitForExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Overview", in: app)
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Calendar", in: app)
        XCTAssertTrue(menu.exists)
        openWorkspacePage("Settings", in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), app.debugDescription)
        let syncNow = app.buttons["Sync Now"]
        XCTAssertTrue(syncNow.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(syncNow.wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
        syncNow.tap()
        openWorkspacePage("Calendar", in: app)
        menu.tap()
        keepScreenshot(app, named: "Signed iPhone workspace menu")
    }
    #endif

    @MainActor
    func testSettingsOpenBundledHelpNoticesAndBackup() {
        let app = launchSamplePractice()
        openWorkspacePage("Settings", in: app)
        labelled("Help", in: app).tap()
        let search = app.textFields["help.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(element("help.heading.slotit-help-for-iphone", in: app).exists)
        search.tap()
        search.typeText("Get to the right place")
        let quickReference = element("help.result.quick-reference.md#get-to-the-right-place", in: app)
        XCTAssertTrue(quickReference.waitForExistence(timeout: 5))
        quickReference.tap()
        let menuPicture = app.buttons["help.picture.ios-workspace-menu.png"]
        XCTAssertTrue(menuPicture.waitForExistence(timeout: 5))
        if !menuPicture.isHittable { element("help.article.quick-reference.md", in: app).swipeUp() }
        menuPicture.tap()
        let picture = app.images["help.expandedPicture"]
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        app.buttons["help.closePicture"].tap()
        XCTAssertTrue(picture.waitForNonExistence(timeout: 5))
        app.buttons["help.clearSearch"].tap()
        search.tap()
        search.typeText("Blackout")
        let result = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "help.result.")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5), app.debugDescription)
        result.tap()
        XCTAssertTrue(element("help.results", in: app).waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Bundled Help match")
        element("help.close", in: app).tap()

        labelled("About SlotIt", in: app).tap()
        XCTAssertTrue(element("about.version", in: app).waitForExistence(timeout: 5))
        element("about.copyVersion", in: app).tap()
        XCTAssertTrue(element("about.copied", in: app).waitForExistence(timeout: 5))
        element("about.terms", in: app).tap()
        element("about.unlicense", in: app).tap()
        let license = element("about.notice", in: app)
        XCTAssertTrue(license.waitForExistence(timeout: 5))
        XCTAssertTrue(license.label.contains("public domain"))
        keepScreenshot(app, named: "Bundled Unlicense")
        let aboutBack = app.buttons["sheet.back"]
        let aboutForward = app.buttons["sheet.forward"]
        XCTAssertTrue(aboutBack.isEnabled)
        XCTAssertFalse(aboutForward.isEnabled)
        aboutBack.tap()
        XCTAssertTrue(element("about.unlicense", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(aboutForward.isEnabled)
        aboutForward.tap()
        XCTAssertTrue(license.waitForExistence(timeout: 5))
        element("about.close", in: app).tap()

        labelled("Pricing", in: app).tap()
        let currency = element("pricing-currency", in: app)
        XCTAssertTrue(currency.waitForExistence(timeout: 8))
        currency.tap()
        let pricing = app.navigationBars["Pricing Settings"]
        let currencyPage = app.navigationBars["Currency"]
        XCTAssertTrue(currencyPage.waitForExistence(timeout: 5))
        app.buttons["sheet.back"].tap()
        XCTAssertTrue(pricing.waitForExistence(timeout: 5))
        app.buttons["sheet.forward"].tap()
        XCTAssertTrue(currencyPage.waitForExistence(timeout: 5))
        app.buttons["sheet.back"].tap()
        XCTAssertTrue(pricing.waitForExistence(timeout: 5))
        app.navigationBars["Pricing Settings"].buttons["Done"].tap()

        labelled("Backup & Restore", in: app).tap()
        XCTAssertTrue(element("backup.export", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("backup.import", in: app).exists)
        keepScreenshot(app, named: "Backup & Restore")
    }

    @MainActor
    func testNewVisitFiltersClientNamesAndCanClearTheSelection() {
        let app = launchSamplePractice()
        openWorkspacePage("Clients", in: app)
        element("new-client", in: app).tap()
        let first = app.textFields["First name"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        first.typeText("Jordan")
        let last = app.textFields["Last name"]
        last.tap()
        last.typeText("Quartz")
        let nickname = app.textFields["profile-nickname"]
        nickname.tap()
        nickname.typeText("Mystery")
        app.buttons["save-client-profile"].tap()
        XCTAssertTrue(labelled("Jordan Quartz", in: app).waitForExistence(timeout: 8), app.debugDescription)
        openWorkspacePage("Calendar", in: app)

        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        let picker = element("booking.client", in: app)
        picker.tap()
        let search = app.searchFields["Search names"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let none = app.buttons["booking.option.none"]
        let avery = bookingOption("Avery Example", in: app)
        let jordan = bookingOption("Jordan Quartz", in: app)
        let robin = bookingOption("Robin Example", in: app)
        XCTAssertTrue(none.isSelected)
        XCTAssertTrue(robin.exists)

        search.tap()
        search.typeText("y")
        XCTAssertTrue(avery.waitForExistence(timeout: 5))
        XCTAssertTrue(jordan.exists)
        XCTAssertFalse(robin.exists)
        XCTAssertFalse(none.exists)

        search.typeText("zz")
        XCTAssertTrue(app.staticTexts["No matches"].waitForExistence(timeout: 5))
        XCTAssertFalse(jordan.exists)
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        XCTAssertTrue(robin.waitForExistence(timeout: 5))
        XCTAssertTrue(none.isSelected)

        search.typeText("UART")
        XCTAssertTrue(jordan.waitForExistence(timeout: 5))
        XCTAssertFalse(avery.exists)
        jordan.tap()
        let save = app.buttons["booking.save"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        picker.tap()
        XCTAssertTrue(jordan.waitForExistence(timeout: 5))
        XCTAssertTrue(jordan.isSelected)
        none.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        app.buttons["booking.cancel"].tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertEqual(visits(in: app).count, 0)
    }

    @MainActor
    func testNewVisitAndStandingAppointmentUseClientSessionLength() throws {
        let app = launchSamplePractice(minute: 480)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        let duration = app.textFields["booking.duration"]
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        XCTAssertEqual(duration.value as? String, "60")
        chooseClient("Sam Example", in: app)
        XCTAssertEqual(duration.value as? String, "90")
        chooseClient("Avery Example", in: app)
        XCTAssertEqual(duration.value as? String, "60")
        chooseClient("Sam Example", in: app)
        app.buttons["booking.save"].tap()
        XCTAssertTrue(element("day.open.630", in: app).waitForExistence(timeout: 5))
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.label.contains("10:30"), visit.label)

        openDayScheduleActions(in: app)
        labelled("New Standing Appointment…", in: app).tap()
        element("standing.client", in: app).tap()
        // The Day card behind the picker also names Sam.
        let options = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Sam Example"))
        let sam = try XCTUnwrap(options.allElementsBoundByIndex.last(where: \.isHittable))
        sam.tap()
        let standingDuration = app.textFields["standing.duration"]
        XCTAssertTrue(standingDuration.waitForExistence(timeout: 5))
        XCTAssertEqual(standingDuration.value as? String, "90")
        standingDuration.tap()
        let keypad = app.keyboards.firstMatch
        XCTAssertTrue(keypad.waitForExistence(timeout: 5))
        keypad.keys["4"].tap()
        keypad.keys["5"].tap()
        element("standing.save", in: app).tap()
        XCTAssertTrue(element("day.open.675", in: app).waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(visits(in: app).count, 2)
    }

    @MainActor
    func testDayBookingSurvivesRelaunch() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        XCTAssertEqual(visits(in: app).count, 0)

        app.buttons["day.next"].tap()
        element("day.today", in: app).tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertEqual(visits(in: app).count, 0)

        opening.tap()
        let save = app.buttons["booking.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        chooseClient("Avery Example", in: app)
        XCTAssertTrue(save.isEnabled)
        app.buttons["booking.cancel"].tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertEqual(visits(in: app).count, 0)

        opening.tap()
        chooseClient("Avery Example", in: app)
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertEqual(save.label, "Save")
        save.doubleTap()

        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 5))
        XCTAssertTrue(booked.label.contains("Avery Example"))
        XCTAssertTrue(element("day.open.600", in: app).exists)
        XCTAssertEqual(visits(in: app).count, 1)
        keepScreenshot(app, named: "Day action column")
        let bookingID = booked.identifier

        app.terminate()
        app.launch()

        XCTAssertTrue(element(bookingID, in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(visits(in: app).count, 1)
        XCTAssertFalse(opening.exists)
    }

    @MainActor
    func testVisitOpensClientAndShowsTheirSavedWebLink() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()

        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8))
        let id = String(visit.identifier.dropFirst("day.visit.".count))
        let actions = element("visit-actions-\(id)", in: app)
        actions.tap()
        let openClient = labelled("Open Client", in: app)
        XCTAssertTrue(openClient.waitForExistence(timeout: 5))
        XCTAssertFalse(labelled("Web Links", in: app).exists)
        openClient.tap()

        let editProfile = app.buttons["Edit Profile"]
        XCTAssertTrue(editProfile.waitForExistence(timeout: 8), app.debugDescription)
        editProfile.tap()
        let addLink = app.buttons["Add Web Link"]
        for _ in 0..<5 where !addLink.isHittable { app.swipeUp() }
        XCTAssertTrue(addLink.isHittable, app.debugDescription)
        addLink.tap()
        let address = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "https://")).firstMatch
        if !address.isHittable { app.swipeUp() }
        let name = app.textFields["Name"]
        name.tap()
        name.typeText("Visit checklist")
        if !address.isHittable { app.swipeUp() }
        address.tap()
        address.typeText("https://example.invalid/checklist")
        let save = element("save-client-profile", in: app)
        for _ in 0..<3 where !save.isHittable { app.swipeDown() }
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)

        goBack(from: "Avery Example", to: "Day", in: app)
        XCTAssertTrue(visit.isHittable)
        XCTAssertFalse(visit.isSelected)
        actions.tap()
        let webLinks = labelled("Web Links", in: app)
        XCTAssertTrue(webLinks.waitForExistence(timeout: 5), app.debugDescription)
        webLinks.tap()
        let link = labelled("Visit checklist", in: app)
        XCTAssertTrue(link.waitForExistence(timeout: 5), app.debugDescription)
        link.tap()
        XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").wait(for: .runningForeground, timeout: 10))
    }

    @MainActor
    func testClientsMenuReturnsToListFromCardHistoryAndCalendar() {
        let app = launchSamplePractice()
        openWorkspacePage("Clients", in: app)
        let avery = labelled("Avery Example", in: app)
        let list = app.navigationBars["Clients"]
        let card = app.navigationBars["Avery Example"]
        XCTAssertTrue(avery.waitForExistence(timeout: 8), app.debugDescription)
        avery.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Clients", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)

        avery.tap()
        element("open-client-history", in: app).tap()
        let history = app.navigationBars["History"]
        XCTAssertTrue(history.waitForExistence(timeout: 8), app.debugDescription)
        openWorkspacePage("Clients", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
        goBack(from: "Clients", to: "History", in: app)
        openWorkspacePage("Calendar", in: app)
        XCTAssertTrue(app.navigationBars["Day"].waitForExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Clients", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor
    func testClientHistoryRevealsTheSameVisitOnDay() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        app.buttons["day.next"].tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["calendar.back"].exists)
        XCTAssertFalse(app.buttons["calendar.forward"].exists)
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()

        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 5))
        let id = String(booked.identifier.dropFirst("day.visit.".count))
        app.buttons["day.today"].tap()
        openWorkspacePage("Clients", in: app)
        assertWorkspaceNavigation(in: app, back: true, forward: false)
        assertSearchClearsNavigation("Search clients", in: app)
        keepScreenshot(app, named: "Clients")
        labelled("Avery Example", in: app).tap()
        assertWorkspaceNavigation(in: app, back: true, forward: false)
        element("open-client-history", in: app).tap()
        element("session-log-filter", in: app).tap()
        labelled("Scheduled", in: app).tap()
        assertSearchClearsNavigation("Search sessions", in: app)
        let historyVisit = element("history-visit-\(id)", in: app)
        XCTAssertTrue(historyVisit.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(historyVisit.label.contains("60 min"), historyVisit.label)
        XCTAssertFalse(historyVisit.label.contains("Expected to use"), historyVisit.label)
        element("history-charge-\(id)", in: app).tap()
        let details = app.navigationBars["Charge Details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Expected to use 1 session from a 1-person package (60 min)."].exists, app.debugDescription)
        details.buttons["Done"].tap()
        keepScreenshot(app, named: "Client history")
        historyVisit.tap()

        XCTAssertTrue(element("day.visit.\(id)", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("day.visit.\(id)", in: app).isHittable)
        XCTAssertFalse(element("day.visit.\(id)", in: app).isSelected)
        assertWorkspaceNavigation(in: app, back: true, forward: false)
        app.buttons["calendar.back"].tap()
        XCTAssertTrue(element("history-visit-\(id)", in: app).waitForExistence(timeout: 5))
        assertWorkspaceNavigation(in: app, back: true, forward: true)

        goBack(from: "History", to: "Avery Example", in: app)
        goBack(from: "Avery Example", to: "Clients", in: app)
        app.buttons["calendar.back"].tap()
        XCTAssertTrue(app.buttons["day.today"].waitForExistence(timeout: 5))
        assertWorkspaceNavigation(in: app, back: false, forward: true)

        tapCalendarForward(in: app)
        XCTAssertTrue(app.navigationBars["Clients"].waitForExistence(timeout: 5))
        tapCalendarForward(in: app)
        XCTAssertTrue(app.navigationBars["Avery Example"].waitForExistence(timeout: 5))
        tapCalendarForward(in: app)
        XCTAssertTrue(element("history-visit-\(id)", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("session-log-filter", in: app).label.contains("Scheduled"))
        tapCalendarForward(in: app)
        XCTAssertTrue(element("day.visit.\(id)", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("day.visit.\(id)", in: app).isHittable)
        XCTAssertFalse(element("day.visit.\(id)", in: app).isSelected)
    }

    @MainActor
    func testClientAttentionFilterClearsAfterFollowingUp() {
        let app = launchSamplePractice()
        let visit = bookMorningVisit(at: 540, in: app)
        openWorkspacePage("Clients", in: app)
        let toggle = app.switches["client-attention-filter"]
        let switchControl = toggle.switches.firstMatch
        let otherClient = labelled("Robin Example", in: app)
        XCTAssertTrue(labelled("Needs Attention (1)", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(otherClient.exists)
        switchControl.tap()
        XCTAssertEqual(toggle.value as? String, "1", app.debugDescription)
        XCTAssertTrue(otherClient.waitForNonExistence(timeout: 5))
        labelled("Avery Example", in: app).tap()
        element("open-client-history", in: app).tap()

        let filter = element("session-log-filter", in: app)
        let actions = element("history-visit-actions-\(visit)", in: app)
        XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(filter.label.contains("Needs Attention"), filter.label)
        actions.tap()
        labelled("Attendees", in: app).tap()
        app.switches["Attendance recorded"].tap()
        app.switches["Avery Example"].tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(labelled("No sessions need attention", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(filter.label.contains("Needs Attention"), filter.label)

        goBack(from: "History", to: "Avery Example", in: app)
        element("open-client-history", in: app).tap()
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.label.contains("History"), filter.label)
        goBack(from: "History", to: "Avery Example", in: app)
        goBack(from: "Avery Example", to: "Clients", in: app)
        XCTAssertTrue(labelled("No clients need attention", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(otherClient.exists)
        switchControl.tap()
        XCTAssertEqual(toggle.value as? String, "0", app.debugDescription)
        XCTAssertTrue(otherClient.waitForExistence(timeout: 5))
    }

    @MainActor
    func testNeedsAttentionBackAndForwardAfterCalendarAttendance() {
        let app = launchSamplePractice()
        let first = bookMorningVisit(at: 540, in: app)
        let second = bookMorningVisit(at: 600, in: app)
        openNeedsAttention(in: app)

        let source = element("history-visit-\(first)", in: app)
        let nextVisit = element("history-visit-\(second)", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 8), app.debugDescription)
        source.tap()
        let calendarVisit = element("day.visit.\(first)", in: app)
        XCTAssertTrue(calendarVisit.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(calendarVisit.isHittable)
        XCTAssertFalse(calendarVisit.isSelected)

        element("calendar.back", in: app).tap()
        XCTAssertTrue(source.waitForExistence(timeout: 5), app.debugDescription)
        tapCalendarForward(in: app)
        XCTAssertTrue(calendarVisit.waitForExistence(timeout: 5))
        XCTAssertTrue(calendarVisit.isHittable)
        XCTAssertFalse(calendarVisit.isSelected)

        element("visit-actions-\(first)", in: app).tap()
        labelled("Attendance…", in: app).tap()
        saveNoShow(in: app)
        element("calendar.back", in: app).tap()
        XCTAssertTrue(nextVisit.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(source.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(element("session-log-filter", in: app).label.contains("Needs Attention"))
        tapCalendarForward(in: app)
        XCTAssertTrue(calendarVisit.waitForExistence(timeout: 5))
        XCTAssertTrue(calendarVisit.isHittable)
        XCTAssertFalse(calendarVisit.isSelected)
        XCTAssertTrue(calendarVisit.label.localizedCaseInsensitiveContains("No-show"), calendarVisit.label)
    }

    @MainActor
    func testNeedsAttentionEditsNotesDeletesAndRecordsAttendanceInPlace() {
        let app = launchSamplePractice()
        let first = bookMorningVisit(at: 540, in: app)
        let second = bookMorningVisit(at: 600, in: app)
        openNeedsAttention(in: app)

        let firstActions = element("history-visit-actions-\(first)", in: app)
        XCTAssertTrue(firstActions.waitForExistence(timeout: 8), app.debugDescription)
        firstActions.tap()
        labelled("Add Note…", in: app).tap()
        let note = app.textViews["visit-note-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("Bring the practice log.")
        let saveNote = element("save-visit-note", in: app)
        saveNote.tap()
        XCTAssertTrue(saveNote.waitForNonExistence(timeout: 8))
        firstActions.tap()
        labelled("Edit Note…", in: app).tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.value as? String, "Bring the practice log.")
        note.tap()
        note.typeText(" Check in at the desk.")
        saveNote.tap()
        XCTAssertTrue(saveNote.waitForNonExistence(timeout: 8))
        let firstRow = element("history-visit-\(first)", in: app)
        element("history-visit-note-\(first)", in: app).tap()
        let savedNote = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Check in at the desk.")).firstMatch
        XCTAssertTrue(savedNote.waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["Visit Note"].buttons["Done"].tap()

        firstActions.tap()
        labelled("Delete Visit…", in: app).tap()
        XCTAssertTrue(labelled("Keep Visit", in: app).waitForExistence(timeout: 5))
        labelled("Keep Visit", in: app).tap()
        XCTAssertTrue(firstRow.exists)
        firstActions.tap()
        labelled("Delete Visit…", in: app).tap()
        labelled("Delete This Visit", in: app).tap()
        XCTAssertTrue(firstRow.waitForNonExistence(timeout: 8), app.debugDescription)

        let secondActions = element("history-visit-actions-\(second)", in: app)
        secondActions.tap()
        labelled("Attendees", in: app).tap()
        let attending = app.switches["Avery Example"]
        XCTAssertTrue(attending.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(attending.value as? String, "1")
        attending.tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(labelled("No sessions need attention", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(element("session-log-filter", in: app).label.contains("Needs Attention"))
        element("session-log-filter", in: app).tap()
        labelled("Skipped and Cancelled", in: app).tap()
        XCTAssertTrue(firstRow.waitForExistence(timeout: 8))
        XCTAssertTrue(firstRow.label.contains("Cancelled"), firstRow.label)
        let secondRow = element("history-visit-\(second)", in: app)
        XCTAssertTrue(secondRow.waitForExistence(timeout: 8))
        XCTAssertTrue(secondRow.label.contains("No-show"), secondRow.label)
    }

    @MainActor
    func testRestoresCancelledBookingFromHistory() {
        let app = launchSamplePractice()
        let id = bookMorningVisit(at: 540, in: app)
        openNeedsAttention(in: app)
        let actions = element("history-visit-actions-\(id)", in: app)
        XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        actions.tap()
        labelled("Delete Visit…", in: app).tap()
        labelled("Delete This Visit", in: app).tap()
        let filter = element("session-log-filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 8))
        filter.tap()
        labelled("Skipped and Cancelled", in: app).tap()
        let row = element("history-visit-\(id)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(row.label.contains("Cancelled"), row.label)
        actions.tap()
        labelled("Restore Booking", in: app).tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 8), app.debugDescription)
        filter.tap()
        labelled("Needs Attention", in: app).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(row.label.contains("Cancelled"), row.label)
    }

    @MainActor
    func testShowsLaterRepeatsOnlyWhenAnotherRepeatingTimeExists() {
        let app = launchSamplePractice()
        _ = bookMorningVisit(at: 540, in: app)
        openNeedsAttention(in: app)
        assertNoLaterRepeats(in: app)
        let filter = element("session-log-filter", in: app)
        filter.tap()
        labelled("Scheduled", in: app).tap()
        assertNoLaterRepeats(in: app)
        filter.tap()
        labelled("All Sessions", in: app).tap()
        assertNoLaterRepeats(in: app)

        openWorkspacePage("Calendar", in: app)
        let opening = element("day.open.600", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8), app.debugDescription)
        opening.tap()
        chooseClient("Avery Example", in: app)
        element("standing.repeat", in: app).tap()
        labelled("Weekly", in: app).tap()
        app.buttons["booking.save"].tap()
        XCTAssertTrue(visits(in: app).firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        openNeedsAttention(in: app)
        assertNoLaterRepeats(in: app)
        filter.tap()
        labelled("Scheduled", in: app).tap()
        let search = app.searchFields["Search sessions"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        search.tap()
        search.typeText("Mar")
        let later = labelled("Show Later Repeats", in: app)
        XCTAssertTrue(later.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(showsMarchFourth(in: app))
        filter.tap()
        labelled("All Sessions", in: app).tap()
        XCTAssertTrue(later.waitForExistence(timeout: 8))
        filter.tap()
        labelled("Scheduled", in: app).tap()
        later.tap()
        XCTAssertTrue(showsMarchFourth(in: app), app.debugDescription)
        XCTAssertTrue(later.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func assertNoLaterRepeats(in app: XCUIApplication) {
        let ready = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@ OR label == %@ OR label == %@",
                        "history-visit-", "No scheduled sessions", "No sessions")).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(labelled("Show Later Repeats", in: app).exists)
    }

    @MainActor
    private func showsMarchFourth(in app: XCUIApplication) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Mar 4, 2027")).firstMatch.exists
    }

    @MainActor
    func testRestoresSkippedVisitFromHistory() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        element("standing.repeat", in: app).tap()
        labelled("Weekly", in: app).tap()
        app.buttons["booking.save"].tap()
        XCTAssertTrue(visits(in: app).firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        labelled("Week", in: app).tap()
        element("calendar.next", in: app).tap()
        let nextWeek = element("calendar.week.day.2026-12-10", in: app)
        XCTAssertTrue(nextWeek.waitForExistence(timeout: 8), app.debugDescription)
        nextWeek.tap()
        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 8))
        let identity = String(proposal.identifier.dropFirst("day.standing.".count))
        element("visit-actions-\(identity)", in: app).tap()
        labelled("Skip This Visit…", in: app).tap()
        element("standing.skip.save", in: app).tap()
        XCTAssertTrue(proposal.waitForNonExistence(timeout: 8), app.debugDescription)

        openWorkspacePage("Clients", in: app)
        let history = element("open-client-history", in: app)
        if !history.isHittable { labelled("Avery Example", in: app).tap() }
        XCTAssertTrue(history.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
        history.tap()
        let filter = element("session-log-filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        labelled("Skipped and Cancelled", in: app).tap()
        let row = element("history-visit-\(identity)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(row.label.contains("Skipped"), row.label)
        element("history-visit-actions-\(identity)", in: app).tap()
        labelled("Restore Visit", in: app).tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func tapCalendarForward(in app: XCUIApplication) {
        let forward = app.buttons["calendar.forward"]
        XCTAssertTrue(forward.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(forward.isEnabled)
        forward.tap()
    }

    @MainActor
    private func assertWorkspaceNavigation(in app: XCUIApplication, back: Bool, forward: Bool,
                                           file: StaticString = #filePath, line: UInt = #line) {
        let menu = app.buttons["workspace-menu"]
        let backButton = app.buttons["calendar.back"]
        let forwardButton = app.buttons["calendar.forward"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), file: file, line: line)
        // On iPhone Duo, the application frame can retain its portrait dimensions.
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(app.buttons.matching(identifier: "calendar.back").count, 1, file: file, line: line)
        XCTAssertEqual(app.buttons.matching(identifier: "calendar.forward").count, 1, file: file, line: line)
        XCTAssertEqual(backButton.isEnabled, back, file: file, line: line)
        XCTAssertEqual(forwardButton.isEnabled, forward, file: file, line: line)
        XCTAssertTrue(window.contains(backButton.frame), file: file, line: line)
        XCTAssertTrue(window.contains(forwardButton.frame), file: file, line: line)
        XCTAssertLessThan(menu.frame.minX - window.minX, window.width / 5, file: file, line: line)
        XCTAssertLessThan(menu.frame.maxY - window.minY, window.height / 4, file: file, line: line)
        XCTAssertLessThan(backButton.frame.minX - window.minX, window.width / 5, file: file, line: line)
        XCTAssertGreaterThan(backButton.frame.midY - window.minY, window.height * 0.85, file: file, line: line)
        XCTAssertEqual(backButton.frame.midY, forwardButton.frame.midY, accuracy: 1, file: file, line: line)
        XCTAssertLessThan(backButton.frame.midX, forwardButton.frame.midX, file: file, line: line)
        XCTAssertFalse(app.buttons["BackButton"].exists, file: file, line: line)
    }

    @MainActor
    private func assertSearchClearsNavigation(_ placeholder: String, in app: XCUIApplication) {
        let search = app.searchFields[placeholder]
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertLessThan(search.frame.maxY, app.buttons["calendar.back"].frame.minY)
    }

    @MainActor
    private func bookMorningVisit(at minute: Int, in app: XCUIApplication) -> String {
        let opening = element("day.open.\(minute)", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10), app.debugDescription)
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let rows = visits(in: app)
        let visit = minute == 540 ? rows.firstMatch : rows.element(boundBy: 1)
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        return String(visit.identifier.dropFirst("day.visit.".count))
    }

    @MainActor
    private func openNeedsAttention(in app: XCUIApplication) {
        openExampleHistory(in: app, expectedFilter: "Needs Attention")
    }

    @MainActor
    private func openExampleHistory(in app: XCUIApplication, expectedFilter: String) {
        openWorkspacePage("Clients", in: app)
        let history = element("open-client-history", in: app)
        if !history.isHittable { labelled("Avery Example", in: app).tap() }
        XCTAssertTrue(history.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
        history.tap()
        let filter = element("session-log-filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.label.contains(expectedFilter), filter.label)
    }

    @MainActor
    private func saveNoShow(in app: XCUIApplication) {
        let outcome = element("attendance.outcome", in: app)
        XCTAssertTrue(outcome.waitForExistence(timeout: 8), app.debugDescription)
        outcome.tap()
        labelled("No-show", in: app).tap()
        let save = element("save-attendance", in: app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testNewClientSetsSessionLengthAfterTypingLastName() {
        let app = launchSamplePractice(priced: true)
        openWorkspacePage("Clients", in: app)
        let newClient = element("new-client", in: app)
        XCTAssertTrue(newClient.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        newClient.tap()

        let first = app.textFields["First name"]
        let last = app.textFields["Last name"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        first.typeText("Robin")
        last.tap()
        last.typeText("Length Test")

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let form = app.collectionViews.firstMatch
        let visibleHeight = keyboard.frame.minY - form.frame.minY
        let lower = form.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: form.frame.width * 0.92, dy: visibleHeight * 0.80))
        let upper = lower.withOffset(CGVector(dx: 0, dy: -visibleHeight * 0.40))
        lower.press(forDuration: 0.1, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        let length = app.buttons["Default session length, None"]
        XCTAssertTrue(length.isHittable, app.debugDescription)
        let contact = app.textFields["Phone"]
        XCTAssertTrue(contact.exists, app.debugDescription)
        let pickerY = length.frame.midY
        XCTAssertLessThan(pickerY, contact.frame.midY)
        length.tap()
        let choice = labelled("60 minutes", in: app)
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        choice.tap()
        let selectedLength = app.buttons["Default session length, 60 minutes"]
        XCTAssertTrue(selectedLength.isHittable, app.debugDescription)
        XCTAssertEqual(selectedLength.frame.midY, pickerY, accuracy: 4)
        XCTAssertTrue(app.buttons["Price plan, Example Rates"].isHittable, app.debugDescription)

        upper.press(forDuration: 0.1, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.1)
        let save = app.buttons["save-client-profile"]
        XCTAssertTrue(save.isHittable, app.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5), app.debugDescription)
        let saved = labelled("Robin Length Test", in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 10), app.debugDescription)
        saved.tap()
        XCTAssertTrue(app.staticTexts["Default session length, 60 minutes"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Price plan, Example Rates"].exists)
    }

    @MainActor
    func testClientIDOnlyDisambiguatesWithinTheSameList() {
        let app = launchSamplePractice()
        openWorkspacePage("Clients", in: app)
        let namesakes = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "client-", "Avery Example"))
        XCTAssertTrue(namesakes.firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(namesakes.firstMatch.label.contains("ID "))

        element("new-client", in: app).tap()
        let first = app.textFields["First name"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        first.typeText("Avery")
        let last = app.textFields["Last name"]
        last.tap()
        last.typeText("Example")
        let save = app.buttons["save-client-profile"]
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))

        let firstMatch = namesakes.element(boundBy: 0)
        let secondMatch = namesakes.element(boundBy: 1)
        XCTAssertTrue(secondMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(firstMatch.label.contains("ID "))
        XCTAssertTrue(secondMatch.label.contains("ID "))
        let archivedID = firstMatch.identifier
        let activeID = secondMatch.identifier

        firstMatch.tap()
        let archive = app.buttons["Archive Client…"]
        for _ in 0..<4 where !archive.isHittable { app.swipeUp() }
        XCTAssertTrue(archive.isHittable)
        archive.tap()
        app.alerts.buttons["Archive Client"].tap()
        XCTAssertTrue(element(archivedID, in: app).waitForNonExistence(timeout: 8))
        let active = element(activeID, in: app)
        XCTAssertTrue(active.exists)
        XCTAssertEqual(active.label, "Avery Example")

        app.buttons["Archived"].tap()
        let archived = element(archivedID, in: app)
        XCTAssertTrue(archived.waitForExistence(timeout: 8))
        XCTAssertEqual(archived.label, "Avery Example")
    }

    @MainActor
    func testClientFilePreviewAndMissingPermission() {
        let app = launchSamplePractice(clientFiles: true)
        openWorkspacePage("Clients", in: app)
        labelled("Avery Example", in: app).tap()
        let locate = app.buttons["Locate File for Checklist"]
        XCTAssertTrue(locate.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Missing document"].tap()
        let failure = app.alerts["Couldn’t open the file"]
        XCTAssertTrue(failure.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(failure.buttons["Locate File…"].exists)
        failure.buttons["Cancel"].tap()
        app.buttons["Example plan"].tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8), app.debugDescription)
        done.tap()
        locate.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8), app.debugDescription)
        cancel.tap()
        XCTAssertTrue(locate.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor
    func testEditingClientFileLabelsPreservesLocalAccess() {
        let app = launchSamplePractice(clientFiles: true)
        openWorkspacePage("Clients", in: app)
        labelled("Avery Example", in: app).tap()
        app.buttons["Edit Profile"].tap()
        let remove = app.buttons["Remove link to Missing document"]
        for _ in 0..<5 where !remove.isHittable { app.swipeUp() }
        XCTAssertTrue(remove.isHittable, app.debugDescription)
        remove.tap()
        let label = app.textFields.matching(NSPredicate(format: "value == %@", "Example plan")).firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 5), app.debugDescription)
        label.tap()
        label.typeText(" revised")
        let save = app.buttons["save-client-profile"]
        for _ in 0..<5 where !save.isHittable { app.swipeDown() }
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["Example plan revised"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Missing document"].exists)
        XCTAssertTrue(app.buttons["Locate File for Checklist"].exists)
    }

    @MainActor
    func testEditingStartDateKeepsTheToggleInPlace() {
        let app = launchSamplePractice()
        openWorkspacePage("Clients", in: app)
        let client = labelled("Avery Example", in: app)
        XCTAssertTrue(client.waitForExistence(timeout: 8))
        client.tap()
        app.buttons["Edit Profile"].tap()
        let startDate = app.switches["Start date"]
        for _ in 0..<3 where !startDate.isHittable { app.swipeUp() }
        XCTAssertTrue(startDate.isHittable, app.debugDescription)
        let dateSwitch = startDate.switches.firstMatch
        let startDateY = dateSwitch.frame.minY
        dateSwitch.tap()
        let datePicker = app.datePickers.matching(NSPredicate(format: "label BEGINSWITH %@", "Start date")).firstMatch
        XCTAssertTrue(datePicker.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(dateSwitch.frame.minY, startDateY, accuracy: 4)

        let save = app.buttons["save-client-profile"]
        for _ in 0..<3 where !save.isHittable { app.swipeDown() }
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        let startDateSummary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Start date,"))
        XCTAssertTrue(startDateSummary.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor
    func testProfileDraftReturnsOnRelaunchAndSavesOnce() {
        let app = launchSamplePractice()
        XCTAssertTrue(element("day.open.540", in: app).waitForExistence(timeout: 10))
        openWorkspacePage("Clients", in: app)
        let newClient = element("new-client", in: app)
        XCTAssertTrue(newClient.waitForExistence(timeout: 5))
        newClient.tap()

        let first = app.textFields["First name"]
        let last = app.textFields["Last name"]
        let nickname = app.textFields["profile-nickname"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        first.typeText("Avery")
        last.tap()
        last.typeText("Example")
        nickname.tap()
        nickname.typeText("Studio Avery")

        app.terminate()
        app.launch()

        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(first.value as? String, "Avery")
        XCTAssertEqual(last.value as? String, "Example")
        let save = app.buttons["save-client-profile"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        let duplicate = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Studio Avery")).firstMatch
        XCTAssertTrue(duplicate.waitForExistence(timeout: 10))

        app.terminate()
        app.launch()
        XCTAssertTrue(element("day.open.540", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(save.exists)
    }

    @MainActor
    func testSavedNoteAppearsOnTheFirstRepeatBeforeTheOneOffEnds() {
        let app = launchSamplePractice(minute: 510)
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let firstVisit = visits(in: app).firstMatch
        XCTAssertTrue(firstVisit.waitForExistence(timeout: 8))
        let firstID = String(firstVisit.identifier.dropFirst("day.visit.".count))
        XCTAssertFalse(app.buttons["previous-visit-note-\(firstID)"].exists)
        element("visit-actions-\(firstID)", in: app).tap()
        XCTAssertFalse(element("compare-note-versions", in: app).exists)
        labelled("Add Note…", in: app).tap()
        let note = app.textViews["visit-note-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        let reminder = "Ask how the foot feels."
        note.tap()
        note.typeText(reminder)
        app.buttons["save-visit-note"].tap()
        XCTAssertTrue(note.waitForNonExistence(timeout: 8))

        labelled("Week", in: app).tap()
        element("calendar.next", in: app).tap()
        let nextThursday = element("calendar.week.day.2026-12-10", in: app)
        XCTAssertTrue(nextThursday.waitForExistence(timeout: 8))
        nextThursday.tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        opening.tap()
        chooseClient("Avery Example", in: app)
        element("standing.repeat", in: app).tap()
        labelled("Weekly", in: app).tap()
        app.buttons["booking.save"].tap()

        let firstRepeat = visits(in: app).firstMatch
        XCTAssertTrue(firstRepeat.waitForExistence(timeout: 8))
        let repeatID = String(firstRepeat.identifier.dropFirst("day.visit.".count))
        XCTAssertNotEqual(repeatID, firstID)
        let preview = app.buttons["previous-visit-note-\(repeatID)"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        preview.tap()
        XCTAssertTrue(app.navigationBars["Previous Visit Note"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[reminder].exists)
    }

    @MainActor
    func testInterruptedRepeatNoteBooksOnceAndReleasesDraftForProfile() {
        let app = launchSamplePractice()
        checkRepeatDraft(in: app, client: "Avery Example")
    }

    #if !targetEnvironment(simulator)
    @MainActor
    func testSignedInterruptedRepeatNote() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.slotit.SlotIt.iOS.Test")
        let workspace = UUID().uuidString
        print("Draft verification workspace \(workspace)")
        app.launchArguments = ["--test-workspace", workspace]
        if app.state != .notRunning { app.terminate() }
        app.launch()
        let setup = app.buttons["Set Up SlotIt"]
        XCTAssertTrue(setup.waitForExistence(timeout: 30), app.debugDescription)
        setup.tap()
        XCTAssertTrue(app.buttons["workspace-menu"].waitForExistence(timeout: 30))
        createDraftCheckClient("Avery", in: app)
        openWorkspacePage("Calendar", in: app)
        checkRepeatDraft(in: app, client: "Avery")
    }
    #endif

    @MainActor
    private func createDraftCheckClient(_ name: String, in app: XCUIApplication) {
        openWorkspacePage("Clients", in: app)
        let newClient = element("new-client", in: app)
        XCTAssertTrue(newClient.wait(for: \.isEnabled, toEqual: true, timeout: 25), app.debugDescription)
        newClient.tap()
        let first = app.textFields["First name"]
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        first.tap()
        first.typeText(name)
        let save = app.buttons["save-client-profile"]
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(labelled(name, in: app).waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func checkRepeatDraft(in app: XCUIApplication, client: String) {
        let opening = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.open.")).firstMatch
        XCTAssertTrue(opening.waitForExistence(timeout: 12), app.debugDescription)
        opening.tap()
        chooseClient(client, in: app)
        element("standing.repeat", in: app).tap()
        labelled("Daily", in: app).tap()
        app.buttons["booking.save"].tap()
        XCTAssertTrue(visits(in: app).firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        let next = element("day.next", in: app)
        next.tap()
        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 8), app.debugDescription)
        let id = String(proposal.identifier.dropFirst("day.standing.".count))
        let actions = element("visit-actions-\(id)", in: app)
        let note = app.textViews["visit-note-text"]
        let save = app.buttons["save-visit-note"]
        let text = "Bring the practice log."
        actions.tap()
        labelled("Add Note…", in: app).tap()
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        note.tap()
        note.typeText(text)
        app.terminate()
        app.launch()
        XCTAssertTrue(note.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(note.value as? String, text)
        XCTAssertEqual(save.label, "Book & Save Note")
        save.tap()
        XCTAssertTrue(note.waitForNonExistence(timeout: 8), app.debugDescription)
        next.tap()
        XCTAssertTrue(element("day.visit.\(id)", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(visits(in: app).count, 1)
        XCTAssertFalse(proposal.exists)
        let savedNote = app.buttons["visit-note-\(id)"]
        XCTAssertTrue(savedNote.waitForExistence(timeout: 8), app.debugDescription)
        savedNote.tap()
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertEqual(note.value as? String, text)
        note.tap()
        note.typeText(" Check progress.")
        let updated = note.value as? String
        XCTAssertNotEqual(updated, text)
        app.terminate()
        app.launch()
        XCTAssertTrue(note.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(note.value as? String, updated)
        XCTAssertEqual(save.label, "Save")
        save.tap()
        XCTAssertTrue(note.waitForNonExistence(timeout: 8), app.debugDescription)
        createDraftCheckClient("Taylor", in: app)
    }

    @MainActor
    func testNoteDraftReturnsOnRelaunchAndCanBeSaved() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let booking = visits(in: app).firstMatch
        XCTAssertTrue(booking.waitForExistence(timeout: 5))
        let id = String(booking.identifier.dropFirst("day.visit.".count))
        let action = element("visit-actions-\(id)", in: app)
        action.tap()
        labelled("Add Note…", in: app).tap()
        let note = app.textViews["visit-note-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("Bring the practice log.")

        app.terminate()
        app.launch()

        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertEqual(note.value as? String, "Bring the practice log.")
        app.buttons["save-visit-note"].tap()
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
        XCTAssertTrue(labelled("Edit Note…", in: app).exists)
    }

    @MainActor
    func testCalendarDrillsFromYearToMonthToTheSameDayAndBack() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        let visitID = visit.identifier
        XCTAssertFalse(visit.label.contains("Booked"))
        let calendarVisit = element("calendar.visit.\(visitID.dropFirst("day.visit.".count))", in: app)
        XCTAssertFalse(element("day.current-time", in: app).exists)

        labelled("Year", in: app).tap()
        let december = element("calendar.year.month.12", in: app)
        for _ in 0..<3 where !december.isHittable { app.swipeUp() }
        XCTAssertTrue(december.waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Year grid")
        december.tap()
        let third = element("calendar.month.day.2026-12-03", in: app)
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        third.tap()
        XCTAssertTrue(calendarVisit.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(calendarVisit.label.contains("Avery Example"))
        XCTAssertFalse(calendarVisit.label.contains("Booked"))
        keepScreenshot(app, named: "Month grid")
        element("calendar.month.openDay", in: app).tap()
        XCTAssertTrue(element(visitID, in: app).waitForExistence(timeout: 5))

        let back = element("calendar.back", in: app)
        back.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(december.waitForExistence(timeout: 5))
        labelled("Week", in: app).tap()
        XCTAssertTrue(element("calendar.week.day.2026-12-03", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(calendarVisit.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(calendarVisit.label.contains("Avery Example"))
        XCTAssertFalse(calendarVisit.label.contains("Booked"))
        keepScreenshot(app, named: "Week")
    }

    @MainActor
    func testDayWeekdayFitsBesideDateAndFollowsBothArrows() {
        for largest in [false, true] {
            let app = launchSamplePractice(atLargestText: largest)
            let weekday = element("day.weekday", in: app)
            let date = element("day.date", in: app)
            let next = app.buttons["day.next"]
            let previous = app.buttons["day.previous"]

            XCTAssertTrue(weekday.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertEqual(weekday.label, "Thursday")
            XCTAssertTrue(date.exists && date.isHittable, app.debugDescription)
            XCTAssertTrue(app.frame.contains(weekday.frame.union(date.frame)))
            XCTAssertLessThanOrEqual(weekday.frame.maxX, date.frame.minX)
            XCTAssertEqual(weekday.frame.midY, date.frame.midY, accuracy: 2)
            keepScreenshot(app, named: largest ? "Day weekday at largest text" : "Day weekday at standard text")

            next.tap()
            XCTAssertTrue(weekday.wait(for: \.label, toEqual: "Friday", timeout: 5), app.debugDescription)
            previous.tap()
            XCTAssertTrue(weekday.wait(for: \.label, toEqual: "Thursday", timeout: 5), app.debugDescription)
        }
    }

    @MainActor
    func testPracticeHoursChangeTheDayViewAndAllowBookingOutsideIt() {
        let app = launchSamplePractice()
        let fixtureOpening = element("day.open.540", in: app)
        XCTAssertTrue(fixtureOpening.waitForExistence(timeout: 8))
        openWorkspacePage("Settings", in: app)
        labelled("Practice Hours", in: app).tap()
        let thursday = element("practice-hours.day.5", in: app)
        XCTAssertTrue(thursday.waitForExistence(timeout: 5), app.debugDescription)
        thursday.tap()
        let useDefaults = labelled("Use Default Hours", in: app)
        XCTAssertTrue(useDefaults.waitForExistence(timeout: 5), app.debugDescription)
        useDefaults.tap()
        let save = element("practice-hours.save", in: app)
        save.tap()
        XCTAssertTrue(thursday.waitForExistence(timeout: 5), app.debugDescription)
        let done = app.buttons["Done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Calendar", in: app)
        XCTAssertTrue(element("day.open.480", in: app).waitForExistence(timeout: 8), app.debugDescription)

        openWorkspacePage("Settings", in: app)
        labelled("Practice Hours", in: app).tap()
        XCTAssertTrue(thursday.waitForExistence(timeout: 5))
        thursday.tap()
        let remove = labelled("Remove Time Range", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        save.tap()
        XCTAssertTrue(thursday.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), app.debugDescription)
        openWorkspacePage("Calendar", in: app)
        XCTAssertTrue(app.staticTexts["No visits scheduled."].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["day.add"].tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let saved = visits(in: app).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(saved.label.contains("Avery Example"))
    }

    @MainActor
    func testDayUsesTheSameScheduleLayoutOnTodayAndOtherDates() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        let marker = element("day.current-time", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 8))
        XCTAssertFalse(marker.exists)
        let todayOpeningY = opening.frame.minY

        element("day.next", in: app).tap()
        XCTAssertTrue(marker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertEqual(opening.frame.minY, todayOpeningY, accuracy: 1)

        element("day.previous", in: app).tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertFalse(marker.exists)
    }

    @MainActor
    func testPressAndDragMovesOneVisitAndRejectsAnOccupiedDrop() {
        let app = launchSamplePractice(minute: 480)

        func book(_ name: String, at minute: Int, repeats: Bool = false) -> XCUIElement {
            let opening = element("day.open.\(minute)", in: app)
            XCTAssertTrue(opening.waitForExistence(timeout: 8), app.debugDescription)
            opening.tap()
            chooseClient(name, in: app)
            if repeats {
                element("standing.repeat", in: app).tap()
                labelled("Weekly", in: app).tap()
            }
            app.buttons["booking.save"].tap()
            let row = visits(in: app).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
            return element(row.identifier, in: app)
        }

        let avery = book("Avery Example", at: 540, repeats: true)
        let robin = book("Robin Example", at: 600)
        let original = avery.label
        let other = robin.label

        func drag(_ row: XCUIElement, down points: CGFloat, hold: TimeInterval = 0.6) {
            let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: hold, thenDragTo: start.withOffset(CGVector(dx: 0, dy: points)))
        }

        drag(avery, down: 192, hold: 0.05)
        XCTAssertEqual(avery.label, original)
        drag(avery, down: 96)
        XCTAssertEqual(avery.label, original)
        XCTAssertEqual(robin.label, other)

        drag(avery, down: 192)
        let moved = app.descendants(matching: .any).matching(identifier: avery.identifier)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "11:00", "12:00")).firstMatch
        XCTAssertTrue(moved.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(robin.label, other)
        openDayScheduleActions(in: app)
        labelled("Undo Move Visit", in: app).tap()
        XCTAssertTrue(avery.wait(for: \.label, toEqual: original, timeout: 8))

        func openNextWeek(day: String) {
            labelled("Week", in: app).tap()
            element("calendar.next", in: app).tap()
            let target = element("calendar.week.day.\(day)", in: app)
            XCTAssertTrue(target.waitForExistence(timeout: 8), app.debugDescription)
            target.tap()
        }

        func proposal() -> XCUIElement {
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertTrue(row.label.contains("9:00"))
            return row
        }

        openNextWeek(day: "2026-12-10")
        let repeatRow = proposal()
        let id = String(repeatRow.identifier.dropFirst("day.standing.".count))
        drag(repeatRow, down: 125)
        let movedRepeat = element("day.visit.\(id)", in: app)
        XCTAssertTrue(movedRepeat.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(movedRepeat.label.contains("10:15"))
        XCTAssertTrue(movedRepeat.label.contains("11:15"))
        openNextWeek(day: "2026-12-17")
        _ = proposal()
    }

    @MainActor
    func testDatedVisitMoveSupportsUndoAndRedo() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        let visitID = visit.identifier
        let originalLabel = visit.label
        let id = String(visitID.dropFirst("day.visit.".count))
        element("visit-actions-\(id)", in: app).tap()
        labelled("Edit Appointment…", in: app).tap()
        let duration = app.textFields["standing.duration"]
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        XCTAssertEqual(duration.value as? String, "60")
        duration.tap()
        XCTAssertEqual(duration.value as? String, "60")
        let keypad = app.keyboards.firstMatch
        XCTAssertTrue(keypad.waitForExistence(timeout: 5))
        keypad.keys["4"].tap()
        keypad.keys["5"].tap()
        XCTAssertEqual(duration.value as? String, "45")
        keepScreenshot(app, named: "Visit editor")
        element("standing.save", in: app).tap()
        XCTAssertTrue(duration.waitForNonExistence(timeout: 5), app.debugDescription)
        let changedVisit = element(visitID, in: app)
        let moved = app.descendants(matching: .any).matching(identifier: visitID)
            .matching(NSPredicate(format: "label != %@", originalLabel)).firstMatch
        XCTAssertTrue(moved.waitForExistence(timeout: 5))
        let changedLabel = changedVisit.label
        XCTAssertTrue(changedLabel.contains("9:45"), changedLabel)

        openDayScheduleActions(in: app)
        labelled("Undo Move Visit", in: app).tap()
        XCTAssertTrue(changedVisit.wait(for: \.label, toEqual: originalLabel, timeout: 5))
        openDayScheduleActions(in: app)
        labelled("Redo Move Visit", in: app).tap()
        XCTAssertTrue(changedVisit.wait(for: \.label, toEqual: changedLabel, timeout: 5))
    }

    @MainActor
    func testEditVisitConvertsBothWaysAndReviewsLaterBookingsBeforeCancelling() {
        let app = launchSamplePractice()
        let next = element("day.next", in: app)
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        next.tap()
        let keptID = bookMorningVisit(at: 540, in: app)
        let kept = element("day.visit.\(keptID)", in: app)
        let keptActions = element("visit-actions-\(keptID)", in: app)
        keptActions.tap()
        labelled("Lock Time", in: app).tap()
        XCTAssertTrue(labelledVisit("day.visit.\(keptID)", containing: "Time locked", in: app).waitForExistence(timeout: 5))

        keptActions.tap()
        labelled("Edit Appointment…", in: app).tap()
        let picker = element("standing.repeat", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        picker.tap()
        labelled("Daily", in: app).tap()
        element("standing.save", in: app).tap()
        XCTAssertTrue(labelledVisit("day.visit.\(keptID)", containing: "Repeating appointment", in: app)
            .waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(kept.label.contains("Time locked"))

        next.tap()
        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.standing.")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 8), app.debugDescription)
        let laterID = String(proposal.identifier.dropFirst("day.standing.".count))
        let laterActions = element("visit-actions-\(laterID)", in: app)
        laterActions.tap()
        labelled("Add Note…", in: app).tap()
        let note = app.textViews["visit-note-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("Bring the practice log.")
        element("save-visit-note", in: app).tap()
        XCTAssertTrue(note.waitForNonExistence(timeout: 8))
        XCTAssertTrue(element("day.visit.\(laterID)", in: app).waitForExistence(timeout: 8), app.debugDescription)
        laterActions.tap()
        labelled("Lock Time", in: app).tap()
        let later = labelledVisit("day.visit.\(laterID)", containing: "Time locked", in: app)
        XCTAssertTrue(later.waitForExistence(timeout: 8), app.debugDescription)

        let previous = element("day.previous", in: app)
        previous.tap()
        openKeepVisitReview(keptActions, in: app)
        let cancellation = element("standing.end.visit.\(laterID)", in: app)
        XCTAssertTrue(cancellation.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(cancellation.label.contains("Will be cancelled"))
        XCTAssertTrue(cancellation.label.contains("Time locked"))
        XCTAssertTrue(cancellation.label.contains("Session note"))
        keepScreenshot(app, named: "Edit Visit cancellation review")

        let cancel = element("standing.cancel", in: app)
        cancel.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(kept.waitForExistence(timeout: 8))
        next.tap()
        XCTAssertTrue(later.waitForExistence(timeout: 8), app.debugDescription)

        previous.tap()
        openKeepVisitReview(keptActions, in: app)
        let confirm = element("standing.keep.save", in: app)
        for _ in 0..<3 where !confirm.isHittable { app.swipeUp() }
        XCTAssertTrue(confirm.isHittable, app.debugDescription)
        confirm.tap()
        XCTAssertTrue(kept.waitForExistence(timeout: 8))
        XCTAssertTrue(kept.label.contains("Time locked"))
        XCTAssertFalse(kept.label.contains("Repeating appointment"))
        next.tap()
        XCTAssertTrue(element("day.open.540", in: app).waitForExistence(timeout: 8))
        XCTAssertFalse(later.exists)
        XCTAssertFalse(proposal.exists)

        app.terminate()
        app.launch()
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        next.tap()
        XCTAssertTrue(kept.waitForExistence(timeout: 8))
        XCTAssertFalse(kept.label.contains("Repeating appointment"))
    }

    @MainActor
    private func openKeepVisitReview(_ actions: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(actions.waitForExistence(timeout: 8))
        actions.tap()
        labelled("Edit Appointment…", in: app).tap()
        let scope = element("standing.scope", in: app)
        XCTAssertTrue(scope.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(scope.label.contains("This Visit") || (scope.value as? String) == "This Visit", app.debugDescription)
        scope.tap()
        labelled("This and Future Repeats", in: app).tap()
        element("standing.repeat", in: app).tap()
        labelled("Never", in: app).tap()
        element("standing.save", in: app).tap()
        XCTAssertTrue(element("standing.keep.title", in: app).waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func labelledVisit(_ id: String, containing status: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id)
            .matching(NSPredicate(format: "label CONTAINS %@", status)).firstMatch
    }

    @MainActor
    func testBlackoutReviewsAnExistingBookingAndCancelsItExplicitly() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        element("day.next", in: app).tap()
        XCTAssertTrue(element("day.today", in: app).waitForExistence(timeout: 8), app.debugDescription)
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        let visitID = visit.identifier
        let bookingID = String(visitID.dropFirst("day.visit.".count))

        openDayScheduleActions(in: app)
        labelled("Add Blackout…", in: app).tap()
        let title = app.textFields["blackout.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        title.typeText("Fake practice closure")
        let save = element("blackout.save", in: app)
        save.tap()
        XCTAssertTrue(labelled("Visits This Blackout Will Pause", in: app).waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(labelled("Avery Example", in: app).exists)
        keepScreenshot(app, named: "Blackout review with the affected booking")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(element(visitID, in: app).waitForExistence(timeout: 8), app.debugDescription)

        let blackout = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.blackout.")).firstMatch
        XCTAssertTrue(blackout.waitForExistence(timeout: 8))
        blackout.press(forDuration: 1)
        labelled("Edit Blackout…", in: app).tap()
        let affectedVisit = element("blackout.visit.\(bookingID)", in: app)
        XCTAssertTrue(affectedVisit.waitForExistence(timeout: 8), app.debugDescription)
        affectedVisit.tap()
        labelled("Cancel Without Charge…", in: app).tap()
        let cancel = element("blackout.cancellation.save", in: app)
        XCTAssertTrue(cancel.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Cancel Without Charge?"].exists)
        keepScreenshot(app, named: "Blackout cancellation confirmation")
        cancel.tap()
        XCTAssertTrue(labelled("No visits overlap this blackout.", in: app).waitForExistence(timeout: 8), app.debugDescription)
        element("blackout.cancel", in: app).tap()
        XCTAssertTrue(blackout.waitForExistence(timeout: 8))
        XCTAssertTrue(element(visitID, in: app).waitForNonExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testRemovingBlackoutResumesTheSameLockedOneOff() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        element("day.next", in: app).tap()
        XCTAssertTrue(element("day.today", in: app).waitForExistence(timeout: 8), app.debugDescription)
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        let visitID = visit.identifier
        let bookingID = String(visitID.dropFirst("day.visit.".count))

        element("visit-actions-\(bookingID)", in: app).tap()
        labelled("Lock Time", in: app).tap()
        let locked = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", visitID, "Time locked")).firstMatch
        XCTAssertTrue(locked.waitForExistence(timeout: 8), app.debugDescription)

        openDayScheduleActions(in: app)
        labelled("Add Blackout…", in: app).tap()
        let save = element("blackout.save", in: app)
        XCTAssertTrue(save.waitForExistence(timeout: 8), app.debugDescription)
        save.tap()
        XCTAssertTrue(labelled("Visits This Blackout Will Pause", in: app).waitForExistence(timeout: 8), app.debugDescription)
        save.tap()
        let paused = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", visitID, "Paused by blackout")).firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 8), app.debugDescription)

        let blackout = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.blackout.")).firstMatch
        XCTAssertTrue(blackout.waitForExistence(timeout: 8))
        blackout.press(forDuration: 1)
        labelled("Edit Blackout…", in: app).tap()
        labelled("Remove Blackout", in: app).tap()
        let confirm = app.sheets["Remove Blackout"].buttons["Remove Blackout"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8), app.debugDescription)
        confirm.tap()
        XCTAssertTrue(blackout.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(locked.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testDayActionColumnAtAccessibilityTextSize() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()
        let visit = visits(in: app).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        let bookedID = visit.identifier
        let id = String(bookedID.dropFirst("day.visit.".count))
        element("visit-actions-\(id)", in: app).tap()
        labelled("Attendance…", in: app).tap()
        let outcome = element("attendance.outcome", in: app)
        XCTAssertTrue(outcome.waitForExistence(timeout: 8))
        outcome.tap()
        labelled("Attended", in: app).tap()
        let save = element("save-attendance", in: app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        XCTAssertTrue(visit.label.contains("Attended"), visit.label)
        keepScreenshot(app, named: "Day standard text")

        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        let enlarged = element(bookedID, in: app)
        XCTAssertTrue(enlarged.waitForExistence(timeout: 10))
        XCTAssertTrue(enlarged.label.contains("Attended"), enlarged.label)
        keepScreenshot(app, named: "Day accessibility text")
    }

    @MainActor
    func testDayMenusDistinguishSameClientVisitsAtLargestText() {
        let app = launchSamplePractice(atLargestText: true)
        let clientName = "Avery Example"

        func reveal(_ target: XCUIElement, towardStart: Bool = false) {
            let list = app.collectionViews.firstMatch
            let scroll = list.exists ? list : app.scrollViews.firstMatch
            for _ in 0..<10 {
                if target.exists && target.isHittable { return }
                XCTAssertTrue(scroll.exists, app.debugDescription)
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardStart ? 0.28 : 0.8))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardStart ? 0.8 : 0.28))
                start.press(forDuration: 0.15, thenDragTo: end)
            }
            XCTAssertTrue(target.exists && target.isHittable, app.debugDescription)
        }

        func bookOpening(_ minute: Int) {
            let opening = element("day.open.\(minute)", in: app)
            reveal(opening)
            opening.tap()
            let picker = element("booking.client", in: app)
            reveal(picker)
            picker.tap()
            let client = app.buttons[clientName]
            reveal(client)
            client.tap()

            let save = app.buttons["booking.save"]
            XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
            XCTAssertTrue(save.isHittable, app.debugDescription)
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        }

        func normalizedLabel(_ element: XCUIElement) -> String {
            element.label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        let menus = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "visit-actions-"))
        bookOpening(540)
        let initialMenu = menus.firstMatch
        reveal(initialMenu)
        let firstMenuIdentifier = initialMenu.identifier

        bookOpening(600)
        let secondMenu = menus.matching(NSPredicate(format: "identifier != %@", firstMenuIdentifier)).firstMatch
        reveal(secondMenu)
        XCTAssertEqual(normalizedLabel(secondMenu), "Actions for Avery Example, 10:00 AM – 11:00 AM")
        keepScreenshot(app, named: "10 a.m. visit action at largest text")

        let firstMenu = element(firstMenuIdentifier, in: app)
        reveal(firstMenu, towardStart: true)
        XCTAssertEqual(normalizedLabel(firstMenu), "Actions for Avery Example, 9:00 AM – 10:00 AM")
        keepScreenshot(app, named: "9 a.m. visit action at largest text")
    }

    @MainActor
    private func buyAveryReceipt(in app: XCUIApplication) {
        openWorkspacePage("Clients", in: app)
        let avery = labelled("Avery Example", in: app)
        XCTAssertTrue(avery.waitForExistence(timeout: 8))
        avery.tap()
        let buy = element("buy-sessions", in: app)
        XCTAssertTrue(buy.waitForExistence(timeout: 8))
        buy.tap()
        let save = element("save-purchase", in: app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 10), app.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
    }

    @MainActor
    private func purchaseReceipts(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "purchase-receipt-"))
    }

    @MainActor
    private func openPurchaseDeletion(in app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.navigationBars["Purchase Details"].waitForExistence(timeout: 8), app.debugDescription)
        let delete = element("delete-purchase", in: app)
        for _ in 0..<3 where !delete.isHittable { app.swipeUp() }
        XCTAssertTrue(delete.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        delete.tap()
        let confirmation = app.alerts["Delete purchase?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8), app.debugDescription)
        return confirmation
    }

    @MainActor
    private func assertNoTimeZoneLabel(in app: XCUIApplication) {
        XCTAssertFalse(app.staticTexts["calendar.practice-time"].exists, app.debugDescription)
        let namedZone = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Times in ")).firstMatch
        XCTAssertFalse(namedZone.exists, app.debugDescription)
    }

    @MainActor
    private func keepScreenshot(_ app: XCUIApplication, named title: String) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = title
        capture.lifetime = .keepAlways
        add(capture)
    }

    @MainActor
    private func launchSamplePractice(priced: Bool = false, groupFinances: Bool = false, clientFiles: Bool = false,
                                      atLargestText: Bool = false,
                                      minute: Int? = nil, deviceTimeZoneID: String? = nil, boundaryDate: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--fake-practice",
            "--verification-workspace", UUID().uuidString,
            "--verification-date", boundaryDate ?? "2026-12-03",
        ]
        if boundaryDate != nil { app.launchArguments.append("--verification-calendar-boundaries") }
        if priced { app.launchArguments.append("--verification-pricing") }
        if groupFinances { app.launchArguments.append("--verification-group-finances") }
        if clientFiles { app.launchArguments.append("--verification-client-files") }
        if atLargestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                                    "-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"]
        }
        if let minute { app.launchArguments += ["--verification-minute", String(minute)] }
        if let deviceTimeZoneID { app.launchEnvironment["TZ"] = deviceTimeZoneID }
        if app.state != .notRunning { app.terminate() }
        app.launch()
        return app
    }

    @MainActor
    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func openDayScheduleActions(in app: XCUIApplication, identifier: String = "day.schedule-actions") {
        let actions = element(identifier, in: app)
        if actions.exists, actions.isHittable {
            actions.tap()
            return
        }
        let more = app.buttons["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), app.debugDescription)
        more.tap()
        let menu = actions.exists ? actions : labelled("Calendar actions", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 5), app.debugDescription)
        menu.tap()
    }

    @MainActor
    private func goBack(from current: String, to previous: String, in app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars[current].waitForExistence(timeout: 5), app.debugDescription)
        let back = app.buttons["calendar.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), app.debugDescription)
        back.tap()
        XCTAssertTrue(app.navigationBars[previous].waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func visits(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.visit."))
    }

    @MainActor
    private func bookingOption(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "booking.option.", name))
            .firstMatch
    }

    @MainActor
    private func chooseClient(_ name: String, in app: XCUIApplication) {
        let picker = element("booking.client", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let options = app.buttons.matching(NSPredicate(format: "label == %@", name))
        XCTAssertTrue(options.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        guard let option = options.allElementsBoundByIndex.last(where: \.isHittable) else {
            XCTFail("Couldn’t find the visible booking option for \(name). \(app.debugDescription)")
            return
        }
        option.tap()
    }

    @MainActor
    private func openWorkspacePage(_ name: String, in app: XCUIApplication) {
        let menu = app.buttons["workspace-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), app.debugDescription)
        // The Simulator can report the Menu button as non-hittable while it is visible.
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let destination = app.buttons[name]
        XCTAssertTrue(destination.waitForExistence(timeout: 5), app.debugDescription)
        destination.tap()
    }

    @MainActor
    private func labelled(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch
    }
}

extension PhoneBookingTests {
    @MainActor
    func testBuySessionsNumericFieldsAtStandardText() {
        checkBuySessionsNumberFields(largest: false)
    }

    @MainActor
    func testBuySessionsNumericFieldsAtLargestText() {
        checkBuySessionsNumberFields(largest: true)
    }

    @MainActor
    func testPaymentPurchaseNumericFieldsAtStandardText() {
        checkPaymentPurchaseNumberFields(largest: false)
    }

    @MainActor
    func testPaymentPurchaseNumericFieldsAtLargestText() {
        checkPaymentPurchaseNumberFields(largest: true)
    }

    @MainActor
    private func checkBuySessionsNumberFields(largest: Bool) {
        let app = launchPurchaseLabelPractice(largest: largest)
        let size = largest ? "Accessibility XXXL" : "Standard"
        openWorkspacePage("Clients", in: app)
        let avery = labelled("Avery Example", in: app)
        XCTAssertTrue(avery.waitForExistence(timeout: 8), app.debugDescription)
        avery.tap()
        revealPurchaseControl(element("buy-sessions", in: app), in: app).tap()
        XCTAssertTrue(app.navigationBars["Buy Sessions"].waitForExistence(timeout: 8), app.debugDescription)

        let count = checkPurchaseNumber("purchase-session-count", label: "Sessions", value: "1", in: app)
        keepScreenshot(app, named: "\(size) Buy Sessions quantity")
        let price = checkPurchaseNumber("purchase-session-price", label: "Price per session (CAD)", value: "60.00", in: app)
        keepScreenshot(app, named: "\(size) Buy Sessions price")
        _ = checkPurchaseNumber("purchase-discount-percentage", label: "Discount (%)", value: "0", in: app)
        _ = checkPurchaseNumber("purchase-discount-amount", label: "Discount amount (CAD)", value: "0.00", in: app)
        keepScreenshot(app, named: "\(size) Buy Sessions discounts")

        revealPurchaseControl(count, in: app, towardStart: true).tap()
        count.typeText("2")
        XCTAssertEqual(count.label, "Sessions")
        XCTAssertEqual(count.value as? String, "2", app.debugDescription)
        revealPurchaseControl(price, in: app).tap()
        let keypad = app.keyboards.firstMatch
        XCTAssertTrue(keypad.waitForExistence(timeout: 5))
        for key in ["5", "1", ".", "2", "5"] { keypad.keys[key].tap() }
        XCTAssertEqual(price.value as? String, "51.25", app.debugDescription)
        let subtotal = labelled("Subtotal, CA$102.50", in: app)
        XCTAssertTrue(revealPurchaseControl(subtotal, in: app).exists)
    }

    @MainActor
    private func checkPaymentPurchaseNumberFields(largest: Bool) {
        let app = launchPurchaseLabelPractice(largest: largest)
        let size = largest ? "Accessibility XXXL" : "Standard"
        revealPurchaseControl(element("day.open.540", in: app), in: app).tap()
        revealPurchaseControl(element("booking.client", in: app), in: app).tap()
        revealPurchaseControl(labelled("Avery Example", in: app), in: app).tap()
        let bookingSave = app.buttons["booking.save"]
        XCTAssertTrue(bookingSave.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        bookingSave.tap()
        let actions = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "visit-actions-")).firstMatch
        revealPurchaseControl(actions, in: app).tap()
        labelled("Attendance…", in: app).tap()
        revealPurchaseControl(element("attendance.outcome", in: app), in: app).tap()
        labelled("Attended", in: app).tap()
        let saveAttendance = element("save-attendance", in: app)
        XCTAssertTrue(saveAttendance.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)
        saveAttendance.tap()
        XCTAssertTrue(saveAttendance.waitForNonExistence(timeout: 8), app.debugDescription)

        revealPurchaseControl(actions, in: app).tap()
        labelled("Review Payment…", in: app).tap()
        revealPurchaseControl(labelled("Record Purchase for Avery Example", in: app), in: app).tap()
        let title = largest ? app.staticTexts["record-payment-purchase-title"] : app.navigationBars["Record Purchase"]
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        _ = checkPurchaseNumber("payment-purchase-sessions", label: "Sessions", value: "1", in: app)
        keepScreenshot(app, named: "\(size) Record Purchase quantity")
        let price = checkPurchaseNumber("payment-purchase-price", label: "Override session price (CAD)", value: "", in: app)
        keepScreenshot(app, named: "\(size) Record Purchase empty override")
        price.tap()
        price.typeText("55")
        XCTAssertEqual(price.label, "Override session price (CAD)")
        XCTAssertEqual(price.value as? String, "55")
        let discount = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Discount")).firstMatch
        revealPurchaseControl(discount, in: app).tap()
        labelled("Percentage", in: app).tap()
        let field = checkPurchaseNumber("payment-purchase-discount", label: "Discount (%)", value: "", in: app)
        keepScreenshot(app, named: "\(size) Record Purchase discount")
        field.tap()
        field.typeText("10")
        XCTAssertEqual(field.label, "Discount (%)")
        XCTAssertEqual(field.value as? String, "10")
        let record = revealPurchaseControl(element("save-payment-purchase", in: app), in: app, towardStart: true)
        XCTAssertTrue(record.isEnabled, app.debugDescription)
        record.tap()
        XCTAssertTrue(record.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Review Payment"].waitForNonExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func launchPurchaseLabelPractice(largest: Bool) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--fake-practice", "--verification-workspace", UUID().uuidString,
            "--verification-date", "2026-12-03", "--verification-pricing",
            "-UIPreferredContentSizeCategoryName",
            largest ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
            "-AppleLanguages", "(en-US)", "-AppleLocale", "en_US",
        ]
        app.launch()
        return app
    }

    @MainActor
    @discardableResult
    private func checkPurchaseNumber(_ id: String, label: String, value: String, in app: XCUIApplication) -> XCUIElement {
        let field = revealPurchaseControl(app.textFields[id], in: app)
        XCTAssertEqual(field.label, label, app.debugDescription)
        XCTAssertEqual(field.value as? String ?? "", value, app.debugDescription)
        return field
    }

    @MainActor
    @discardableResult
    private func revealPurchaseControl(_ control: XCUIElement, in app: XCUIApplication,
                                       towardStart: Bool = false) -> XCUIElement {
        if control.exists && control.isHittable { return control }
        let list = app.collectionViews.firstMatch
        let scroll = list.exists ? list : app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 8), app.debugDescription)
        for _ in 0..<12 {
            if control.exists && control.isHittable { return control }
            let frame = scroll.frame
            let keyboard = app.keyboards.firstMatch
            let visibleBottom = keyboard.exists ? min(frame.maxY, keyboard.frame.minY) : frame.maxY
            let visibleFraction = (visibleBottom - frame.minY) / frame.height
            let upper = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: visibleFraction * 0.38))
            let lower = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: visibleFraction * 0.82))
            (towardStart ? upper : lower).press(forDuration: 0.1, thenDragTo: towardStart ? lower : upper,
                                               withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(control.exists && control.isHittable, app.debugDescription)
        return control
    }
}

extension PhoneBookingTests {
    @MainActor
    func testReleasedPrepaidVisitExplainsWhyPaymentIsOnHold() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--review-development-direct-prepaid-session", UUID().uuidString]
        if app.state != .notRunning { app.terminate() }
        app.launch()
        let day = app.collectionViews.firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 12), app.debugDescription)
        prepaidFixtureDayAction("Taylor Example", in: app, day: day).tap()
        let review = app.buttons["review-prepaid-session"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        review.tap()
        let first = prepaidFixtureChoice("9:00", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 8), app.debugDescription)
        first.tap()
        let save = app.buttons["save-prepaid-session-choice"]
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), app.debugDescription)
        let unpaid = visits(in: app).matching(NSPredicate(format: "label CONTAINS %@", "Needs Payment")).firstMatch
        XCTAssertTrue(unpaid.waitForExistence(timeout: 8), app.debugDescription)
        let id = String(unpaid.identifier.dropFirst("day.visit.".count))
        element("visit-actions-\(id)", in: app).tap()
        labelled("Review Payment…", in: app).tap()
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "can’t apply a session")).firstMatch
        XCTAssertTrue(explanation.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(labelled("Record Purchase for Taylor Example", in: app).exists)
        XCTAssertFalse(element("apply-prepaid-session", in: app).exists)
    }

    @MainActor
    func testPrepaidConflictChoiceInDayAtStandardText() {
        checkPrepaidConflictChoice(largest: false)
    }

    @MainActor
    func testPrepaidConflictChoiceInDayAtLargestText() {
        checkPrepaidConflictChoice(largest: true)
    }

    @MainActor
    private func checkPrepaidConflictChoice(largest: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication()
        let workspace = UUID().uuidString
        let size = largest ? "Accessibility XXXL" : "Standard"
        let chosenName = largest ? "Robin Example" : "Morgan Example"
        let releasedName = largest ? "Morgan Example" : "Robin Example"
        print("FAKE_PREPAID_REVIEW_WORKSPACE \(workspace) KEEP \(chosenName)")
        app.launchArguments = [
            "--review-development-prepaid-session", workspace,
            "-UIPreferredContentSizeCategoryName",
            largest ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
            "-AppleLanguages", "(en-US)", "-AppleLocale", "en_US",
        ]
        app.launch()
        let day = app.collectionViews.firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 12), app.debugDescription)
        let chosenAction = prepaidFixtureDayAction(chosenName, in: app, day: day)
        chosenAction.tap()
        let review = app.buttons["review-prepaid-session"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        review.tap()

        let title = app.staticTexts["Review Prepaid Session"]
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        let sheet = app.scrollViews["prepaid-session-choices"]
        let close = app.buttons["close-prepaid-session-choice"]
        let save = app.buttons["save-prepaid-session-choice"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(close.isHittable && save.isHittable, app.debugDescription)
        XCTAssertFalse(save.isEnabled, app.debugDescription)

        let morgan = prepaidFixtureChoice("Morgan Example", in: app)
        let robin = prepaidFixtureChoice("Robin Example", in: app)
        for (choice, details) in [(morgan, ["9:00", "10:00", "Recorded as booked"]),
                                  (robin, ["11:00", "12:00", "11:15", "12:05", "Actual visit"])] {
            XCTAssertTrue(choice.waitForExistence(timeout: 8), app.debugDescription)
            let label = choice.label
            for part in ["Booked", "Attended"] + details {
                XCTAssertTrue(label.contains(part), label)
            }
        }

        let winner = largest ? robin : morgan
        let released = largest ? morgan : robin
        revealPrepaidFixtureControl(winner, in: sheet, app: app)
        winner.tap()
        XCTAssertTrue(winner.isSelected, app.debugDescription)
        XCTAssertTrue(winner.label.contains("Keeps the prepaid session"), winner.label)
        XCTAssertTrue(released.label.contains("Needs separate payment"), released.label)
        XCTAssertTrue(close.isHittable && save.isHittable && save.isEnabled, app.debugDescription)
        XCTAssertLessThanOrEqual(sheet.frame.maxY, save.frame.minY + 1)
        keepScreenshot(app, named: "\(size) Prepaid session with selected visit")
        save.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 8), app.debugDescription)

        let otherAction = prepaidFixtureDayAction(releasedName, in: app, day: day, towardStart: largest)
        otherAction.tap()
        let payment = labelled("Review Payment…", in: app)
        XCTAssertTrue(payment.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(review.exists, app.debugDescription)
        payment.tap()
        XCTAssertTrue(app.navigationBars["Review Payment"].waitForExistence(timeout: 8), app.debugDescription)
        let record = labelled("Record Purchase for \(releasedName)", in: app)
        revealPrepaidFixtureControl(record, in: app.collectionViews.firstMatch, app: app)
        XCTAssertTrue(record.isHittable, app.debugDescription)
        keepScreenshot(app, named: "\(size) Released visit payment review")
    }

    @MainActor
    private func prepaidFixtureDayAction(_ name: String, in app: XCUIApplication, day: XCUIElement,
                                         towardStart: Bool = false) -> XCUIElement {
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                       "visit-actions-", name)).firstMatch
        let headerBottom = app.buttons["day.next"].frame.maxY
        revealPrepaidFixtureControl(button, in: day, app: app, towardStart: towardStart, below: headerBottom)
        return button
    }

    @MainActor
    private func prepaidFixtureChoice(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "prepaid-session-choice-", name)).firstMatch
    }

    @MainActor
    private func revealPrepaidFixtureControl(_ target: XCUIElement, in viewport: XCUIElement, app: XCUIApplication,
                                             towardStart: Bool = false, below headerBottom: CGFloat = 0) {
        func isReachable() -> Bool {
            target.exists && target.isHittable && target.frame.midY > headerBottom
        }
        for _ in 0..<10 {
            if isReachable() { return }
            let frame = viewport.frame
            let top = max(0, (headerBottom - frame.minY) / frame.height)
            let lower = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: top + (1 - top) * 0.85))
            let upper = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: top + (1 - top) * 0.24))
            (towardStart ? upper : lower).press(forDuration: 0.1, thenDragTo: towardStart ? lower : upper,
                                               withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(isReachable(), app.debugDescription)
    }
}

extension PhoneBookingTests {
    @MainActor
    private func openPricing(in app: XCUIApplication) {
        openWorkspacePage("Settings", in: app)
        labelled("Pricing", in: app).tap()
        XCTAssertTrue(element("pricing-maximum-people", in: app).waitForExistence(timeout: 8))
    }

    @MainActor
    private func revealPrice(_ field: XCUIElement, in app: XCUIApplication) {
        let bottom = app.buttons["sheet.back"].frame.minY
        if field.frame.maxY > bottom {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.8 * bottom / app.frame.height))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.4 * bottom / app.frame.height))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    @MainActor
    func testPricingRejectsOversizedGroupsAndWarnsBeforeRemovingRates() {
        let app = launchSamplePractice(priced: true)
        openPricing(in: app)
        let capacity = app.textFields["pricing-maximum-people"]
        let save = element("save-pricing", in: app)
        let plan = labelled("Example Rates", in: app)
        capacity.tap()
        capacity.typeText("500000")
        XCTAssertTrue(labelled("Enter a whole number from 1 to 100.", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(save.isEnabled)
        revealPurchaseControl(plan, in: app).tap()
        XCTAssertTrue(labelled("Set Maximum people in Pricing Settings.", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(app.textFields["pricing-rate-60-1"].exists)
        app.buttons["sheet.back"].tap()
        // Back can restore focus to Maximum people without selecting its contents again.
        app.textFields["pricing-new-duration"].tap()
        capacity.tap()
        capacity.typeText("2")
        XCTAssertEqual(capacity.value as? String, "2")
        XCTAssertTrue(labelled("Saving will remove prices for more than 2 people.", in: app).waitForExistence(timeout: 3))
        save.tap()
        XCTAssertTrue(element("pricing-saved", in: app).waitForExistence(timeout: 5))
        app.navigationBars["Pricing Settings"].buttons["Done"].tap()
        labelled("Pricing", in: app).tap()
        XCTAssertTrue(capacity.waitForExistence(timeout: 5))
        XCTAssertEqual(capacity.value as? String, "2")
        capacity.tap()
        capacity.typeText("3")
        revealPurchaseControl(plan, in: app).tap()
        XCTAssertTrue(app.textFields["pricing-rate-60-3"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["pricing-rate-60-3"].value as? String, "Enter price")
        XCTAssertEqual(app.textFields["pricing-rate-60-2"].value as? String, "90.00")
    }

    @MainActor
    func testPlanPricesByDurationAndGroupSize() {
        let app = launchSamplePractice(priced: true)
        openPricing(in: app)
        let duration = app.textFields["pricing-new-duration"]
        duration.tap()
        duration.typeText("45")
        element("pricing-add-duration", in: app).tap()
        let plan = labelled("Example Rates", in: app)
        revealPurchaseControl(plan, in: app).tap()
        let solo = app.textFields["pricing-rate-45-1"]
        let pair = app.textFields["pricing-rate-45-2"]
        let hour = app.textFields["pricing-rate-60-2"]
        XCTAssertTrue(solo.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(pair.label, "Total price for 45 min, 2 people in CAD")
        XCTAssertEqual(hour.value as? String, "90.00")
        keepScreenshot(app, named: "Prices by duration and group size")
        solo.tap()
        solo.typeText("45")
        revealPrice(pair, in: app)
        pair.tap()
        pair.typeText("0")
        let shortSession = app.buttons["pricing-duration-45"]
        shortSession.tap()
        XCTAssertTrue(pair.waitForNonExistence(timeout: 3))
        revealPrice(hour, in: app)
        hour.tap()
        hour.typeText("95")
        XCTAssertEqual(hour.value as? String, "95")
        app.buttons["sheet.back"].tap()
        element("save-pricing", in: app).tap()
        XCTAssertTrue(element("pricing-saved", in: app).waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["Pricing Settings"].buttons["Done"].tap()
        labelled("Pricing", in: app).tap()
        XCTAssertTrue(plan.waitForExistence(timeout: 5))
        plan.tap()
        XCTAssertTrue(solo.waitForExistence(timeout: 5))
        XCTAssertEqual(solo.value as? String, "45.00")
        XCTAssertEqual(pair.value as? String, "0.00")
        XCTAssertEqual(app.textFields["pricing-rate-45-3"].value as? String, "Enter price")
        XCTAssertEqual(hour.value as? String, "95.00")
        keepScreenshot(app, named: "Reopened prices")
    }

    @MainActor
    func testSoloPlanPriceAtLargestText() {
        let app = launchSamplePractice(priced: true, atLargestText: true)
        openPricing(in: app)
        let capacity = app.textFields["pricing-maximum-people"]
        // At this size the label and number occupy separate lines in one accessibility frame.
        capacity.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.83)).tap()
        capacity.typeText("1")
        revealPurchaseControl(labelled("Example Rates", in: app), in: app).tap()
        let solo = app.textFields["pricing-rate-60-1"]
        XCTAssertTrue(solo.waitForExistence(timeout: 5))
        revealPrice(solo, in: app)
        XCTAssertEqual(solo.label, "Total price for 60 min, 1 person in CAD")
        XCTAssertFalse(app.textFields["pricing-rate-60-2"].exists)
        keepScreenshot(app, named: "Solo price at largest text")
        solo.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.8)).tap()
        solo.typeText("65")
        XCTAssertEqual(solo.value as? String, "65")
    }
}
