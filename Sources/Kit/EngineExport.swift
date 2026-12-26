import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes the ground as a 16-bit heightmap and 8-bit weight maps, with the scale beside them.
/// The files are plain PNG and raw samples. Caves, scatter and water need the terrain folder instead.
public enum EngineExport {
    public static let usage = "export-maps <project> --out <new folder>"

    /// The weight rises from 0 to full between two values of one measurement.
    struct Layer {
        let name: String, source: String, unit: String, from: Double, to: Double
        func cover(_ value: Double) -> Double { min(1,max(0,(value - from) / (to - from))) }
    }

    /// In order. Each layer covers part of what the ones before it left, and the ground takes the rest.
    static let layers = [
        Layer(name:"cliff",source:"slope",unit:"degrees",from:32,to:42),
        Layer(name:"channel",source:"flow",unit:"riverThresholds",from:0.5,to:1),
        Layer(name:"wet",source:"wetness",unit:"of255",from:25,to:128),
        Layer(name:"sediment",source:"sediment",unit:"meters",from:0.1,to:0.5),
        Layer(name:"high",source:"height",unit:"ofRange",from:0.7,to:0.85)
    ]
    static let ground = "ground"
    static func file(_ layer: String) -> String { "weight_\(layer).png" }
    static func owns(_ path: String) -> Bool {
        ["manifest.json","height.png","height.r16"].contains(path) || (layers.map(\.name) + [ground]).map(file).contains(path)
    }

    private struct MapHeader: Decodable {
        struct Height: Decodable { let png, raw: String }
        struct Weight: Decodable { let file: String }
        let format: String
        let version, samplesPerSide: Int
        let height: Height
        let weights: [Weight]
    }

    private static func exportedPaths(in data: Data) -> Set<String>? {
        guard let header = try? JSONDecoder().decode(MapHeader.self, from: data),
              header.format == "terrain-maps", header.version == 1, (2...4097).contains(header.samplesPerSide),
              header.height.png == "height.png", header.height.raw == "height.r16",
              header.weights.map(\.file) == (layers.map(\.name) + [ground]).map(file) else { return nil }
        return Set(["manifest.json",header.height.png,header.height.raw] + header.weights.map(\.file))
    }

    /// Spreads the terrain's own height range over all 65,536 steps. A flat map keeps a range of one metre.
    struct Scale: Equatable {
        let low: Int, span: Int
        init(_ height: [UInt16]) {
            low = Int(height.min() ?? 0)
            span = max(100,Int(height.max() ?? 0) - low)
        }
        /// Recover the integer scale used to write height.r16. A nearly flat
        /// map can have a nominal upper bound up to 1 m above its lowest point.
        init?(minimumMeters: Double, maximumMeters: Double, metersPerStep: Double) {
            guard let base = Int(exactly: (minimumMeters * 100).rounded()), (0...65535).contains(base),
                  let top = Int(exactly: (maximumMeters * 100).rounded()),
                  (base + 100...max(65535,base + 100)).contains(top) else { return nil }
            low = base
            span = top - base
            guard abs(self.minimumMeters - minimumMeters) < 1e-9,
                  abs(self.maximumMeters - maximumMeters) < 1e-9,
                  abs(self.metersPerStep - metersPerStep) < 1e-14 else { return nil }
        }
        func step(_ centimetres: UInt16) -> UInt16 { UInt16(((Int(centimetres) - low) * 65535 + span / 2) / span) }
        /// One encoded step is at most one centimetre, so rounding the inverse
        /// recovers the original sample. Reject codes this scale cannot produce.
        func centimetres(_ sample: UInt16) -> UInt16? {
            let cm = low + (Int(sample) * span + 32767) / 65535
            guard let height = UInt16(exactly: cm), step(height) == sample else { return nil }
            return height
        }
        var minimumMeters: Double { Double(low) / 100 }
        var maximumMeters: Double { Double(low + span) / 100 }
        var metersPerStep: Double { Double(span) / 100 / 65535 }
    }

