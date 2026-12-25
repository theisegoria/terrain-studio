import Foundation
import SwiftUI
import StudioKit

/// The document asks the renderer for a launch check. Nothing is drawn here.
enum Renderer { static func verifySample(_: Project) {} }

/// Exercise the native document and undo callbacks, without creating a window.
/// The background job uses the same API and priority as Editor.refresh.
@main struct EditorResponsiveness {
    private static func checkWaterPrompt() throws {
        for request in [WaterSaveState.Exit.close, .open] {
            var saves = WaterSaveState()
            saves.changed()
            saves.exportedSnapshot()
            saves.requestExit(request)
            guard saves.asking, saves.unsaved, saves.snapshotSaved, !saves.sessionSaved, saves.exit == request else {
                throw StudioError("Exporting a snapshot dismissed the unsaved water session warning.")
            }
            // Cancelling the dialog or the save panel must leave the same work at risk.
            saves.asking = false
            saves.requestExit(request)
            guard saves.asking else { throw StudioError("Cancelling skipped the next water session warning.") }
            saves.asking = false
            saves.savedSession()
            guard saves.exit == request else { throw StudioError("Saving lost the requested water action.") }
            saves.exportedSnapshot()
            saves.requestExit(request)
            guard !saves.asking, !saves.unsaved, saves.snapshotSaved, saves.sessionSaved else {
                throw StudioError("A snapshot made a saved water session look unsaved.")
            }
            saves.changed()
            saves.requestExit(request)
            guard saves.asking, !saves.snapshotSaved, !saves.sessionSaved else {
                throw StudioError("A later water edit kept an obsolete save receipt.")
            }
        }
        print("Water session prompts passed for Done and Open session")
    }

    @MainActor static func main() async throws {
        try checkWaterPrompt()
        if CommandLine.arguments.dropFirst().first == "--water-only" { return }
        let document = StudioDocument()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let host = NSDocument()
        host.undoManager = undo
        document.attachHistory(undo, document: host)
        var p = Project()
        p["power"] = 11
        p.brushes = [.init(kind:.raise, path:[[0.12,0.14],[0.43,0.4]], radius:0.08, strength:0.5)]
        document.change(p, undo: undo, name:"Set up map")
        document.enableHistory()
        let original = document.project
        var cache = TerrainPreviewCache()
        func frame(_ input: Project, _ cache: TerrainPreviewCache) async throws -> (StudioKit.Preview,TerrainPreviewCache) {
            let job = Task.detached(priority:.userInitiated) {
                var next = cache
                let result = try Engine.preview(input, mode:5, time:0.25, cache:&next)
                return (result,next)
            }
            return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        }
        let (first, seed) = try await frame(original,cache)
        cache = seed
        var longestEditMS = 0.0
        let heartbeat = Task { @MainActor in
            var last = DispatchTime.now().uptimeNanoseconds
            var largest: UInt64 = 0, ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(2))
                let now = DispatchTime.now().uptimeNanoseconds
                largest = max(largest, now - last)
                ticks += 1
                last = now
            }
            return (ticks, Double(largest)/1e6)
        }
        await Task.yield()
        for i in 0..<3 {
            var q = document.project
            q.brushes?.append(.init(kind:.lower,path:[[0.72,0.8],[0.75,0.83]],radius:0.03,strength:0.65))
            let start = DispatchTime.now().uptimeNanoseconds
            document.change(q,undo:undo,name:"Lower")
            let prepared = DispatchTime.now().uptimeNanoseconds
            let (painted, updated) = try await frame(document.project,cache)
            let finish = DispatchTime.now().uptimeNanoseconds
            guard document.project == q, first.mapColors != painted.mapColors, document.historyIssue == nil else {
                throw StudioError("Edit failed")
            }
            let undoStart = DispatchTime.now().uptimeNanoseconds
            undo.undo()
            let restored = DispatchTime.now().uptimeNanoseconds
            let (clean, next) = try await frame(document.project,updated)
            guard document.project == original, first.mapColors == clean.mapColors, first.curves == clean.curves, document.historyIssue == nil else {
                throw StudioError("Undo failed")
            }
            let editMS = Double(prepared-start)/1e6, undoMS = Double(restored-undoStart)/1e6
            longestEditMS = max(longestEditMS, editMS, undoMS)
            print("Trial", i + 1, "documentChangeMS", editMS, "asyncPreviewMS", Double(finish-prepared)/1e6,
                  "documentUndoMS", undoMS, "samples", painted.metrics[0].1)
            cache = next
        }
        heartbeat.cancel()
        let (ticks, maxGap) = await heartbeat.value
        print("MainActor heartbeat ticks", ticks, "largestGapMS", maxGap)
        guard ticks > 0, maxGap < 100, longestEditMS < 100 else {
            throw StudioError("Check editor responsiveness on an idle machine.")
        }
    }
}
