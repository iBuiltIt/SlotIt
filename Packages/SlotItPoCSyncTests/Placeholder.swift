import SlotItPoCSync
import XCTest

final class PlaceholderSyncTests: XCTestCase {
    func testPackageLinks() {
        XCTAssertEqual(SyncModuleMarker.name, "SlotItPoCSync")
    }
}
