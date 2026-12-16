import SwiftUI
import StudioKit

private extension Landform {
    var caption: LocalizedStringKey {
        switch self {
        case .valley: "A winding low channel between ridged banks."
        case .highlands: "Intersecting ridges separated by narrow valleys."
        case .canyon: "A descending channel between stepped cliffs."
        case .caldera: "An enclosed basin with an uneven volcanic rim."
        case .islands: "Scattered hills surrounded by zero-height ground."
        }
    }
}

private struct LandformThumbnail: Identifiable, Sendable {
    let id: Landform
    let preview: LandformPreview
    let image: CGImage

    @concurrent static func render(_ project: Project) async throws -> [Self] {
        try await Task.sleep(for:.milliseconds(80))
        return try Landform.allCases.map { shape in
            let frame = try LandformPreview(project:project,shape:shape)
            guard let provider = CGDataProvider(data:frame.pixels as CFData),
                  let image = CGImage(width:frame.side,height:frame.side,bitsPerComponent:8,bitsPerPixel:32,
                                      bytesPerRow:4*frame.side,space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else {
                throw StudioError(String(localized:"Could not display the landform."))
            }
            return Self(id:shape,preview:frame,image:image)
        }
    }
}

/// Seed changes preview a separate draft. Applying commits one undoable edit.
struct LandformGallery: View {
    let project: Project
    let apply: (Project) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Landform
    @State private var seed: Int
    @State private var renderedSeed: Int?
    @State private var options = [LandformThumbnail]()
    @State private var failure: String?

    init(project: Project, apply: @escaping (Project) -> Void) {
        self.project = project
        self.apply = apply
        _selected = State(initialValue:project.sourceLandform)
        _seed = State(initialValue:Int(project["seed"]))
    }

    private var draft: Project {
        var next = project
        next.sourceLandform = selected
        next["seed"] = Double(seed)
        if Landform.allCases.contains(where:{ $0.title == project.name }) { next.name = selected.title }
        return next
    }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text("Choose a landform").font(.title2.bold())
                Spacer()
                Stepper(value:$seed,in:0...999) {
                    Text("Seed \(seed)").monospacedDigit()
                }.fixedSize()
                Button("Shuffle",systemImage:"shuffle") {
                    seed = (seed+Int.random(in:1...999)) % 1000
                }
            }
            HStack(alignment:.top,spacing:18) {
                ZStack {
                    Theme.viewportPanel
                    if let item = options.first(where:{ $0.id == selected }) {
                        Image(decorative:item.image,scale:1).resizable().interpolation(.high)
                            .opacity(renderedSeed == seed ? 1 : 0.35)
                    }
                    if let failure {
                        Text(failure).foregroundStyle(.white).padding()
                    } else if renderedSeed != seed {
                        ProgressView("Shading terrain…").padding()
                            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:10))
                    }
                }.frame(width:366,height:366)
                    .clipShape(RoundedRectangle(cornerRadius:Theme.Radius.viewportPanel))
                    .accessibilityElement(children:.ignore)
                    .accessibilityLabel(Text(LocalizedStringKey(selected.title)))
                VStack(spacing:9) {
                    ForEach(Landform.allCases,id:\.self) { shape in
                        option(shape)
                    }
                }.frame(width:268)
            }
            if let item = options.first(where:{ $0.id == selected }), renderedSeed == seed {
                HStack {
                    Text("Ground preview").fontWeight(.semibold)
                    Text(verbatim:"\(item.preview.side) × \(item.preview.side)")
                    Spacer()
                    Text(verbatim:"\(height(item.preview.lowCM)) – \(height(item.preview.highCM)) m")
                }.monospacedDigit()
            }
            Text("The preview includes erosion and brush strokes. Water, scatter and caves appear in the editor.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use Landform") {
                    apply(draft)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(renderedSeed != seed || failure != nil)
            }
        }.padding(22).frame(width:696)
        .task(id:seed) {
            let requested = seed
            failure = nil
            do {
                let thumbnails = try await LandformThumbnail.render(draft)
                try Task.checkCancellation()
                options = thumbnails
                renderedSeed = requested
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func height(_ cm: Int) -> String {
        (Double(cm)/100).formatted(.number.precision(.fractionLength(0...2)))
    }

    private func option(_ shape: Landform) -> some View {
        Button { selected = shape } label: {
            HStack(spacing:10) {
                ZStack {
                    Theme.viewportPanel
                    if let item = options.first(where:{ $0.id == shape }) {
                        Image(decorative:item.image,scale:1).resizable()
                    }
                }.frame(width:54,height:54).clipShape(RoundedRectangle(cornerRadius:6))
                VStack(alignment:.leading,spacing:3) {
                    Text(LocalizedStringKey(shape.title)).font(.headline)
                    Text(shape.caption).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Spacer(minLength:0)
                if shape == selected {
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(Theme.accent)
                }
            }.padding(6).frame(maxWidth:.infinity,alignment:.leading)
                .background(Theme.accent.opacity(selected == shape ? 0.14:0.04),in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).stroke(Theme.accent.opacity(selected == shape ? 0.90:0.1)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == shape ? .isSelected : [])
    }
}
