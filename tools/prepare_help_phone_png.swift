import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Capture: String {
    case screen, sheet, device
}

enum CleanupError: Error {
    case unreadable, missingOutline, cannotWrite
}

func prepare(_ source: URL, _ destination: URL, as capture: Capture) throws {
    guard let sourceImage = CGImageSourceCreateWithURL(source as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(sourceImage, 0, nil),
          let color = CGColorSpace(name: CGColorSpace.sRGB) else {
        throw CleanupError.unreadable
    }
    let width = image.width
    let height = image.height
    guard width >= 40, height >= 40,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 4 * width, space: color,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let data = context.data else {
        throw CleanupError.unreadable
    }
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = data.assumingMemoryBound(to: UInt8.self)

    // Trace the foreground against the dimmed backdrop of a light sheet or the
    // black surround of a light device capture. Keep the device notch intact.
    func isForeground(_ x: Int, _ y: Int) -> Bool {
        let pixel = (y * width + x) * 4
        return bytes[pixel] >= 224 && bytes[pixel + 1] >= 224 && bytes[pixel + 2] >= 224
            && bytes[pixel + 3] >= 240
    }

    func edge(at row: Int, fromRight: Bool) -> Int? {
        let right = width - 1
        for offset in 0..<(width / 3) {
            let x = fromRight ? right - offset : offset
            let step = fromRight ? -1 : 1
            if isForeground(x, row), isForeground(x + step, row), isForeground(x + step * 2, row) {
                return offset
            }
        }
        return nil
    }

    func isTopOfSheet(_ row: Int) -> Bool {
        let samples = (2...7).map { isForeground(width * $0 / 10, row) }
        return samples.filter { $0 }.count >= 3
    }

    let half = height / 2
    let side: (Int, Int)
    let top: Int
    if capture == .screen {
        side = (0, 0)
        top = 0
    } else {
        guard let left = edge(at: half, fromRight: false),
              let right = edge(at: half, fromRight: true),
              left < width / 16, right < width / 16 else { throw CleanupError.missingOutline }
        side = (left, right)
        switch capture {
        case .sheet:
            let stableRows = max(3, height / 125)
            guard let first = (0..<(height / 10)).first(where: { row in
                (row..<(row + stableRows)).allSatisfy(isTopOfSheet)
            }) else {
                throw CleanupError.missingOutline
            }
            top = first
        case .device:
            top = 0
        case .screen:
            preconditionFailure()
        }
    }

    // Crop the straight sides to the content. Preserve the captured curvature
    // where one exists, with a small radius at the cut end of an app viewport.
    let outputWidth = width - side.0 - side.1
    let traceDepth = width / 6
    let viewportRadius = Double(outputWidth) * 0.055
    let minimumSheetRadius = Double(outputWidth) * 0.012
    func roundInset(distance: Int, radius: Double) -> Double {
        let dy = max(0, radius - Double(distance) - 0.5)
        return radius - sqrt(radius * radius - dy * dy)
    }

    let bounds: [(Double, Double)] = (0..<height).map { row in
        let bottom = height - 1 - row
        if row < top { return (Double(width), Double(width)) }
        if capture == .screen {
            let inset = roundInset(distance: min(row, bottom), radius: viewportRadius)
            return (inset, inset)
        }
        if row - top < traceDepth || (capture == .device && bottom < traceDepth) {
            let inset = capture == .sheet ? roundInset(distance: row - top, radius: minimumSheetRadius) : 0
            return (max(Double(side.0) + inset, Double(edge(at: row, fromRight: false) ?? width)),
                    max(Double(side.1) + inset, Double(edge(at: row, fromRight: true) ?? width)))
        }
        let inset = capture == .sheet ? roundInset(distance: bottom, radius: viewportRadius) : 0
        return (Double(side.0) + inset, Double(side.1) + inset)
    }

    for row in top..<height {
        let (left, right) = bounds[row]
        for x in side.0..<(width - side.1) {
            let coverage = min(1, min(Double(x + 1) - left, Double(width - x) - right))
            guard coverage < 1 else { continue }
            let pixel = (row * width + x) * 4
            let alpha = max(0, coverage)
            for component in 0...3 {
                bytes[pixel + component] = UInt8((Double(bytes[pixel + component]) * alpha).rounded())
            }
        }
    }

    guard let masked = context.makeImage(),
          let cropped = masked.cropping(to: CGRect(x: side.0, y: top, width: outputWidth, height: height - top)),
          let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CleanupError.cannotWrite }
    CGImageDestinationAddImage(output, cropped, nil)
    guard CGImageDestinationFinalize(output) else { throw CleanupError.cannotWrite }
}

let args = CommandLine.arguments
guard args.count == 4, let capture = Capture(rawValue: args[1]) else {
    FileHandle.standardError.write(Data("Usage: swift prepare_help_phone_png.swift screen|sheet|device input.png output.png\n".utf8))
    exit(2)
}
let input = URL(filePath: args[2]).standardizedFileURL
let output = URL(filePath: args[3]).standardizedFileURL
guard input != output else {
    FileHandle.standardError.write(Data("Stage the output separately from the original screenshot.\n".utf8))
    exit(2)
}
do {
    try prepare(input, output, as: capture)
} catch {
    FileHandle.standardError.write(Data("Could not prepare \(input.lastPathComponent): \(error)\n".utf8))
    exit(1)
}
