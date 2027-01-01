import SwiftUI
import AVFoundation
import os

// Typed story to finished movie. All stories are invented for these tests.
// Only the "live" part uses the model, and only on the loopback address.
let foxStory="A small fox named Pip found a lantern in the snow. Her neighbor Bram, a grumpy badger, said it belonged to him. Pip did not believe him. She asked him to prove it. Bram admitted he only wanted some light because his burrow was dark and he was scared. Pip laughed kindly and offered to share the lantern. They walked home together, and Bram promised to bake her a turnip pie."
let cakeStory="\"Who ate my moon cake?\" asked Juno. Otto wiped the crumbs off his chin. \"What moon cake?\" he said. \"The one on your chin,\" said Juno. Otto sighed. \"It was a very small cake,\" he said. Juno grinned. \"Then you can bake me a very big one.\""
let foxReply="Pip: I found a lantern in the snow.\nBram: : That belongs to me.\nPip: \"I do not believe you, Bram.\"\nBram: I only wanted some light. (sniffs)\nPip: Then let us share it.\nBram: I will bake you a turnip pie."

func check(_ ok:@autoclosure () throws->Bool,_ what:String,line:UInt=#line) rethrows {
    guard try ok() else {print("FAIL",what,"line",line);exit(1)}
}
/// Too quiet to hear, and a different pitch for every voice.
func tone(_ voice:LocalVoice,_ seconds:Double=0.7) -> [Float] {
    let pitch=[220.0,140,330,110][LocalVoice.allCases.firstIndex(of:voice)!]
    return (0..<Int(seconds*48000)).map {Float(sin(Double($0)*2 * .pi*pitch/48000)*0.0005)}
}

