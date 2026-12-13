import Foundation
import simd

/// Bounded, world-anchored displacement. The integer lattice hash is independent
/// of Swift's randomised Hasher, brick traversal and the order of other layers.
public struct VolumeNoise: Codable, Equatable, Sendable {
    public let amplitudeM: Double
    public let wavelengthM: Double
    public let seed: UInt32

    public init(amplitudeM: Double, wavelengthM: Double, seed: UInt32) {
        self.amplitudeM = amplitudeM
        self.wavelengthM = wavelengthM
        self.seed = seed
    }

    func validate(cell: Double, radius: Double) throws {
        guard amplitudeM > 0, amplitudeM <= min(16, radius*0.5),
              (cell*2...256).contains(wavelengthM) else {
            throw StudioError("Noise amplitude must fit half the smallest radius or half extent, up to 16 m. Use a wavelength of two cells to 256 m.")
        }
    }

    private func value(_ x: Int, _ y: Int, _ z: Int) -> Double {
        var a = seed ^ (UInt32(truncatingIfNeeded:x) &* 0x9e3779b1)
        a ^= UInt32(truncatingIfNeeded:y) &* 0x85ebca77
        a ^= UInt32(truncatingIfNeeded:z) &* 0xc2b2ae3d
        a = (a ^ (a >> 16)) &* 0x7feb352d
        a = (a ^ (a >> 15)) &* 0x846ca68b
        a ^= a >> 16
        return Double(a) * (2 / Double(UInt32.max)) - 1
    }

    func displacement(_ position: SIMD3<Double>) -> Double {
        let q = position / wavelengthM
        let p = floor(q), t = q-p
        let x = Int(p.x), y = Int(p.y), z = Int(p.z)
        func ease(_ d: Double) -> Double { d*d*d*(d*(6*d-15)+10) }
        let u = ease(t.x), v = ease(t.y), w = ease(t.z)
        func blend(_ a: Double, _ b: Double, _ t: Double) -> Double { a+(b-a)*t }
        func row(_ i: Int, _ j: Int) -> Double { blend(value(x,i,j),value(x+1,i,j),u) }
        func slice(_ j: Int) -> Double { blend(row(y,j),row(y+1,j),v) }
        return amplitudeM * blend(slice(z),slice(z+1),w)
    }
}
