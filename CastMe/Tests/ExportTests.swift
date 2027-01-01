import AVFoundation
import Foundation

extension SceneTest {
    // Swap folders after the private copy is ready, without racing a timer.
    // Use a real render for the MP4 checks and the silent draft for the rest.
    static func folderChanges(_ work:URL, scene:Scene, movie:URL?=nil) throws {
        let fm=FileManager.default
        let marker=Data("Keep this neighboring file".utf8)
        enum Change:CaseIterable { case moved, replaced, redirected, ancestor }
        for ext in (movie == nil ? ["castme","srt"] : ["mp4"]) {
            let name="Été 🎬 100%." + ext
            for change in Change.allCases {
                let base=work.appendingPathComponent("Output-\(ext)-\(change)",isDirectory:true)
                let root=base.appendingPathComponent("First",isDirectory:true)
                let folder=root.appendingPathComponent("Chosen",isDirectory:true)
                let away=base.appendingPathComponent("Moved",isDirectory:true)
                let moved=change == .ancestor ? away.appendingPathComponent("Chosen",isDirectory:true) : away
                let other=change == .redirected ? base.appendingPathComponent("Other",isDirectory:true) : folder
                let output=folder.appendingPathComponent(name)
                let retry=moved.appendingPathComponent(name)
                try fm.createDirectory(at:folder,withIntermediateDirectories:true)
                try marker.write(to:folder.appendingPathComponent("Original"))
                var stage:URL?
                var expected=Data()
                func swap(_ temporary:URL) throws {
                    stage=temporary.deletingLastPathComponent()
                    expected=try Data(contentsOf:temporary)
                    try fm.moveItem(at:change == .ancestor ? root : folder,to:away)
                    if change != .moved {
                        try fm.createDirectory(at:other,withIntermediateDirectories:true)
                        try marker.write(to:other.appendingPathComponent("Neighbor"))
                    }
                    if change == .redirected {
                        try fm.createSymbolicLink(at:folder,withDestinationURL:other)
                    }
                }
                func save(_ url:URL, checkpoint:(URL)throws->Void) throws {
                    if let movie {
                        try Movie.save(movie,to:url,afterStaging:checkpoint)
                    } else if ext == "castme" {
                        try Project.save(scene,selection:1,to:ExportDestination(url),afterStaging:checkpoint)
                    } else {
                        try Movie.saveSubtitles(scene,to:url,afterStaging:checkpoint)
                    }
                }
                do {
                    try save(output,checkpoint:swap)
                    throw StageFailure("Published to a changed folder.")
                } catch ExportDestination.Failure.changed {}
                precondition(!expected.isEmpty && stage != nil && !fm.fileExists(atPath:stage!.path))
                precondition(!fm.fileExists(atPath:output.path) && !fm.fileExists(atPath:retry.path))
                try save(retry) { _ in }
                let copy=try Data(contentsOf:retry)
                let kept=try Data(contentsOf:moved.appendingPathComponent("Original"))
                precondition(copy==expected && kept==marker && !fm.fileExists(atPath:output.path))
                if change != .moved {
                    let intact=try Data(contentsOf:other.appendingPathComponent("Neighbor"))
                    precondition(intact==marker)
                }
                if let movie {precondition(fm.contentsEqual(atPath:movie.path,andPath:retry.path))}
                if ext=="castme" {
                    let project=try Project.open(retry)
                    precondition(project.selection==1 && project.scene.cues[1].caption==scene.cues[1].caption)
                }
            }
            print("PASS",ext,"move, replacement, redirected link and ancestor swap after staging. Neighbors, cleanup and four exact retries")
        }
    }

    @MainActor static func queuedProject(_ work:URL) async throws {
        let model=Director()
        defer {model.stop()}
        let fm=FileManager.default
        let folder=work.appendingPathComponent("Picked",isDirectory:true)
        let moved=work.appendingPathComponent("New location",isDirectory:true)
        let name="Queued.castme"
        let output=folder.appendingPathComponent(name)
        let retry=moved.appendingPathComponent(name)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        for i in model.scene.cues.indices {
            model.scene.cues[i].recording=Recording(filename:"silent.wav",samples:Array(repeating:0,count:24000))
        }
        model.index=1
        model.scene.cues[1].caption="New dialogue"
        let id=model.scriptID
        let queued=model.saveCopy {output}
        try fm.moveItem(at:folder,to:moved)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        await queued?.value
        precondition(!model.busy && model.status==ExportDestination.Failure.changed.localizedDescription)
        precondition(model.dirty && model.index==1 && model.scriptID==id && model.projectName=="Untitled")
        precondition(!fm.fileExists(atPath:output.path) && !fm.fileExists(atPath:retry.path))
        await model.saveCopy {retry}?.value
        let saved=try Project.open(retry)
        precondition(!model.dirty && model.projectName==name && saved.selection==1)
        precondition(saved.scene.cues[1].caption=="New dialogue" && saved.scene.cues[1].recording?.samples.count==24000)
        print("PASS same-turn project folder substitution before worker, unsaved draft and selection kept, fresh project reopened")
        try folderChanges(work,scene:model.scene)
    }

