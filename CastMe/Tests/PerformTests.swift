import SwiftUI
import AVFoundation
import os

// Whole-scene performances. Scripts are invented. Only the "live" part runs
// the real voice engine. The others use a small stand-in.
func check(_ ok:@autoclosure () throws->Bool,_ what:String,line:UInt=#line) rethrows {
    guard try ok() else {print("FAIL",what,"line",line);exit(1)}
}
/// A take whose samples are all different, so any slip shows.
func ramp(_ frames:[Int],_ level:Float=0.4) -> Performance.Take {
    let count=frames.reduce(0,+)*Dialogue.perFrame
    var samples=[Float](repeating:0,count:count)
    for i in 0..<count {
        let swell:Float=0.3+0.7*Float(i)/Float(count)
        samples[i]=level*swell*sin(Float(i)*0.031)
    }
    return Performance.Take(seed:1,samples:samples,frames:frames)
}
@MainActor func script(_ model:Director) {
    model.scene.peach="Juno"
    model.scene.sky="Otto"
    model.scene.cues=[Cue(actor:.peach,caption:"So… you came back.",voice:.boss),
                      Cue(actor:.sky,caption:"I forgot my umbrella.",voice:.squeaky),
                      Cue(actor:.peach,caption:"Otto, it isn’t raining (at all)!",voice:.natural)]
}
let standin=#"""
#!/usr/bin/perl
use strict; $|=1; my $job=$ARGV[-1]; my ($home)=$ARGV[-2]=~m{(.*)/};
open(my $m,"<","$home/mode") or die; my $mode=<$m>; chomp $mode; my ($what,$arg)=split(/ /,$mode,2);
open(my $r,"<","$job/request.json") or die; my $ask=<$r>; my $lines=()=$ask=~/"say"/g;
print "{\"stage\":\"loading\"}\nnot json\n{\"stage\":\"performing\",\"seconds\":3.5,\"most\":20}\n";
if($what eq "slow"){ sleep 60 }
if($what eq "stubborn"){ $SIG{TERM}="IGNORE"; for(1..60){select(undef,undef,undef,1)} }
if($what eq "memory"){ print "{\"error\":\"memory\",\"free\":7}\n"; exit 3 }
if($what eq "unusable"){ print "{\"error\":\"unusable\"}\n"; exit 4 }
if($what eq "crash"){ kill 9,$$ }
if($what eq "pry"){
  my $read=open(my $a,"<",$arg)?1:0; my $write=open(my $b,">","$arg.made")?1:0; my $own=open(my $c,">","$home/made")?1:0;
  use Socket; socket(my $s,PF_INET,SOCK_STREAM,6); my $net=connect($s,sockaddr_in(11434,inet_aton("127.0.0.1")))?1:($!{EPERM}?0:2);
  print "{\"done\":true,\"frames\":[".join(",",10+$read,10+$write,10+$own,10+$net)."]}\n"; wav(40+$read+$write+$own+$net); exit 0
}
my $n=$what eq "short"?$lines-1:$lines; wav(12*$lines-($what eq "torn"?1:0));
print "{\"done\":true,\"frames\":[".join(",",(12)x$n)."]}\n";
sub wav{ my $f=shift; my $bytes=$f*4000; open(my $w,">","$job/take.wav") or die; binmode $w;
  print $w "RIFF".pack("V",36+$bytes)."WAVEfmt ".pack("VvvVVvv",16,1,1,48000,96000,2,16)."data".pack("V",$bytes);
  print $w pack("s<*",map{$_%2000}(0..$f*2000-1)); close $w }
