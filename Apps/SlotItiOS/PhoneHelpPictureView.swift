import SwiftUI
import UIKit

struct PhoneHelpPicture: Identifiable {
    let id: String
    let image: UIImage
    let description: String
    let caption: String?
}

struct PhoneHelpPictureView: View {
    let picture: PhoneHelpPicture

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let viewport = geometry.size
                let imageSize = picture.image.size
                let fit = min(max(1, viewport.width - 24) / max(1, imageSize.width),
                              max(1, viewport.height - 24) / max(1, imageSize.height))
                let displayScale = fit * clamped(scale * magnification)
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: picture.image)
                        .resizable()
                        .frame(width: imageSize.width * displayScale, height: imageSize.height * displayScale)
                        .accessibilityLabel(picture.description)
                        .accessibilityIdentifier("help.expandedPicture")
                        .gesture(MagnifyGesture()
                            .updating($magnification) { value, state, _ in state = value.magnification }
                            .onEnded { value in scale = clamped(scale * value.magnification) })
                        .padding(12)
                        .frame(minWidth: viewport.width, minHeight: viewport.height)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let caption = picture.caption {
                    Text(caption)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(.regularMaterial)
                }
            }
            .navigationTitle("Picture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("help.closePicture")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") { scale = clamped(scale / 1.5) }
                        .disabled(scale <= 1)
                    Button("Zoom In", systemImage: "plus.magnifyingglass") { scale = clamped(scale * 1.5) }
                        .disabled(scale >= 4)
                }
            }
        }
    }

    private func clamped(_ scale: CGFloat) -> CGFloat { min(4, max(1, scale)) }
}
