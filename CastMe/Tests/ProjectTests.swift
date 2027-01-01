import Foundation
import CryptoKit

extension SceneTest {
    @MainActor
    static func panelAnswers(_ work:URL) async throws {
        let model=Director()
        defer {model.stop()}
        let file=work.appendingPathComponent("Again.castme")
        let stale=work.appendingPathComponent("Late.castme")
        try Project.save(Scene(),selection:0,to:file)
        await model.openProject(file)
        model.scene.cues[0].caption="Keep this edit"
        let edited=model.scriptID
        let bytes=try Data(contentsOf:file)
        func kept() throws {
            precondition(model.scriptID==edited && model.dirty && model.projectName==file.lastPathComponent)
            precondition(model.scene.cues[0].caption=="Keep this edit" && !model.busy)
            precondition(!FileManager.default.fileExists(atPath:stale.path))
            let current=try Data(contentsOf:file)
            precondition(current==bytes)
        }
        let save=model.saveCopy {
            model.chooseProject {nil}
            return stale
        }
        await save?.value
        try kept()
        let open=model.chooseProject {
            model.saveCopy {nil}
            return file
        }
        await open?.value
        try kept()
        let queued=model.saveCopy {stale}
        model.chooseProject {nil}
        await queued?.value
        try kept()
        for opening in [true,false] {
            let editBack:()->URL?={
                model.scene.cues[0].caption="Temporary"
                model.scene.cues[0].caption="Keep this edit"
                return opening ? file : stale
            }
            let job=opening ? model.chooseProject(choosing:editBack) : model.saveCopy(choosing:editBack)
            await job?.value
            try kept()
        }
        print("PASS nested cancellation and caption round trips retired Open, Save and queued Save, with the same path and original bytes")
        let reset=model.beginChoice()!
        let replacement=model.beginChoice()!
        model.answer(reset){model.stop()}
        model.answer(replacement){}
        model.answer(replacement){model.stop()}
        try kept()
        let fresh=work.appendingPathComponent("Deliberate.castme")
        await model.saveCopy {fresh}?.value
        let saved=try Project.open(fresh)
        precondition(!model.dirty && saved.scene.cues[0].caption=="Keep this edit")
        let old=model.beginChoice()!
        await model.chooseProject {file}?.value
        let reopened=model.scriptID
        precondition(reopened != edited && model.projectName==file.lastPathComponent)
        await model.chooseProject {file}?.value
        let again=model.scriptID
        model.answer(old){model.stop()}
        precondition(again != reopened && model.scriptID==again && model.projectName==file.lastPathComponent)
        var count=0
        let current=model.beginChoice()!
        model.answer(current){count+=1}
        model.answer(current){count+=1}
        precondition(count==1)
        print("PASS one-use confirmations, explicit Save retry and repeated Open of identical project bytes")
    }
    @MainActor
    static func changedInputs(_ work:URL) async throws {
        let model=Director()
        defer {model.stop()}
        model.scene.cues[0].missingName="Lost.wav"
        let initial=model.scene.cues[0].id
        let selectedWAV=work.appendingPathComponent("Selected.wav")
        let otherWAV=work.appendingPathComponent("Replacement.wav")
        try silence(selectedWAV,rate:48000,channels:1,count:24000)
        try silence(otherWAV,rate:48000,channels:1,count:36000)
        let queued=model.importTake(selectedWAV,for:model.draft)!
        try Data(contentsOf:otherWAV).write(to:selectedWAV,options:.atomic)
        await queued.value
        precondition(model.scene.cues[0].id==initial && model.missingLines==[1])
        precondition(model.scene.cues[0].recording==nil && model.status.contains("changed"))
        let retry=model.importTake(selectedWAV,for:model.draft)!
        await retry.value
        precondition(model.scene.cues[0].recording?.samples.count==36000 && model.missingLines.isEmpty)
        // Replace an already decoded file with a new inode of identical size.
        let sameBytes=try Data(contentsOf:selectedWAV)
        model.afterInputRead={try sameBytes.write(to:selectedWAV,options:.atomic)}
        let late=model.importTake(selectedWAV,for:model.draft)!
        await late.value
        model.afterInputRead=nil
        precondition(model.status.contains("changed") && !model.busy)
        let removed=model.importTake(selectedWAV,for:model.draft)!
        try FileManager.default.removeItem(at:selectedWAV)
        await removed.value
        precondition(model.status.contains("changed") && model.scene.cues[0].recording?.samples.count==36000)
        print("PASS 24,000 to 36,000-frame WAV swap blocked, deliberate relink passed, equal-size replacement and removal refused")

        let first=work.appendingPathComponent("First choice.castme")
        let second=work.appendingPathComponent("Second choice.castme")
        var script=Scene()
        script.cues[0].caption="Rain"
        try Project.save(script,selection:0,to:first)
        script.cues[0].caption="Snow"
        try Project.save(script,selection:0,to:second)
        let replacement=try Data(contentsOf:second)
        let original=try Data(contentsOf:first)
        precondition(original.count==replacement.count)
        model.focus(1)
        let queuedOpen=model.queueProject(first,for:model.draft)!
        try replacement.write(to:first,options:.atomic)
        await queuedOpen.value
        precondition(model.status.contains("changed") && model.index==1 && model.dirty)
        model.afterInputRead={
            let handle=try FileHandle(forWritingTo:first)
            defer {try? handle.close()}
            try handle.write(contentsOf:original)
            try handle.synchronize()
        }
        await model.openProject(first)
        precondition(model.status.contains("changed") && model.index==1 && model.scene.cues[0].id==initial)
        model.afterInputRead={model.scene.cues[1].caption="Local change"}
        await model.openProject(first)
        model.afterInputRead=nil
        precondition(!model.busy && model.dirty && model.index==1 && model.scene.cues[1].caption=="Local change")
        precondition(model.scene.cues[0].recording?.samples.count==36000)
        await model.openProject(first)
        precondition(!model.dirty && model.index==0 && model.scene.cues[0].caption=="Rain")
        print("PASS equal-size project swap, in-place rewrite after read and late local edits kept draft, selection and take intact. Retry opened Rain.")
    }

