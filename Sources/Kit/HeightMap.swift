import Foundation

struct HeightMap {
    let n: Int
    let samples: [UInt16]

    init(bytes: Data, name: String) throws {
        let data = [UInt8](bytes)
        let exact = name.lowercased().hasSuffix(".u16")
        if name.lowercased().hasSuffix(".r16") || exact {
            let width = Int(sqrt(Double(data.count / 2)))
            if exact, ![65,129,257,513,1025,2049].contains(width) || width*width*2 != data.count {
                throw StudioError("Expected a square centimetre height.u16 map of 65, 129, 257, 513, 1025 or 2049 samples per side.")
            }
            guard (2...4097).contains(width), width * width * 2 == data.count else {
                throw StudioError("Expected a square little-endian R16 height map of 2–4097 samples per side.")
            }
            n = width
            samples = stride(from: 0, to: data.count, by: 2).map {
                UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8
            }
            return
        }
        var i = 0
        let whitespace: [UInt8] = [9, 10, 13, 32]
        func token() throws -> String {
            while i < data.count {
                if data[i] == 35 { while i < data.count && data[i] != 10 { i += 1 } }
                else if whitespace.contains(data[i]) { i += 1 }
                else { break }
            }
            let start = i
            while i < data.count && !whitespace.contains(data[i]) && data[i] != 35 { i += 1 }
            guard start < i, i - start <= 12 else { throw StudioError("Invalid PGM header or truncated samples.") }
            return String(decoding: data[start..<i], as: UTF8.self)
        }
        let kind = try token()
        guard kind == "P2" || kind == "P5",
              let width = Int(try token()), (2...4097).contains(width),
              Int(try token()) == width,
              let peak = Int(try token()), (1...65535).contains(peak) else {
            throw StudioError("Expected a square P2 or P5 grayscale PGM, 2–4097 samples per side.")
        }
        if kind == "P5" {
            guard i < data.count, whitespace.contains(data[i]) else { throw StudioError("Missing PGM separator.") }
            if data[i] == 13 && i + 1 < data.count && data[i + 1] == 10 { i += 1 }
            i += 1
            guard data.count - i == width * width * (peak > 255 ? 2 : 1) else {
                throw StudioError("Binary PGM raster size does not match its dimensions.")
            }
        }
        var values = [UInt16]()
        values.reserveCapacity(width * width)
        for _ in 0..<(width * width) {
            let sample: Int
            if kind == "P2" { sample = Int(try token()) ?? -1 }
            else if peak > 255 { sample = Int(data[i]) * 256 + Int(data[i + 1]); i += 2 }
            else { sample = Int(data[i]); i += 1 }
            guard (0...peak).contains(sample) else { throw StudioError("PGM sample exceeds its declared range.") }
            values.append(UInt16(sample * 65535 / peak))
        }
        n = width
        samples = values
    }

    func value(_ u: Double, _ v: Double) -> Double {
        let x = u * Double(n - 1), z = v * Double(n - 1)
        let i = min(n - 2, Int(x)), j = min(n - 2, Int(z))
        let tx = x - Double(i), tz = z - Double(j)
        func row(_ p: Int) -> Double {
            Double(samples[p]) * (1 - tx) + Double(samples[p + 1]) * tx
        }
        return (row(j * n + i) * (1 - tz) + row((j + 1) * n + i) * tz) / 65535
    }
}
