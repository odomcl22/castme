import AppKit
import Darwin

// Synthetic takes only. Every folder is inside the test's scratch directory.
extension SceneTest {
    private static func need(_ ok:Bool,_ reason:@autoclosure ()->String,line:Int=#line) throws {
        if !ok {throw StageFailure("CrashRecovery.swift:\(line) "+reason())}
    }
    private static func list(_ root:URL,_ suffix:String="") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath:root.path)) ?? []).filter {$0 != ".lock" && $0.hasSuffix(suffix)}.sorted()
    }
    private static func mode(_ url:URL) -> mode_t {
        var info=stat()
        return lstat(url.path,&info)==0 ? info.st_mode & 0o777 : 0
    }
    // Every value names its edit, so a mix of two edits can't pass.
    private static func script(_ edit:Int,lines:Int=2,count:Int=24000) -> Scene {
        var scene=Scene(peach:"Plum",sky:"Moss")
        while scene.cues.count<lines {scene.add()}
        for i in scene.cues.indices {
            scene.cues[i].caption="Edit \(edit) line \(i)"
            scene.cues[i].voice=Voice.allCases[(edit+i)%3]
            scene.cues[i].recording=Recording(filename:"Take \(edit).wav",samples:Array(repeating:Float(edit%1000+1)/4096,count:count))
        }
        return scene
    }
    private static func same(_ a:Scene,_ b:Scene) -> Bool {
        a.peach==b.peach && a.sky==b.sky && a.drawCaptions==b.drawCaptions && a.cues.count==b.cues.count &&
        zip(a.cues,b.cues).allSatisfy {
            $0.actor==$1.actor && $0.caption==$1.caption && $0.voice==$1.voice && $0.missingName==$1.missingName &&
            $0.recording?.filename==$1.recording?.filename && $0.recording?.samples==$1.recording?.samples
        }
    }
    @MainActor private static func until(_ reason:String,line:Int=#line,_ ready:()->Bool) async throws {
        let deadline=ContinuousClock.now.advanced(by:.seconds(8))
        while !ready() {
            try need(ContinuousClock.now<deadline,"Timed out waiting for "+reason,line:line)
            try await Task.sleep(for:.milliseconds(5))
        }
    }
    @MainActor private static func director(_ root:URL,ask:@escaping (Director.RestorePrompt)->Director.Restoring={_ in
        fatalError("Unexpected recovery prompt")
    }) async throws -> Director {
        let model=Director()
        model.recoveryDelay = .milliseconds(20)
        model.recoveryRetry = .milliseconds(40)
        await model.startRecovery(at:root,ask:ask).value
        return model
    }
    // Leave a copy the way a crash does, with no owner.
    private static func abandon(_ scene:Scene,_ root:URL,selection:Int=0) throws -> URL {
        let store=try RecoveryStore(root)
        let before=Set(list(root,".castme"))
        try need(try store.write(scene,selection:selection,ticket:store.ticket),"No copy")
        return root.appendingPathComponent(Set(list(root,".castme")).subtracting(before).first!)
    }

    @MainActor static func recoveryChild() async throws -> Never {
        let root=URL(fileURLWithPath:ProcessInfo.processInfo.environment["CASTME_RECOVERY_CHILD"]!,isDirectory:true)
        let model=Director()
        model.recoveryDelay = .zero
        await model.startRecovery(at:root) {_ in fatalError("Unexpected recovery prompt")}.value
        for edit in 1...100000 {
            model.scene=script(edit,lines:8,count:Dialogue.limit)
            print("EDIT \(edit)")
            try await Task.sleep(for:.milliseconds(30))
        }
        exit(1)
    }

    // Even rounds wait for a write to begin. Odd rounds kill at a set delay.
    @MainActor private static func kill(_ round:Int,_ work:URL) async throws -> (partials:Int,edit:Int) {
        let root=work.appendingPathComponent("Killed \(round)",isDirectory:true)
        let child=Process()
        child.executableURL=URL(fileURLWithPath:CommandLine.arguments[0])
        child.arguments=[work.path]
        child.environment=ProcessInfo.processInfo.environment.merging(["CASTME_RECOVERY_CHILD":root.path]){$1}
        child.standardOutput=FileHandle.nullDevice
        try child.run()
        defer {if child.isRunning {Darwin.kill(child.processIdentifier,SIGKILL)}}
        try await until("a first copy") {!list(root,".castme").isEmpty}
        try await Task.sleep(for:.milliseconds(round*13))
        if round%2==0 {
            let deadline=ContinuousClock.now.advanced(by:.seconds(8))
            while list(root,".partial").isEmpty {
                try need(ContinuousClock.now<deadline,"No write began")
                usleep(200)
            }
            usleep(UInt32(round)*400)
        }
        Darwin.kill(child.processIdentifier,SIGKILL)
        child.waitUntilExit()
        try need(child.terminationReason == .uncaughtSignal,"The child ended by itself")
        let partials=list(root,".partial").count
        let store=try RecoveryStore(root)
        try need(list(root,".partial").isEmpty,"An interrupted write remained")
        let copies=store.waiting()
        try need(copies.count==1,"Found \(copies.count) copies")
        let opened=try Project.open(copies[0].url)
        let edit=Int(opened.scene.cues[0].caption.split(separator:" ")[1])!
        try need(opened.missing.isEmpty && same(opened.scene,script(edit,lines:8,count:Dialogue.limit)),"Edit \(edit) is incomplete")
        try FileManager.default.removeItem(at:root)
        return (partials,edit)
    }
    @MainActor static func forcedKills(_ work:URL) async throws {
        var interrupted=0, edits=Set<Int>()
        for round in 0..<24 {
            let result=try await kill(round,work)
            interrupted+=result.partials
            edits.insert(result.edit)
        }
        try need(interrupted>=4,"Only \(interrupted) kills landed during a write")
        print("PASS 24 forced kills with eight 12-second takes. \(interrupted) landed during a write, and every copy opened complete (\(edits.count) different edits)")
    }

    @MainActor static func crashRecovery(_ work:URL) async throws {
        let fm=FileManager.default
        func folder() -> URL {work.appendingPathComponent("Recovery "+UUID().uuidString,isDirectory:true)}

        // A clean script leaves nothing. An edited one gets one private copy.
        var root=folder()
        var model=try await director(root)
        try need(model.protection == .on && list(root).isEmpty,"A new script made a copy")
        try need(mode(root)==0o700 && mode(root.appendingPathComponent(".lock"))==0o600,"The folder isn't private")
        try need(try root.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup==true,"Backups include the folder")
        var expected=script(7,lines:4)
        expected.drawCaptions=false
        expected.cues[2].recording=nil
        expected.cues[2].missingName="Lost.wav"
        model.scene=expected
        model.focus(3)
        try await until("a copy") {list(root,".castme").count==1}
        let copy=root.appendingPathComponent(list(root,".castme")[0])
        try need(mode(copy)==0o600,"The copy isn't private")
        model.setSpeaker(.peach,on:model.scene.cues[3].id)
        expected=model.scene
        try await until("the newer copy") {(try? Project.open(copy)).map {same($0.scene,expected)} ?? false}
        try need(list(root,".castme")==[copy.lastPathComponent],"Copies piled up")
        // A second CastMe must not offer, replace or delete the first one's work.
        do {_=try RecoveryStore(root);throw StageFailure("Two owners")} catch RecoveryStore.Failure.busy {}
        let second=Director()
        second.recoveryDelay = .milliseconds(20)
        second.recoveryRetry = .milliseconds(40)
        await second.startRecovery(at:root) {_ in fatalError("Offered a live script")}.value
        try need(second.unprotected && second.safetyNote.contains("Another CastMe is open"),"Second app looked protected")
        second.scene.cues[0].caption="Second"
        try await Task.sleep(for:.milliseconds(150))
        try need(list(root)==[copy.lastPathComponent] && same(try Project.open(copy).scene,expected),"Second app changed the copy")
        second.stop()
        model.stop()
        try need(list(root).isEmpty,"Start over left \(list(root))")
        print("PASS one private copy follows the script, a second CastMe is refused, Start over deletes it")

        // Restore exact work, then continue in the same file.
        root=folder()
        expected.cues[2].missingName=nil
        expected.cues[2].recording=Recording(filename:"Back.wav",samples:Array(repeating:0.125,count:12345))
        let left=try abandon(expected,root,selection:2)
        let bytes=try Data(contentsOf:left)
        var prompts=[Director.RestorePrompt]()
        model=try await director(root) {prompts.append($0);return .later}
        try need(prompts.count==1 && prompts[0].readable && prompts[0].detail.contains("4-line") && prompts[0].detail.contains("Edit 7 line 0"),"Wrong prompt")
        try need(!model.dirty && model.leavePrompt==nil && model.status.contains("kept"),"Decide later changed the script")
        // Work after that answer gets its own copy and cleanup.
        model.scene.cues[0].caption="New work"
        try await until("a second copy") {list(root,".castme").count==2}
        model.stop()
        try need(try list(root)==[left.lastPathComponent] && Data(contentsOf:left)==bytes,"Decide later lost the copy")
        withExtendedLifetime(model) {}
        model=Director()
        model=try await director(root) {_ in .restore}
        try need(same(model.scene,expected) && model.index==2,"Restored a different script")
        try need(model.dirty && model.undoAction==nil && model.projectName=="Recovered script" && model.leavePrompt?.offersSave==true,"Restored work looks saved")
        try need(list(root)==[left.lastPathComponent],"Restore left a gap")
        model.typeCaption("After restoring",on:model.scene.cues[2].id)
        model.commitCaption()
        try await until("the continued copy") {(try? Project.open(left))?.scene.cues[2].caption=="After restoring"}
        model.restoreLines()
        try need(same(model.scene,expected) && model.dirty && fm.fileExists(atPath:left.path),"Undo marked restored work saved")
        let saved=work.appendingPathComponent("Recovered.castme")
        await model.saveProject(to:saved)
        try need(!model.dirty && list(root).isEmpty && same(try Project.open(saved).scene,expected),"Save didn't finish recovery")
        print("PASS restored names, speakers, voices, captions, samples and selection. Decide later kept exact bytes, saving removed the copy")

        // Every way to finish with a script removes its copy.
        for action in ["undo","open","episode","discard","delay"] {
            model.typeCaption("Edit for "+action,on:model.scene.cues[model.index].id)
            if action != "delay" {try await until("a copy before "+action) {list(root,".castme").count==1}}
            switch action {
            case "undo": model.restoreLines()
            case "open": await model.openProject(saved)
            case "episode":
                model.startEpisode(for:model.requestEpisode()!)
                try need(list(root).isEmpty,"New episode kept the last one")
                try await until("the new episode") {list(root,".castme").count==1}
                try need(try Project.open(root.appendingPathComponent(list(root,".castme")[0])).scene.cues.allSatisfy {$0.recording==nil},"Kept discarded audio")
                model.stop()
            case "discard":
                try need(model.mayLeave(ask:{_ in .discard}),"Couldn't leave")
                await model.finishJobs()?.value
            default: model.restoreLines()
            }
            try need(!model.dirty && list(root).isEmpty,action+" left \(list(root))")
            // A write that was already under way must not bring it back.
            try await Task.sleep(for:.milliseconds(80))
            try need(list(root).isEmpty,action+" brought back \(list(root))")
            if action=="discard" {await model.openProject(saved)}
        }
        do {
            let race=folder(), store=try RecoveryStore(race), held=store.ticket
            let published=try store.write(expected,selection:0,ticket:held) {
                try! store.clear()
                precondition(list(race).isEmpty,"Clearing left \(list(race))")
            }
            try need(try !published && list(race).isEmpty && !store.write(expected,selection:0,ticket:held),"A late write returned")
        }
        print("PASS Undo to saved, Open, New episode, discard and early Undo removed the copy, including one still being written")

        // Damage, foreign files and several copies.
        root=folder()
        let good=try abandon(script(1),root), audio=try abandon(script(2),root), header=try abandon(script(3),root), empty=try abandon(script(4),root)
        var data=try Data(contentsOf:audio)
        data[data.count-3] ^= 0x40
        try data.write(to:audio)
        data=try Data(contentsOf:header)
        data[60] ^= 1
        try data.write(to:header)
        try Data().write(to:empty)
        let link=root.appendingPathComponent(UUID().uuidString+".castme"), note=root.appendingPathComponent("Notes.castme")
        try fm.createSymbolicLink(at:link,withDestinationURL:saved)
        try Data("Mine".utf8).write(to:note)
        for (age,file) in [good,audio,header,empty].enumerated() {
            try fm.setAttributes([.modificationDate:Date(timeIntervalSinceNow:Double(age-10)*60)],ofItemAtPath:file.path)
        }
        prompts=[]
        model=Director()
        model=try await director(root) {prompts.append($0);return $0.readable ? .restore : .delete}
        try need(prompts.map(\.readable)==[false,false,true] && prompts[2].detail.contains("missing on line 2"),"Wrong order or damage report")
        try need(!fm.fileExists(atPath:header.path) && !fm.fileExists(atPath:empty.path) && fm.fileExists(atPath:good.path),"Wrong copy removed")
        try need(model.missingLines==[2] && model.index==1 && model.scene.cues[0].caption=="Edit 2 line 0","Lost readable lines")
        model.stop()
        try need(!fm.fileExists(atPath:audio.path) && fm.fileExists(atPath:good.path) && fm.fileExists(atPath:note.path) &&
                 (try? fm.destinationOfSymbolicLink(atPath:link.path)) != nil && fm.fileExists(atPath:saved.path),"Removed a file it doesn't own")
        print("PASS damaged copies are reported, only chosen copies are deleted, readable lines return, other files are untouched")

        let shown=prompts[2].alert.buttons, broken=prompts[0].alert.buttons
        try need(shown.map(\.title)==["Restore script","Decide later","Delete it"] && shown.map(\.keyEquivalent)==["\r","\u{1b}",""],"Wrong alert keys")
        try need(broken.map(\.title)==["Keep the copy","Delete it"] && broken.map(\.keyEquivalent)==["\r",""],"Wrong damage alert keys")

        // Work that begins before or behind the prompt always wins.
        let before=try Data(contentsOf:good)
        model=Director()
        model.scene.cues[0].caption="Already typing"
        await model.startRecovery(at:root) {_ in fatalError("Offered over new work")}.value
        try need(model.scene.cues[0].caption=="Already typing" && model.status.contains("waiting"),"Lost early work")
        model.stop()
        model=Director()
        await model.startRecovery(at:root) { _ in
            model.scene.cues[0].caption="Behind the alert"
            return .restore
        }.value
        try need(model.scene.cues[0].caption=="Behind the alert" && model.projectName=="Untitled","Replaced work behind the prompt")
        model.stop()
        try need(try Data(contentsOf:good)==before,"Changed a waiting copy")

        // Failures are visible, keep the last copy and recover by themselves.
        root=folder()
        model=Director()
        model=try await director(root)
        model.scene.cues[0].caption="Before"
        try await until("a copy") {list(root,".castme").count==1}
        let last=root.appendingPathComponent(list(root,".castme")[0])
        try fm.setAttributes([.posixPermissions:0o500],ofItemAtPath:root.path)
        model.scene.cues[0].caption="Blocked"
        try await until("a warning") {model.unprotected}
        try need(try Project.open(last).scene.cues[0].caption=="Before" && model.scene.cues[0].caption=="Blocked","A failed write lost work")
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:root.path)
        try await until("protection again") {model.protection == .on && (try? Project.open(last))?.scene.cues[0].caption=="Blocked"}
        try fm.moveItem(at:root,to:folder())
        model.scene.cues[0].caption="Moved"
        try await until("a new folder") {list(root,".castme").count==1}
        model.stop()
        let target=folder(), alias=folder()
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        try fm.createSymbolicLink(at:alias,withDestinationURL:target)
        do {_=try RecoveryStore(alias);throw StageFailure("Followed a link")} catch RecoveryStore.Failure.unavailable {}
        try need(list(target).isEmpty,"Wrote through a link")
        print("PASS new work wins over the prompt, failed writes warn and keep the last copy, protection returns, linked folder refused")

        for bad in [Float.nan,.infinity,-.infinity] {
            for spot in [0,23999] {
                var samples=[Float](repeating:.greatestFiniteMagnitude,count:24000)
                try need(Project.finite(samples),"Refused finite samples")
                samples[spot]=bad
                try need(!Project.finite(samples),"Accepted \(bad)")
            }
        }
        let clock=ContinuousClock(), large=script(9,lines:8,count:Dialogue.limit)
        let store=try RecoveryStore(folder())
        var times=[Duration]()
        for _ in 0..<5 {times.append(try clock.measure {try store.write(large,selection:0,ticket:store.ticket)})}
        let clearing=try clock.measure {try store.clear()}
        print("PASS largest script, 96 seconds of audio, copied in \(times.max()!) at most and cleared in \(clearing)")
    }
}