    static func checkStaging(_ url: URL, work: URL) throws {
        let fm = FileManager.default
        let bytes = try Data(contentsOf:url)
        let output = work.appendingPathComponent("Stage test.mp4")
        enum Case: CaseIterable { case storage, incomplete, changed, cancel, competition }
        for scenario in Case.allCases {
            var stage: URL?
            mustFail {
                try Movie.save(url,to:output,stage:{ movie, temp in
                    stage = temp.deletingLastPathComponent()
                    switch scenario {
                    case .storage:
                        try bytes.prefix(30).write(to:temp)
                        throw CocoaError(.fileWriteOutOfSpace)
                    case .incomplete:
                        try bytes.dropLast().write(to:temp)
                    case .changed:
                        var altered = bytes
                        altered[altered.count/2] ^= 1
                        try altered.write(to:temp)
                    case .cancel:
                        try fm.copyItem(at:movie,to:temp)
                        throw CancellationError()
                    case .competition:
                        try fm.copyItem(at:movie,to:temp)
                        try Data("other writer".utf8).write(to:output,options:.withoutOverwriting)
                    }
                })
            }
            precondition(stage != nil && !fm.fileExists(atPath:stage!.path))
            if scenario == .competition {
                let other = try Data(contentsOf:output)
                precondition(other == Data("other writer".utf8))
                try fm.removeItem(at:output)
            } else {precondition(!fm.fileExists(atPath:output.path))}
            let preserved = try Data(contentsOf:url)
            precondition(preserved == bytes)
        }
        let missing = work.appendingPathComponent("missing")
        try fm.createSymbolicLink(at:output,withDestinationURL:missing)
        mustFail {try Movie.save(url,to:output)}
        let dest = try fm.destinationOfSymbolicLink(atPath:output.path)
        precondition(dest == missing.path && !fm.fileExists(atPath:missing.path))
        try fm.removeItem(at:output)
        try Movie.save(url,to:output)
        precondition(fm.contentsEqual(atPath:url.path,andPath:output.path))
        print("PASS verified MP4 staging, storage failure, partial and altered copies, cancellation, racing writer, dangling link and retry")
    }

