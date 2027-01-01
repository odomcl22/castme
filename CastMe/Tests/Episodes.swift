import AVFoundation

extension SceneTest {
    @MainActor static func episodeAnswers(_ root:URL) async throws {
        let model=Director()
        defer {model.stop()}
        model.scene.peach="Pip"
        model.scene.sky="Juniper"
        model.scene.drawCaptions=false
        for _ in 2..<Scene.limit {model.add()}
        for i in model.scene.cues.indices {
            model.scene.cues[i].caption="Old line \(i+1)"
            model.scene.cues[i].actor=i%3==0 ? .sky : .peach
            model.scene.cues[i].voice=Voice.allCases[i%3]
        }
        model.scene.cues[2].missingName="Absent.wav"
        model.replace(7,with:Recording(filename:"Prior.wav",samples:Array(repeating:0,count:12000)))
        model.move(7,-1)
        let old=model.scene
        let oldID=model.scriptID
        let oldSelection=model.index
        func unchanged() {
            precondition(model.scriptID==oldID && model.index==oldSelection && model.dirty)
            precondition(model.scene.cues.map(\.id)==old.cues.map(\.id) && model.missingLines==[3])
            precondition(model.scene.cues[oldSelection].recording?.filename=="Prior.wav")
        }
        let cancelled=model.requestEpisode()!
        model.answer(cancelled){}
        model.startEpisode(for:cancelled)
        unchanged()
        let edited=model.requestEpisode()!
        let caption=model.scene.cues[0].caption
        model.scene.cues[0].caption="Edited"
        model.scene.cues[0].caption=caption
        model.startEpisode(for:edited)
        unchanged()
        let selection=model.requestEpisode()!
        model.focus(1)
        model.focus(oldSelection)
        model.startEpisode(for:selection)
        unchanged()
        let history=model.requestEpisode()!
        model.drop(6)
        model.restoreLines()
        model.startEpisode(for:history)
        unchanged()
        let nested=model.requestEpisode()!
        model.saveCopy {nil}
        model.startEpisode(for:nested)
        unchanged()
        let busy=model.requestEpisode()!
        model.progress=0.2
        precondition(model.requestEpisode()==nil)
        model.startEpisode(for:busy)
        model.progress=nil
        model.startEpisode(for:busy)
        unchanged()
        let replacement=model.requestEpisode()!
        let approved=model.requestEpisode()!
        model.startEpisode(for:replacement)
        unchanged()
        model.startEpisode(for:approved)
        let fresh=model.scriptID
        precondition(model.scriptID != oldID && model.dirty && model.projectName=="Untitled" && model.index==0)
        precondition(model.scene.cues.count==8 && !model.scene.drawCaptions && !model.scene.ready)
        precondition(model.scene.peach==old.peach && model.scene.sky==old.sky)
        precondition(model.undoAction==nil && model.redoAction==nil && model.missingLines.isEmpty)
        for (before,after) in zip(old.cues,model.scene.cues) {
            precondition(before.actor==after.actor && before.voice==after.voice && before.id != after.id)
            precondition(after.caption.isEmpty && after.recording==nil && after.missingName==nil)
        }
        model.restoreLines()
        model.restoreLines(redo:true)
        model.startEpisode(for:approved)
        precondition(model.scriptID==fresh && model.next=="Write a caption for line 1.")
        let blank=root.appendingPathComponent("Cast only.castme")
        await model.saveProject(to:blank)
        let restored=try Project.open(blank)
        precondition(!model.dirty && restored.scene.cues.count==8 && restored.selection==0)
        precondition(restored.scene.cues.allSatisfy{$0.caption.isEmpty && $0.recording==nil && $0.missingName==nil})
        let payload=try Data(contentsOf:blank)
        precondition(payload.count<4096 && ["Prior.wav","Absent.wav","Old line"].allSatisfy{payload.range(of:Data($0.utf8))==nil})
        print("PASS new episode rejects stale, nested, duplicate and busy approvals. Eight-line cast, roles, voices and caption setting kept without old takes, captions, missing names or history")
    }

