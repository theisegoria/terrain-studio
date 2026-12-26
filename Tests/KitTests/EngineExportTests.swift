import Foundation
import ImageIO
import Testing
@testable import StudioKit

/// Reads the samples as stored, with no color conversion.
private func samples(_ url: URL) throws -> (bits: Int, side: Int, values: [Int]) {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
    let bytes = [UInt8](try #require(image.dataProvider?.data) as Data), wide = image.bitsPerComponent == 16
    let little = image.byteOrderInfo == .order16Little
    #expect(image.bitsPerPixel == image.bitsPerComponent && image.width == image.height)
    var values = [Int]()
    for z in 0..<image.height {
        for x in 0..<image.width {
            let i = z * image.bytesPerRow + x * (wide ? 2 : 1)
            values.append(!wide ? Int(bytes[i]) : little ? Int(bytes[i]) | Int(bytes[i+1]) << 8 : Int(bytes[i]) << 8 | Int(bytes[i+1]))
        }
    }
    return (image.bitsPerComponent,image.width,values)
}

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    return url
}

@Test func heightmapReadsBackAsTheTerrainFolderHeights() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    var project = Project()
    project["power"] = 7
    let maps = work.appendingPathComponent("Maps"), bundle = work.appendingPathComponent("Ground.terrain")
    try EngineExport.export(project,to:maps)
    try Engine.export(project,to:bundle)
    let raster = [UInt8](try Data(contentsOf:bundle.appendingPathComponent("height.u16")))
    let heights = stride(from:0,to:raster.count,by:2).map { Int(raster[$0]) | Int(raster[$0+1]) << 8 }
    let manifest = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:maps.appendingPathComponent("manifest.json"))) as? [String:Any])
    let scale = try #require(manifest["height"] as? [String:Any])
    let low = try #require(scale["minimumMeters"] as? Double), step = try #require(scale["metersPerStep"] as? Double)
    let map = try samples(maps.appendingPathComponent("height.png"))
    #expect(map.bits == 16 && map.side == 129 && map.values.count == heights.count && manifest["samplesPerSide"] as? Int == 129)
    for (value,centimetres) in zip(map.values,heights) {
        #expect(abs(low + Double(value) * step - Double(centimetres) / 100) <= step)
    }
    #expect(map.values.min() == 0 && map.values.max() == 65535)
    let raw = [UInt8](try Data(contentsOf:maps.appendingPathComponent("height.r16")))
    #expect(stride(from:0,to:raw.count,by:2).map { Int(raw[$0]) | Int(raw[$0+1]) << 8 } == map.values)
}

@Test func weightsAddUpAtEverySample() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    let maps = work.appendingPathComponent("Maps")
    var project = Project()
    project["power"] = 7
    try EngineExport.export(project,to:maps)
    var total = [Int](repeating:0,count:129 * 129)
    for name in EngineExport.layers.map(\.name) + [EngineExport.ground] {
        let map = try samples(maps.appendingPathComponent(EngineExport.file(name)))
        #expect(map.bits == 8 && map.side == 129)
        for i in total.indices { total[i] += map.values[i] }
    }
    #expect(total.allSatisfy { $0 == 255 })
}

/// A flat shelf, a 45 degree wedge and a flat top, with one wet, one river and one sediment sample.
@Test func aWedgePicksTheExpectedLayers() {
    let n = 65, count = n * n
    let height = (0..<count).map { UInt16(max(0,min(20,$0 % n - 20)) * 100 + 1000) }
    var wetness = [UInt8](repeating:0,count:count), flow = [UInt32](repeating:1,count:count), sediment = [UInt16](repeating:0,count:count)
    wetness[5 * n + 5] = 255
    flow[6 * n + 5] = 400
    sediment[7 * n + 5] = 50
    let maps = EngineExport.weights(height:height,sediment:sediment,wetness:wetness,flow:flow,threshold:400,side:n)
    func full(_ x: Int, _ z: Int) -> String? {
        maps.firstIndex { $0[z * n + x] == 255 }.map { (EngineExport.layers.map(\.name) + [EngineExport.ground])[$0] }
    }
    #expect(full(10,20) == "ground")
    #expect(full(30,20) == "cliff")
    #expect(full(50,20) == "high")
    #expect(full(5,5) == "wet" && full(5,6) == "channel" && full(5,7) == "sediment")
    #expect((0..<count).allSatisfy { i in maps.reduce(0) { $0 + Int($1[i]) } == 255 })
}

@Test func aFlatMapKeepsAUsableScale() {
    let scale = EngineExport.Scale([UInt16](repeating:4200,count:16))
    #expect(scale.step(4200) == 0 && scale.minimumMeters == 42 && scale.maximumMeters == 43)
}

@Test func mapScaleRecoversCentimetresAcrossTheFullRange() throws {
    for (low, high) in [(0,65535), (1234,45432), (23450,23451), (65499,65535), (65535,65535)] {
        let written = EngineExport.Scale([UInt16(low),UInt16(high)])
        let restored = try #require(EngineExport.Scale(minimumMeters: written.minimumMeters,
                                                       maximumMeters: written.maximumMeters,
                                                       metersPerStep: written.metersPerStep))
        #expect(restored == written)
        let exact = (low...high).allSatisfy { cm in
            restored.centimetres(written.step(UInt16(cm))) == UInt16(cm)
        }
        #expect(exact)
    }
}

