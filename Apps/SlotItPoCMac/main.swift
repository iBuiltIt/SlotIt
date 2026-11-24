import SwiftUI
import SlotItPoCHarness

@main
struct SlotItPoCMacApp: App {
    @State private var model = HarnessModel()

    var body: some Scene {
        WindowGroup("SlotIt proof of concept") {
            HarnessView(model: model)
        }
    }
}
