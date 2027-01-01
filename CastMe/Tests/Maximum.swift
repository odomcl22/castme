import AVFoundation
import Darwin

extension SceneTest {
    private static func peakMiB() -> Double {
        var usage=rusage()
        precondition(getrusage(RUSAGE_SELF,&usage)==0)
        // Darwin reports bytes, Linux reports KiB.
        return Double(usage.ru_maxrss)/1_048_576
    }

    private static func contents(_ work:URL) throws -> [String] {
        precondition(!Movie.workspace.occupied)
        let parent=Movie.workspace.root.lastPathComponent
        return try FileManager.default.contentsOfDirectory(atPath:work.path).filter{$0 != parent}.sorted()
    }

    private static func makeMaximum(_ work:URL) throws -> Scene {
        let clip=work.appendingPathComponent("silent.caf")
        let project=work.appendingPathComponent("maximum.castme")
        defer {
            try? FileManager.default.removeItem(at:clip)
            try? FileManager.default.removeItem(at:project)
        }
        try silence(clip,rate:48000,channels:1,count:576000)
        var scene=Scene()
        for _ in 0..<6 {scene.add()}
        for i in scene.cues.indices {
            var take=try Dialogue.load(clip)
            precondition(take.samples.count==576000 && take.samples.allSatisfy{$0==0})
            take.filename="Take-\(i+1).caf"
            scene.cues[i].recording=take
            scene.cues[i].voice=Voice.allCases[i%3]
            scene.cues[i].caption="\(i+1) " + String(repeating:i.isMultiple(of:2) ? "W":"M",count:98)
        }
        try Project.save(scene,selection:7,to:project)
        let restored=try Project.open(project)
        precondition(restored.selection==7 && restored.missing.isEmpty)
        precondition(restored.scene.ready && restored.scene.frames==Array(repeating:288,count:8))
        precondition(restored.scene.seconds==96 && restored.scene.cues.allSatisfy{$0.caption.count==100})
        return restored.scene
    }

