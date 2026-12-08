import SlotItDomain
import SlotItStore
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

struct PaymentTrackingSetup: ViewModifier {
    let reader: PracticeReader
    var canWrite: () -> Bool = { true }
    let save: (Bool) throws -> Void
    @State private var choosing = false
    @State private var failed = false

    func body(content: Content) -> some View {
        content
            .task(id: canWrite()) {
                guard canWrite() else { return }
                if let needsSetup = try? await reader.read({ try $0.needsPaymentTrackingSetup() }), !Task.isCancelled {
                    choosing = needsSetup
                }
            }
            .sheet(isPresented: $choosing) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Do you charge for visits?")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("You can use SlotIt for scheduling, attendance, and history with or without payments. Change this anytime in Settings.")
                    Button("Use Without Payments") { choose(false) }
                        .buttonStyle(.borderedProminent)
                    Button("Track Payments") { choose(true) }
                        .buttonStyle(.bordered)
                    if failed { Text("Couldn’t save your choice. Try again.").foregroundStyle(.red) }
                }
                .padding(24)
                #if os(macOS)
                .frame(width: 380)
                #endif
                .interactiveDismissDisabled()
            }
    }

    private func choose(_ enabled: Bool) {
        do {
            try save(enabled)
            failed = false
            choosing = false
        } catch {
            failed = true
        }
    }
}
