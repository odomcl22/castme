import Foundation
import CryptoKit

extension SceneTest {
    private static func testScene() -> Scene {
        var scene=Scene()
        for i in scene.cues.indices {
            scene.cues[i].voice = .natural
            scene.cues[i].recording=Recording(filename:"Quiet.wav",samples:Array(repeating:0,count:12000))
        }
        return scene
    }

    // Keep all substituted folders in the test's own temporary tree. Move
    // them aside after inspection so later cleanup tests start with no debris.
    private static func quarantine(_ folder:URL, in root:URL) throws {
        let fm=FileManager.default
        precondition(folder.deletingLastPathComponent().path==Movie.workspace.root.path)
        precondition(root.resolvingSymlinksInPath().path==fm.temporaryDirectory.resolvingSymlinksInPath().path)
        try fm.moveItem(at:folder,to:root.appendingPathComponent(UUID().uuidString))
    }

    static func privateStages(_ work:URL, movie:URL?=nil) throws {
        let fm=FileManager.default
        let scene=testScene()
        let active=try Movie.workspace.begin()
        defer {Movie.workspace.finish(active)}
        let other=active.appendingPathComponent("Project.castme")
        let sentinel=Data("Other editor".utf8)
        try sentinel.write(to:other)
        let held=try Movie.workspace.pin(other)
        let recovery=PrivateWorkspace(.castme)
        for ext in (movie == nil ? ["castme","srt"] : ["mp4"]) {
            for swapFolder in [true,false] {
                let target=work.appendingPathComponent("Verified-\(swapFolder)."+ext)
                var selected:URL?
                var original=Data()
                func save(_ inspect:(URL)throws->Void) throws {
                    if let movie {
                        try Movie.save(movie,to:target,afterStaging:inspect)
                    } else if ext == "castme" {
                        try Project.save(scene,selection:1,to:ExportDestination(target),afterStaging:inspect)
                    } else {
                        try Movie.saveSubtitles(scene,to:target,afterStaging:inspect)
                    }
                }
                do {
                    try save { temporary in
                        selected=temporary
                        original=try Data(contentsOf:temporary)
                        if swapFolder {
                            let folder=temporary.deletingLastPathComponent()
                            let parked=work.appendingPathComponent(UUID().uuidString)
                            try fm.moveItem(at:folder,to:parked)
                            try fm.copyItem(at:parked,to:folder)
                            try sentinel.write(to:folder.appendingPathComponent("neighbor"))
                        } else {
                            // This replacement has the original name, size and bytes.
                            try original.write(to:temporary,options:.atomic)
                        }
                    }
                    throw StageFailure("Saved an unapproved temporary copy.")
                } catch is PrivateWorkspace.Unavailable {}
                guard let selected, !original.isEmpty, !fm.fileExists(atPath:target.path) else {
                    throw StageFailure("Invalid staging test")
                }
                let job=selected.deletingLastPathComponent()
                for _ in 0..<2 {
                    recovery.recover()
                    try held.check()
                    let intact=try Data(contentsOf:other)
                    let substitute=try Data(contentsOf:selected)
                    guard intact==sentinel, substitute==original else {throw StageFailure("Unexpected cleanup")}
                    if swapFolder {
                        let neighbor=try Data(contentsOf:job.appendingPathComponent("neighbor"))
                        guard neighbor==sentinel else {throw StageFailure("Removed a neighboring file")}
                    }
                }
                try quarantine(job,in:work)
                try save { _ in }
                let retry=try Data(contentsOf:target)
                guard retry==original else {throw StageFailure("Retry changed the output")}
            }
            print("PASS",ext,"private folder and same-byte file swap, neighbors and second job kept through two recovery passes, exact retries")
        }
    }