    @MainActor
    static func delayedActions(_ work:URL) async throws {
        let model=Director()
        defer {model.stop()}
        let source=work.appendingPathComponent("Take A.caf")
        let alternate=work.appendingPathComponent("Take B.caf")
        let staleCopy=work.appendingPathComponent("Wrong draft.castme")
        let copy=work.appendingPathComponent("Selected.castme")
        try silence(source,rate:48000,channels:1,count:24000)
        try silence(alternate,rate:48000,channels:1,count:24000)
        try await episodeAnswers(work)
        try await panelAnswers(work)
        try await queuedProject(work)
        try privateStages(work)
        try await changedInputs(work)
        model.add()
        model.scene.cues[2].missingName="Missing.wav"
        let original=model.draft
        let line=model.scene.cues[2].id
        model.move(2,-1)
        precondition(model.importTake(source,for:original)==nil)
        let moved=model.draft
        model.drop(1)
        precondition(model.importTake(source,for:moved)==nil)
        model.restoreLines()
        precondition(model.scene.cues[1].id==line && model.importTake(source,for:moved)==nil)
        let selected=model.draft
        model.focus(0)
        model.focus(1)
        precondition(model.importTake(source,for:selected)==nil)
        precondition(model.missingLines==[2] && model.redoAction=="line removal")
        print("PASS relink rejected after reorder, removal, Undo restoring the same UUID and selection round trip")

        let fresh=model.draft
        let job=model.importTake(source,for:fresh)!
        precondition(model.importing && model.importTake(alternate,for:model.draft)==nil)
        model.restoreLines(redo:true)
        model.restoreLines()
        await model.saveProject(to:staleCopy)
        await job.value
        precondition(!model.busy && model.missingLines.isEmpty && model.scene.cues[1].id==line)
        precondition(model.scene.cues[1].recording?.filename==source.lastPathComponent &&
                     model.scene.cues[1].recording?.samples.count==24000 && model.redoAction==nil)
        precondition(model.scene.cues[0].recording==nil && model.scene.cues[2].recording==nil)
        await model.saveProject(to:staleCopy,for:fresh)
        let beforeSave=model.draft
        await model.saveProject(to:copy,for:beforeSave)
        precondition(!model.dirty && model.projectName==copy.lastPathComponent)
        precondition(model.importTake(alternate,for:beforeSave)==nil)
        let beforeEdit=model.draft
        model.scene.cues[1].caption="New caption"
        await model.openProject(copy,for:beforeEdit)
        precondition(model.dirty && model.scene.cues[1].caption=="New caption")
        let prior=model.draft
        await model.openProject(copy,for:prior)
        precondition(model.scene.cues[1].id != line && !model.dirty && model.undoAction==nil)
        precondition(model.importTake(alternate,for:prior)==nil)
        await model.saveProject(to:staleCopy,for:prior)
        precondition(!FileManager.default.fileExists(atPath:staleCopy.path))
        print("PASS current silent relink and project round trip, busy Undo/Redo and duplicate import blocked, stale save/open ignored")

        // Stop before the task can commit. Reuse the exact cue IDs, then
        // launch another take on the same selected cue before yielding.
        let current=model.scene
        let oldJob=model.importTake(source,for:model.draft)!
        model.stop()
        model.scene=current
        model.focus(1)
        let nextJob=model.importTake(alternate,for:model.draft)!
        await oldJob.value
        await nextJob.value
        precondition(!model.busy && model.scene.cues[1].recording?.filename==alternate.lastPathComponent)
        let inFlight=model.importTake(source,for:model.draft)!
        model.scene.cues.swapAt(0,1)
        await inFlight.value
        precondition(model.scene.cues[0].recording?.filename==alternate.lastPathComponent &&
                     model.scene.cues[1].recording==nil && !model.busy)
        print("PASS superseded completion ignored across reset with reused IDs and a mid-import order change")
    }

