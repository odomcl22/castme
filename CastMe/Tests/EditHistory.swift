import AVFoundation
import Foundation

extension SceneTest {
    // Line history without a window. Digital silence and fictional text only.
    @MainActor static func editHistory(_ work:URL) async throws {
        let model=Director()
        defer {model.stop()}
        func take(_ n:Int)->Recording {Recording(filename:"Line.wav",samples:Array(repeating:0,count:n))}
        func undo(_ action:String) {
            precondition(model.undoAction==action,"Expected \(action), found \(model.undoAction ?? "none")")
            model.restoreLines()
        }
        func redo(_ action:String) {
            precondition(model.redoAction==action,"Expected \(action), found \(model.redoAction ?? "none")")
            model.restoreLines(redo:true)
        }
        var scene=Scene()
        scene.add()
        for i in scene.cues.indices {
            scene.cues[i].caption="Line \(i+1)"
            scene.cues[i].recording=take(12000+i*4000)
        }
        model.scene=scene
        let file=work.appendingPathComponent("Edits.castme")
        await model.saveProject(to:file)
        let bytes=try Data(contentsOf:file)
        let ids=model.scene.cues.map(\.id)
        let original=model.scene.cues[0].recording!.identity

        // Retired controls and unselected lines cannot edit.
        model.setSpeaker(.peach,on:ids[1])
        model.typeCaption("Wrong line",on:ids[2])
        model.setVoice(.natural,on:UUID())
        model.importing=true
        model.setSpeaker(.sky,on:ids[0])
        model.typeCaption("Busy",on:ids[0])
        model.importing=false
        precondition(!model.dirty && model.undoAction==nil)

        // One typing session is one step, whatever ends it.
        for text in ["L","Li","Line one"] {model.typeCaption(text,on:ids[0])}
        model.setVoice(.squeaky,on:ids[0])
        model.setSpeaker(.sky,on:ids[0])
        model.replace(0,with:take(24000))
        undo("take replacement")
        precondition(model.scene.cues[0].recording?.identity==original && model.scene.cues[0].caption=="Line one" &&
                     model.scene.cues[0].voice == .squeaky && model.scene.cues[0].actor == .sky)
        undo("speaker change")
        undo("voice change")
        precondition(model.scene.cues[0].actor == .peach && model.scene.cues[0].voice == .boss && model.scene.cues[0].caption=="Line one")
        undo("caption edit")
        precondition(model.scene.cues[0].caption=="Line 1" && !model.dirty && model.undoAction==nil)
        for action in ["caption edit","voice change","speaker change","take replacement"] {redo(action)}
        precondition(model.scene.frames==[12,8,10] && model.scene.cues[0].actor == .sky && model.dirty)
        for _ in 0..<4 {model.restoreLines()}
        precondition(!model.dirty)

        // Undoing a move keeps words still being typed. They follow as the
        // next step, and Redo survives both.
        model.move(0,1)
        model.typeCaption("Still typing",on:ids[0])
        undo("line move")
        precondition(model.scene.cues.map(\.id)==ids && model.scene.cues[0].caption=="Still typing")
        undo("caption edit")
        precondition(model.scene.cues[0].caption=="Line 1" && !model.dirty && model.undoAction==nil)
        redo("caption edit")
        redo("line move")
        precondition(model.scene.cues[1].id==ids[0] && model.scene.cues[1].caption=="Still typing" && model.index==1)
        undo("line move")
        undo("caption edit")

        // Selecting another line ends typing, so its words now go first.
        model.move(0,1)
        model.typeCaption("Finished",on:ids[0])
        model.focus(2)
        undo("caption edit")
        precondition(model.index==1 && model.scene.cues[1].caption=="Line 1")
        undo("line move")

        // Two sessions on the same line undo newest first.
        model.typeCaption("First pass",on:ids[0])
        model.commitCaption()
        model.typeCaption("Second pass",on:ids[0])
        undo("caption edit")
        precondition(model.scene.cues[0].caption=="First pass")
        undo("caption edit")
        precondition(model.scene.cues[0].caption=="Line 1" && !model.dirty)

        // An added line keeps its unfinished words and later edits.
        model.add()
        let added=model.scene.cues[3].id
        model.typeCaption("Draft",on:added)
        undo("added line")
        precondition(model.scene.cues.count==3 && model.undoAction==nil && !model.dirty)
        redo("added line")
        precondition(model.scene.cues[3].id==added && model.scene.cues[3].caption=="Draft" && model.index==3)
        model.setSpeaker(.peach,on:added)
        precondition(model.scene.cues[3].actor == .peach)
        model.setSpeaker(.sky,on:added)
        model.drop(3)
        undo("line removal")
        precondition(model.scene.cues[3].actor == .sky && model.scene.cues[3].caption=="Draft")
        undo("speaker change")
        precondition(model.scene.cues[3].actor == .peach && model.scene.cues[3].caption=="Draft")
        undo("speaker change")
        undo("added line")

        // A new edit clears Redo. Names and picture captions count as changes.
        model.setVoice(.natural,on:ids[0])
        model.restoreLines()
        model.setSpeaker(.sky,on:ids[0])
        precondition(model.redoAction==nil)
        undo("speaker change")
        model.scene.peach="Mira"
        precondition(model.dirty)
        model.scene.peach="Peach"
        model.scene.drawCaptions=false
        precondition(model.dirty)
        model.scene.drawCaptions=true
        precondition(!model.dirty)

        // Text and roles are cheap, audio is not.
        for i in 0..<Director.undoLimit+5 {model.setSpeaker(i%2==0 ? .sky : .peach,on:ids[0])}
        var count=0
        while model.undoAction != nil && count<200 {model.restoreLines();count+=1}
        precondition(count==Director.undoLimit)
        for i in 0..<Director.takeLimit+4 {
            model.replace(0,with:take(12000))
            model.setVoice(i%2==0 ? .natural : .squeaky,on:ids[0])
        }
        var takes=0
        count=0
        while let action=model.undoAction,count<200 {if action=="take replacement" {takes+=1};model.restoreLines();count+=1}
        precondition(takes==Director.takeLimit && count<=Director.undoLimit)

        // Closing asks only when something would be lost.
        while model.undoAction != nil {model.restoreLines()}
        await model.openProject(file)
        precondition(model.leavePrompt==nil && model.mayLeave(ask:{_ in fatalError("Clean script asked")}))
        model.typeCaption("Unsaved",on:model.scene.cues[0].id)
        precondition(!model.mayLeave(ask:{ prompt in
            precondition(prompt.offersSave && !model.mayLeave(ask:{_ in fatalError("Asked twice")}))
            return .stay
        }))
        precondition(model.dirty && model.undoAction=="caption edit" && model.scene.cues[0].caption=="Unsaved")
        var saves=0
        precondition(!model.mayLeave(ask:{_ in .save},save:{saves+=1}) && saves==0)
        try await Task.sleep(for:.milliseconds(20))
        precondition(saves==1)
        // A retired save request or work that lands behind the prompt stays.
        precondition(!model.mayLeave(ask:{_ in .save},save:{saves+=1}))
        model.typeCaption("Later",on:model.scene.cues[0].id)
        try await Task.sleep(for:.milliseconds(20))
        precondition(saves==1)
        precondition(!model.mayLeave(ask:{_ in model.typeCaption("Changed",on:model.scene.cues[0].id);return .discard}))
        precondition(model.scene.cues[0].caption=="Changed" && model.status.contains("changed while closing"))
        precondition(model.mayLeave(ask:{_ in .discard}) && model.scene.cues[0].caption=="Changed")
        model.importing=true
        precondition(!model.mayLeave(ask:{precondition(!$0.offersSave && $0.detail.contains("unsaved"));return .stay}) && model.importing)
        model.importing=false
        print("PASS closing asks once for unsaved or active work, keeps late changes, offers Save and leaves clean scripts alone")

        // Opening another revision or starting an episode drops unfinished steps.
        await model.openProject(file)
        model.typeCaption("Open edit",on:model.scene.cues[0].id)
        await model.openProject(file)
        precondition(model.undoAction==nil && !model.dirty && model.scene.cues[0].caption=="Line 1")
        model.typeCaption("Before episode",on:model.scene.cues[0].id)
        model.startEpisode(for:model.requestEpisode()!)
        precondition(model.undoAction==nil && model.redoAction==nil && model.dirty)
        let unchanged=try Data(contentsOf:file)
        precondition(unchanged==bytes)
        print("PASS speaker, voice and caption history, stale and busy edits refused, typing sessions, move while typing, added and removed lines, saved state, 64-step and 16-take limits")
    }
}
