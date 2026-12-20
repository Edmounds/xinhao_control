import AppKit
import CoreGraphics
import Foundation

public enum HeatmapColormap: String, CaseIterable, Identifiable, Sendable {
    case slateBlue = "蓝黑"
    case grayscale = "黑白"

    public var id: String { rawValue }

    /// Maps normalized value t in [0, 1] to (R, G, B) in 0...255
    public func rgb(for t: Double) -> (UInt8, UInt8, UInt8) {
        let clamped = min(max(t, 0.0), 1.0)
        switch self {
        case .grayscale:
            let v = UInt8((clamped * 255.0).rounded())
            return (v, v, v)
        case .slateBlue:
            return Self.interpolateStops(clamped, stops: Self.slateBlueStops)
        }
    }

    // Pure black -> deep navy -> Apple blue -> crisp ice white (zero green)
    private static let slateBlueStops: [(Double, Double, Double)] = [
        (0.05, 0.06, 0.08),
        (0.06, 0.14, 0.28),
        (0.04, 0.36, 0.72),
        (0.04, 0.52, 1.00),
        (0.45, 0.74, 1.00),
        (0.95, 0.97, 1.00)
    ]

    private static func interpolateStops(_ t: Double, stops: [(Double, Double, Double)]) -> (UInt8, UInt8, UInt8) {
        let scaled = t * Double(stops.count - 1)
        let idx = min(Int(scaled), stops.count - 2)
        let frac = scaled - Double(idx)
        let c0 = stops[idx]
        let c1 = stops[idx + 1]
        let r = c0.0 + (c1.0 - c0.0) * frac
        let g = c0.1 + (c1.1 - c0.1) * frac
        let b = c0.2 + (c1.2 - c0.2) * frac
        return (
            UInt8((r * 255.0).rounded()),
            UInt8((g * 255.0).rounded()),
            UInt8((b * 255.0).rounded())
        )
    }

    /// Renders a 2D UInt16 matrix [width x height] into a CGImage (row 0 at bottom).
    public func makeCGImage(values: [UInt16], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, values.count == width * height else { return nil }
        var minVal = UInt16.max
        var maxVal = UInt16.min
        for v in values {
            if v < minVal { minVal = v }
            if v > maxVal { maxVal = v }
        }
        let span = Double(maxVal) - Double(minVal)
        let denom = span > 0 ? span : 1.0

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            let srcRow = height - 1 - row
            let srcBase = srcRow * width
            let dstBase = row * width * 4
            for col in 0..<width {
                let raw = values[srcBase + col]
                let t = span > 0 ? (Double(raw) - Double(minVal)) / denom : 0.0
                let (r, g, b) = rgb(for: t)
                let p = dstBase + col * 4
                rgba[p] = r
                rgba[p + 1] = g
                rgba[p + 2] = b
                rgba[p + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    public static func savePNG(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "PandaSTMApp", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法生成 PNG"])
        }
        try data.write(to: url)
    }
}
