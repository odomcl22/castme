import AVFoundation
import CryptoKit
import Darwin
import ImageIO
import os
import UniformTypeIdentifiers

enum Movie {
    static let workspace=PrivateWorkspace(.castme)
    struct ChangedPreview: LocalizedError {
        var errorDescription:String? { "The preview changed or moved. Update the preview to save this scene." }
    }

    // The on-disk seal is never the sole authority for a render. Retain its
    // verified digest and both file identities for the lifetime of the preview.
    private struct Revision:Equatable, Sendable {
        let bytes:off_t, modified:Int, nanos:Int, changed:Int, changeNanos:Int
        init(_ url:URL) throws {
            var info=stat()
            guard lstat(url.path,&info)==0, info.st_mode & S_IFMT == S_IFREG else {throw ChangedPreview()}
            bytes=info.st_size
            modified=info.st_mtimespec.tv_sec
            nanos=info.st_mtimespec.tv_nsec
            changed=info.st_ctimespec.tv_sec
            changeNanos=info.st_ctimespec.tv_nsec
        }
    }
    private struct Preview: Sendable {
        let movie:PrivateWorkspace.Ticket
        let marker:PrivateWorkspace.Ticket
        let revision:Revision
        let digest:Data

        func check(_ url:URL) throws {
            do {
                try movie.check()
                try marker.check()
                guard try Revision(url)==revision, try Revision(seal(url)).bytes==32,
                      try Data(contentsOf:seal(url))==digest else {throw ChangedPreview()}
                try marker.check()
                try movie.check()
            } catch {throw ChangedPreview()}
        }
    }
    private static let previews=OSAllocatedUnfairLock(initialState:[String:Preview]())
    private static func verified(_ url:URL) throws -> Preview {
        guard let preview=previews.withLock({$0[url.path]}) else {throw ChangedPreview()}
        try preview.check(url)
        return preview
    }
    static func checkPreview(_ url:URL) throws {
        _ = try verified(url)
    }

