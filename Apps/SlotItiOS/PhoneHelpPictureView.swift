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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
                    VStack(alignment: .leading, spacing: 0) {
                        Image(uiImage: picture.image)
                            .resizable()
                            .frame(width: imageSize.width * displayScale, height: imageSize.height * displayScale)
                            .accessibilityLabel(picture.description)
                            .accessibilityIdentifier("help.expandedPicture")
                            .gesture(MagnifyGesture()
                                .updating($magnification) { value, state, _ in state = value.magnification }
                                .onEnded { value in scale = clamped(scale * value.magnification) })
                            .padding(12)
                            .frame(minWidth: viewport.width, minHeight: scrollsCaption ? nil : viewport.height)
                        if scrollsCaption, let caption = picture.caption {
                            captionText(caption)
                                .frame(width: viewport.width, alignment: .leading)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if dynamicTypeSize.isAccessibilitySize {
                    HStack(spacing: 8) {
                        closeButton
                        Spacer(minLength: 8)
                        zoomButtons
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
                } else if let caption = picture.caption {
                    captionText(caption)
                        .background(.regularMaterial)
                }
            }
            .navigationTitle("Picture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !dynamicTypeSize.isAccessibilitySize {
                    ToolbarItem(placement: .cancellationAction) { closeButton }
                    ToolbarItemGroup(placement: .topBarTrailing) { zoomButtons }
                }
            }
        }
    }

    private var scrollsCaption: Bool { dynamicTypeSize.isAccessibilitySize && picture.caption != nil }

    private var closeButton: some View {
        Button { dismiss() } label: {
            if dynamicTypeSize.isAccessibilitySize {
                Label("Close", systemImage: "xmark").labelStyle(.iconOnly)
            } else {
                Text("Close")
            }
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("help.closePicture")
    }

    private var zoomButtons: some View {
        Group {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { scale = clamped(scale / 1.5) }
                .disabled(scale <= 1)
            Button("Zoom In", systemImage: "plus.magnifyingglass") { scale = clamped(scale * 1.5) }
                .disabled(scale >= 4)
        }
    }

    private func captionText(_ caption: String) -> some View {
        Text(caption)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
    }

    private func clamped(_ scale: CGFloat) -> CGFloat { min(4, max(1, scale)) }
}
