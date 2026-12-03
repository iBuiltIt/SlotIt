import XCTest

final class PhoneBookingTests: XCTestCase {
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
        let bookingID = booked.identifier

        app.terminate()
        app.launch()

        XCTAssertTrue(element(bookingID, in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(visits(in: app).count, 1)
        XCTAssertFalse(opening.exists)
    }

    @MainActor
    func testClientHistoryRevealsTheSameVisitOnDay() {
        let app = launchSamplePractice()
        let opening = element("day.open.540", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10))
        app.buttons["day.next"].tap()
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        opening.tap()
        chooseClient("Avery Example", in: app)
        app.buttons["booking.save"].tap()

        let booked = visits(in: app).firstMatch
        XCTAssertTrue(booked.waitForExistence(timeout: 5))
        let id = String(booked.identifier.dropFirst("day.visit.".count))
        app.buttons["day.today"].tap()
        labelled("Clients", in: app).tap()
        labelled("Avery Example", in: app).tap()
        element("open-client-history", in: app).tap()
        element("session-log-filter", in: app).tap()
        labelled("Scheduled", in: app).tap()
        element("history-visit-\(id)", in: app).tap()

        XCTAssertTrue(element("day.visit.\(id)", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("day.visit.\(id)", in: app).isSelected)
        labelled("Clients", in: app).tap()
        XCTAssertTrue(element("history-visit-\(id)", in: app).exists)
    }

    @MainActor
    func testProfileDraftReturnsOnRelaunchAndSavesOnce() {
        let app = launchSamplePractice()
        XCTAssertTrue(element("day.open.540", in: app).waitForExistence(timeout: 10))
        labelled("Clients", in: app).tap()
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
        XCTAssertTrue(element("day.current-time", in: app).waitForExistence(timeout: 5))

        labelled("Year", in: app).tap()
        let december = element("calendar.year.month.12", in: app)
        for _ in 0..<3 where !december.isHittable { app.swipeUp() }
        XCTAssertTrue(december.waitForExistence(timeout: 5))
        december.tap()
        let third = element("calendar.month.day.2026-12-03", in: app)
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        third.tap()
        element("calendar.month.openDay", in: app).tap()
        XCTAssertTrue(element(visitID, in: app).waitForExistence(timeout: 5))

        let back = element("calendar.back", in: app)
        back.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(december.waitForExistence(timeout: 5))
    }

    @MainActor
    private func launchSamplePractice() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--fake-practice",
            "--verification-workspace", UUID().uuidString,
            "--verification-date", "2026-12-03",
        ]
        if app.state != .notRunning { app.terminate() }
        app.launch()
        return app
    }

    @MainActor
    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func visits(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "day.visit."))
    }

    @MainActor
    private func chooseClient(_ name: String, in app: XCUIApplication) {
        let picker = element("booking.client", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let client = labelled(name, in: app)
        XCTAssertTrue(client.waitForExistence(timeout: 5), app.debugDescription)
        client.tap()
    }

    @MainActor
    private func labelled(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch
    }
}
