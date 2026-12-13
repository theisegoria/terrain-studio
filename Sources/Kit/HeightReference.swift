import Foundation

/// Position of sample (0,0) and elevation of local Y=0, all in metres.
/// Coordinates remain in the caller's projected metre frame.
public struct GridReference: Codable, Sendable, Equatable {
    public var eastingM: Double
    public var northingM: Double
    public var datumM: Double
    public init(eastingM: Double = 0, northingM: Double = 0, datumM: Double = 0) {
        self.eastingM = eastingM
        self.northingM = northingM
        self.datumM = datumM
    }

    func validate() throws {
        guard abs(eastingM) <= 1e9, abs(northingM) <= 1e9, abs(datumM) <= 1e6 else {
            throw StudioError("Check the reference easting, northing and elevation in metres.")
        }
    }

    public func coordinate(x: Int, z: Int, heightCM: UInt16) -> SIMD3<Double> {
        SIMD3(eastingM+Double(x),datumM+Double(heightCM)/100,northingM-Double(z))
    }
}

extension Project {
    public var usesCentimetres: Bool { inputName?.lowercased().hasSuffix(".u16") == true }

    func validateHeightInput() throws {
        if usesCentimetres {
            guard let power = Int(exactly:self["power"]), (6...11).contains(power),
                  input?.count == 2*((1<<power)+1)*((1<<power)+1) else {
                throw StudioError("Keep the native resolution of a centimetre map. Import a new height.u16 to change it.")
            }
        }
        if let gridReference {
            guard usesCentimetres else { throw StudioError("A grid reference needs a centimetre height source.") }
            try gridReference.validate()
        }
    }
}

extension Engine {
    static func heightCommand(_ args: [String]) throws -> String {
        guard [4,6].contains(args.count), args[args.count-2] == "--out",
              args[1].lowercased().hasSuffix(".u16"), let output = args.last,
              output.lowercased().hasSuffix("."+Studio.projectExtension) else { throw StudioError(help) }
        let url = URL(fileURLWithPath:args[1])
        var p = try importing(Data(contentsOf:url),named:url.lastPathComponent,into:Project())
        if args.count == 6 {
            let fields = args[3].split(separator:",",omittingEmptySubsequences:false)
            guard args[2] == "--origin-m", fields.count == 3, let e = Double(fields[0]),
                  let n = Double(fields[1]), let h = Double(fields[2]) else { throw StudioError(help) }
            p.gridReference = GridReference(eastingM:e,northingM:n,datumM:h)
        }
        try p.encoded().write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        return "Saved \((1<<Int(p["power"]))+1)² centimetre heights at one metre spacing."
    }
}
