import SlotItDomain
import SwiftUI

extension EnvironmentValues {
    @Entry var tracksPayments = true
}

struct PaymentTrackingToggle: View {
    let enabled: Bool
    var canWrite = true
    let save: (Bool) throws -> Void
    @State private var error: String?

    var body: some View {
        Toggle("Track payments", isOn: Binding(get: { enabled }, set: update))
            .disabled(!canWrite)
            .accessibilityIdentifier("track-payments")
            .alert("Couldn’t change payment tracking", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
    }

    private func update(_ enabled: Bool) {
        do { try save(enabled) }
        catch AttendanceError.billingTermsNeedReview {
            error = "Open Review Sync Issues to settle the billing settings, then try again."
        } catch {
            self.error = "Try again."
        }
    }
}
