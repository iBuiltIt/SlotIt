import XCTest

final class PhoneBookingTests: XCTestCase {
    @MainActor
    func testDayBookingSurvivesRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--fake-practice",
            "--verification-workspace", UUID().uuidString,
            "--verification-date", "2026-12-03",
        ]

        if app.state != .notRunning { app.terminate() }
        app.launch()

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
        let client = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(client.waitForExistence(timeout: 5), app.debugDescription)
        client.tap()
    }
}