    /// One map per layer, then the ground. The weights of a sample always add up to 255.
    static func weights(height: [UInt16], sediment: [UInt16], wetness: [UInt8], flow: [UInt32], threshold: UInt32,
                        side n: Int) -> [[UInt8]] {
        let scale = Scale(height)
        var maps = [[UInt8]](repeating:[UInt8](repeating:0,count:height.count),count:layers.count + 1)
        for z in 0..<n {
            for x in 0..<n {
                let i = z * n + x, left = max(0,x - 1), right = min(n - 1,x + 1), up = max(0,z - 1), down = min(n - 1,z + 1)
                let across = (Double(height[z * n + right]) - Double(height[z * n + left])) / Double(right - left)
                let along = (Double(height[down * n + x]) - Double(height[up * n + x])) / Double(down - up)
                let values = [atan((across * across + along * along).squareRoot() / 100) * 180 / .pi,
                              Double(flow[i]) / Double(max(1,threshold)),Double(wetness[i]),Double(sediment[i]) / 100,
                              Double(Int(height[i]) - scale.low) / Double(scale.span)]
                var left255 = 255
                for (k,layer) in layers.enumerated() {
                    let part = Int((layer.cover(values[k]) * Double(left255)).rounded())
                    maps[k][i] = UInt8(part)
                    left255 -= part
                }
                maps[layers.count][i] = UInt8(left255)
            }
        }
        return maps
    }

    /// One gray channel, 8 or 16 bits deep, without a color profile that a reader might apply.
    static func png<T: FixedWidthInteger & UnsignedInteger>(_ samples: [T], side: Int) throws -> Data {
        let bytes = T.bitWidth / 8, output = NSMutableData()
        let order = bytes == 2 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        guard samples.count == side * side,
              let provider = CGDataProvider(data:TerrainWriter.binary(samples) as CFData),
              let image = CGImage(width:side,height:side,bitsPerComponent:T.bitWidth,bitsPerPixel:T.bitWidth,bytesPerRow:side * bytes,
                                  space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue | order),
                                  provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent),
              let destination = CGImageDestinationCreateWithData(output,UTType.png.identifier as CFString,1,nil) else {
            throw StudioError("Could not write the PNG map.")
        }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination) else { throw StudioError("Could not write the PNG map.") }
        return output as Data
    }

    static func write(_ t: Landscape, omitting: [String] = [], to url: URL, replacing: Bool = false) throws {
        try OutputSafety.write(to:url,replacing:replacing,owns:owns,previousFiles:exportedPaths) { folder in
            let scale = Scale(t.height), steps = t.height.map(scale.step)
            try png(steps,side:t.n).write(to:folder.appendingPathComponent("height.png"))
            try TerrainWriter.binary(steps).write(to:folder.appendingPathComponent("height.r16"))
            let maps = weights(height:t.height,sediment:t.sediment,wetness:t.wetness,flow:t.water.area,threshold:t.threshold,side:t.n)
            for (name,map) in zip(layers.map(\.name) + [ground],maps) {
                try png(map,side:t.n).write(to:folder.appendingPathComponent(file(name)))
            }
            var rules: [[String:Any]] = layers.map {
                ["name":$0.name,"file":file($0.name),"source":$0.source,"unit":$0.unit,"from":$0.from,"to":$0.to]
            }
            rules.append(["name":ground,"file":file(ground),"source":"remainder"])
            var manifest: [String:Any] = [
                "format":"terrain-maps","version":1,"samplesPerSide":t.n,"spacingMeters":1,"sizeMeters":t.n - 1,
                "height":["png":"height.png","raw":"height.r16","rawByteOrder":"little","bits":16,
                          "minimumMeters":scale.minimumMeters,"maximumMeters":scale.maximumMeters,"metersPerStep":scale.metersPerStep],
                "rows":"The first row is minimum Z. X increases along each row.",
                "weights":rules,"weightSum":255,"riverThresholdCells":Int(t.threshold),"notIncluded":omitting
            ]
            if let reference = t.gridReference {
                manifest["gridReference"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
            }
            try TerrainWriter.json(manifest,to:folder.appendingPathComponent("manifest.json"))
        }
    }

    public static func export(_ project: Project, to url: URL, replacing: Bool = false) throws {
        try project.validateVolume()
        var omitted = [String]()
        if project.volume?.active.isEmpty == false { omitted.append("volume") }
        if !project.activeScatter.isEmpty { omitted.append("scatter") }
        if project["waterEnabled"] == 1 { omitted.append("water") }
        try write(Landscape(project,size:project.samplesPerSide),omitting:omitted,to:url,replacing:replacing)
    }

    static func command(_ arguments: [String]) throws -> String {
        guard arguments.count == 4, arguments[2] == "--out" else { throw StudioError(verbatim:usage) }
        let project = try Project.read(Data(contentsOf:URL(fileURLWithPath:arguments[1]))), url = URL(fileURLWithPath:arguments[3])
        try export(project,to:url)
        return "Exported maps to \(url.lastPathComponent)."
    }
}