    @MainActor static func secondEpisode(_ root:URL) async throws {
        let model=Director()
        defer {model.stop()}
        let fm=FileManager.default
        let old=root.appendingPathComponent("Episode One.castme")
        let saved=root.appendingPathComponent("Episode Two.castme")
        let first=root.appendingPathComponent("Episode One.mp4")
        let second=root.appendingPathComponent("Episode Two.mp4")
        let captions=root.appendingPathComponent("Episode Two.srt")
        let source=root.appendingPathComponent("Episode Two.caf")
        try silence(source,rate:48000,channels:1,count:36000)
        let sourceBytes=try Data(contentsOf:source)
        func saveMovie(_ url:URL) async throws {
            model.saveMovie(to:url)
            let deadline=ContinuousClock.now.advanced(by:.seconds(12))
            while model.savingMovie {
                if ContinuousClock.now>=deadline {throw StageFailure("Episode save stalled")}
                try await Task.sleep(for:.milliseconds(10))
            }
            guard model.savedMovie==url else {throw StageFailure(model.status)}
        }
        model.scene.peach="Bramble"
        model.scene.sky="Pip"
        model.add()
        for i in model.scene.cues.indices {
            model.scene.cues[i].caption="First cue \(i+1)"
            model.replace(i,with:Recording(filename:"First \(i).wav",samples:Array(repeating:0,count:12000)))
        }
        model.move(2,-1)
        await model.saveProject(to:old)
        let original=try Data(contentsOf:old)
        let preview=try await Movie.render(model.scene)
        model.renderURL=preview
        try await saveMovie(first)
        let movieBytes=try Data(contentsOf:first)
        let denied=model.requestEpisode()!
        model.answer(denied){}
        model.startEpisode(for:denied)
        precondition(!model.dirty && model.renderURL==preview && model.savedMovie==first)
        try Movie.checkPreview(preview)
        let previous=model.draft
        model.startEpisode(for:model.requestEpisode()!)
        precondition(model.dirty && model.index==0 && model.projectName=="Untitled" && model.scene.drawCaptions)
        precondition(model.player==nil && model.renderURL==nil && model.savedMovie==nil && !model.previewStale)
        precondition(!fm.fileExists(atPath:preview.path) && model.previewTitle=="Make preview")
        model.preview()
        model.saveMovie(to:second)
        model.saveSubtitles(to:captions)
        precondition(!model.busy && !fm.fileExists(atPath:second.path) && !fm.fileExists(atPath:captions.path))
        precondition(model.importTake(source,for:previous)==nil)
        for i in model.scene.cues.indices {
            model.scene.cues[i].caption="Second cue \(i+1)"
            model.replace(i,with:Recording(filename:"Second \(i).wav",samples:Array(repeating:0,count:24000)))
        }
        model.focus(1)
        let line=model.scene.cues[1].id
        guard let take=model.importTake(source,for:model.draft) else {throw StageFailure("Missing episode import")}
        await take.value
        model.drop(1)
        model.restoreLines()
        precondition(model.scene.cues[1].id==line && model.scene.cues[1].recording?.samples.count==36000)
        precondition(model.scene.frames==[12,18,12] && model.scene.ready && model.undoAction=="take replacement")
        await model.saveProject(to:old)
        precondition(model.dirty && model.projectName=="Untitled")
        await model.saveProject(to:saved)
        let reopened=try Project.open(saved)
        precondition(!model.dirty && reopened.selection==1 && reopened.scene.frames==[12,18,12])
        let prior=try Project.open(old)
        precondition(prior.scene.frames==[6,6,6] && prior.scene.cues[0].caption=="First cue 1")
        precondition(reopened.scene.cues.map(\.actor)==prior.scene.cues.map(\.actor))
        precondition(reopened.scene.cues.map(\.voice)==prior.scene.cues.map(\.voice))
        model.renderURL=try await Movie.render(reopened.scene)
        try await saveMovie(second)
        model.saveSubtitles(to:captions)
        let text=try String(contentsOf:captions,encoding:.utf8)
        precondition(text.contains("Second cue 2") && text.contains("00:00:01,750") && !text.contains("First cue"))
        let duration=try await AVURLAsset(url:second).load(.duration)
        precondition(abs(duration.seconds-1.75)<0.001)
        guard try Data(contentsOf:old)==original, try Data(contentsOf:first)==movieBytes,
              try Data(contentsOf:source)==sourceBytes else {throw StageFailure("An existing file changed")}
        print("PASS independent episodes, cancelled reset preserves movie, retired preview removed, fresh replacement and Undo, 18 then 42 frames, 1.75 s SRT, original project, MP4 and take unchanged")
    }
}