    @MainActor static func checkSave(_ model:Director, movie:URL, work:URL) async throws {
        func waitFor(_ condition:()->Bool) async throws {
            let limit = ContinuousClock.now.advanced(by:.seconds(10))
            while !condition() {
                guard ContinuousClock.now < limit else {throw StageFailure("Editor timed out. " + model.status)}
                try await Task.sleep(for:.milliseconds(30))
            }
        }
        precondition(Director.renderStatus(0.49,spans:[50,50]).contains("line 1 of 2"))
        precondition(Director.renderStatus(0.5,spans:[50,50]).contains("line 2 of 2"))
        precondition(Director.renderStatus(1,spans:[50,50]).contains("checking"))
        if ProcessInfo.processInfo.environment["CASTME_TRANSPORT"] == "1" {
            model.preview()
            try await waitFor { (model.player?.currentTime().seconds ?? 0) > 0.15 }
            model.focus(0)
            precondition(model.player == nil && model.renderURL == movie)
            model.preview()
            try await waitFor { (model.player?.currentTime().seconds ?? 0) > 0.15 }
            print("PASS silent AVPlayer preview, selection pause and replay from the completed MP4")
        }
        let fm = FileManager.default
        let output = work.appendingPathComponent("Director copy.mp4")
        let duplicate = work.appendingPathComponent("Double tap.mp4")
        try folderChanges(work,scene:model.scene,movie:movie)
        let beforeExport=model.draft
        let original=model.scene.cues.map(\.id)
        model.saveMovie(to:output)
        let duringExport=model.draft
        model.listenOriginal(for:duringExport)
        precondition(!model.canCompareOriginal && !model.listening)
        model.restoreLines()
        model.add()
        precondition(model.scene.cues.map(\.id)==original && model.importTake(movie,for:duringExport)==nil)
        precondition(model.savingMovie && model.busy)
        model.saveMovie(to:duplicate)
        model.cancelSave()
        try await waitFor { !model.busy }
        precondition(!fm.fileExists(atPath:output.path) && !fm.fileExists(atPath:duplicate.path))
        precondition(model.savedMovie == nil && model.renderURL == movie && model.status.contains("cancelled"))
        precondition(model.importTake(movie,for:beforeExport)==nil && model.importTake(movie,for:duringExport)==nil)
        print("PASS import callbacks blocked across cancelled MP4 save without retiring the preview")
        model.saveMovie(to:work.appendingPathComponent("Missing/fail.mp4"))
        try await waitFor { !model.busy }
        precondition(model.savedMovie == nil && model.renderURL == movie)
        model.saveMovie(to:output)
        model.saveMovie(to:duplicate)
        try await waitFor { !model.busy }
        precondition(model.savedMovie == output && model.status.contains("Movie saved") && model.renderURL == movie)
        precondition(fm.contentsEqual(atPath:movie.path,andPath:output.path) && !fm.fileExists(atPath:duplicate.path))
        try fm.removeItem(at:output)
        // Exercise the absent-path branch without opening a Finder window.
        model.revealMovie()
        precondition(model.savedMovie == nil && model.status.contains("moved"))
        model.saveMovie(to:output)
        try await waitFor { !model.busy }
        precondition(model.savedMovie == output)
        let first=work.appendingPathComponent("Picked MP4",isDirectory:true)
        let moved=work.appendingPathComponent("Moved MP4",isDirectory:true)
        let queued=first.appendingPathComponent("Next.mp4")
        let retry=moved.appendingPathComponent("Next.mp4")
        try fm.createDirectory(at:first,withIntermediateDirectories:false)
        model.saveMovie(to:queued)
        try fm.moveItem(at:first,to:moved)
        try fm.createDirectory(at:first,withIntermediateDirectories:false)
        try await waitFor { !model.busy }
        precondition(model.status==ExportDestination.Failure.changed.localizedDescription)
        precondition(model.savedMovie==output && model.renderURL==movie)
        precondition(!fm.fileExists(atPath:queued.path) && !fm.fileExists(atPath:retry.path))
        model.saveMovie(to:retry)
        try await waitFor { !model.busy }
        precondition(model.savedMovie==retry && fm.contentsEqual(atPath:retry.path,andPath:movie.path))
        precondition(fm.contentsEqual(atPath:output.path,andPath:movie.path))
        print("PASS same-turn movie folder replacement, last confirmed copy and preview kept, new destination verified")
        let prior=try Movie.subtitles(model.scene)
        let versions=model.scene.cues.map(\.voice)
        let history=(model.undoAction,model.redoAction,model.dirty)
        let priorMovie=try Data(contentsOf:retry)
        precondition(model.canCompareOriginal)
        precondition(model.scene.cues.allSatisfy{$0.recording?.samples.allSatisfy{$0==0}==true})
        model.listenOriginal(for:model.draft)
        try await waitFor {model.listeningOriginal && (model.linePlayhead ?? 0)>0.1}
        model.listen(for:model.draft)
        try await waitFor {model.listeningSelected && (model.linePlayhead ?? 0)>0.1}
        model.listen(for:model.draft)
        let after=try Data(contentsOf:retry)
        precondition(!model.listening && model.renderURL==movie && model.savedMovie==retry && priorMovie==after)
        precondition(model.scene.cues.map(\.voice)==versions && !model.previewStale)
        precondition(model.undoAction==history.0 && model.redoAction==history.1 && model.dirty==history.2)
        print("PASS original and effect playback after saving, unchanged MP4, voice choices, script history and subtitle eligibility")
        let savedSRT = work.appendingPathComponent("Director copy.srt")
        model.saveSubtitles(to:savedSRT)
        let actual = try Data(contentsOf:savedSRT)
        let expected = try Movie.subtitles(model.scene)
        precondition(actual == expected && actual==prior && model.savedMovie == retry && model.status.contains("Captions saved"))
        model.saveSubtitles(to:savedSRT)
        let existing = try Data(contentsOf:savedSRT)
        precondition(existing == actual && !model.status.contains("Captions saved"))
        mustFail {try Movie.saveSubtitles(model.scene,to:output)}
        mustFail {_ = try Movie.subtitles(Scene())}
        var mixed=Scene()
        for _ in 0..<6 {mixed.add()}
        // Each line is exactly one second plus one sample, hence 25 frames.
        for i in mixed.cues.indices {
            mixed.cues[i].caption=" Caffè   \n  👋 \(i+1) "
            mixed.cues[i].recording=Recording(filename:"private.wav",samples:[Float](repeating:0,count:48001))
        }
        let text=String(decoding:try Movie.subtitles(mixed),as:UTF8.self)
        precondition(text.hasPrefix("1\r\n00:00:00,000 --> 00:00:01,042\r\nCaffè 👋 1\r\n\r\n"))
        precondition(text.hasSuffix("8\r\n00:00:07,292 --> 00:00:08,333\r\nCaffè 👋 8\r\n\r\n"))
        precondition(!text.contains("private.wav"))
        print("PASS eight timed UTF-8 SRT cues, cumulative frame rounding and overwrite protection")
        print("PASS line progress, controller save cancellation and retry, duplicate tap protection, missing-file feedback and exact MP4 copy")
    }
}