@Test func mapExportsPreserveTheProjectedGridAndLocateRawSamples() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    let side = 257
    var samples = [UInt16](repeating: 4321, count: side * side)
    samples[0] = 1234
    samples[side * side - 1] = 45432
    let input = work.appendingPathComponent("Relief.u16")
    let project = work.appendingPathComponent("Turned.terrainproject")
    let maps = work.appendingPathComponent("Turned Maps")
    try TerrainWriter.binary(samples).write(to:input)
    _ = try Engine.run(["import-height",input.path,"--origin-m","334000,6252000,-120.25",
                        "--rotation-deg","30","--utm-zone","56S","--out",project.path])
    _ = try Engine.run(["export-maps",project.path,"--out",maps.path])
    let manifest = maps.appendingPathComponent("manifest.json")
    struct Header: Decodable { let gridReference: GridReference? }
    let reference = try #require(JSONDecoder().decode(Header.self,from:Data(contentsOf:manifest)).gridReference)
    #expect(reference == GridReference(eastingM:334000,northingM:6252000,datumM:-120.25,
                                       transform:GridTransform(rotationDeg:30,utmZone:56,southern:true)))
    let point = reference.coordinate(x:43,z:161,heightCM:samples[161 * side + 43])
    let place = try #require(reference.place(x:43,z:161))
    for query in [["--cell","0,0"], ["--cell","256,256"], ["--cell","43,161"],
                  ["--projected","\(point.x),\(point.z)"], ["--geodetic","\(place.latitudeDeg),\(place.longitudeDeg)"]] {
        let expected = try Engine.run(["locate",project.path] + query)
        let actual = try Engine.run(["locate",maps.path] + query)
        #expect(actual == expected)
    }
    // The editor replaces this same export after Clear origin. No old position may survive.
    var cleared = try Project.read(Data(contentsOf:project))
    cleared.gridReference = nil
    try EngineExport.export(cleared,to:maps,replacing:true)
    let header = try JSONDecoder().decode(Header.self,from:Data(contentsOf:manifest))
    #expect(header.gridReference == nil)
    #expect(throws:StudioError.self) { try Engine.run(["locate",maps.path,"--cell","43,161"]) }
}

@Test func locateRejectsInconsistentMapScalesAndRasters() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    let maps = work.appendingPathComponent("Maps")
    let samples = [UInt16](repeating:65535,count:65*65)
    var project = try Engine.importing(TerrainWriter.binary(samples),named:"flat.u16",into:Project())
    project.gridReference = GridReference(datumM:-15)
    try EngineExport.export(project,to:maps)
    let query = ["locate",maps.path,"--cell","64,64"]
    let text = try Engine.run(query)
    let result = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
    #expect(result["elevationM"] as? Double == 640.35)
    let file = maps.appendingPathComponent("manifest.json")
    let original = try Data(contentsOf:file)
    let manifest = try #require(JSONSerialization.jsonObject(with:original) as? [String:Any])
    let changes: [(String,Any)] = [("metersPerStep",0), ("bits",8), ("rawByteOrder","big"), ("raw","other.r16")]
    for (field,value) in changes {
        var changed = manifest
        var height = try #require(manifest["height"] as? [String:Any])
        height[field] = value
        changed["height"] = height
        try TerrainWriter.json(changed,to:file)
        #expect(throws:StudioError.self) { try Engine.run(query) }
    }
    try original.write(to:file)
    let raw = maps.appendingPathComponent("height.r16")
    var bytes = try Data(contentsOf:raw)
    bytes[bytes.count-1] = 255 // This flat map's nominal maximum exceeds UInt16 in centimetres.
    try bytes.write(to:raw)
    #expect(throws:StudioError.self) { try Engine.run(query) }
    try bytes.dropLast().write(to:raw)
    #expect(throws:StudioError.self) { try Engine.run(query) }
}

@Test func mapsReplaceOnlyAnEarlierExportOfTheSameKind() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    let maps = work.appendingPathComponent("Maps"), bundle = work.appendingPathComponent("Ground.terrain")
    var project = Project()
    project["power"] = 6
    try EngineExport.export(project,to:maps)
    #expect(throws:StudioError.self) { try EngineExport.export(project,to:maps) }
    let sidecar = maps.appendingPathComponent("height.png.import")
    try Data("kept".utf8).write(to:sidecar)
    try EngineExport.export(project,to:maps,replacing:true)
    #expect(try Data(contentsOf:sidecar) == Data("kept".utf8))
    for path in try FileManager.default.subpathsOfDirectory(atPath:maps.path) where path != sidecar.lastPathComponent {
        #expect(EngineExport.owns(path),"\(path)")
    }
    try Engine.export(project,to:bundle)
    #expect(throws:StudioError.self) { try EngineExport.export(project,to:bundle,replacing:true) }
}
