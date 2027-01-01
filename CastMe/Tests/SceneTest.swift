import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import ImageIO

@main
enum SceneTest {
    static func silence(_ url: URL, rate: Double, channels: UInt32, count: Int) throws {
        let format=AVAudioFormat(standardFormatWithSampleRate:rate,channels:channels)!
        var settings=format.settings; settings[AVLinearPCMIsNonInterleaved]=false
        let file=try AVAudioFile(forWriting:url,settings:settings)
        defer { file.close() }
        let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(count))!
        buffer.frameLength=buffer.frameCapacity
        for i in 0..<Int(channels) { buffer.floatChannelData![i].initialize(repeating:0,count:count) }
        try file.write(from:buffer)
    }
    static func mustFail(_ action:() throws -> Void) {
        do {try action(); fatalError("Expected a failure")} catch {}
    }
    static func png(_ image:CGImage, _ file:String) {
        guard ProcessInfo.processInfo.environment["CASTME_SKIP_PNG"] != "1" else {return}
        let url=URL(fileURLWithPath:"Tests/"+file+".png")
        let out=CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(out,image,nil)
        precondition(CGImageDestinationFinalize(out))
    }
    static func pixels(_ image:CGImage) -> [UInt8] {
        var values=[UInt8](repeating:0,count:108*192*4)
        values.withUnsafeMutableBytes { data in
            let c=CGContext(data:data.baseAddress,width:108,height:192,bitsPerComponent:8,bytesPerRow:108*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.interpolationQuality = .high
            c.draw(image,in:CGRect(x:0,y:0,width:108,height:192))
        }
        return values
    }
    static func readingGuide() throws {
        func silent(_ count:Int)->Recording {Recording(filename:"Line.wav",samples:Array(repeating:0,count:count))}
        var scene=Scene()
        precondition(scene.captionTiming(at:-1)==nil && scene.captionTiming(at:2)==nil)
        precondition(scene.captionTiming(at:0)==nil)
        scene.cues[1].recording=silent(12001)
        scene.cues[1].caption=" \t e\u{301} \n   🏔️! "
        let partial=scene.captionTiming(at:1)!
        precondition(partial.startMS==nil && partial.endMS==nil && partial.frames==7)
        precondition(partial.words==2 && partial.characters==4 && partial.short && !partial.fast)
        scene.cues[0].recording=silent(12001)
        let timing=scene.captionTiming(at:1)!
        precondition(timing.startMS==292 && timing.endMS==583 && timing.target==5)
        // The two 7-frame intervals meet at 292 ms and end at 583 ms, not 584.
        let srt=try Movie.subtitles(scene)
        precondition(String(decoding:srt,as:UTF8.self).contains("00:00:00,292 --> 00:00:00,583\r\ne\u{301} 🏔️!"))
        scene.drawCaptions=false
        scene.cues[1].voice = .natural
        let plain=try Movie.subtitles(scene)
        precondition(scene.captionTiming(at:1)==timing && srt==plain)
        scene.cues[1].caption=" \n\t"
        let blank=scene.captionTiming(at:1)!
        precondition(!blank.short && !blank.fast && blank.words==0)
        scene.cues[1].caption=String(repeating:"a",count:20)
        scene.cues[1].recording=silent(46000)
        let both=scene.captionTiming(at:1)!
        precondition(both.short && both.fast && both.frames==23 && both.target==19)
        scene.cues[1].recording=silent(46001)
        let boundary=scene.captionTiming(at:1)!
        precondition(!boundary.short && !boundary.fast && boundary.frames==24 && boundary.target==20)
        scene.cues[1].caption+="!"
        let fast=scene.captionTiming(at:1)!
        precondition(fast.fast && !fast.short && scene.ready)
        scene.add()
        precondition(scene.captionTiming(at:1)==fast && scene.captionTiming(at:2)==nil)
        while scene.cues.count<Scene.limit {scene.add()}
        let longest=silent(Dialogue.limit)
        for i in scene.cues.indices {scene.cues[i].recording=longest}
        let last=scene.captionTiming(at:7)!
        precondition(last.frames==288 && last.startMS==84000 && last.endMS==96000)
        print("PASS reading guide, normalized characters, exact thresholds, incomplete takes and SRT boundaries through 96 seconds")
    }
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        if ProcessInfo.processInfo.environment["CASTME_RECOVERY_CHILD"] != nil {try await recoveryChild()}
        // The two halves are independent and can run at the same time.
        if let part=ProcessInfo.processInfo.environment["CASTME_RECOVERY"] {
            let work=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
            do {
                if part != "kills" {try await crashRecovery(work)}
                if part != "states" {try await forcedKills(work)}
            }
            catch {print("FAIL crash recovery",error);exit(1)}
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_MAXIMUM"]=="1" {
            do {try await maximum(URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true))}
            catch {print("FAIL maximum-load export",error); exit(1)}
            return
        }
        let scratch=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        if ProcessInfo.processInfo.environment["CASTME_TAKES"]=="1" {
            try await takeHistory(scratch)
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_EDITS"]=="1" {
            try await editHistory(scratch)
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_RECORDERS"]=="1" {
            do {try await recorderChecks(scratch)}
            catch {print("FAIL recorder",error);exit(1)}
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_EPISODES"]=="1" {
            do {
                try await episodeAnswers(scratch)
                try await secondEpisode(scratch)
            } catch {print("FAIL episodes",error);exit(1)}
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_PRIVATE_JOBS"]=="1" {
            do {try await privatePreviews(scratch)}
            catch {print("FAIL private preview",error);exit(1)}
            return
        }
        if ProcessInfo.processInfo.environment["CASTME_ACTIONS_ONLY"]=="1" {
            try await delayedActions(scratch)
            return
        }
        let final=scratch.appendingPathComponent("Interrupted.mp4")
        if MovieRecovery.child {
            var play=Scene()
            for i in play.cues.indices {
                play.cues[i].recording=Recording(filename:"silence.wav",samples:Array(repeating:0,count:24000))
            }
            let movie=try await Movie.render(play)
            try Movie.save(movie,to:final,stage:MovieRecovery.breakCopy)
            fatalError("Expected interrupted movie")
        }
        try readingGuide()
        try margins()
        if ProcessInfo.processInfo.environment["CASTME_LAYOUT_ONLY"]=="1" {return}
        do {try await linePreview(scratch)}
        catch {print("FAIL line preview", error);exit(1)}
        if ProcessInfo.processInfo.environment["CASTME_LINES_ONLY"]=="1" {return}
        let work=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try await takeHistory(work)
        try await editHistory(work)
        try await crashRecovery(work)
        try await forcedKills(work)
        try await recorderChecks(work)
        try await delayedActions(work)
        try MovieRecovery.verify(Movie.workspace,root:work,filename:"Dialogue.mp4",final:final,jobs:2)
        try await secondEpisode(work)
        let first=work.appendingPathComponent("first.caf")
        let last=work.appendingPathComponent("last.caf")
        try silence(first,rate:44100,channels:2,count:48000)
        try silence(last,rate:48000,channels:1,count:50000)
        let a=try Dialogue.load(first), b=try Dialogue.load(last)
        precondition(abs(a.seconds - 48000.0/44100.0)<0.001 && b.samples.count==50000)
        precondition(a.samples.allSatisfy{$0==0} && b.samples.allSatisfy{$0==0})
        let tooLong=work.appendingPathComponent("long.caf")
        try silence(tooLong,rate:8000,channels:1,count:96001)
        mustFail { _ = try Dialogue.load(tooLong) }
        let short=work.appendingPathComponent("short.caf")
        try silence(short,rate:8000,channels:1,count:1999)
        mustFail { _ = try Dialogue.load(short) }
        let bad=work.appendingPathComponent("bad.wav")
        try Data("broken".utf8).write(to:bad)
        mustFail { _ = try Dialogue.load(bad) }
        mustFail { _ = try Dialogue.process([.nan],voice:.boss) }
        for v in Voice.allCases {
            let result=try Dialogue.process(a.samples,voice:v)
            precondition(result.count==a.samples.count && result.allSatisfy{abs($0)<0.00001})
        }
        print("PASS silent mono/stereo, sample rate conversion, 3 pitch paths, invalid sizes and corrupt input")
        var scene=Scene()
        precondition(!scene.ready)
        scene.cues[0].recording=a
        scene.cues[1].recording=b
        precondition(scene.ready)
        var copy=scene
        copy.cues.reverse()
        precondition(copy.cues[1].id==scene.cues[0].id && copy.cues[1].voice == .boss)
        for _ in 0..<10 {copy.add()}
        precondition(copy.cues.count == 8 && !copy.ready)
        copy.cues[0].caption=String(repeating:"W",count:100)
        png(try Stage.still(copy,0),"Longest")
        copy.cues[0].caption="   "
        precondition(!copy.cues[0].isReady)
        let director=Director()
        // Start with a reversed script and the wrong role. Exercise the same
        // order and role mutations as the editor before rendering its snapshot.
        director.scene=scene
        director.scene.cues.reverse()
        director.scene.cues[1].actor = .sky
        director.move(0,1)
        precondition(director.index==1 && director.scene.cues[1].voice == .squeaky)
        director.scene.cues[0].actor = .peach
        precondition(director.scene.cues[0].id==scene.cues[0].id)
        precondition(director.scene.cues[1].actor == .sky)
        scene=director.scene
        director.add()
        director.add()
        director.drop(3)
        director.drop(2)
        director.drop(1)
        precondition(director.scene.cues.count==2 && director.scene.ready)
        for _ in 0..<6 {director.add()}
        precondition(director.index==7 && director.scene.cues.count==8)
        director.focus(1)
        let selected=director.scene.cues[1].id
        director.add()
        director.focus(8)
        precondition(director.index==1)
        director.move(1,1)
        director.drop(0)
        precondition(director.index==1 && director.scene.cues[1].id==selected)
        director.progress=0.2
        director.focus(0)
        director.move(1,1)
        director.drop(0)
        director.add()
        precondition(director.index==1 && director.scene.cues.count==7 && director.scene.cues[1].id==selected)
        director.progress=nil
        director.stop()
        precondition(!director.scene.ready && director.index==0)
        print("PASS selected line follows reorder and deletion, list bounds and busy controls")
        scene=try await projects(scene,work:work)
        let url=try await Movie.render(scene)
        defer { Movie.discard(url) }
        let asset=AVURLAsset(url:url)
        let v=try await asset.loadTracks(withMediaType:.video).first!
        let track=try await asset.loadTracks(withMediaType:.audio).first!
        let dimensions=try await v.load(.naturalSize), orientation=try await v.load(.preferredTransform)
        let video=try await v.load(.timeRange), sound=try await track.load(.timeRange)
        let vtype=try await v.load(.formatDescriptions)[0].mediaSubType.rawValue
        let atype=try await track.load(.formatDescriptions)[0].mediaSubType.rawValue
        precondition(dimensions==CGSize(width:1080,height:1920) && orientation.isIdentity)
        precondition(vtype==kCMVideoCodecType_H264 && atype==kAudioFormatMPEG4AAC)
        precondition(abs(video.duration.seconds-scene.seconds)<0.043 && abs(sound.duration.seconds-scene.seconds)<0.043)
        precondition(abs(video.start.seconds-sound.start.seconds)<0.043)
        let decoder=AVAssetImageGenerator(asset:asset)
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        let split=scene.frames[0], total=scene.frames.reduce(0,+)
        let stills=try [0,1].map { pixels(try Stage.still(scene,$0)) }
        for frame in [0,split-1,split,total-1] {
            let requested=CMTime(value:Int64(frame),timescale:24)
            let (image,time)=try await decoder.image(at:requested)
            precondition(time==requested)
            let index=frame < split ? 0 : 1
            let actual=pixels(image)
            let line=scene.cues[index]
            checkMargins(image,StageText.caption(line),StageText.role(scene.name(for:line.actor)),1,decoded:true)
            let distances=stills.map { still in zip(still,actual).reduce(0){$0+abs(Int($1.0)-Int($1.1))} }
            precondition(distances[index] < distances[1-index])
            if frame==0 || frame==total-1 {png(image,index==0 ? "Peach" : "Sky")}
        }
        print("PASS reordered script and reassigned speaker before 1080×1920 H.264/AAC, exact caption cut at frame",split,"of",total,"including first and last frame")
        let dest=work.appendingPathComponent("copy.mp4")
        try Movie.save(url,to:dest)
        let before=try Data(contentsOf:dest)
        mustFail { try Movie.save(url,to:dest) }
        let after=try Data(contentsOf:dest)
        precondition(before==after)
        let beforeCancel=try FileManager.default.contentsOfDirectory(atPath:work.path).sorted()
        let cancelled=Task {
            try await Movie.render(scene) { value in
                if value>0.1 {withUnsafeCurrentTask { $0?.cancel() }}
            }
        }
        do { _ = try await cancelled.value; fatalError("Cancellation missing") } catch is CancellationError {}
        let afterCancel=try FileManager.default.contentsOfDirectory(atPath:work.path).sorted()
        precondition(afterCancel==beforeCancel)
        try checkStaging(url,work:work)
        try await privatePreviews(work)
        director.scene=scene
        director.renderURL=url
        try await checkSave(director,movie:url,work:work)
        director.focus(1)
        precondition(director.previewTitle=="Replay" && !director.previewStale && director.renderURL==url)
        director.scene.cues[0].caption="Another line."
        precondition(director.renderURL==nil && director.savedMovie==nil && director.previewStale && director.previewTitle=="Update preview")
        director.scene.cues[1].voice = .natural
        precondition(director.previewStale)
        director.stop()
        precondition(!director.previewStale && director.previewTitle=="Make preview")
        precondition(!FileManager.default.fileExists(atPath:url.deletingLastPathComponent().path))
        print("PASS repeated render cancellation, existing destination protected and temporary MP4 removed")
    }
}
