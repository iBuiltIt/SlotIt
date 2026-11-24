import SlotItPoCStore
import XCTest

final class PlaceholderStoreTests: XCTestCase {
    func testPackageLinks() {
        XCTAssertEqual(StoreModuleMarker.name, "SlotItPoCStore")
    }
}