    @MainActor
    static func projectHistory(_ work:URL) async throws {
        let saved=work.appendingPathComponent("Before.castme")
        let after=work.appendingPathComponent("After.castme")
        let controller=Director()
        defer {controller.stop()}
        var scene=Scene()
        while scene.cues.count < Scene.limit {scene.add()}
        for i in scene.cues.indices {
            scene.cues[i].caption="Line \(i+1)"
            scene.cues[i].voice=Voice.allCases[i%3]
            scene.cues[i].recording=Recording(filename:"Take-\(i).wav",
                samples:Array(repeating:0,count:24000+i*2000))
        }
        controller.scene=scene
        controller.focus(7)
        await controller.saveProject(to:saved)
        precondition(!controller.dirty && controller.index==7)
        let reference=try Data(contentsOf:saved)
        func checkLine(_ a:Cue,_ b:Cue) {
            precondition(a.actor==b.actor && a.caption==b.caption && a.voice==b.voice)
            precondition(a.recording?.filename==b.recording?.filename && a.recording?.samples==b.recording?.samples)
        }
        for i in stride(from:7,to:0,by:-1) {
            controller.move(i,-1)
            checkLine(controller.scene.cues[i-1],scene.cues[7])
        }
        controller.drop(0)
        precondition(controller.scene.cues.count==7 && controller.dirty)
        for i in 0..<8 {
            controller.restoreLines()
            precondition(controller.index==i && controller.scene.cues.count==8)
            checkLine(controller.scene.cues[i],scene.cues[7])
        }
        precondition(!controller.dirty && controller.undoAction==nil &&
                     controller.scene.cues.map(\.id)==scene.cues.map(\.id))
        for _ in 0..<8 {controller.restoreLines(redo:true)}
        precondition(controller.dirty && controller.scene.cues.count==7 && controller.redoAction==nil)
        controller.restoreLines()
        await controller.saveProject(to:after)
        precondition(!controller.dirty && controller.redoAction != nil)
        let reopened=try Project.open(after)
        precondition(reopened.scene.cues.count==8 && reopened.selection==0)
        for i in 0..<8 {checkLine(reopened.scene.cues[i],scene.cues[(i+7)%8])}
        controller.restoreLines(redo:true)
        await controller.openProject(work.appendingPathComponent("absent.castme"))
        precondition(controller.undoAction != nil && controller.scene.cues.count==7 && controller.dirty)
        controller.restoreLines()
        precondition(controller.scene.cues.count==8 && !controller.dirty)
        // Replacing the restored take must clear any old deletion redo.
        controller.replace(0,with:Recording(filename:"Updated.wav",samples:Array(repeating:0,count:24000)))
        precondition(controller.redoAction==nil && controller.dirty)
        controller.restoreLines()
        precondition(controller.scene.cues[0].recording?.filename=="Take-7.wav" && !controller.dirty)
        controller.restoreLines()
        precondition(controller.scene.cues[1].recording?.filename=="Take-7.wav" && controller.dirty)
        controller.restoreLines(redo:true)
        controller.restoreLines(redo:true)
        precondition(controller.scene.cues[0].recording?.filename=="Updated.wav" && controller.dirty)
        await controller.openProject(saved)
        precondition(controller.undoAction==nil && controller.redoAction==nil && !controller.dirty)
        for i in 0..<Director.undoLimit+9 {controller.move(i%2,i%2==0 ? 1 : -1)}
        var count=0
        while controller.undoAction != nil && count < Director.undoLimit+20 { controller.restoreLines(); count += 1 }
        precondition(count==Director.undoLimit && controller.undoAction==nil)
        controller.add()
        controller.move(1,-1)
        precondition(controller.redoAction==nil)
        let unchanged=try Data(contentsOf:saved)
        precondition(unchanged==reference)
        print("PASS eight-line history, 7 reorders and removal, 8 undos and redos, saved selection and audio, replacement, failed open, reset and history bound")
    }

