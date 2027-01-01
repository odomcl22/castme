import AVFoundation
import Foundation

extension SceneTest {
    // A single incomplete stereo sample would silently shorten this take
    // from 13 movie frames to 12. All samples and padding are digital zero.
    private static func silentRecorderWAV(_ kind:String,missing:Int=0,secondRate:UInt32?=nil) -> Data {
        func tag(_ text:String) -> Data {Data(text.utf8)}
        func le<T:FixedWidthInteger>(_ value:T) -> Data {
            withUnsafeBytes(of:value.littleEndian) {Data($0)}
        }
        let extended=kind != "RIFF", marker=le(UInt32.max)
        let bytes=24001*6-missing
        var body=tag("fmt ")+le(UInt32(16))+le(UInt16(1))+le(UInt16(2))
        body+=le(UInt32(48000))+le(UInt32(288000))+le(UInt16(6))+le(UInt16(24))
        body+=tag("data")+(extended ? marker : le(UInt32(bytes)))
        body+=Data(count:bytes+bytes%2)
        if let rate=secondRate {
            body+=tag("fmt ")+le(UInt32(16))+le(UInt16(1))+le(UInt16(2))
            body+=le(rate)+le(rate*6)+le(UInt16(6))+le(UInt16(24))
        }
        if extended {
            // The frame count may be unknown. Only the declared byte length
            // can distinguish an odd final byte from the RIFF alignment pad.
            var ds=le(UInt64(body.count+40))+le(UInt64(bytes))
            ds+=le(UInt64(0))+le(UInt32(0))
            body=tag("ds64")+le(UInt32(ds.count))+ds+body
        }
        return tag(kind)+(extended ? marker : le(UInt32(body.count+4)))+tag("WAVE")+body
    }

