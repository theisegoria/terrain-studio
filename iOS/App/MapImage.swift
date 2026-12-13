import Foundation
import CoreGraphics
import ImageIO
import simd
import CompanionFormat

/// Small images drawn straight from grid values: the live coverage map, the
/// shaded height map, the depth overlay and the orthophoto.
enum MapImage {
    static func image(width: Int, height: Int, rgba: [UInt8]) -> CGImage? {
        guard rgba.count == width * height * 4, let provider = CGDataProvider(data: Data(rgba) as CFData) else {
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Low ground is green, high ground is pale. Holes are near black.
    static func ramp(_ t: Float) -> SIMD3<Float> {
        let low = SIMD3<Float>(0.20, 0.42, 0.22), middle = SIMD3<Float>(0.62, 0.56, 0.34)
        let high = SIMD3<Float>(0.93, 0.92, 0.88)
        return t < 0.5 ? low + (middle - low) * (t * 2) : middle + (high - middle) * (t * 2 - 1)
    }

    /// The live map: height colour where a cell has data, dimmer at low confidence.
    static func coverage(heights: [Float], coverage: [UInt8], side: Int) -> [UInt8] {
        var lowest = Float.infinity, highest = -Float.infinity
        for i in heights.indices where coverage[i] >= 2 {
            lowest = min(lowest, heights[i])
            highest = max(highest, heights[i])
        }
        let span = max(0.05, highest - lowest)
        var rgba = [UInt8](repeating: 255, count: side * side * 4)
        for i in 0..<side * side {
            var colour = SIMD3<Float>(0.09, 0.09, 0.10)
            if coverage[i] >= 2 { colour = ramp((heights[i] - lowest) / span) * (coverage[i] == 3 ? 1 : 0.7) }
            for channel in 0..<3 { rgba[i * 4 + channel] = UInt8(min(255, max(0, colour[channel] * 255))) }
        }
        return rgba
    }

    /// The finished map: height colour with light from the north-west, and
    /// filled cells tinted blue so interpolated ground is easy to tell apart.
    static func shaded(_ raster: ScanRaster) -> [UInt8] {
        let n = raster.side
        let lowest = raster.height.min() ?? 0, span = max(0.05, (raster.height.max() ?? 0) - lowest)
        var rgba = [UInt8](repeating: 255, count: n * n * 4)
        for row in 0..<n {
            for column in 0..<n {
                let i = row * n + column
                let west = raster.height[row * n + max(0, column - 1)], east = raster.height[row * n + min(n - 1, column + 1)]
                let north = raster.height[max(0, row - 1) * n + column], south = raster.height[min(n - 1, row + 1) * n + column]
                let cell = Float(raster.cellM)
                let normal = simd_normalize(SIMD3<Float>((west - east) / (2 * cell), 1, (north - south) / (2 * cell)))
                let light = max(0, simd_dot(normal, simd_normalize(SIMD3<Float>(-0.6, 0.7, -0.6))))
                var colour = ramp((raster.height[i] - lowest) / span) * (0.45 + 0.75 * light)
                if raster.coverage[i] == ScanRaster.Coverage.filled.rawValue {
                    colour = colour * 0.6 + SIMD3<Float>(0.25, 0.45, 0.85) * 0.4
                }
                for channel in 0..<3 { rgba[i * 4 + channel] = UInt8(min(255, max(0, colour[channel] * 255))) }
            }
        }
        return rgba
    }

    /// Depth as brightness (near is bright), tinted by confidence. Pixels with no reading are clear.
    static func depth(_ frame: DepthFrame) -> CGImage? {
        var rgba = [UInt8](repeating: 0, count: frame.width * frame.height * 4)
        for i in 0..<min(frame.depthMM.count, frame.width * frame.height) where frame.depthMM[i] > 0 {
            let near = 1 - min(1, Float(frame.depthMM[i]) / 5000)
            let tint: SIMD3<Float> = frame.confidence[i] >= 2 ? SIMD3(0.3, 0.9, 0.5)
                : (frame.confidence[i] == 1 ? SIMD3(0.95, 0.8, 0.3) : SIMD3(0.9, 0.3, 0.3))
            let alpha: Float = 0.75
            for channel in 0..<3 { rgba[i * 4 + channel] = UInt8(tint[channel] * (0.25 + 0.75 * near) * alpha * 255) }
            rgba[i * 4 + 3] = UInt8(alpha * 255)
        }
        return image(width: frame.width, height: frame.height, rgba: rgba)
    }

    static func rgba(fromRGB rgb: [UInt8]) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: rgb.count / 3 * 4)
        for i in 0..<rgb.count / 3 {
            rgba[i * 4] = rgb[i * 3]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        return rgba
    }

    /// Encode a square RGB raster as HEIC, or nil where the encoder is missing.
    static func heic(rgb: [UInt8], side: Int) -> Data? {
        guard rgb.count == side * side * 3, let image = image(width: side, height: side, rgba: rgba(fromRGB: rgb)) else {
            return nil
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