"""#

@main
enum PerformTests {
    @MainActor static func rules(_ folder:URL) throws {
        let model=Director()
        script(model)
        model.scene.cues[0].opening = .sings
        model.scene.cues[2].opening = .laughs
        model.scene.cues[2].closing = .sighs
        let ask=Performance.request(model.scene)
        check(ask.lines==[.init(voice:1,say:"(singing) So... you came back."),.init(voice:2,say:"I forgot my umbrella."),.init(voice:1,say:"(laughs) Otto, it isn't raining, at all, ! (sighs)")],"directions and plain words \(ask.lines)")
        model.scene.womanPlays = .sky
        check(Performance.request(model.scene).lines.map(\.voice)==[2,1,2],"voices trade")
        check(Performance.plain("[S2] “Café” — naïve 🎭\nok")=="S2 \"Cafe\", naive ok","brackets, accents and symbols: \(Performance.plain("[S2] “Café” — naïve 🎭\nok"))")
        check(Performance.problem(model.scene)==nil,"scene is ready to perform")
        var other=model.scene
        other.cues[1].caption="🎭"
        check(Performance.problem(other)!.hasPrefix("Line 2"),"no words")
        other=model.scene
        for i in other.cues.indices {other.cues[i].actor = .sky}
        check(Performance.problem(other)!.contains("each character"),"one speaker")
        other=model.scene
        other.cues=(0..<8).map {Cue(actor:$0%2==0 ? .peach : .sky,caption:String(repeating:"go ",count:11),voice:.natural)}
        check(Performance.problem(other)!.contains("88 words"),"too many words")
        // Cut and rejoined, a performance is the same sound sample for sample.
        let take=ramp([31,6,44])
        check(take.part(1).count==12000,"line length")
        var scene=Performance.applied(take,to:model.scene)!
        check(scene.ready && scene.frames==take.frames && !scene.blend && scene.cues.allSatisfy {$0.voice == .natural && $0.pause==nil},"lines fit the script")
        check(scene.cues.map(\.caption)==model.scene.cues.map(\.caption),"captions are untouched")
        let wave=folder.appendingPathComponent("joined.caf")
        try Dialogue.assemble(scene,at:wave) {}
        let file=try AVAudioFile(forReading:wave,commonFormat:.pcmFormatFloat32,interleaved:false)
        let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:65536)!
        var joined=[Float]()
        // One read can stop short of the end.
        while file.framePosition<file.length {
            try file.read(into:buffer)
            if buffer.frameLength==0 {break}
            joined+=UnsafeBufferPointer(start:buffer.floatChannelData![0],count:Int(buffer.frameLength))
        }
        let slip=joined.indices.first {$0>=take.samples.count || joined[$0] != take.samples[$0]}
        check(joined==take.samples,"joined sound is exact: \(joined.count) of \(take.samples.count), first difference \(slip.map {"\($0): \(joined[$0]) \(take.samples[$0])"} ?? "none")")
        check(Performance.applied(ramp([31,6]),to:model.scene)==nil && Performance.applied(ramp([31,300,20]),to:model.scene)==nil && Performance.applied(ramp([31,0,20]),to:model.scene)==nil,"wrong shapes are refused")
        // A later edit is noticed, and never filled by the single-line voices.
        scene.cues[1].caption="I forgot my hat."
        check(scene.outdated(1) && !scene.outdated(0) && scene.linesToVoice.isEmpty,"performed lines are not voiced over")
        // Projects keep directions and performed words.
        scene.mood = .heated
        scene.pace = .quick
        let saved=folder.appendingPathComponent("Performed.castme")
        try Project.save(scene,selection:1,to:saved)
        let back=try Project.open(saved).scene
        check(back.mood == .heated && back.pace == .quick && back.womanPlays == .sky && back.cues.map(\.opening)==[.sings,nil,.laughs] && back.cues[2].closing == .sighs,"directions are saved")
        check(back.outdated(1) && !back.outdated(0) && back.cues.map {$0.recording!.samples}==scene.cues.map {$0.recording!.samples},"performed takes are saved")
        let next=scene.newEpisode()
        check(next.mood == .heated && next.womanPlays == .sky && next.cues.allSatisfy {$0.opening==nil},"next episode keeps the direction")
        check(Troupe.needed>=36 && Troupe.needed<=90 && (1...100).contains(Troupe.free()),"memory reading \(Troupe.free()) of \(Troupe.needed)")
        print("PASS performance text, exact joining, limits and projects")
    }

    /// The real client against a stand-in engine, inside the real limits.
    static func engine(_ folder:URL) async throws {
        let files=FileManager.default, voices=folder.appendingPathComponent("CastMe Voices")
        func write(_ name:String,_ text:String) throws {
            let to=voices.appendingPathComponent(name)
            try files.createDirectory(at:to.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(text.utf8).write(to:to)
        }
        func fails(_ expected:Troupe.Failure,_ what:String,_ body:() async throws->Void) async {
            do {try await body();print("FAIL no error:",what);exit(1)}
            catch {check(error as? Troupe.Failure==expected,"\(what): \(error)")}
        }
        let troupe=Troupe.local {voices}
        let ask=Performance.Request(lines:[.init(voice:1,say:"Hi."),.init(voice:2,say:"Oh."),.init(voice:1,say:"Yes."),.init(voice:2,say:"No.")],mood:.warm,pace:.natural)
        await fails(.absent,"no folder") {try Troupe.local {nil}.check()}
        await fails(.absent,"empty folder") {try troupe.check()}
        try write("perform.py","\nVERSION = 1\n")
        await fails(.damaged,"incomplete folder") {try troupe.check()}
        for name in ["small.py","dia/config.json","dac/config.json"]+["clean","slow","hot"].flatMap({["samples/ref_\($0).wav","samples/ref_\($0).txt"]}) {try write(name,"x")}
        for (name,size) in [("dia/model.safetensors",3_222_361_673),("dac/model.safetensors",306_644_869)] {
            try write(name,"")
            check(truncate(voices.appendingPathComponent(name).path,off_t(size))==0,"stand-in size")
        }
        try write("python/bin/python3",standin)
        try files.setAttributes([.posixPermissions:0o755],ofItemAtPath:voices.appendingPathComponent("python/bin/python3").path)
        try troupe.check()
        try write("perform.py","\nVERSION = 2\n")
        await fails(.damaged,"other version") {try troupe.check()}
        try write("perform.py","\nVERSION = 1\n")
        func play(_ mode:String,_ ask:Performance.Request=ask) async throws -> (Performance.Take,Double) {
            try write("mode",mode+"\n")
            let last=OSAllocatedUnfairLock(initialState:0.0)
            let take=try await troupe.perform(ask,7) {seconds in last.withLock {$0=seconds}}
            return (take,last.withLock {$0})
        }
        let (take,seconds)=try await play("fine")
        check(take.frames==[12,12,12,12] && take.samples.count==96000 && take.samples[1999]==1999/32768 && take.seed==7 && seconds==3.5,"a take arrives")
        await fails(.memory(7),"out of memory") {_=try await play("memory")}
        await fails(.unusable,"off script") {_=try await play("unusable")}
        await fails(.stopped,"crash") {_=try await play("crash")}
        await fails(.stopped,"missing line") {_=try await play("short")}
        await fails(.unusable,"torn sound") {_=try await play("torn")}
        // The engine can't read or change the user's files, its own folder or the network.
        let home=files.homeDirectoryForCurrentUser.appendingPathComponent(".CFUserTextEncoding")
        let secret=folder.appendingPathComponent("Private.txt")
        try Data("private".utf8).write(to:secret)
        check(secret.path.hasPrefix("/Users/") && files.isReadableFile(atPath:secret.path) && home.path.hasPrefix("/Users/"),"fixture is under the user's folder")
        let (pry,_)=try await play("pry "+secret.path)
        check(pry.frames==[10,10,10,10],"read, write, own folder, network: \(pry.frames.map {$0-10})")
        for mode in ["slow","stubborn"] {
            try write("mode",mode+"\n")
            let begun=ContinuousClock.now, started=OSAllocatedUnfairLock(initialState:false)
            let job=Task {try await troupe.perform(ask,1) {_ in started.withLock {$0=true}}}
            for _ in 0..<300 where !started.withLock({$0}) {try await Task.sleep(for:.milliseconds(20))}
            check(started.withLock {$0},"\(mode) started")
            job.cancel()
            do {_=try await job.value;print("FAIL cancel \(mode)");exit(1)} catch {check(error is CancellationError,"cancel \(mode): \(error)")}
            check(ContinuousClock.now-begun < .seconds(12),"\(mode) stops promptly")
        }
        let early=Task {try await troupe.perform(ask,1) {_ in}}
        early.cancel()
        do {_=try await early.value;print("FAIL early cancel");exit(1)} catch {check(error is CancellationError,"early cancel")}
        // No job folder stays, and one from a CastMe that has gone is removed.
        let temp=files.temporaryDirectory
        func left() throws -> [String] {try files.contentsOfDirectory(atPath:temp.path).filter {$0.hasPrefix("castme-performance-")}}
        try check(left().isEmpty,"job folders are removed")
        for owner in ["\(getpid())","99999999"] {try files.createDirectory(at:temp.appendingPathComponent("castme-performance-\(owner)-x"),withIntermediateDirectories:false)}
        Troupe.tidy()
        try check(left()==["castme-performance-\(getpid())-x"],"only abandoned folders go")
        print("PASS engine client: takes, failures, cancel, cleanup, no network and no reach into the user's files")
    }

    @MainActor static func session(_ folder:URL) async throws {
        struct Plan {var results:[Result<[Int],Troupe.Failure>]=[]; var hold=false; var rests=0; var free=80}
        let plan=OSAllocatedUnfairLock(initialState:Plan())
        let words=["So you came back","I forgot my umbrella","Otto it isn't raining at all"]
        let heard=OSAllocatedUnfairLock(initialState:[String]()), closed=OSAllocatedUnfairLock(initialState:false)
        let studio=LocalStudio(check:{if closed.withLock({$0}) {throw LocalStudio.Failure.closed}},write:{_,_ in ""},speak:{_,_ in [Float](repeating:0.001,count:24000)},
            hear:{_,_ in heard.withLock {$0.isEmpty ? "" : $0.removeFirst()}},rest:{plan.withLock {$0.rests+=1}})
        let troupe=Troupe(check:{},memory:{(plan.withLock {$0.free},58)},perform:{ request,_,seconds in
            seconds(2.4)
            while plan.withLock({$0.hold}) {try await Task.sleep(for:.milliseconds(5))}
            try Task.checkCancellation()
            return ramp(try plan.withLock {$0.results.isEmpty ? .success([31,26,44]) : $0.results.removeFirst()}.get())
        })
        let model=Director(studio:studio,troupe:troupe)
        script(model)
        let own=Recording(filename:"Mine.wav",samples:[Float](repeating:0.01,count:24000))
        model.replace(1,with:own)
        model.setBlend(true)
        let before=model.scene
        check(model.memoryWarning==nil,"enough memory")
        plan.withLock {$0.free=40}
        check(model.memoryWarning!.contains("40%") && model.memoryWarning!.contains("58%"),"memory warning comes first")
        // Three versions: the second fails, the third has doubtful words.
        plan.withLock {$0.results=[.success([31,26,44]),.failure(.unusable),.success([31,6,44])]}
        heard.withLock {$0=words+[words[0],words[1],"completely different"]}
        await model.perform(3)?.value
        check(model.versions.count==2 && model.versions.map(\.number)==[1,2] && model.versions[0].take.doubts==[] && model.versions[1].take.doubts==[1,2],"versions and word check \(model.versions.map(\.take.doubts))")
        check(model.storyStatus.contains("2 versions are ready") && model.storyStatus.contains("Another one failed") && !model.busy,"status \(model.storyStatus)")
        check(plan.withLock {$0.rests}==2,"the listening model makes room before and after")
        check(model.scene.cues.map {$0.recording?.identity}==before.cues.map {$0.recording?.identity},"the script waits for a choice")
        check(model.performanceReplacesRecordings,"own recording needs a question")
        // Directions are saved work, and retire versions of the old script only.
        let first=model.versions[0]
        model.direct {$0.pace = .quick}
        check(model.fits(first) && model.dirty,"pace keeps versions")
        model.direct {$0.cues[0].opening = .gasps}
        check(!model.fits(first) && !model.use(first),"another script")
        model.direct {$0.cues[0].opening=nil}
        check(model.use(first),"use a version")
        check(model.scene.ready && model.scene.frames==[31,26,44] && !model.scene.blend && !model.performanceReplacesRecordings && model.undoAction=="performance","performance is in the script")
        model.direct {$0.cues[2].closing = .laughs}
        model.restoreLines()
        check(model.scene.cues[1].recording?.identity==own.identity && model.scene.blend && model.scene.cues[0].recording==nil && model.scene.cues.map(\.voice)==[.boss,.squeaky,.natural],"undo restores every line")
        check(model.scene.cues[2].closing == .laughs,"undo leaves directions alone")
        model.restoreLines(redo:true)
        check(model.scene.frames==[31,26,44] && !model.scene.blend,"redo")
        // Later line steps still unwind one at a time.
        model.move(0,1)
        model.focus(1)
        model.typeCaption("So. You came back.",on:model.scene.cues[1].id)
        model.commitCaption()
        check(model.next.contains("Perform the scene again") || model.scene.outdated(1),"changed line is named")
        model.restoreLines();model.restoreLines();model.restoreLines()
        check(model.scene.cues[1].recording?.identity==own.identity && model.undoAction != "performance","unwound to the start")
        model.restoreLines(redo:true)
        // Playing and dropping.
        model.toggle(first)
        check(model.playing==first.id,"plays")
        model.toggle(first)
        check(model.playing==nil,"stops")
        model.drop(model.versions[1])
        check(model.versions.count==1,"dropped")
        // Cancel keeps finished versions. Editing waits for the job.
        plan.withLock {$0.hold=true}
        let job=model.perform(2)!
        for _ in 0..<200 where model.storyWork != .performing(version:1,of:2,seconds:2) {try await Task.sleep(for:.milliseconds(5))}
        check(model.storyWork == .performing(version:1,of:2,seconds:2) && model.perform(1)==nil && model.leavePrompt != nil,"progress, and one job at a time")
        let mood=model.scene.mood
        model.direct {$0.mood = .heated}
        check(model.scene.mood==mood && !model.use(first),"locked while performing")
        model.cancelStory()
        await job.value
        check(model.versions.count==1 && !model.busy && model.storyStatus.hasPrefix("Stopped"),"cancelled")
        plan.withLock {$0.hold=false;$0.results=[.success([31,26,44]),.failure(.memory(7))]}
        closed.withLock {$0=true}
        await model.perform(4)?.value
        check(model.versions.count==2 && model.versions[1].take.doubts==nil && model.storyStatus.contains("1 version is ready") && model.storyStatus.contains("7%") && model.storyStatus.contains("weren’t checked"),"memory stop keeps the finished one: \(model.storyStatus)")
        plan.withLock {$0.results=[.failure(.memory(7))]}
        await model.perform(1)?.value
        check(model.storyStatus.contains("Not enough free memory (7%)"),"memory stop alone")
        for _ in 0..<3 {await model.perform(3)?.value}
        check(model.versions.count==Director.versionLimit,"oldest versions go")
        model.stop()
        check(model.versions.isEmpty,"starting over clears versions")
        print("PASS performing, word check, choosing, undo, cancel and memory stops")
    }

    @MainActor static func desk(_ folder:URL) async throws {
        let shots=ProcessInfo.processInfo.environment["CASTME_PERFORM_PNG"].map {URL(fileURLWithPath:$0,isDirectory:true)}
        let studio=LocalStudio(check:{},write:{_,_ in ""},speak:{_,_ in []},hear:{_,_ in "So you came back"})
        NSApplication.shared.setActivationPolicy(.prohibited)
        func show(_ name:String,_ view:some View,_ size:NSSize) async throws {
            let host=NSHostingView(rootView:view)
            let window=NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.contentView=host
            for _ in 0..<4 {try await Task.sleep(for:.milliseconds(120));host.layoutSubtreeIfNeeded();host.displayIfNeeded()}
            check(!window.isVisible && host.bounds.size==size,"\(name) size \(host.bounds.size)")
            func all(_ view:NSView) -> [NSView] {[view]+view.subviews.flatMap(all)}
            let controls=all(host).filter {$0 is NSButton || $0 is NSSegmentedControl || $0 is NSPopUpButton}
            check(controls.count>=6,"\(name) controls \(controls.count)")
            for control in controls where control.enclosingScrollView==nil && !control.isHiddenOrHasHiddenAncestor {
                let frame=control.convert(control.bounds,to:host)
                check(host.bounds.contains(frame.insetBy(dx:4,dy:4)),"\(name) control outside \(frame)")
            }
            if let shots,let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                host.cacheDisplay(in:host.bounds,to:image)
                try image.representation(using:.png,properties:[:])!.write(to:shots.appendingPathComponent(name+".png"))
            }
            window.contentView=nil
        }
        for name in ["PerformEmpty","PerformVersions","PerformAbsent","PerformLarge"] {
            let gone=name=="PerformAbsent", big=name=="PerformLarge"
            let model=Director(studio:studio,troupe:Troupe(check:{if gone {throw Troupe.Failure.absent}},memory:{(80,58)},perform:{ request,_,_ in ramp(request.lines.map {_ in 40}) }))
            script(model)
            if big {
                model.scene.peach=String(repeating:"W",count:18)
                model.scene.cues=(0..<8).map {Cue(actor:$0%2==0 ? .peach : .sky,caption:String(repeating:"Wide words. ",count:3),voice:.natural,opening:.sings,closing:.laughs)}
            } else {model.scene.cues[2].opening = .laughs}
            if name=="PerformVersions" || big {await model.perform(big ? 4 : 2)?.value}
            try await show(name,PerformDesk(model:model){}.dynamicTypeSize(big ? .xxxLarge : .large),NSSize(width:900,height:660))
        }
        let model=Director(studio:studio,troupe:Troupe(check:{},memory:{(80,58)},perform:{_,_,_ in ramp([40,40,40])}))
        script(model)
        await model.perform(1)?.value
        check(model.use(model.versions[0]),"version in the script")
        try await show("PerformScript",Editor(model:model),NSSize(width:920,height:735))
        print("PASS perform window fits empty, with versions, without the engine and with the largest text")
    }

    /// One real performance, from script to checked movie.
    @MainActor static func live(_ folder:URL) async throws {
        let home=URL(fileURLWithPath:ProcessInfo.processInfo.environment["CASTME_VOICES"] ?? "build/CastMe Voices",isDirectory:true)
        let studio=LocalStudio.ollama(), model=Director(studio:studio,troupe:.local {home})
        if let trouble=model.troupeProblem {print("SKIP live performance:",trouble);return}
        script(model)
        model.scene.cues[0].caption="So... you came back."
        model.scene.cues[1].caption="I, um... I forgot my umbrella."
        model.scene.cues[2]=Cue(actor:.peach,caption:"Otto... it isn’t raining.",voice:.natural,opening:.laughs)
        model.scene.cues.append(Cue(actor:.sky,caption:"No... no, it’s not. Okay. You caught me.",voice:.natural,closing:.laughs))
        print("memory",model.memoryWarning ?? "fine, \(Troupe.free())% free, needs \(Troupe.needed)%")
        let start=ContinuousClock.now
        await model.perform(1)?.value
        guard let version=model.versions.first else {print("FAIL live performance:",model.storyStatus);exit(1)}
        print("performed",String(format:"%.1f s",version.take.seconds),"in",ContinuousClock.now-start,"lines",version.take.frames,"check lines",version.take.doubts.map {$0.map {$0+1}} as Any)
        check(model.use(version) && model.scene.ready,"live version used")
        let movie=try await Movie.render(model.scene), out=folder.appendingPathComponent("Performed.mp4")
        try Movie.save(movie,to:out)
        Movie.discard(movie)
        if let keep=ProcessInfo.processInfo.environment["CASTME_KEEP"] {
            let copy=URL(fileURLWithPath:keep,isDirectory:true).appendingPathComponent("Performed scene.mp4")
            try? FileManager.default.removeItem(at:copy)
            try FileManager.default.copyItem(at:out,to:copy)
        }
        let asset=AVURLAsset(url:out), length=try await asset.load(.duration).seconds
        check(abs(length-version.take.seconds)<0.1,"movie length \(length) for \(version.take.seconds)")
        var total=0.0
        for (i,cue) in model.scene.cues.enumerated() {
            let heard=try await studio.hear(version.take.part(i),Dialogue.rate), score=Story.resemblance(cue.words,heard)
            print(String(format:"  %.2f s %.2f",Double(version.take.frames[i])/24,score),"“\(cue.words)” heard “\(heard)”")
            total+=score
        }
        await studio.rest()
        check(total/Double(model.scene.cues.count)>=0.75,"live words \(total)")
        print("PASS live performance to a captioned movie in",ContinuousClock.now-start)
    }

    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        let part=CommandLine.arguments[1], folder=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
        do {
            switch part {
            case "rules": try rules(folder)
            case "engine": try await engine(folder)
            case "session": try await session(folder)
            case "desk": try await desk(folder)
            case "live": try await live(folder)
            default: exit(2)
            }
        } catch {print("FAIL",part,error);exit(1)}
        exit(0)
    }
}