    // Keep the clock at the movie's 48 kHz to test packet boundaries
    // independently of any sample-rate conversion.
    private static func silentRecorderM4A(_ url:URL,frames:Int,lossless:Bool) throws -> (front:Data,tail:Data) {
        let channels=lossless ? 2 : 1
        var settings:[String:Any]=[AVFormatIDKey:lossless ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC,
                                   AVSampleRateKey:48000,AVNumberOfChannelsKey:channels]
        if lossless {settings[AVEncoderBitDepthHintKey]=16}
        else {settings[AVEncoderBitRateKey]=96000}
        let file=try AVAudioFile(forWriting:url,settings:settings)
        let pcm=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:UInt32(frames))!
        pcm.frameLength=pcm.frameCapacity
        for channel in 0..<channels {pcm.floatChannelData![channel].update(repeating:0,count:frames)}
        try file.write(from:pcm)
        file.close()
        if lossless {
            let check=try AVAudioFile(forReading:url)
            defer {check.close()}
            let format=check.fileFormat.streamDescription.pointee
            guard format.mFormatID==kAudioFormatAppleLossless,format.mChannelsPerFrame==2,
                  format.mFramesPerPacket==4096,check.length==frames else {
                throw StageFailure("Unexpected Apple Lossless fixture format")
            }
        }
        let data=try Data(contentsOf:url)
        var boxes=[String:Range<Int>](), i=0
        while data.count-i>=8 {
            let size=data[i..<i+4].reduce(0){$0*256+Int($1)}
            guard size>=8 && size<=data.count-i else {throw StageFailure("Invalid native M4A fixture")}
            let kind=String(decoding:data[i+4..<i+8],as:UTF8.self)
            boxes[kind]=i..<i+size
            i+=size
        }
        guard i==data.count,let ftyp=boxes["ftyp"],let moov=boxes["moov"],let mdat=boxes["mdat"],
              mdat.count>40,moov.count>40 else {
            throw StageFailure("Missing native M4A fixture boxes")
        }
        // Build both layouts from the tiny native fixture regardless of
        // encoder order or reserved space. Rebase its single audio chunk
        // table once. A same-size free box keeps offsets equal in both.
        var meta=Data(data[moov])
        guard let table=meta.range(of:Data("stco".utf8)),table.lowerBound>=4,
              table.upperBound+8<=meta.count else {throw StageFailure("Missing M4A chunk table")}
        func number(_ pos:Int) -> Int {meta[pos..<pos+4].reduce(0){$0*256+Int($1)}}
        let count=number(table.upperBound+4),start=table.upperBound+8
        guard count>0,start+count*4<=meta.count,number(table.lowerBound-4)==16+count*4 else {
            throw StageFailure("Invalid native M4A chunk count")
        }
        for pos in stride(from:start,to:start+count*4,by:4) {
            let old=number(pos)
            guard old>=mdat.lowerBound+8 && mdat.contains(old) else {throw StageFailure("Invalid M4A chunk location")}
            let next=UInt32(ftyp.count+moov.count+old-mdat.lowerBound)
            withUnsafeBytes(of:next.bigEndian) {meta.replaceSubrange(pos..<pos+4,with:$0)}
        }
        let free=Data(meta.prefix(4))+Data("free".utf8)+Data(count:meta.count-8)
        let prefix=Data(data[ftyp]), audio=Data(data[mdat])
        return (prefix+meta+audio,prefix+free+audio+meta)
    }

    // Put the last ALAC packet into its own referenced media box. The
    // first has spare bytes after the preceding packets. Removing bytes
    // from the second and adding them to the first keeps the file length,
    // total media capacity and every sample count exactly the same.
    private static func pairedMedia(_ input:Data,wide:Bool,cut:Int) -> Data {
        func number(_ data:Data,_ pos:Int) -> Int {
            data[pos..<pos+4].reduce(0){$0*256+Int($1)}
        }
        func be(_ n:Int) -> Data {withUnsafeBytes(of:UInt32(n).bigEndian){Data($0)}}
        func box(_ tag:String,_ contents:Data) -> Data {
            be(contents.count+8)+Data(tag.utf8)+contents
        }
        func find(_ key:String,in data:Data) -> Int {
            data.range(of:Data(key.utf8))!.lowerBound-4
        }
        let start=find("moov",in:input), media=find("mdat",in:input)
        let size=number(input,start)
        precondition(start+size==media && media+number(input,media)==input.count)
        var movie=Data(input[start..<media])
        let table=find("stsz",in:movie)
        let constant=number(movie,table+12), packets=number(movie,table+16)
        precondition(packets>2)
        let last=constant==0 ? number(movie,table+20+(packets-1)*4):constant
        precondition(last>cut)
        let split=input.count-last
        var output=Data(input.prefix(start))
        let a=output.count+8
        output+=box("mdat",Data(input[(media+8)..<split])+Data(count:16+cut))
        let b=output.count+8
        output+=box("mdat",Data(input[split..<(input.count-cut)]))
        var mapping=be(0)+be(2)
        mapping+=be(1)+be(packets-1)+be(1)
        mapping+=be(2)+be(1)+be(1)
        var offsets=be(0)+be(2)
        for location in [a,b] {
            if wide {offsets+=be(0)}
            offsets+=be(location)
        }
        for (tag,replacement) in [("stsc",box("stsc",mapping)),("stco",box(wide ? "co64":"stco",offsets))] {
            let index=find(tag,in:movie)
            let prior=number(movie,index)
            for parent in ["moov","trak","mdia","minf","stbl"] {
                let i=find(parent,in:movie)
                let next=number(movie,i)+replacement.count-prior
                movie.replaceSubrange(i..<(i+4),with:be(next))
            }
            movie.replaceSubrange(index..<(index+prior),with:replacement)
        }
        return output+movie
    }

    // Both versions use one path. The earlier take exists only in memory
    // after replacement, and the second file goes offline before Undo.
    @MainActor static func takeHistory(_ scratch:URL) async throws {
        let root=scratch.appendingPathComponent("Take history",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let url=root.appendingPathComponent("Shared.caf")
        let project=root.appendingPathComponent("Before.castme")
        let updated=root.appendingPathComponent("After.castme")
        let model=Director()
        defer {model.stop()}
        model.scene.cues[0].caption="Open."
        model.scene.cues[1].caption="Done."
        model.replace(1,with:Recording(filename:"Other.caf",samples:Array(repeating:0,count:12000)))
        model.focus(0)
        func importCurrent() async throws {
            guard let target=model.beginChoice(),let job=model.importTake(url,for:target) else {
                throw StageFailure("No target for take")
            }
            await job.value
        }
        try silence(url,rate:48000,channels:2,count:12001)
        try await importCurrent()
        let old=model.scene.cues[0].recording!
        let oldSRT=try Movie.subtitles(model.scene)
        precondition(old.samples.count==12001 && model.scene.captionTiming(at:1)?.startMS==292)
        await model.saveProject(to:project)
        let held=model.draft
        let controls=model.controlsID
        try silence(url,rate:16000,channels:1,count:12000)
        try await importCurrent()
        let new=model.scene.cues[0].recording!
        let newSRT=try Movie.subtitles(model.scene)
        precondition(new.identity != old.identity && new.filename==old.filename && new.samples.count==36000)
        precondition(oldSRT != newSRT && model.scene.captionTiming(at:1)?.startMS==750)
        precondition(model.dirty && model.undoAction=="take replacement" && !model.accepts(controls))
        try FileManager.default.removeItem(at:url)
        let recent=model.draft
        let active=model.controlsID
        model.listenOriginal(for:recent)
        guard let work=model.pendingListen else {throw StageFailure("Missing pending voice")}
        model.restoreLines()
        await work.value
        precondition(work.isCancelled && !model.listening && !model.dirty && !model.accepts(active))
        precondition(model.scene.cues[0].recording?.identity==old.identity && model.redoAction=="take replacement")
        let restored=try Movie.subtitles(model.scene)
        precondition(restored==oldSRT)
        for request in [held,recent] {
            model.listen(for:request)
            model.listenOriginal(for:request)
            precondition(!model.listening && model.importTake(url,for:request)==nil)
            await model.saveProject(to:updated,for:request)
            precondition(!FileManager.default.fileExists(atPath:updated.path))
        }
        model.restoreLines(redo:true)
        let repeated=try Movie.subtitles(model.scene)
        precondition(model.dirty && repeated==newSRT && model.scene.cues[0].recording?.identity==new.identity)
        await model.saveProject(to:updated)
        let first=try Project.open(project),last=try Project.open(updated)
        precondition(first.scene.frames==[7,6] && last.scene.frames==[18,6] && !model.dirty)
        model.restoreLines()
        precondition(model.dirty && model.scene.frames==[7,6])
        model.restoreLines(redo:true)
        precondition(!model.dirty && model.scene.frames==[18,6])
        model.scene.cues[0].caption="Finish."
        model.scene.cues[0].voice = .squeaky
        model.scene.cues[0].actor = .sky
        model.restoreLines()
        let line=model.scene.cues[0]
        precondition(line.actor == .sky && line.caption=="Finish." && line.voice == .squeaky)
        precondition(line.recording?.identity==old.identity && model.dirty)
        model.replace(0,with:Recording(filename:old.filename,samples:old.samples))
        precondition(model.redoAction==nil && model.scene.cues[0].recording?.identity != old.identity)
        await model.saveProject(to:root.appendingPathComponent("Identical.castme"))
        model.restoreLines()
        precondition(model.dirty && model.scene.cues[0].recording?.identity==old.identity)
        model.restoreLines(redo:true)
        precondition(!model.dirty)
        print("PASS same-name 48 kHz stereo to 16 kHz mono, offline Undo and Redo, 292/750 ms captions, dirty state and retired voice, picker and save")
        model.stop()
        model.scene.cues[0].missingName="Lost.caf"
        model.replace(0,with:old)
        precondition(model.undoAction=="relink" && model.missingLines.isEmpty)
        model.restoreLines()
        precondition(model.missingLines==[1] && model.scene.cues[0].missingName=="Lost.caf" && !model.canListen)
        model.restoreLines(redo:true)
        precondition(model.scene.cues[0].recording?.identity==old.identity && model.missingLines.isEmpty)
        for _ in 0..<20 {
            model.replace(0,with:Recording(filename:old.filename,samples:old.samples))
        }
        var count=0
        while model.undoAction != nil && count<20 { model.restoreLines();count+=1 }
        precondition(count==Director.takeLimit)
        print("PASS relink restored missing filename and playable take, 16-entry replacement history, same-length save boundaries")
    }

    @MainActor static func recorderChecks(_ root:URL) async throws {
        let model=Director()
        defer {model.stop()}
        let take=root.appendingPathComponent("Booth.wav")
        let saved=root.appendingPathComponent("Booth.mp4")
        let subtitles=root.appendingPathComponent("Booth.srt")
        model.scene.cues[0].caption="Open the gate."
        model.scene.cues[1].caption="Ready?"
        model.scene.cues[1].voice = .natural
        for (i,n) in [24000,18000].enumerated() {
            model.replace(i,with:Recording(filename:"Prior \(i).wav",samples:Array(repeating:0,count:n)))
        }
        model.move(0,1)
        precondition(model.index==1 && model.undoAction=="line move" && model.scene.frames==[9,12])
        let scene=model.scene, script=model.scriptID
        model.preview()
        await model.rendering?.value
        guard let preview=model.renderURL,let player=model.player else {throw StageFailure(model.status)}
        player.pause()
        func saveReviewed(_ url:URL) async throws {
            model.saveMovie(to:url)
            let deadline=ContinuousClock.now.advanced(by:.seconds(12))
            while model.savingMovie {
                guard ContinuousClock.now<deadline else {throw StageFailure("Recorder test save stalled")}
                try await Task.sleep(for:.milliseconds(10))
            }
            guard model.savedMovie==url else {throw StageFailure(model.status)}
        }
        try await saveReviewed(saved)
        let movie=try Data(contentsOf:saved)
        func replace(_ url:URL) async throws {
            guard let target=model.beginChoice(),let pending=model.importTake(url,for:target) else {
                throw StageFailure("Could not start the recorder import")
            }
            await pending.value
        }
        func refuse(_ url:URL,_ bytes:Data,_ label:String) async throws {
            try bytes.write(to:url,options:.atomic)
            try await replace(url)
            guard model.status==Dialogue.incomplete.message else {
                throw StageFailure("Expected incomplete-file guidance for \(label). "+model.status)
            }
            guard !model.busy, model.scriptID==script, model.index==1,
                  model.dirty, model.undoAction=="line move", model.redoAction==nil,
                  model.player===player,model.renderURL==preview,!model.previewStale,model.savedMovie==saved,
                  model.scene.cues.map(\.id)==scene.cues.map(\.id),
                  zip(model.scene.cues,scene.cues).allSatisfy({current,prior in
                      current.caption==prior.caption && current.actor==prior.actor && current.voice==prior.voice &&
                      current.recording?.filename==prior.recording?.filename &&
                      current.recording?.samples==prior.recording?.samples && current.missingName==nil
                  }),try Data(contentsOf:url)==bytes else {
                throw StageFailure("Damaged \(label) changed the reviewed scene")
            }
        }
        var rejected=0
        for kind in ["RIFF","RF64","BW64"] {
            let complete=silentRecorderWAV(kind)
            try complete.write(to:take,options:.atomic)
            let recording=try Dialogue.load(take)
            guard recording.samples.count==24001, recording.samples.allSatisfy({$0==0}) else {
                throw StageFailure("Wrong decoded length or samples for \(kind)")
            }
            // Two physical truncations leave the original headers. The five
            // other files have accurate sizes but stop inside a stereo frame.
            let cuts=[Data(complete.dropLast()),Data(complete.dropLast(6))]+(1...5).map{silentRecorderWAV(kind,missing:$0)}
            for (index,bytes) in cuts.enumerated() {
                try await refuse(take,bytes,"\(kind) case \(index+1)")
                rejected+=1
            }
        }
        // A second fmt after all complete samples can change duration
        // without changing the amount of audio. Refuse even identical tags.
        for kind in ["RIFF","RF64","BW64"] {
            for rate:UInt32 in [48000,24000] {
                try await refuse(take,silentRecorderWAV(kind,secondRate:rate),"\(kind) additional format \(rate)")
            }
        }
        print("PASS 6 extra WAV format chunks refused after complete stereo samples, including 3 conflicting rates")
        let aac=root.appendingPathComponent("Booth.m4a")
        var retries=[(Int,Data)](),badAAC=0
        for count in [12000,12001,48001] {
            let files=try silentRecorderM4A(aac,frames:count,lossless:false)
            for (location,data) in [("front",files.front),("tail",files.tail)] {
                try data.write(to:aac,options:.atomic)
                let intact=try Dialogue.load(aac)
                guard intact.samples.count==count && intact.samples.allSatisfy({$0==0}) else {
                    throw StageFailure("Lost AAC trim at \(count) frames with \(location) metadata")
                }
                for cut in [1,3,7,8,11,16,32] {
                    try await refuse(aac,data.dropLast(cut),"M4A \(count) \(location) minus \(cut)")
                    badAAC+=1
                }
            }
            // A copier may revise the outer size on a short write. The
            // final metadata child must still fit inside its parent.
            let tail=files.tail
            guard let moov=tail.range(of:Data("moov".utf8))?.lowerBound,
                  let udta=tail.range(of:Data("udta".utf8),options:.backwards)?.lowerBound,
                  udta>moov,moov>=4,
                  tail[udta-4..<udta].reduce(0,{$0*256+Int($1)})==tail.count-udta+4 else {
                throw StageFailure("Expected the native M4A to end with user metadata")
            }
            var short=Data(tail.dropLast())
            let size=UInt32(short.count-moov+4)
            withUnsafeBytes(of:size.bigEndian) {short.replaceSubrange(moov-4..<moov,with:$0)}
            try await refuse(aac,short,"M4A \(count) shortened moov with incomplete udta")
            badAAC+=1
            retries.append((count,files.tail))
        }
        // 512,000 samples end on both an ALAC packet and a movie frame.
        // One more sample requires a new packet and a new frame.
        let alac=root.appendingPathComponent("Lossless.m4a")
        var losslessRetries=[(Int,Data)](),badLossless=0
        var pairedRetries=[(Int,Data)](),badPairs=0
        for count in [12000,12001,12289,512000,512001] {
            let files=try silentRecorderM4A(alac,frames:count,lossless:true)
            for (location,data) in [("front",files.front),("tail",files.tail)] {
                try data.write(to:alac,options:.atomic)
                let intact=try Dialogue.load(alac)
                guard intact.samples.count==count && intact.samples.allSatisfy({$0==0}) else {
                    throw StageFailure("Lost ALAC packet at \(count) frames with \(location) metadata")
                }
                for cut in [1,8,32] {
                    try await refuse(alac,data.dropLast(cut),"ALAC \(count) \(location) minus \(cut)")
                    badLossless+=1
                }
            }
            // A short media box followed by unrelated space can have the
            // original file length while losing the final packet bytes.
            let data=files.front
            guard let mdat=data.range(of:Data("mdat".utf8))?.lowerBound,mdat>=4,
                  data[mdat-4..<mdat].reduce(0,{$0*256+Int($1)})==data.count-mdat+4 else {
                throw StageFailure("Expected trailing ALAC data")
            }
            var short=Data(data.dropLast(8))
            let reduced=UInt32(short.count-mdat+4)
            withUnsafeBytes(of:reduced.bigEndian) {short.replaceSubrange(mdat-4..<mdat,with:$0)}
            let space=Data([0,0,0,8])+Data("free".utf8)
            try await refuse(alac,short+space,"ALAC \(count) missing eight media bytes")
            // An unreferenced second media box also cannot make those
            // bytes available to a packet that ends inside its header.
            let extra=Data([0,0,0,16])+Data("mdat".utf8)+Data(count:8)
            try await refuse(alac,short+extra,"ALAC \(count) ending across a media box boundary")
            badLossless+=2
            losslessRetries.append((count,data))
            for wide in [false,true] {
                let full=pairedMedia(data,wide:wide,cut:0)
                try full.write(to:alac,options:.atomic)
                let reference=try Dialogue.load(alac)
                guard reference.samples.count==count,reference.samples.allSatisfy({$0==0}) else {
                    throw StageFailure("Wrong intact two-chunk take at \(count)")
                }
                for cut in [1,2,4] {
                    let damaged=pairedMedia(data,wide:wide,cut:cut)
                    precondition(damaged.count==full.count)
                    try await refuse(alac,damaged,"paired ALAC \(count) minus \(cut), wide offsets \(wide)")
                    badPairs+=1
                }
                pairedRetries.append((count,full))
            }
        }
        try Movie.checkPreview(preview)
        let recovered=root.appendingPathComponent("Reviewed copy.mp4")
        try await saveReviewed(recovered)
        guard model.player===player, model.renderURL==preview, !model.previewStale,
              model.index==1,model.undoAction=="line move",try Data(contentsOf:recovered)==movie else {
            throw StageFailure("Could not save the same reviewed movie after the failed replacements")
        }
        model.saveSubtitles(to:subtitles)
        let srt=try Data(contentsOf:subtitles)
        guard srt==Data("1\r\n00:00:00,000 --> 00:00:00,375\r\nReady?\r\n\r\n2\r\n00:00:00,375 --> 00:00:00,875\r\nOpen the gate.\r\n\r\n".utf8) else {
            throw StageFailure("Damaged take changed the saved subtitles")
        }
        let intact=silentRecorderWAV("BW64")
        try intact.write(to:take,options:.atomic)
        try await replace(take)
        let line=model.scene.cues[1]
        guard model.index==1, line.id==scene.cues[1].id, line.voice == .boss, line.caption==scene.cues[1].caption,
              line.recording?.samples.count==24001, line.recording?.filename==take.lastPathComponent,
              model.scene.frames==[9,13],model.renderURL==nil,model.savedMovie==nil,model.previewStale,
              model.undoAction=="take replacement",try Data(contentsOf:saved)==movie,try Data(contentsOf:subtitles)==srt else {
            throw StageFailure("Intact BW64 retry failed or damaged a prior export")
        }
        model.restoreLines()
        precondition(model.index==1 && model.scene.frames==[9,12] && model.redoAction=="take replacement")
        model.restoreLines()
        precondition(model.scene.cues[0].id==line.id && model.scene.frames==[12,9] && model.redoAction=="line move")
        model.restoreLines(redo:true)
        model.restoreLines(redo:true)
        precondition(model.scene.frames==[9,13] && model.scene.cues[1].recording?.identity==line.recording?.identity)
        model.move(1,-1)
        precondition(model.scene.frames==[13,9])
        print("PASS three 24-bit stereo RIFF, RF64 and BW64 takes,",rejected,"damaged replacements refused, reviewed MP4 and SRT kept, 24001-frame retry and Undo")
        model.focus(0)
        for ((count,data),frames) in zip(retries,[6,7,25]) {
            try data.write(to:aac,options:.atomic)
            try await replace(aac)
            let current=model.scene.cues[0]
            guard current.id==line.id,current.voice==line.voice,current.caption==line.caption,
                  current.recording?.filename==aac.lastPathComponent,current.recording?.samples.count==count,
                  model.scene.frames==[frames,9],try Data(contentsOf:saved)==movie,try Data(contentsOf:subtitles)==srt else {
                throw StageFailure("Failed complete AAC retry at \(count) frames")
            }
        }
        print("PASS 6 exact M4A inputs with metadata at front and tail,",badAAC,"truncated replacements refused, 12000/12001/48001 samples retried as 6/7/25 movie frames")
        let timings=[(6,250),(7,292),(7,292),(256,10667),(257,10708)]
        let allRetries=losslessRetries+pairedRetries
        let expectedTimes=timings+timings.flatMap{[$0,$0]}
        precondition(allRetries.count==15 && expectedTimes.count==15 && badPairs==30)
        for ((count,data),(frames,end)) in zip(allRetries,expectedTimes) {
            try data.write(to:alac,options:.atomic)
            try await replace(alac)
            let current=model.scene.cues[0]
            guard model.index==0,current.id==line.id,current.voice==line.voice,current.caption==line.caption,
                  current.recording?.filename==alac.lastPathComponent,current.recording?.samples.count==count,
                  current.recording?.samples.allSatisfy({$0==0})==true,
                  model.scene.frames==[frames,9],model.scene.captionTiming(at:0)?.endMS==end,
                  model.scene.captionTiming(at:1)?.startMS==end,try Data(contentsOf:alac)==data,
                  try Data(contentsOf:saved)==movie,try Data(contentsOf:subtitles)==srt else {
                throw StageFailure("Failed complete ALAC retry at \(count) frames")
            }
            let stamps=[250:("00,250","00,625"),292:("00,292","00,667"),
                        10667:("10,667","11,042"),10708:("10,708","11,083")]
            let (cut,finish)=stamps[end]!
            let expected="1\r\n00:00:00,000 --> 00:00:\(cut)\r\nOpen the gate.\r\n\r\n" +
                         "2\r\n00:00:\(cut) --> 00:00:\(finish)\r\nReady?\r\n\r\n"
            guard try Movie.subtitles(model.scene)==Data(expected.utf8) else {
                throw StageFailure("ALAC retry did not retime both subtitle cues")
            }
        }
        guard try Data(contentsOf:recovered)==movie else {throw StageFailure("A successful retry changed the earlier MP4")}
        print("PASS second byte-identical reviewed MP4 saved after all damaged takes, retained after retries and Undo")
        print("PASS 10 paired ALAC controls, 30 same-size short packets rejected, exact 32/64-bit offset retries and both subtitle intervals")
        print("PASS 10 exact stereo ALAC inputs,",badLossless,"damaged replacements refused, 512000/512001 samples retried as 256/257 movie frames, caption cut at 10667/10708 ms")
    }
}