    private static func verifyTimeline(_ url:URL) async throws {
        let asset=AVURLAsset(url:url)
        let tracks=try await asset.load(.tracks)
        guard tracks.count==2,let video=tracks.first(where:{$0.mediaType == .video}),
              let audio=tracks.first(where:{$0.mediaType == .audio}) else {throw StageFailure("Missing track.")}
        let size=try await video.load(.naturalSize)
        let rate=try await video.load(.nominalFrameRate)
        let v=try await video.load(.timeRange)
        let a=try await audio.load(.timeRange)
        let vtype=try await video.load(.formatDescriptions)[0].mediaSubType.rawValue
        let atype=try await audio.load(.formatDescriptions)[0].mediaSubType.rawValue
        precondition(vtype==kCMVideoCodecType_H264 && atype==kAudioFormatMPEG4AAC)
        precondition(size==CGSize(width:1080,height:1920) && abs(rate-24)<0.01)
        precondition(v.start.seconds==0 && abs(v.duration.seconds-96)<0.001)
        precondition(abs(a.start.seconds)<1/24.0 && abs(a.end.seconds-96)<1/24.0)

        // Read compressed samples in decode order. B frames may be reordered.
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:video,outputSettings:nil)
        output.alwaysCopiesSampleData=false
        reader.add(output)
        guard reader.startReading() else {throw StageFailure("Cannot read maximum-length movie.")}
        var seen=[Bool](repeating:false,count:2304)
        // In an MP4 with reordered frames, encoded media time can start
        // after zero. Use the track edit list to recover movie presentation time.
        let segments=try await video.load(.segments).filter{!$0.isEmpty}
        guard segments.count==1,let mapping=segments.first?.timeMapping else {
            throw StageFailure("Expected one continuous video segment.")
        }
        print("Video media start",mapping.source.start.seconds,"movie start",mapping.target.start.seconds)
        var events=0,largest=0
        while let sample=output.copyNextSampleBuffer() {
            let count=CMSampleBufferGetNumSamples(sample)
            if count==0 {events+=1;continue}
            largest=max(largest,count)
            for j in 0..<count {
                var timing=CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(sample,at:j,timingInfoOut:&timing)==noErr,
                      timing.presentationTimeStamp.isNumeric else {throw StageFailure("Missing sample timestamp.")}
                let raw=timing.presentationTimeStamp
                if !seen.contains(true) {print("First packet raw and output PTS",raw.seconds,CMSampleBufferGetOutputPresentationTimeStamp(sample).seconds)}
                let pts=CMTimeMapTimeFromRangeToRange(raw,fromRange:mapping.source,toRange:mapping.target)
                let frame=Int((pts.seconds*24).rounded())
                guard seen.indices.contains(frame),!seen[frame],
                      CMTimeCompare(pts,CMTime(value:Int64(frame),timescale:24))==0 else {
                    throw StageFailure("Unexpected frame at \(pts.seconds) seconds, index \(frame), batch \(count).")
                }
                seen[frame]=true
            }
        }
        print("Compressed sample buffers, empty events",events,"largest batch",largest,"unique frames",seen.filter{$0}.count)
        guard reader.status == .completed && !seen.contains(false) else {throw StageFailure("Incomplete movie timeline.")}
        // Decode both sides of every cut. The character changes on each line.
        let decoder=AVAssetImageGenerator(asset:asset)
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        decoder.maximumSize=CGSize(width:108,height:192)
        for i in 0..<8 {
            for frame in [288*i,288*i+287] {
                let requested=CMTime(value:Int64(frame),timescale:24)
                let (image,time)=try await decoder.image(at:requested)
                precondition(time==requested)
                let p=pixels(image)
                var warm=0,cool=0
                for j in stride(from:0,to:p.count,by:4) {
                    if Int(p[j])-Int(p[j+2])>65 {warm+=1}
                    if Int(p[j+2])-Int(p[j])>65 {cool+=1}
                }
                precondition(i.isMultiple(of:2) ? warm>cool : cool>warm)
            }
        }
        print("PASS all 2304 presentation times and 16 decoded endpoints, 1080×1920, 24 fps, H.264/AAC, video/audio seconds",v.duration.seconds,a.duration.seconds)
    }

    static func maximum(_ work:URL) async throws {
        // Only the opt-in test process gets a deadline. The shell EXIT trap
        // owns the private scratch tree even if the system codec stops replying.
        alarm(180)
        defer {alarm(0)}
        let start=ProcessInfo.processInfo.systemUptime
        let baseline=try contents(work)
        let scene=try makeMaximum(work)
        print("PASS eight reopened 12 s silent takes with 100-character captions. Peak MiB",peakMiB())
        var broken=scene
        // Inject a zero-length internal take late in the mixer. Seven valid
        // takes enter the mix before the eighth fails the processor bounds.
        broken.cues[7].recording=Recording(filename:"empty.caf",samples:[])
        do {
            let unexpected=try await Movie.render(broken)
            Movie.discard(unexpected)
            fatalError("An empty final take was exported.")
        } catch let error as StageFailure {
            precondition(error.message==Dialogue.invalid.message)
        }
        let remaining=try contents(work)
        precondition(remaining==baseline)
        print("PASS invalid eighth take failed cleanly. Peak MiB",peakMiB())
        let renderStart=ProcessInfo.processInfo.systemUptime
        let movie=try await Movie.render(scene) { fraction in
            let frame=Int((fraction*2304).rounded())
            if frame%288==0 {print("Frame",frame,"elapsed",ProcessInfo.processInfo.systemUptime-renderStart,"peak MiB",peakMiB())}
            if peakMiB()>768 || ProcessInfo.processInfo.systemUptime-renderStart>120 {
                withUnsafeCurrentTask {$0?.cancel()}
            }
        }
        let renderSeconds=ProcessInfo.processInfo.systemUptime-renderStart
        defer {Movie.discard(movie)}
        let bytes=try movie.resourceValues(forKeys:[.fileSizeKey]).fileSize!
        print("Rendered bytes",bytes,"seconds",renderSeconds,"peak MiB",peakMiB())
        let destination=work.appendingPathComponent("export.mp4")
        let absent=work.appendingPathComponent("absent/file.mp4")
        mustFail {try Movie.save(movie,to:absent)}
        precondition(!FileManager.default.fileExists(atPath:absent.path))
        try Movie.save(movie,to:destination)
        mustFail {try Movie.save(movie,to:destination)}
        precondition(FileManager.default.contentsEqual(atPath:movie.path,andPath:destination.path))
        Movie.discard(movie)
        try await verifyTimeline(destination)
        try FileManager.default.removeItem(at:destination)
        let final=try contents(work)
        precondition(final==baseline)
        print("PASS failed destination, retry, no overwrite, complete cleanup. Total seconds",ProcessInfo.processInfo.systemUptime-start,"peak MiB",peakMiB())
    }
}