    @MainActor
    static func projects(_ source:Scene, work:URL) async throws -> Scene {
        try await projectHistory(work)
        func file(_ name:String)->URL {work.appendingPathComponent(name).appendingPathExtension("castme")}
        let target=file("dialogue")
        let controller=Director()
        controller.scene=source
        controller.index=1
        precondition(controller.scene.drawCaptions)
        controller.scene.drawCaptions=false
        controller.scene.peach="Café"
        controller.scene.sky="Mochi"
        controller.scene.cues[1].caption="Box saved. 🍕"
        precondition(controller.dirty)
        await controller.saveProject(to:target)
        precondition(!controller.dirty && !controller.busy && controller.projectName==target.lastPathComponent)
        let original=try Data(contentsOf:target)
        let metadata=try FileManager.default.attributesOfItem(atPath:target.path)
        precondition((metadata[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let offset=44+original[8..<12].reduce(0){$0*256+Int($1)}
        let manifest=String(decoding:original[44..<offset],as:UTF8.self)
        precondition(!manifest.contains(work.path))
        controller.stop()
        await controller.openProject(target)
        precondition(controller.scene.ready && controller.index==1 && !controller.dirty)
        precondition(!controller.scene.drawCaptions)
        precondition(controller.scene.peach=="Café" && controller.scene.sky=="Mochi")
        precondition(controller.scene.cues[1].caption=="Box saved. 🍕")
        for i in source.cues.indices {
            let a=source.cues[i],b=controller.scene.cues[i]
            precondition(a.actor==b.actor && a.voice==b.voice)
            precondition(a.recording?.samples==b.recording?.samples)
            precondition(a.recording?.filename==b.recording?.filename)
        }
        controller.scene.cues[1].caption="Edited and unsaved"
        await controller.saveProject(to:target)
        precondition(controller.dirty && controller.status.contains("already in use"))
        let unchanged=try Data(contentsOf:target)
        precondition(unchanged==original)
        let link=file("alias")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:target)
        mustFail { _=try Project.open(link) }
        mustFail { try Project.save(source,selection:0,to:link) }
        let linkedBytes=try Data(contentsOf:target)
        precondition(linkedBytes==original)
        mustFail { try Project.save(source,selection:0,to:work.appendingPathComponent("movie.mp4")) }
        mustFail { try Project.save(source,selection:44,to:file("out-of-range")) }
        let leftovers=try FileManager.default.contentsOfDirectory(atPath:work.path)
        precondition(!leftovers.contains{$0.hasSuffix(".castme-part")})
        print("PASS versioned project round trip, names, selection, audio, permissions, edit tracking and collision protection")

        var changed=original
        changed[44] ^= 1
        try changed.write(to:file("bad-script"))
        let previous=controller.scene.cues.map(\.id)
        await controller.openProject(file("bad-script"))
        precondition(controller.scene.cues.map(\.id)==previous && controller.dirty && controller.index==1)
        precondition(controller.scene.cues[1].caption=="Edited and unsaved")
        precondition(controller.status.contains("damaged"))
        for (name,bytes) in [("empty",Data()),("header",Data(original.prefix(40))),("suffix",original+Data([1]))] {
            try bytes.write(to:file(name))
            mustFail { _=try Project.open(file(name)) }
        }
        // A valid checksum cannot turn an unsupported project version into v1.
        var object=try JSONSerialization.jsonObject(with:Data(original[44..<offset])) as! [String:Any]
        object.removeValue(forKey:"drawCaptions")
        let legacy=try JSONSerialization.data(withJSONObject:object)
        var prior=Data(original.prefix(8))
        var legacySize=UInt32(legacy.count).bigEndian
        withUnsafeBytes(of:&legacySize){prior.append(contentsOf:$0)}
        prior.append(contentsOf:SHA256.hash(data:legacy))
        prior.append(legacy)
        prior.append(original.suffix(from:offset))
        try prior.write(to:file("older"))
        let priorProject=try Project.open(file("older"))
        precondition(priorProject.scene.drawCaptions && priorProject.scene.ready)
        print("PASS optional caption setting round trip, pre-option v1 file defaults to captions on")
        object["version"]=2
        let future=try JSONSerialization.data(withJSONObject:object)
        var futureFile=Data(original.prefix(8))
        var size=UInt32(future.count).bigEndian
        withUnsafeBytes(of:&size){futureFile.append(contentsOf:$0)}
        futureFile.append(contentsOf:SHA256.hash(data:future))
        futureFile.append(future)
        try futureFile.write(to:file("future"))
        mustFail { _=try Project.open(file("future")) }
        print("PASS failed open preserves unsaved script, truncation, trailing bytes and unsupported version")

        changed=original
        changed[offset+1] ^= 1
        try changed.write(to:file("first-damaged"))
        await controller.openProject(file("first-damaged"))
        precondition(controller.index==0 && !controller.scene.ready)
        controller.move(0,1)
        precondition(controller.missingLines==[2] && controller.next.contains("line 2"))
        controller.move(1,-1)
        precondition(controller.missingLines==[1] && controller.next.contains("line 1"))
        precondition(controller.scene.cues[0].recording==nil)
        precondition(controller.scene.cues[0].missingName==source.cues[0].recording?.filename)
        precondition(controller.scene.cues[1].recording?.samples==source.cues[1].recording?.samples)
        await controller.saveProject(to:file("salvage"))
        let salvage=try Project.open(file("salvage"))
        precondition(salvage.missing==[0] && salvage.scene.cues[1].isReady)
        controller.replace(0,with:source.cues[0].recording!)
        precondition(controller.dirty && controller.scene.ready && controller.scene.cues[0].missingName==nil)
        precondition(controller.recoveryNotice==nil)
        let truncated=Data(original.dropLast(8))
        try truncated.write(to:file("tail"))
        let rescued=try Project.open(file("tail"))
        precondition(rescued.missing==[1] && rescued.scene.cues[0].isReady)
        try original.prefix(offset).write(to:file("script-only"))
        let script=try Project.open(file("script-only"))
        precondition(script.missing==[0,1] && script.scene.cues[1].caption=="Box saved. 🍕")
        var draft=Scene()
        for _ in 0..<6 {draft.add()}
        try Project.save(draft,selection:7,to:file("draft"))
        let back=try Project.open(file("draft"))
        precondition(back.selection==7 && back.scene.cues.count==8 && !back.scene.ready && back.missing.isEmpty)
        print("PASS damaged first take, truncated last take, lost media, relink, saved recovery and incomplete eight-line draft")
        // The subsequent video test uses reopened, relinked material. Restore
        // the sample names and script so the visual examples stay stable.
        controller.scene.drawCaptions=true
        controller.scene.peach=source.peach
        controller.scene.sky=source.sky
        controller.scene.cues[1].caption=source.cues[1].caption
        await controller.saveProject(to:file("repaired"))
        let repaired=try Project.open(file("repaired"))
        precondition(repaired.scene.ready && repaired.missing.isEmpty)
        return repaired.scene
    }
}
