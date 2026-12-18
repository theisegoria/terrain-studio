// The brush probe supplies the production render path and a depth readback.
// Render the same project with a single display setting changed.
extension Renderer {
    fileprivate func exerciseRelief() throws {
        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try prepare(view,multisample:false)
        let banks = try BankCheck(view)
        try banks.extremes()
        let sample = try Project.read(Data(contentsOf:URL(fileURLWithPath:"Examples/Sample.terrainproject")))
        camera = TerrainCamera(yaw:0.45,pitch:0.86,zoom:1.18)

        func frame(_ p: Project, _ mode: Int, _ shaded: Bool, _ name: String, _ brush: BrushFootprint? = nil) throws -> Pixels {
            var request = p
            request["overlay.relief"] = shaded ? 1 : 0
            let output = try Engine.preview(request,mode:mode,time:0)
            upload(output.mesh,to:view)
            try requireBrush((relief != nil) == (output.mesh.relief != nil),"Missing relief attributes.")
            if let field = output.mesh.relief, name.hasSuffix("-relief") {
                try banks.verify(name,field.material,side:field.side,unit:field.millimetresPerDepthUnit)
                try banks.verifyProbe(name,field)
            }
            let pixels = try renderBrush(view,brush)
            if !name.isEmpty { try pixels.save(name) }
            return pixels
        }
        func matched(_ p: Project, _ mode: Int, _ name: String, expectChange: Bool = true) throws -> (Pixels,Pixels) {
            let a = try frame(p,mode,false,name+"-base")
            let b = try frame(p,mode,true,name+"-relief")
            var changed = 0, depth = 0
            for i in a.depth.indices {
                if a.depth[i].bitPattern != b.depth[i].bitPattern { depth += 1 }
                if a.bgra[i] != b.bgra[i] { changed += 1 }
            }
            print(name,"changed",changed,"colour pixels and",depth,"depth samples")
            try requireBrush(depth == 0, "Shading changed the rendered surface.")
            try requireBrush(expectChange ? changed > 100_000 : changed == 0, "Unexpected shading result.")
            return (a,b)
        }
        func compareMarkers(_ name: String, bare: Pixels, standard: Pixels, shaded: Pixels) throws {
            var count = 0, errors = 0
            for i in bare.depth.indices where standard.depth[i] < bare.depth[i] {
                count += 1
                if standard.bgra[i] != shaded.bgra[i] { errors += 1 }
            }
            print(name,count,"pixels, errors",errors)
            try requireBrush(count > 100 && errors == 0,"Marker shading changed for \(name).")
        }

        var plain = sample
        plain["overlay.flow"] = 0
        plain["overlay.protection"] = 0
        let (a,b) = try matched(plain,0,"Valley")
        var test = plain
        test["overlay.relief"] = 1
        let mesh = try Engine.preview(test,mode:0,time:0).mesh
        for failure in 1...2 {
            upload(mesh,to:view)
            var allocation = 0
            uploadRelief(mesh.relief) { desc in
                allocation += 1
                return allocation == failure ? nil : view.device?.makeTexture(descriptor:desc)
            }
            let fallback = try renderBrush(view,nil)
            try requireBrush(relief == nil && allocation == failure && fallback.bgra == a.bgra && fallback.depth == a.depth,
                             "A failed optional texture did not restore the original view.")
        }
        print("Both optional texture failures matched all original colour and depth pixels.")
        guard let grid = try Engine.preview(plain,mode:0,time:0).surface else { throw StudioError("No relief grid.") }
        try b.compare(grid,camera:camera)
        let brush = BrushFootprint(vertexCount:grid.vertexCount,center:SIMD2(0.59,0.48),
            radius:0.055,path:[SIMD2(0.41,0.48),SIMD2(0.59,0.48)])
        let legacyMark = try frame(plain,0,false,"Valley-brush-base",brush)
        let mark = try frame(plain,0,true,"Valley-brush-relief",brush)
        try requireBrush(mark.depth == b.depth && legacyMark.depth == a.depth && mark.bgra != b.bgra,
                         "The surface brush did not preserve depth.")
        // The white antialiased edge blends over two different ground colours.
        // An edge pixel can therefore round to 255 on one and 254 on the other.
        // Test both directions at the same pixel, with no spatial tolerance.
        func compareRim(_ name: String, _ source: Pixels, _ bare: Pixels, _ target: Pixels) throws {
            var rim = 0, rounded = 0, mismatches = 0
            for i in source.bgra.indices where source.bgra[i] == UInt32.max && bare.bgra[i] != UInt32.max {
                rim += 1
                let pixel = target.bgra[i]
                if pixel == UInt32.max { continue }
                if pixel & 0xFFFEFEFE == 0xFFFEFEFE { rounded += 1 }
                else { mismatches += 1 }
            }
            print("Brush rim",name,rim,"white pixels, rounded",rounded,"errors",mismatches)
            try requireBrush(rim > 50 && mismatches == 0,"The brush outline moved.")
        }
        try compareRim("base to relief",legacyMark,a,mark)
        try compareRim("relief to base",mark,b,legacyMark)
        var flow = plain
        flow["overlay.flow"] = 1
        let (lines,shadedLines) = try matched(flow,0,"Flow")
        try compareMarkers("Flow",bare:a,standard:lines,shaded:shadedLines)
        var glade = try Project.read(Data(contentsOf:URL(fileURLWithPath:"Examples/Glade.terrainproject")))
        glade["overlay.flow"] = 0
        let (trees,shadedTrees) = try matched(glade,5,"Glade")
        glade.scatterLayers = nil
        let clearing = try frame(glade,5,false,"")
        try compareMarkers("Scatter",bare:clearing,standard:trees,shaded:shadedTrees)
        var locked = plain
        locked["plateau"] = 0.14
        let cleared = try frame(locked,0,false,"")
        locked["overlay.protection"] = 1
        let (gold,shadedGold) = try matched(locked,0,"Protected")
        var protectedCount = 0, errors = 0
        for i in gold.bgra.indices where cleared.bgra[i] != gold.bgra[i] {
            protectedCount += 1
            if gold.bgra[i] != shadedGold.bgra[i] { errors += 1 }
        }
        print("Protected",protectedCount,"pixels, errors",errors)
        try requireBrush(protectedCount > 100 && errors == 0,"Protection marker shading changed.")
        for mode in 1...3 {
            _ = try matched(plain,mode,"Diagnostic-\(mode)",expectChange:false)
        }
        for name in ["Caldera","Canyon","Highlands","Islands"] {
            try autoreleasepool {
                var p = try Project.read(Data(contentsOf:URL(fileURLWithPath:"Examples/Landforms/"+name+".terrainproject")))
                p["overlay.flow"] = 0
                p["overlay.protection"] = 0
                camera = TerrainCamera(yaw:0.45,pitch:0.70,zoom:1.14)
                _ = try matched(p,5,name)
            }
        }
        var transient = plain
        transient["waterEnabled"] = 1
        _ = try matched(transient,5,"Seeded-water")
        transient["waterTicks"] = 20
        transient["waterRain"] = 2
        _ = try matched(transient,5,"Transient")
    }
}