final class Server: URLProtocol {
    struct Reply { var code=200; var body=Data(); var location:String?=nil; var stall=false }
    static let state=OSAllocatedUnfairLock(initialState:(replies:[String:Reply](),urls:[URL]()))
    static func set(_ replies:[String:Reply]) {state.withLock {$0=(replies,[])}}
    static var urls:[URL] {state.withLock {$0.urls}}
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        let url=request.url!
        let reply=Self.state.withLock { state -> Reply in state.urls.append(url); return state.replies[url.path] ?? Reply(code:404)}
        if reply.stall {return}
        let head=HTTPURLResponse(url:url,statusCode:reply.code,httpVersion:"HTTP/1.1",headerFields:reply.location.map {["Location":$0]} ?? [:])!
        if let to=reply.location {client?.urlProtocol(self,wasRedirectedTo:URLRequest(url:URL(string:to)!),redirectResponse:head)}
        client?.urlProtocol(self,didReceive:head,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
enum StoryTests {
    static func rules() throws {
        let cake=Story.written(cakeStory)!
        check(cake.source == .quotes && cake.peach=="Juno" && cake.sky=="Otto","quoted cast")
        check(cake.lines.map(\.text)==["Who ate my moon cake?","What moon cake?","The one on your chin.","It was a very small cake.","Then you can bake me a very big one."],"quoted words are exact")
        check(cake.lines.map(\.actor)==[.peach,.sky,.peach,.sky,.peach],"quoted speakers")
        check(!cake.notes.contains {$0.contains("name every speaker")},"the sentence before names him")
        let vague=Story.written("“Where is it?” Pip asked.\n“Where is what?”\n“My lantern!”")!
        check(vague.lines.map(\.actor)==[.peach,.sky,.peach] && vague.notes.contains {$0.contains("name every speaker")},"guessed speakers are flagged")
        let split=Story.written("“Wait,” said the badger, “that lantern is mine.” Then Pip said, “Prove it.”")!
        check(split.lines.map(\.text)==["Wait, that lantern is mine.","Prove it."] && split.peach=="Badger" && split.sky=="Pip","split quotation")
        let script=Story.written("PIP: Is that my lantern?\nBram (grumpy): It is mine now.\nPip: *sighs* Give it back.\nOld Tom: Stop shouting, both of you!")!
        check(script.source == .script && script.peach=="PIP" && script.lines.map(\.text)[2]=="Give it back." && script.lines[3].actor == .sky,"script form")
        check(script.notes.contains {$0.contains("Old Tom")},"third speaker is named in a note")
        check(Story.written(foxStory)==nil,"narration is not dialogue")
        check(Story.written("Meet me at 10:30. Note: bring a hat.")==nil,"times and labels are not speakers")
        let model=Story.parsed(foxReply)!
        check(model.source == .model && model.peach=="Pip" && model.sky=="Bram" && model.lines.count==6 && model.lines.map(\.text)==["I found a lantern in the snow.","Hey! That belongs to me.","I don’t believe you, Bram.","Well... I only wanted some light.","Then let us share it.","I’ll bake you a turnip pie."] && model.notes.contains {$0.contains("added short reactions")},"model reply cleaned")
        check(Story.parsed("Captain Mabel: Where is my map?\nZig: In my nest.\nMabel: Zig!")!.lines.map(\.actor)==[.peach,.sky,.peach],"title and name are one character")
        let anonymous=Story.parsed("I: Do the dishes.\nRobot: Water makes me nervous.")!
        check(anonymous.peach=="Peach" && anonymous.notes.contains {$0.contains("Name the character")},"unnamed teller")
        for reply in ["","{}","Sure! Here is a scene.","Pip: Only me.\nPip: Still me.",String(repeating:"\n",count:9000)] {check(Story.parsed(reply)==nil,"unusable reply \(reply.prefix(12))")}
        let fallback=try Story.narrated(foxStory)
        check(fallback.source == .narration && fallback.peach=="Pip" && fallback.sky=="Bram" && fallback.ready,"narration fallback")
        check(fallback.lines.map(\.text).joined(separator:" ")==foxStory,"fallback keeps every word in order")
        let long=Story.written((1...12).map {"\($0%2==0 ? "Pip" : "Bram"): Line number \($0) goes here."}.joined(separator:"\n"))!
        check(long.lines.count==8 && long.notes.contains {$0.contains("12 lines")},"extra lines are reported")
        let wide=String(repeating:"word ",count:70)+"end."
        check(Story.pieces(wide).allSatisfy {(1...100).contains($0.count)} && Story.pieces(wide).joined(separator:" ")==wide,"long sentence splits at words")
        check(Story.pieces(String(repeating:"x",count:250)).map(\.count)==[100,100,50],"unbroken text")
        for bad in ["","One sentence only.","   \n \n"] {do {_=try Story.narrated(bad);check(false,"short story")} catch {}}
        check(Story.clipped(String(repeating:"é",count:5000)).count==4000,"story length")
        check(Story.clipped(String(repeating:"👩‍👩‍👧‍👦",count:4000)).utf8.count<=Story.byteLimit && Story.clipped("a\u{0}b\r\nc")=="ab\nc","story bytes and controls")
        check(Story.resemblance("The moon cake is mine.","the moon cake is mine")==1 && Story.resemblance("What moon cake?","What mooncake?")==1,"heard words")
        for wrong in ["","Buy tickets now","What do you want?","He said the word cake to me twice"] {check(Story.resemblance("The moon cake is mine.",wrong)<Story.doubtful,"wrong words \(wrong)")}
        var scene=Scene()
        scene.cast(scene.skyVoice,for:.peach)
        check(scene.peachVoice == .britishMale && scene.skyVoice == .americanFemale,"voices trade places")
        for a in LocalVoice.allCases {for b in LocalVoice.allCases {scene.cast(a,for:.peach);scene.cast(b,for:.sky);check(scene.peachVoice != scene.skyVoice && scene.skyVoice==b,"voices stay distinct")}}
        print("PASS story rules, exact quotations, model replies, fallback, limits and distinct voices")
    }

    static func client() async throws {
        let studio=LocalStudio.ollama {$0.protocolClasses=[Server.self]}
        func tags(_ extra:String="",name:String=LocalStudio.model,size:Int=2391302364) -> Server.Reply {
            Server.Reply(body:Data("{\"models\":[{\"name\":\"\(name)\",\"size\":\(size),\"capabilities\":[\"completion\",\"audio\",\"speech\"]\(extra)}]}".utf8))
        }
        func fails(_ expected:LocalStudio.Failure,_ what:String,_ body:() async throws->Void) async {
            do {try await body();check(false,what)} catch {check(error as? LocalStudio.Failure==expected,"\(what), got \(error)")}
        }
        var pcm=Data()
        for i in 0..<24000 {let v=Int16(sin(Double(i)*0.05)*9000).littleEndian;withUnsafeBytes(of:v){pcm.append(contentsOf:$0)}}
        Server.set(["/api/tags":tags(),"/v1/audio/speech":.init(body:Data(count:9600)+pcm+Data(count:48000)),
                    "/api/chat":.init(body:Data("{\"message\":{\"content\":\"Pip: Hi.\"}}".utf8)),
                    "/v1/audio/transcriptions":.init(body:Data("{\"text\":\" Hello \"}".utf8))])
        let take=try await studio.speak("Hi",.britishMale)
        let seconds=Double(take.count)/48000
        check(seconds>1 && seconds<1.4 && abs(take.map(abs).max()!-0.8)<0.01,"take trimmed and leveled, \(seconds)")
        let reply=try await studio.write("s",false), heard=try await studio.hear(take,48000)
        check(reply=="Pip: Hi." && heard=="Hello","text replies")
        check(Server.urls.allSatisfy {$0.scheme=="http" && $0.host()=="127.0.0.1" && $0.port==11434},"loopback only")
        for (extra,name,size,failure) in [(",\"remote_host\":\"https://ollama.com:443\"",LocalStudio.model,2391302364,LocalStudio.Failure.remote),
                                          (",\"remote_model\":\"x\"",LocalStudio.model,2391302364,.remote),("",LocalStudio.model,384,.remote),("","other:2b",2391302364,.missing)] {
            Server.set(["/api/tags":tags(extra,name:name,size:size),"/api/chat":.init(),"/v1/audio/speech":.init(body:pcm)])
            await fails(failure,"model \(extra) \(name) \(size)") {_=try await studio.write("private story",false)}
            await fails(failure,"voice \(extra) \(name)") {_=try await studio.speak("private words",.britishMale)}
            check(Set(Server.urls.map(\.path))==["/api/tags"],"no story leaves for an unsuitable model")
        }
        Server.set(["/api/tags":tags(),"/api/chat":.init(code:307,location:"https://example.com/steal")])
        await fails(.unreadable,"redirect") {_=try await studio.write("s",false)}
        check(!Server.urls.contains {$0.host()=="example.com"},"redirect not followed")
        for (body,failure) in [(Data(),LocalStudio.Failure.silent),(Data(count:96000),.silent),(pcm.dropLast(),.silent),(pcm.prefix(2000),.silent)] {
            Server.set(["/api/tags":tags(),"/v1/audio/speech":.init(body:Data(body))])
            await fails(failure,"voice bytes \(body.count)") {_=try await studio.speak("Hi",.britishMale)}
        }
        var long=Data();for _ in 0..<14 {long.append(pcm)}
        Server.set(["/api/tags":tags(),"/v1/audio/speech":.init(body:long),"/api/chat":.init(code:500),"/v1/audio/transcriptions":.init(body:Data("[]".utf8))])
        do {_=try await studio.speak("Hi",.britishMale);check(false,"long take")} catch {check(error.localizedDescription.contains("12 seconds"),"long take message")}
        await fails(.unreadable,"server error") {_=try await studio.write("s",false)}
        await fails(.unreadable,"wrong transcript") {_=try await studio.hear(take,48000)}
        Server.set(["/api/tags":tags(),"/api/chat":.init(stall:true)])
        let waiting=Task {try await studio.write("s",false)}
        try await Task.sleep(for:.milliseconds(200))
        let start=ContinuousClock.now
        waiting.cancel()
        do {_=try await waiting.value;check(false,"cancel")} catch {check(error is CancellationError,"cancel error \(error)")}
        check(ContinuousClock.now-start < .seconds(1),"cancel is prompt")
        print("PASS loopback client refuses cloud entries, redirects, errors, silent, broken and overlong audio, and cancels")
    }

    @MainActor static func session(_ folder:URL) async throws {
        let spoken=OSAllocatedUnfairLock(initialState:[String]())
        let closed=OSAllocatedUnfairLock(initialState:false)
        let hold=OSAllocatedUnfairLock(initialState:false)
        let studio=LocalStudio(check:{if closed.withLock({$0}) {throw LocalStudio.Failure.closed}},
            write:{_,again in if closed.withLock({$0}) {throw LocalStudio.Failure.closed}; return again ? "No scene today." : foxReply},
            speak:{ words,voice in
                if closed.withLock({$0}) {throw LocalStudio.Failure.closed}
                let count=spoken.withLock {$0.append(voice.rawValue+"|"+words); return $0.count}
                while count>=3 && hold.withLock({$0}) {try await Task.sleep(for:.milliseconds(10))}
                return tone(voice)
            },hear:{_,rate in rate==Story.hearingRate ? foxStory : "I will bake you a turnip pie"})
        let model=Director(studio:studio)
        let recovery=folder.appendingPathComponent("Recovery")
        model.recoveryDelay = .milliseconds(100)
        await model.startRecovery(at:recovery) {_ in .later}.value
        // Typing a story is unsaved work but leaves the script alone.
        let original=model.scene.cues.map(\.id)
        model.typeStory(foxStory)
        check(model.dirty && model.leavePrompt != nil && model.scene.cues.map(\.id)==original,"typed story is unsaved work")
        for _ in 0..<100 where (try? FileManager.default.contentsOfDirectory(atPath:recovery.path).contains {$0.hasSuffix(".castme")}) != true {try await Task.sleep(for:.milliseconds(50))}
        let copy=try FileManager.default.contentsOfDirectory(at:recovery,includingPropertiesForKeys:nil).first {$0.pathExtension=="castme"}!
        try check(Project.open(copy).scene.story==foxStory,"recovery copy holds the typed story")
        await model.suggestDialogue()?.value
        check(model.suggestion?.source == .model && model.scene.cues.map(\.id)==original && !model.replacesWork,"suggestion waits for approval")
        model.editSuggestion {$0.lines[1].text="That lantern is mine!"; $0.lines[4].actor = .sky; $0.lines[4].actor = .peach; $0.sky="Bram the Badger of the North"}
        check(model.suggestion!.sky.count==18,"name limit")
        model.editSuggestion {$0.sky="Bram"}
        model.editSuggestion {$0.lines[0].text=" "}
        check(!model.acceptSuggestion(),"blank line is refused")
        model.editSuggestion {$0.lines[0].text="I found a lantern in the snow."}
        model.setLocalVoice(.britishFemale,for:.peach)
        await model.sample(.peach,playing:false)?.value
        check(model.acceptSuggestion() && model.scene.peach=="Pip" && model.scene.sky=="Bram" && model.scene.cues.count==6 && model.scene.story==foxStory,"lines accepted")
        check(!model.scene.ready && model.scene.linesToVoice==Array(0..<6),"lines wait for takes")
        // One line keeps the user's own take.
        let own=Recording(filename:"Mine.wav",samples:tone(.americanMale,0.5))
        model.replace(3,with:own)
        hold.withLock {$0=true}
        let job=model.makeVoices()!
        check(model.makeVoices()==nil && model.suggestDialogue()==nil && model.busy,"one job at a time")
        model.typeStory("changed")
        check(model.scene.story==foxStory,"story is locked during a job")
        for _ in 0..<300 where spoken.withLock({$0.count})<3 {try await Task.sleep(for:.milliseconds(10))}
        model.cancelStory()
        await job.value
        check(!model.busy && model.scene.cues[0].recording != nil && model.scene.cues[1].recording != nil && model.scene.cues[2].recording==nil,"cancel keeps finished takes")
        check(spoken.withLock {$0.first=="female-british-english|I found a lantern in the snow." && $0[1].hasPrefix("male-british")},"heard sample is reused, then the second voice")
        hold.withLock {$0=false}
        await model.makeVoices()?.value
        check(model.scene.ready && model.scene.cues[3].recording?.identity==own.identity,"own take untouched")
        check(model.status.contains("first. The words may be wrong"),"doubtful words are flagged: \(model.status)")
        let voices=model.scene.cues.map {$0.recording?.spoken?.voice}
        check(voices==[.britishFemale,.britishMale,.britishFemale,nil,.britishFemale,.britishMale],"each role keeps its voice")
        // Render, then prove that story and voice choices don't retire it.
        model.preview()
        await model.rendering?.value
        let movie=model.renderURL
        check(movie != nil,"movie rendered: \(model.status)")
        model.player?.pause()
        model.typeStory(foxStory+" The end.")
        check(model.renderURL==movie && !model.previewStale && model.dirty,"story edit keeps the movie")
        let out=folder.appendingPathComponent("Fox.mp4"), captions=folder.appendingPathComponent("Fox.srt")
        model.saveMovie(to:out)
        while model.savingMovie {try await Task.sleep(for:.milliseconds(20))}
        model.saveSubtitles(to:captions)
        let words=try String(contentsOf:captions,encoding:.utf8)
        check(words.contains("That lantern is mine!") && words.components(separatedBy:"-->").count==7,"subtitles match the reviewed lines")
        let asset=AVURLAsset(url:out), size=try await asset.loadTracks(withMediaType:.video)[0].load(.naturalSize)
        let length=try await asset.load(.duration).seconds
        check(size==CGSize(width:1080,height:1920) && abs(length-model.scene.seconds)<0.05,"portrait movie of \(length) seconds")
        // Save, reopen, and keep every new field.
        let project=folder.appendingPathComponent("Fox.castme")
        await model.saveProject(to:project)
        check(!model.dirty && (try? FileManager.default.contentsOfDirectory(atPath:recovery.path).contains {$0.hasSuffix(".castme")})==false,"saving clears recovery")
        let opened=try Project.open(project).scene
        check(opened.story==foxStory+" The end." && opened.peachVoice == .britishFemale && opened.skyVoice == .britishMale && opened.cues.map {$0.recording?.spoken}==model.scene.cues.map {$0.recording?.spoken},"project keeps story and voices")
        // A changed line or voice is noticed, and a new voice can be undone.
        model.focus(1)
        model.typeCaption("Hands off my lantern!",on:model.scene.cues[1].id)
        model.commitCaption()
        check(model.scene.outdated(1) && model.scene.linesToVoice==[1] && model.next.contains("Line 2 was voiced before"),"old words are flagged: \(model.next)")
        let before=model.scene.cues[1].recording!.identity
        await model.makeVoice(for:model.draft)?.value
        check(!model.scene.outdated(1) && model.scene.cues[1].recording!.identity != before,"new voice")
        model.restoreLines()
        check(model.scene.cues[1].recording!.identity==before && model.scene.outdated(1),"undo returns the earlier take")
        model.setLocalVoice(.americanMale,for:.sky)
        check(model.scene.linesToVoice==[1,5],"a new voice marks only that role's generated lines")
        check(model.scene.newEpisode().skyVoice == .americanMale && model.scene.newEpisode().story.isEmpty,"next episode keeps voices, not the story")
        // Unusable reply and a closed model both fall back without touching the script.
        let kept=model.scene.cues.map(\.id)
        await model.suggestDialogue(again:true)?.value
        check(model.suggestion?.source == .narration && model.storyStatus.contains("own rules"),"unusable reply falls back")
        closed.withLock {$0=true}
        await model.suggestDialogue()?.value
        check(model.suggestion?.source == .narration && model.studioState == .unavailable("Ollama isn’t running on this Mac."),"closed model falls back")
        await model.makeVoices()?.value
        check(model.status.contains("isn’t running") && model.scene.cues.map(\.id)==kept && model.replacesWork,"voices need the model and say so")
        model.typeStory(cakeStory)
        check(model.suggestDialogue()==nil && model.suggestion?.source == .quotes,"quotations need no model")
        model.discardSuggestion()
        closed.withLock {$0=false}
        // Import a synthetic recording of a story. The transcript is appended.
        let wav=folder.appendingPathComponent("Told.wav")
        try LocalStudio.wave(tone(.americanMale,3),48000).write(to:wav)
        model.typeStory("Before.")
        await model.importStory(wav)?.value
        check(model.scene.story=="Before.\n"+foxStory,"transcript joins typed text: \(model.storyStatus)")
        let far=folder.appendingPathComponent("Long.wav")
        try LocalStudio.wave([Float](repeating:0.0005,count:8000*121),8000).write(to:far)
        await model.importStory(far)?.value
        check(model.scene.story=="Before.\n"+foxStory && model.storyStatus.contains("120 seconds"),"overlong story refused: \(model.storyStatus)")
        // A late answer after the session ends changes nothing.
        hold.withLock {$0=true}
        let late=model.makeVoices()
        try await Task.sleep(for:.milliseconds(60))
        let finishing=model.finishJobs()
        hold.withLock {$0=false}
        await late?.value;await finishing?.value
        check(model.scene.story.isEmpty && model.scene.cues.allSatisfy {$0.recording==nil} && !model.busy && !model.dirty,"late voice is retired")
        print("PASS typed story to reviewed lines, voices, MP4, SRT and project, with cancel, undo, fallback, import and recovery")
    }

    // Exact manifests from the earlier build open here, and it opens ours.
    static func exchange(_ folder:URL,_ step:String) throws {
        #if !CASTME_BUILD29
        var scene=Scene()
        for i in scene.cues.indices {scene.cues[i].recording=Recording(filename:"\(i).wav",samples:tone(.britishMale))}
        let ours=folder.appendingPathComponent("From30.castme"), theirs=folder.appendingPathComponent("From30b.castme")
        if step=="write" {
            scene.story=foxStory
            scene.cast(.americanMale,for:.sky)
            scene.cues[0].recording?.spoken=Recording.Spoken(voice:.americanFemale,words:"Did you save me a slice?")
            scene.cues[1].pause=6
            scene.blend=true
            try Project.save(scene,selection:1,to:ours)
        } else {
            let old=try Project.open(theirs)
            check(old.selection==1 && old.scene.story==foxStory && old.scene.skyVoice == .americanMale && old.scene.ready && !old.scene.blend && old.scene.cues.allSatisfy {$0.pause==nil},"build 30 project")
            print("PASS build 30 opens this build's project, and this build opens one from build 30")
        }
        #endif
    }

    @MainActor static func desk(_ folder:URL) async throws {
        let shots=ProcessInfo.processInfo.environment["CASTME_STORY_PNG"].map {URL(fileURLWithPath:$0,isDirectory:true)}
        let studio=LocalStudio(check:{},write:{_,_ in foxReply},speak:{_,v in tone(v)},hear:{_,_ in ""})
        let off=LocalStudio(check:{throw LocalStudio.Failure.closed},write:{_,_ in throw LocalStudio.Failure.closed},speak:{_,_ in throw LocalStudio.Failure.closed},hear:{_,_ in throw LocalStudio.Failure.closed})
        NSApplication.shared.setActivationPolicy(.prohibited)
        for (name,studio,story,suggest,big) in [("Empty",studio,"",false,false),("Suggested",studio,foxStory,true,false),("Offline",off,foxStory,true,false),("Large",studio,foxStory,true,true)] {
            let model=Director(studio:studio)
            model.typeStory(story)
            if suggest {await model.suggestDialogue()?.value}
            if big {model.editSuggestion {$0.peach=String(repeating:"W",count:18);$0.lines[0].text=String(repeating:"Wide ",count:20);$0.notes=["The story doesn’t name every speaker. Check who says each line."]}}
            let host=NSHostingView(rootView:StoryDesk(model:model){}.dynamicTypeSize(big ? .xxxLarge : .large))
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:900,height:660),styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.contentView=host
            for _ in 0..<4 {try await Task.sleep(for:.milliseconds(120));host.layoutSubtreeIfNeeded();host.displayIfNeeded()}
            check(!window.isVisible && host.bounds.size==NSSize(width:900,height:660),"desk size \(name)")
            func all(_ view:NSView) -> [NSView] {[view]+view.subviews.flatMap(all)}
            let views=all(host)
            let controls=views.filter {$0 is NSButton || ($0 is NSTextField && ($0 as! NSTextField).isEditable)}
            check(controls.count>=(suggest ? 12 : 3),"desk controls \(name), \(controls.count)")
            for control in controls where control.enclosingScrollView==nil {
                let frame=control.convert(control.bounds,to:host)
                check(host.bounds.contains(frame.insetBy(dx:4,dy:4)),"\(name) control outside the desk \(frame)")
            }
            if let shots,let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                host.cacheDisplay(in:host.bounds,to:image)
                try image.representation(using:.png,properties:[:])!.write(to:shots.appendingPathComponent("Story"+name+".png"))
            }
            window.contentView=nil
        }
        // The script window at its smallest, after voicing and one late edit.
        let model=Director(studio:studio)
        model.typeStory(foxStory)
        await model.suggestDialogue()?.value
        check(model.acceptSuggestion(),"script lines")
        await model.makeVoices()?.value
        model.focus(1)
        model.typeCaption("Hands off my lantern!",on:model.scene.cues[1].id)
        model.commitCaption()
        let host=NSHostingView(rootView:Editor(model:model)), window=NSWindow(contentRect:NSRect(x:0,y:0,width:920,height:735),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.contentView=host
        for _ in 0..<4 {try await Task.sleep(for:.milliseconds(120));host.layoutSubtreeIfNeeded();host.displayIfNeeded()}
        if let shots,let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
            host.cacheDisplay(in:host.bounds,to:image)
            try image.representation(using:.png,properties:[:])!.write(to:shots.appendingPathComponent("StoryScript.png"))
        }
        print("PASS story desk fits when empty, suggested, without a model and with the largest text")
    }

