import AVFoundation

extension SceneTest {
    // The numerical peaks never go to an output device. Read back both
    // containers with Core Audio and compare the samples before AAC.
    private static func decoded(_ url:URL) throws -> [Float] {
        let file=try AVAudioFile(forReading:url)
        defer {file.close()}
        let format=file.processingFormat
        precondition(format.channelCount==1 && format.sampleRate==48000)
        let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096)!
        let expected=Int(file.length)
        var result=[Float]()
        while result.count<expected {
            try file.read(into:block,frameCount:UInt32(min(4096,expected-result.count)))
            guard block.frameLength>0 else {break}
            result.append(contentsOf:UnsafeBufferPointer(start:block.floatChannelData![0],count:Int(block.frameLength)))
        }
        guard result.count==expected else {
            throw StageFailure("Read back \(result.count) of \(expected) frames from \(url.lastPathComponent).")
        }
        return result
    }
    @MainActor static func linePreview(_ root:URL) async throws {
        var compared=0
        for count in [12000,48001,Dialogue.limit] {
            var scene=Scene()
            scene.add()
            let span=((count+1999)/2000)*2000
            var expected=[Float]()
            for (i,voice) in Voice.allCases.enumerated() {
                var values=[Float](repeating:0,count:count)
                for start in stride(from:130+i, to:count-1, by:1919) {
                    values[start]=1.125
                    values[start+1] = -0.5625
                }
                scene.cues[i].recording=Recording(filename:"Marker.wav",samples:values)
                scene.cues[i].voice=voice
                scene.cues[i].caption="Example"
                let url=root.appendingPathComponent("Check-\(count)-\(i).wav")
                let data=try Dialogue.lineWAV(scene.cues[i])
                precondition(data.count==56+4*span)
                try data.write(to:url,options:.withoutOverwriting)
                let preview=try decoded(url)
                precondition(preview.count==span && preview[count...].allSatisfy{$0==0})
                precondition(preview.allSatisfy{$0.isFinite && abs($0)<0.98001})
                precondition(preview.contains{abs($0)>0.001})
                if i==0 {precondition(abs(preview[130]-0.98)<0.00001)}
                else {precondition(!preview.elementsEqual(expected.prefix(span)))}
                // Compare the SAME input to the movie's natural path. A
                // different line can have a similar duration and peak.
                var unpitched=scene.cues[i]
                unpitched.voice = .natural
                let original=try Dialogue.lineWAV(scene.cues[i],original:true)
                let reference=try Dialogue.lineWAV(unpitched)
                guard original==reference, (original==data)==(voice == .natural),
                      scene.cues[i].voice==voice,scene.cues[i].recording?.samples==values else {
                    throw StageFailure("Original comparison changed the take or used the wrong effect.")
                }
                let naturalURL=root.appendingPathComponent("Original-\(count)-\(i).wav")
                try original.write(to:naturalURL,options:.withoutOverwriting)
                let source=try decoded(naturalURL)
                let expectedPeak=130+i
                precondition(source.count==span && source.firstIndex(where:{$0 != 0})==expectedPeak)
                precondition(abs(source[expectedPeak]-0.98)<0.00001 && source[count...].allSatisfy{$0==0})
                expected+=preview
            }
            let mix=root.appendingPathComponent("Mix-\(count).caf")
            try Dialogue.assemble(scene,at:mix,onCreate:{})
            let rendered=try decoded(mix)
            guard rendered==expected else {
                throw StageFailure("Voice samples differ in \(count)-sample scene.")
            }
            compared+=rendered.count
        }
        print("PASS all three voices and silence through the next frame match movie audio before AAC across \(compared) mono samples")
        print("PASS nine natural references including both effects, exact source markers, peak handling and frame padding")
        var cue=Scene().cues[0]
        mustFail { _=try Dialogue.lineWAV(cue) }
        for invalid:[Float] in [[],[.nan],[.infinity],Array(repeating:0,count:Dialogue.limit+1)] {
            cue.recording=Recording(filename:"Invalid",samples:invalid)
            mustFail { _=try Dialogue.lineWAV(cue) }
        }
        let silence=Recording(filename:"Silence.wav",samples:[Float](repeating:0,count:48000))
        cue.recording=silence
        cue.missingName="Missing"
        mustFail { _=try Dialogue.lineWAV(cue) }

        // Suspend delivery after preparation. None of these stale jobs
        // should reach playback or clear the current line player's state.
        let model=Director()
        defer {model.stop()}
        model.replace(0,with:silence)
        model.scene.cues[0].caption=""
        var paused:CheckedContinuation<Void,Never>?
        model.beforeListenDelivery={await withCheckedContinuation {paused=$0}}
        func begin(original:Bool=false) async throws -> Task<Void,Never> {
            if original {model.listenOriginal(for:model.draft)}
            else {model.listen(for:model.draft)}
            guard let job=model.pendingListen else {throw StageFailure("Line did not start")}
            let deadline=ContinuousClock.now.advanced(by:.seconds(4))
            while paused==nil && model.listening && ContinuousClock.now<deadline {
                try await Task.sleep(for:.milliseconds(5))
            }
            guard paused != nil else {throw StageFailure("Line preparation failed")}
            return job
        }
        func release() {
            let gate=paused!
            paused=nil
            gate.resume()
        }
        let panel=model.beginChoice()!
        let first=try await begin()
        model.answer(panel){preconditionFailure("Expired panel changed a line")}
        let stop=model.draft
        model.listen(for:stop)
        precondition(!model.listening && first.isCancelled)
        let gate=paused!
        paused=nil
        let second=try await begin()
        model.listen(for:stop)
        gate.resume()
        await first.value
        precondition(model.listening && model.pendingListen==second)
        model.scene.cues[0].voice = .squeaky
        release()
        await second.value
        precondition(!model.listening && second.isCancelled)
        let snapshot=model.draft
        let a=try await begin()
        let firstGate=paused!
        paused=nil
        let selected=model.draft
        let b=try await begin(original:true)
        let secondGate=paused!
        paused=nil
        precondition(a.isCancelled && model.listeningOriginal && !model.listeningSelected)
        let natural=model.draft
        let c=try await begin()
        precondition(b.isCancelled && model.listeningSelected && !model.listeningOriginal)
        // Answer the two obsolete jobs in reverse order. Even an old
        // shortcut for the currently playing voice must be inert.
        secondGate.resume()
        await b.value
        firstGate.resume()
        await a.value
        model.listenOriginal(for:natural)
        model.listen(for:selected)
        model.listenOriginal(for:snapshot)
        precondition(model.pendingListen==c && model.listeningSelected && !c.isCancelled)
        let dGate=paused!
        paused=nil
        let d=try await begin(original:true)
        dGate.resume()
        await c.value
        precondition(c.isCancelled && model.pendingListen==d && model.listeningOriginal)
        model.listenOriginal(for:model.draft)
        release()
        await d.value
        precondition(!model.listening && model.scene.cues[0].voice == .squeaky)
        model.scene.cues[0].voice = .natural
        precondition(!model.canCompareOriginal && model.canListen)
        model.listenOriginal(for:model.draft)
        precondition(!model.listening)
        model.scene.cues[0].voice = .boss
        print("PASS alternating selected and original across four held jobs, late results and obsolete shortcuts ignored")
        for turn in 0..<5 {
            let task=try await begin(original:true)
            switch turn {
            case 0: _=model.beginChoice()
            case 1: model.importing=true; model.importing=false
            case 2: model.progress=0; model.progress=nil
            case 3: model.move(0,1); model.restoreLines()
            default: model.stop()
            }
            release()
            await task.value
            precondition(task.isCancelled && !model.listening && model.pendingListen==nil)
        }
        precondition(!model.canListen && !model.dirty && model.renderURL==nil)
        print("PASS missing and invalid takes, late line delivery, rapid restart, voice, panel, import, render, reorder, Undo and close")
    }
}