    private static func interruptedRender(_ scene:Scene, _ work:URL) async throws {
        let fm=FileManager.default
        let root=Movie.workspace.root
        let before=Set((try? fm.contentsOfDirectory(atPath:root.path)) ?? [])
        let parked=work.appendingPathComponent("Writing job")
        let witness=work.appendingPathComponent("Replacement file")
        let neighbor=Data("Independent neighbor".utf8)
        do {
            let unexpected=try await Movie.render(scene) { _ in
                // First progress callback, while the writer is still active.
                let fm=FileManager.default
                if fm.fileExists(atPath:parked.path) {return}
                let jobs=try! fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
                let current=jobs.filter {!before.contains($0.lastPathComponent)}
                precondition(current.count==1)
                let job=current[0]
                try! fm.moveItem(at:job,to:parked)
                try! fm.copyItem(at:parked,to:job)
                try! neighbor.write(to:job.appendingPathComponent("neighbor"))
                try! Data(contentsOf:job.appendingPathComponent("Dialogue.mp4")).write(to:witness)
            }
            Movie.discard(unexpected)
            throw StageFailure("Completed a movie in a replaced job")
        } catch is PrivateWorkspace.Unavailable {}
        let jobs=try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        let current=jobs.filter {!before.contains($0.lastPathComponent)}
        guard current.count==1 else {throw StageFailure("Missing replacement folder")}
        let job=current[0]
        let replacement=job.appendingPathComponent("Dialogue.mp4")
        for _ in 0..<2 {
            Movie.workspace.recover()
            let kept=try Data(contentsOf:job.appendingPathComponent("neighbor"))
            guard kept==neighbor, fm.contentsEqual(atPath:witness.path,andPath:replacement.path),
                  fm.fileExists(atPath:job.appendingPathComponent("mix.caf").path),
                  !fm.fileExists(atPath:job.appendingPathComponent(".ready").path) else {
                throw StageFailure("The interrupted writer changed the replacement folder.")
            }
        }
        try quarantine(job,in:work)
        print("PASS live render folder swap. Replacement MP4, audio and neighbor survived without a completion marker")
    }

    @MainActor static func privatePreviews(_ work:URL) async throws {
        let fm=FileManager.default
        let scene=testScene()
        let kept=try await Movie.render(scene)
        defer {Movie.discard(kept)}
        try privateStages(work,movie:kept)
        try await interruptedRender(scene,work)
        enum Swap:CaseIterable {case folder, movie, seal, corrupt, coordinated}
        for swap in Swap.allCases {
            let movie=try await Movie.render(scene)
            let job=movie.deletingLastPathComponent()
            let marker=job.appendingPathComponent(".ready")
            let output=work.appendingPathComponent("Preview-\(swap).mp4")
            let neighbor=job.appendingPathComponent("Independent")
            let original=try Data(contentsOf:movie)
            let model=Director()
            defer {model.stop()}
            model.scene=scene
            model.index=1
            model.renderURL=movie
            let id=model.scriptID
            func change() throws {
                switch swap {
                case .folder:
                    let parked=work.appendingPathComponent(UUID().uuidString)
                    try fm.moveItem(at:job,to:parked)
                    try fm.copyItem(at:parked,to:job)
                case .movie: try original.write(to:movie,options:.atomic)
                case .seal: try Data(contentsOf:marker).write(to:marker,options:.atomic)
                case .corrupt: try original.dropLast().write(to:movie)
                case .coordinated:
                    var bytes=original
                    bytes[bytes.count-1] ^= 1
                    try bytes.write(to:movie)
                    try Data(SHA256.hash(data:bytes)).write(to:marker)
                }
                try Data("Keep".utf8).write(to:neighbor)
            }
            do {
                if swap == .folder || swap == .seal {
                    try Movie.save(movie,to:output,afterStaging:{_ in try change()})
                } else {
                    try change()
                    try Movie.save(movie,to:output)
                }
                throw StageFailure("Published an invalidated preview")
            } catch is Movie.ChangedPreview {}
            guard !fm.fileExists(atPath:output.path) else {throw StageFailure("Unexpected output")}
            let before=try [movie,marker,neighbor].map {try Data(contentsOf:$0)}
            if swap == .movie || swap == .corrupt {
                model.preview()
            } else {
                model.saveMovie(to:output)
                let deadline=ContinuousClock.now.advanced(by:.seconds(8))
                while model.busy {
                    guard ContinuousClock.now < deadline else {throw StageFailure("Stale movie save did not end")}
                    try await Task.sleep(for:.milliseconds(5))
                }
            }
            guard model.renderURL==nil, model.player==nil, model.savedMovie==nil, model.previewStale,
                  model.status==Movie.ChangedPreview().localizedDescription,
                  model.index==1, model.scriptID==id, model.scene.ready, model.dirty,
                  !fm.fileExists(atPath:output.path) else {throw StageFailure("Lost draft after changed preview")}
            for _ in 0..<2 {
                Movie.workspace.recover()
                let after=try [movie,marker,neighbor].map {try Data(contentsOf:$0)}
                guard after==before else {throw StageFailure("Lost unowned files during recovery")}
                try Movie.checkPreview(kept)
            }
            try quarantine(job,in:work)
            let fresh=try await Movie.render(model.scene)
            defer {Movie.discard(fresh)}
            try Movie.save(fresh,to:output)
            guard fm.contentsEqual(atPath:fresh.path,andPath:output.path) else {throw StageFailure("Invalid retry")}
            print("PASS",swap,"preview refused, editor kept, parallel preview intact, fresh render and export")
        }
    }
}
