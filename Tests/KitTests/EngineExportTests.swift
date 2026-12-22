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