    /// Files belong to a fresh, private render directory. No user path is
    /// handed to the encoder. Saving later copies only the completed MP4.
    static func render(_ scene: Scene, progress: @escaping @Sendable (Double)->Void = {_ in}) async throws -> URL {
        guard scene.ready else { throw StageFailure("Every line needs audio and a caption.") }
        let folder = try workspace.begin()
        let wave = folder.appendingPathComponent("mix.caf")
        let out = folder.appendingPathComponent("Dialogue.mp4")
        do {
            try workspace.check(folder)
            // Hold the mix identity from initial file creation through pitch
            // processing. A second pin verifies that the path still matches.
            try Dialogue.assemble(scene, at: wave) { _ = try workspace.pin(wave) }
            let audio=try workspace.pin(wave)
            let movie=try await write(scene:scene,wave:wave,audioTicket:audio,out:out,progress:progress)
            try audio.remove()
            try movie.check()
            let revision=try Revision(out)
            try await verify(out, frames:scene.frames.reduce(0,+))
            try movie.check()
            let digest=try checksum(out)
            try movie.check()
            try digest.write(to:seal(out), options:.withoutOverwriting)
            let marker=try workspace.pin(seal(out))
            let preview=Preview(movie:movie,marker:marker,revision:revision,digest:digest)
            try preview.check(out)
            try Task.checkCancellation()
            previews.withLock { $0[out.path]=preview }
            return out
        } catch {
            workspace.finish(folder)
            throw error
        }
    }
    static func discard(_ url: URL?) {
        guard let url, url.lastPathComponent == "Dialogue.mp4" else { return }
        _ = previews.withLock { $0.removeValue(forKey:url.path) }
        workspace.finish(url.deletingLastPathComponent())
    }
    // Check the completed render before presenting it for preview. Source
    // tracks may contain an edit list, so compare their movie time ranges.
    private static func verify(_ url: URL, frames:Int) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url:url)
        let videos = try await asset.loadTracks(withMediaType:.video)
        let sounds = try await asset.loadTracks(withMediaType:.audio)
        let expected = Double(frames)/24
        guard frames > 0, videos.count == 1, sounds.count == 1,
              try await asset.load(.isPlayable),
              try await videos[0].load(.naturalSize) == CGSize(width:1080,height:1920),
              try await videos[0].load(.formatDescriptions).first?.mediaSubType.rawValue == kCMVideoCodecType_H264,
              try await sounds[0].load(.formatDescriptions).first?.mediaSubType.rawValue == kAudioFormatMPEG4AAC
        else { throw StageFailure("Couldn’t verify the video or audio. Make the preview again.") }
        for track in [videos[0], sounds[0]] {
            let range = try await track.load(.timeRange)
            guard abs(range.start.seconds) < 1.0/24, abs(range.duration.seconds - expected) < 1.0/24 else {
                throw StageFailure("The movie timing changed. Make the preview again.")
            }
        }
        let decoder = AVAssetImageGenerator(asset:asset)
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        for frame in [0, frames-1] {
            try Task.checkCancellation()
            let target = CMTime(value:Int64(frame),timescale:24)
            let (_, actual) = try await decoder.image(at:target)
            guard actual == target else { throw StageFailure("The preview is incomplete. Try again.") }
        }
    }

    private static func seal(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".ready")
    }

    private static func checksum(_ url: URL) throws -> Data {
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw StageFailure("Couldn’t check the completed movie.")
        }
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        var bytes = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount:1_048_576), !data.isEmpty else { break }
            bytes.update(data:data)
        }
        return Data(bytes.finalize())
    }

    private static func copyMovie(_ movie:URL, _ staged:URL) throws {
        try FileManager.default.copyItem(at:movie,to:staged)
    }

    static func save(_ movie: URL, to destination: URL, afterStaging:(URL)throws->Void = { _ in },
                     stage: (URL,URL) throws -> Void = copyMovie) throws {
        try save(movie,to:ExportDestination(destination),afterStaging:afterStaging,stage:stage)
    }

    static func save(_ movie: URL, to location: ExportDestination, afterStaging:(URL)throws->Void = { _ in },
                     stage: (URL,URL) throws -> Void = copyMovie) throws {
        try Task.checkCancellation()
        try location.check()
        guard location.url.pathExtension.lowercased() == "mp4" else {
            throw StageFailure("Choose a new .mp4 name.")
        }
        let preview=try verified(movie)
        try publish(to:location,expected:preview.digest,afterStaging:afterStaging,
                    verifySource:{try preview.check(movie)}) { try stage(movie,$0) }
    }

    /// Use the same whole-frame spans as the video. Rounding cumulative
    /// boundaries once ensures adjacent cues meet even at 24 fps.
    static func subtitles(_ scene: Scene) throws -> Data {
        let spans = scene.frames
        guard scene.ready, spans.allSatisfy({ $0 > 0 }) else {
            throw StageFailure("Finish the lines before saving captions.")
        }
        func stamp(_ frame:Int) -> String {
            let ms = Dialogue.milliseconds(atFrame: frame)
            return String(format:"%02d:%02d:%02d,%03d",ms/3600000,ms/60000%60,ms/1000%60,ms%1000)
        }
        var frame = 0
        var text = ""
        for i in spans.indices {
            let start = stamp(frame)
            frame += spans[i]
            let words = scene.cues[i].words
            guard !words.isEmpty, words.utf8.count <= 4000, !words.utf8.contains(0) else {
                throw StageFailure("Shorten or clean up caption \(i+1) before saving subtitles.")
            }
            text += "\(i+1)\r\n\(start) --> \(stamp(frame))\r\n\(words)\r\n\r\n"
        }
        return Data(text.utf8)
    }

    static func saveSubtitles(_ scene: Scene, to destination: URL,
                              afterStaging:(URL)throws->Void = { _ in }) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "srt" else {
            throw StageFailure("Choose an unused .srt filename.")
        }
        let location=try ExportDestination(destination)
        let data = try subtitles(scene)
        try publish(to:location,expected:Data(SHA256.hash(data:data)),afterStaging:afterStaging) {
            try data.write(to:$0,options:.withoutOverwriting)
        }
    }

    private static func publish(to location: ExportDestination, expected: Data,
                                afterStaging:(URL)throws->Void, verifySource:()throws->Void = {},
                                stage:(URL)throws->Void) throws {
        try Task.checkCancellation()
        try location.check()
        let destination=location.url
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath:parent.path,isDirectory:&isDirectory), isDirectory.boolValue,
              !fm.fileExists(atPath:destination.path) else {
            throw StageFailure("Choose a new filename in a writable folder. CastMe keeps existing files intact.")
        }
        let staging = try workspace.begin(for:destination)
        defer { workspace.finish(staging) }
        let copy = staging.appendingPathComponent("Dialogue." + destination.pathExtension.lowercased())
        try verifySource()
        try workspace.check(staging)
        try stage(copy)
        let ticket=try workspace.pin(copy)
        try afterStaging(copy)
        try ticket.check()
        guard try checksum(copy) == expected else {
            throw StageFailure("The copy didn’t pass verification. Try saving again.")
        }
        try Task.checkCancellation()
        try verifySource()
        do { try ticket.publish(to:location) }
        catch ExportDestination.Failure.occupied {
            throw StageFailure("Save stopped. Choose an unused name on a writable local volume.")
        }
    }
    private static func write(scene: Scene, wave:URL, audioTicket:PrivateWorkspace.Ticket, out:URL,
                              progress:@escaping @Sendable (Double)->Void) async throws -> PrivateWorkspace.Ticket {
        try audioTicket.check()
        let asset = AVURLAsset(url:wave)
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0, duration.seconds <= Dialogue.longest + 0.001,
              let track = try await asset.loadTracks(withMediaType:.audio).first else { throw StageFailure("Choose a short audio clip.") }
        let reader = try AVAssetReader(asset:asset)
        let pcm = AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM])
        reader.add(pcm)
        try audioTicket.check()
        let writer = try AVAssetWriter(outputURL:out,fileType:.mp4)
        let audio = AVAssetWriterInput(mediaType:.audio,outputSettings:[AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:48000, AVNumberOfChannelsKey:1, AVEncoderBitRateKey:96000])
        let video = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:1080,AVVideoHeightKey:1920,AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:2800000,AVVideoExpectedSourceFrameRateKey:24]])
        let pool = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:video,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:1080,kCVPixelBufferHeightKey as String:1920])
        guard writer.canAdd(video), writer.canAdd(audio) else { throw StageFailure("Media encoder unavailable.") }
        writer.add(video)
        writer.add(audio)
        try audioTicket.check()
        guard reader.startReading(),writer.startWriting() else { throw writer.error ?? reader.error ?? StageFailure("Cannot start encoder.") }
        writer.startSession(atSourceTime:.zero)
        var complete = false
        let ticket=try workspace.pin(out)
        defer {
            if !complete {
                reader.cancelReading()
                if writer.status == .writing, (try? ticket.check()) != nil { writer.cancelWriting() }
                // The private job owns cleanup. Never unlink a replacement by path.
            }
        }
        let spans = scene.frames
        let count = spans.reduce(0,+)
        var line = 0
        var cut = spans[0]
        var still = try await Stage.still(scene,0)
        var frame = 0, ended = false
        var last = Date()
        while frame<count || !ended {
            try Task.checkCancellation()
            guard writer.status == .writing, Date().timeIntervalSince(last)<30 else { throw writer.error ?? StageFailure("Encoder stalled.") }
            var moved = false
            if !ended && audio.isReadyForMoreMediaData {
                if let sample = pcm.copyNextSampleBuffer() {
                    guard audio.append(sample) else { throw writer.error ?? StageFailure("Audio encoding failed.") }
                } else {
                    guard reader.status == .completed else { throw reader.error ?? StageFailure("Audio read failed.") }
                    audio.markAsFinished()
                    ended = true
                }
                moved = true
            }
            if frame<count && video.isReadyForMoreMediaData {
                if frame == cut {
                    line += 1
                    cut += spans[line]
                    still = try await Stage.still(scene,line)
                }
                try autoreleasepool { () throws -> Void in
                    var buffer:CVPixelBuffer?
                    guard let p = pool.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil,p,&buffer)==0, let b = buffer else { throw StageFailure("Video memory unavailable.") }
                    CVPixelBufferLockBaseAddress(b,[])
                    do {
                        defer { CVPixelBufferUnlockBaseAddress(b,[]) }
                        guard let c = CGContext(data:CVPixelBufferGetBaseAddress(b),width:1080,height:1920,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(b),space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { throw StageFailure("Cannot render video.") }
                        c.draw(still,in:CGRect(x:0,y:0,width:1080,height:1920))
                        // A quiet timeline along the bottom tracks real movie time.
                        let timeline = CGFloat(frame+1) / CGFloat(count)
                        c.setFillColor(red:1,green:0.96,blue:0.91,alpha:0.8)
                        c.fill(CGRect(x:0,y:0,width:1080*timeline,height:12))
                    }
                    guard pool.append(b,withPresentationTime:CMTime(value:Int64(frame),timescale:24)) else { throw writer.error ?? StageFailure("Frame encoding failed.") }
                }
                frame += 1
                if frame==count { video.markAsFinished() }
                if frame % 6 == 0 || frame == count {
                    progress(Double(frame)/Double(count))
                    try ticket.check()
                    try audioTicket.check()
                }
                moved = true
            }
            if moved { last = Date() } else { try await Task.sleep(nanoseconds:2_000_000) }
        }
        try ticket.check()
        writer.endSession(atSourceTime:duration)
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? StageFailure("Cannot finalize video.") }
        complete = true
        try ticket.check()
        return ticket
    }
}