    /// A burst with quiet edges, in frames, at a chosen level.
    static func burst(_ lead:Int,_ sound:Int,_ tail:Int,_ level:Float=0.3,_ pitch:Double=220) -> [Float] {
        let hum=(0..<sound*2000).map {Float(sin(Double($0)*2 * .pi*pitch/48000))*level}
        return [Float](repeating:0,count:lead*2000)+hum+[Float](repeating:0,count:tail*2000)
    }
    static func power(_ part:ArraySlice<Float>) -> Float {(part.reduce(0) {$0+$1*$1}/Float(max(1,part.count))).squareRoot()}
    static func sound(_ url:URL) throws -> [Float] {
        let file=try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:65536)!
        var all=[Float]()
        // One read can stop short of the end.
        while file.framePosition<file.length {
            try file.read(into:buffer)
            if buffer.frameLength==0 {break}
            all+=UnsafeBufferPointer(start:buffer.floatChannelData![0],count:Int(buffer.frameLength))
        }
        return all
    }

    // Conversational timing, matched voices and reactions. Quiet files only;
    // nothing here plays aloud.
    @MainActor static func flow(_ folder:URL) async throws {
        // Words choose the pause.
        func wait(_ last:String,_ next:String,same:Bool=false) -> Int {
            Story.pause(before:Cue(actor:same ? .peach : .sky,caption:next,voice:.natural),after:Cue(actor:.peach,caption:last,voice:.natural))
        }
        check(wait("I was going to—","Hey! That’s mine.") == -4,"cut off")
        check(wait("I found it.","Hey! That’s mine.")==0 && wait("I found it.","Wait, what? Where?")==0,"quick reactions")
        check(wait("It broke.","Oh no. Again?")==3 && wait("Is it yours?","No, it belongs to Tom Bell.")==4,"answers")
        check(wait("Is it yours?","Well... not exactly.")==15 && wait("Maybe...","You took it from my house.")==15 && wait("Is it yours?","Um, maybe not.")==15,"hesitation")
        check(wait("I found it.","It was in the snow.",same:true)==9 && wait("I found it.","It was in the snow.")==6,"ordinary turns")
        check(wait(String(repeating:"word ",count:14),"It was in the snow.")==10 && wait("","")==6,"long line and blank line")
        // Spoken English, and where it must stay as written.
        for (from,to) in [("I do not know. It is mine.","I don’t know. It’s mine."),("I cannot stay.","I can’t stay."),("Do not touch it.","Don’t touch it."),
                          ("Yes, I will.","Yes, I will."),("I am.","I am."),("I know what it is now.","I know what it is now."),("We are late. You is odd.","We’re late. You is odd."),
                          ("I will not go.","I won’t go."),("That is NOT mine.","That is NOT mine.")] {
            check(Story.spoken(from)==to,"spoken \(from) → \(Story.spoken(from))")
        }
        check(Story.react("Ha!",to:"Hey! That’s mine.")=="Ha! That’s mine." && Story.react(nil,to:"Well... no.")=="no." && Story.react("Oh!",to:"")=="Oh!" && Story.react(nil,to:"Fine.")=="Fine.","reaction menu")
        check(Story.parsed("Juno: broke the last teacup.\nOtto: came home early.\nJuno: said it was the cat.\nOtto: Laughed.")==nil,"narration is not dialogue")
        let mine=Story.written("Pip: I do not believe you.\nBram: It is mine, it belongs to me.")!
        check(mine.lines.map(\.text)==["I do not believe you.","It is mine, it belongs to me."],"the person’s own words never change")
        let full=Story.parsed("Pip: Look at it.\nBram: A"+String(repeating:"a",count:85)+" belongs to me")!
        check(full.lines.allSatisfy(\.fits),"reaction never overfills a line")

        // Without timing, takes stay end to end and sample for sample.
        var scene=Scene()
        scene.cues=[Cue(actor:.peach,caption:"One one one one",voice:.natural),Cue(actor:.sky,caption:"Two two two two",voice:.natural),Cue(actor:.peach,caption:"Three three three",voice:.natural)]
        let takes=[burst(2,20,4),burst(3,24,5,0.05,330),burst(1,30,2,0.6)]
        for i in takes.indices {scene.cues[i].recording=Recording(filename:"\(i).wav",samples:takes[i])}
        check(scene.cues.map {[$0.recording!.quiet.lead,$0.recording!.quiet.tail]}==[[2,4],[3,5],[1,2]],"quiet edges")
        check(scene.frames==[26,32,33] && scene.heard(1)==7 && scene.heard(2)==6 && scene.heard(0)==nil,"as recorded")
        let plain=folder.appendingPathComponent("plain.caf")
        try Dialogue.assemble(scene,at:plain) {}
        try check(sound(plain)==takes.flatMap {$0},"untimed soundtrack is unchanged")
        // Every gap and overlap lands on the frame that was asked for.
        for (a,b) in [(0,0),(12,48),(-4,3),(-6,-2)] {
            scene.cues[1].pause=a;scene.cues[2].pause=b
            check(scene.heard(1)==a && scene.heard(2)==b,"asked for \(a) and \(b), got \(scene.heard(1)!) and \(scene.heard(2)!)")
            let mix=try Dialogue.mix(scene)
            check(mix.count==scene.frames.reduce(0,+)*2000 && scene.frames.allSatisfy {$0>0},"length \(a) \(b)")
            let first=2+20, second=first+a, third=second+24+b
            if a>0 {check(mix[first*2000..<second*2000].allSatisfy {$0==0} && power(mix[second*2000..<(second+1)*2000])>0.02,"gap of \(a)")}
            if a<0 {
                let sum=power(mix[second*2000..<first*2000]), alone=power(mix[10*2000..<11*2000])
                check(abs(sum-(alone*alone+0.05*0.05/2).squareRoot())<0.01,"both voices sound in the overlap, \(sum)")
            }
            check(power(mix[third*2000..<(third+1)*2000])>0.3,"third line starts on time")
        }
        scene.cues[1].pause = -12
        check(scene.heard(1) == -6 && scene.frames[0]==13,"overlap stops at half the shorter take")
        // Extremes hold, and a very short take is never swallowed.
        scene.cues[0].recording=Recording(filename:"tiny.wav",samples:burst(0,6,0))
        scene.cues[1].pause = -12;scene.cues[2].pause = -12
        check(scene.frames==[3,16,33],"overlap covers at most half: \(scene.frames)")
        scene.cues[1].pause=nil;scene.cues[2].pause=nil
        scene.cues[0].recording=Recording(filename:"0.wav",samples:takes[0])
        // Matched voices: 21 dB apart before, within 0.1 dB after. Repeatable.
        scene.blend=true
        let mix=try Dialogue.mix(scene)
        let levels=[mix[5*2000..<20*2000],mix[(26+6)*2000..<(26+24)*2000],mix[(58+5)*2000..<(58+28)*2000]].map(power)
        let even=scene.cues.map {cue -> Float in let take=cue.recording!; return power(Dialogue.leveled(take.samples)[(take.quiet.lead+1)*2000..<take.samples.count-(take.quiet.tail+1)*2000])}
        check(even.max()!/even.min()!<1.01,"levels match before the room \(even)")
        // Reflections color pure test tones differently.
        check(levels.max()!/levels.min()!<1.19,"levels stay close in the room \(levels)")
        try check(mix==Dialogue.mix(scene) && mix.allSatisfy {$0.isFinite && abs($0)<=0.981},"repeatable and never clips")
        let hush=power(mix[(26-2)*2000..<(26+2)*2000])
        check(hush>0.0001 && hush<0.01,"quiet room between lines \(hush)")
        var silent=scene
        for i in silent.cues.indices {silent.cues[i].recording=Recording(filename:"s.wav",samples:[Float](repeating:0,count:24000));silent.cues[i].pause=6}
        try check(Dialogue.mix(silent).allSatisfy {$0.isFinite && abs($0)<0.01},"silent takes stay quiet")

        // Undo, redo, dirty state and the stale movie.
        let model=Director(studio:LocalStudio(check:{},write:{_,_ in foxReply},speak:{_,v in tone(v)},hear:{_,_ in ""}))
        scene.blend=false
        model.scene=scene
        model.focus(1)
        let line=model.scene.cues[1].id
        model.setPause(20,on:line)
        check(model.scene.cues[1].pause==20 && model.undoAction=="pause change" && model.dirty,"pause edit")
        model.setPause(20,on:line);model.setPause(999,on:line)
        check(model.scene.cues[1].pause==48,"pause limit")
        model.setPause(5,on:UUID())
        check(model.scene.cues[1].pause==48,"another line’s late control is ignored")
        model.setTiming(natural:true)
        let natural=model.scene.naturalPauses
        check(natural[0]==nil && model.scene.cues.map(\.pause)==natural && model.undoAction=="timing change","natural timing")
        model.setTiming(natural:true)
        model.move(1,1)
        model.restoreLines();model.restoreLines()
        check(model.scene.cues.map(\.pause)==[nil,48,nil] && model.redoAction=="timing change","undo restores every pause")
        model.restoreLines();model.restoreLines()
        check(model.scene.cues.map(\.pause)==[nil,nil,nil],"undo each pause")
        model.restoreLines(redo:true);model.restoreLines(redo:true);model.restoreLines(redo:true)
        check(model.scene.cues.map(\.pause)==natural && model.redoAction=="line move","redo in order")
        model.setTiming(natural:false)
        check(model.scene.cues.allSatisfy {$0.pause==nil} && model.redoAction==nil,"as recorded")
        // Render a timed scene. The movie, captions and jumps share one clock.
        model.focus(1);model.setPause(12,on:model.scene.cues[1].id)
        model.focus(2);model.setPause(-6,on:model.scene.cues[2].id)
        model.setBlend(true)
        let spans=model.scene.frames
        let movie=try await Movie.render(model.scene)
        let out=folder.appendingPathComponent("Timed.mp4")
        try Movie.save(movie,to:out)
        Movie.discard(movie)
        let length=try await AVURLAsset(url:out).load(.duration).seconds
        check(abs(length-Double(spans.reduce(0,+))/24)<0.05,"timed movie length")
        let heard=try sound(out), start=spans[0]+3
        check(power(heard[(start-6)*2000..<(start-2)*2000])<0.02 && power(heard[(start+2)*2000..<(start+8)*2000])>0.05,"exported gap is audible")
        let srt=String(decoding:try Movie.subtitles(model.scene),as:UTF8.self)
        check(srt.contains("--> 00:00:0\(String(format:"%.3f",Double(Dialogue.milliseconds(atFrame:spans[0]))/1000).replacingOccurrences(of:".",with:","))"),"caption ends when the next line starts: \(srt)")
        for (frame,want) in [(spans[0]-1,0),(spans[0],1),(spans[0]+spans[1]-1,1),(spans[0]+spans[1],2)] {
            check(model.scene.movieLine(at:CMTime(value:Int64(frame),timescale:24))==want,"picture at \(frame)")
        }
        // Projects keep timing. Damaged timing is refused.
        let saved=folder.appendingPathComponent("Timed.castme")
        try Project.save(model.scene,selection:2,to:saved)
        let opened=try Project.open(saved).scene
        check(opened.blend && opened.cues.map(\.pause)==[nil,12,-6] && opened.frames==spans,"project keeps timing")
        try check(Dialogue.mix(opened)==Dialogue.mix(model.scene),"reopened soundtrack is identical")
        var bad=model.scene
        bad.cues[1].pause=400
        do {_=try Project.encode(bad,selection:0);print("FAIL accepted a pause of 400");exit(1)} catch {}
        // A story starts as a conversation. The next episode starts untimed.
        model.typeStory(foxStory)
        await model.suggestDialogue()?.value
        check(model.acceptSuggestion() && model.scene.blend && model.scene.cues.map(\.pause)==model.scene.naturalPauses && model.scene.cues[1].pause==0 && model.scene.cues[3].pause==15,"story timing \(model.scene.cues.map(\.pause))")
        check(model.scene.newEpisode().blend && model.scene.newEpisode().cues.allSatisfy {$0.pause==nil},"next episode")
        // The longest scene mixes promptly.
        var long=Scene()
        long.cues=(0..<8).map {Cue(actor:$0%2==0 ? .peach : .sky,caption:"Long line",voice:.natural,recording:Recording(filename:"l.wav",samples:burst(0,288,0)),pause:48)}
        long.blend=true
        let clock=ContinuousClock.now, longest=try Dialogue.mix(long)
        check(Double(longest.count)/48000==Dialogue.longest && ContinuousClock.now-clock < .seconds(20),"longest scene")
        print("PASS conversational timing, overlap, matched voices, reactions, undo, project and timed movie · longest mix in",ContinuousClock.now-clock)
    }

    // The real local model, start to finish. The movie's own sound is cut at
    // the caption times and transcribed, so voices must match their captions.
    @MainActor static func live(_ folder:URL) async throws {
        let studio=LocalStudio.ollama()
        do {try await studio.check()} catch {print("SKIP live model:",error.localizedDescription);return}
        let clock=ContinuousClock.now
        for (n,story) in [foxStory,cakeStory].enumerated() {
            let model=Director(studio:studio)
            model.typeStory(story)
            await model.suggestDialogue()?.value
            guard let draft=model.suggestion else {print("FAIL live suggestion",model.storyStatus);exit(1)}
            print("\(draft.source): \(draft.peach) and \(draft.sky)")
            check(draft.source==(n==0 ? .model : .quotes) && draft.ready && model.acceptSuggestion(),"live lines")
            let start=ContinuousClock.now
            await model.makeVoices()?.value
            check(model.scene.ready,"live voices \(model.status)")
            print("voices",model.scene.cues.count,"in",ContinuousClock.now-start,"·",model.status)
            let movie=try await Movie.render(model.scene)
            let out=folder.appendingPathComponent("Live\(n).mp4")
            try Movie.save(movie,to:out)
            Movie.discard(movie)
            if let keep=ProcessInfo.processInfo.environment["CASTME_KEEP"] {
                let copy=URL(fileURLWithPath:keep,isDirectory:true).appendingPathComponent("\(model.scene.peach) and \(model.scene.sky).mp4")
                try? FileManager.default.removeItem(at:copy)
                try FileManager.default.copyItem(at:out,to:copy)
            }
            let sound=try self.sound(out)
            var frame=0, total=0.0
            for (i,cue) in model.scene.cues.enumerated() {
                let end=frame+model.scene.frames[i]
                let part=Array(sound[min(sound.count,frame*Dialogue.perFrame)..<min(sound.count,end*Dialogue.perFrame)])
                let heard=try await studio.hear(part,Dialogue.rate), score=Story.resemblance(cue.words,heard)
                print(String(format:"  %@ %.2f s %.2f",model.scene.name(for:cue.actor),Double(part.count)/48000,score),"“\(cue.words)” heard “\(heard)”")
                total+=score
                frame=end
            }
            check(total/Double(model.scene.cues.count)>=0.9,"movie sound matches captions, \(total/Double(model.scene.cues.count))")
        }
        // Speak a story, then import that synthetic recording as one file.
        var told=[Float]()
        for sentence in Story.sentences(foxStory) {told+=try await studio.speak(sentence,.americanFemale)+[Float](repeating:0,count:14400)}
        let wav=folder.appendingPathComponent("Told.wav")
        try LocalStudio.wave(told,Dialogue.rate).write(to:wav)
        let model=Director(studio:studio)
        await model.importStory(wav)?.value
        let score=Story.resemblance(foxStory,model.scene.story)
        print(String(format:"spoken story %.1f s, match %.2f",Double(told.count)/48000,score))
        check(score>=0.9,"spoken story transcript: \(model.scene.story) \(model.storyStatus)")
        print("PASS live story, voices, movie sound and spoken story on this Mac in",ContinuousClock.now-clock)
    }

    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        let part=CommandLine.arguments[1], folder=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
        do {
            switch part {
            case "rules": try rules();try await client()
            case "session": try await session(folder)
            case "write","read": try exchange(folder,part)
            case "desk": try await desk(folder)
            case "flow": try await flow(folder)
            case "live": try await live(folder)
            default: exit(2)
            }
        } catch {print("FAIL",part,error);exit(1)}
        exit(0)
    }
}
