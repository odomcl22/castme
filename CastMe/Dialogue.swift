import Accelerate
import AVFoundation
import Darwin
import Foundation
import NaturalLanguage

struct StageFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Voice: String, CaseIterable, Sendable {
    case natural = "Original", boss = "Big Boss", squeaky = "Squeaky"
    var cents: Float {
        switch self {
        case .natural: return 0
        case .boss: return -525
        case .squeaky: return 650
        }
    }
}

enum Actor: String, CaseIterable, Sendable {
    case peach = "Peach", sky = "Sky"
}

/// Preset English voices of the local model. None copies a person the user
/// supplies. The two characters never share one.
enum LocalVoice: String, CaseIterable, Sendable {
    case americanFemale = "female-american-english", americanMale = "male-american-english"
    case britishFemale = "female-british-english", britishMale = "male-british-english"
    var title: String {
        switch self {
        case .americanFemale: return "American female"
        case .americanMale: return "American male"
        case .britishFemale: return "British female"
        case .britishMale: return "British male"
        }
    }
}

struct Recording: Sendable {
    // Kept with a generated take, so later edits to the line can be noticed.
    struct Spoken: Equatable, Sendable {
        let voice: LocalVoice
        let words: String
    }
    // A same-name retake can have the same length and different audio.
    // Identity is local to this editing session, never saved in the project.
    let identity=UUID()
    var filename: String
    let samples: [Float]
    var spoken: Spoken?
    // The words of a line cut from a whole-scene performance.
    var performed: String?
    // Whole quiet frames before and after the sound.
    let quiet: (lead: Int, tail: Int)
    var seconds: Double { Double(samples.count) / Double(Dialogue.rate) }
    init(filename: String, samples: [Float], spoken: Spoken? = nil) {
        self.filename = filename
        self.samples = samples
        self.spoken = spoken
        let peaks = stride(from: 0, to: samples.count, by: Dialogue.perFrame).map {
            vDSP.maximumMagnitude(samples[$0..<min(samples.count, $0 + Dialogue.perFrame)])
        }
        let floor = (peaks.max() ?? 0) * 0.03
        if floor > 0.0003, let first = peaks.firstIndex(where: { $0 > floor }), let last = peaks.lastIndex(where: { $0 > floor }) {
            quiet = (first, peaks.count - 1 - last)
        } else { quiet = (0, 0) }
    }
}

struct Cue: Identifiable, Sendable {
    let id = UUID()
    var actor: Actor
    var caption: String
    var voice: Voice
    var recording: Recording?
    var missingName: String?
    /// Frames between the end of the previous line's sound and this one's.
    /// Below zero they overlap. Nil keeps the takes end to end, as recorded.
    var pause: Int?
    /// Sounds a performance acts around the words. Never part of the caption.
    var opening: Act?
    var closing: Act?
    static let pauses = -12...48
    var words: String { caption.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    var isReady: Bool { recording != nil && !words.isEmpty && caption.count <= 100 }
}

/// A reading guide, independent of caption layout and export eligibility.
struct CaptionTiming: Equatable, Sendable {
    static let charactersPerSecond = 20
    let startFrame: Int?
    let frames: Int
    let words: Int
    let characters: Int
    var startMS: Int? { startFrame.map { Dialogue.milliseconds(atFrame: $0) } }
    var endMS: Int? { startFrame.map { Dialogue.milliseconds(atFrame: $0 + frames) } }
    var target: Int { frames * Self.charactersPerSecond / Dialogue.fps }
    var short: Bool { characters > 0 && frames < Dialogue.fps }
    var fast: Bool { characters > target }
}

struct Scene: Sendable {
    static let limit = 8
    var peach = "Peach"
    var sky = "Sky"
    var cues = [
        Cue(actor: .peach, caption: "Did you save me a slice?", voice: .boss),
        Cue(actor: .sky, caption: "I saved you the box.", voice: .squeaky)
    ]
    var drawCaptions = true
    // The typed or transcribed story stays with its project. It never appears
    // in the movie, and changing it leaves a reviewed movie alone.
    var story = ""
    fileprivate(set) var peachVoice = LocalVoice.americanFemale
    fileprivate(set) var skyVoice = LocalVoice.britishMale
    func localVoice(for actor: Actor) -> LocalVoice { actor == .peach ? peachVoice : skyVoice }
    /// Choosing the other character's voice trades the two.
    mutating func cast(_ voice: LocalVoice, for actor: Actor) {
        let old = localVoice(for: actor)
        if actor == .peach {
            if skyVoice == voice { skyVoice = old }
            peachVoice = voice
        } else {
            if peachVoice == voice { peachVoice = old }
            skyVoice = voice
        }
    }
    // How the scene is performed. Changing these leaves a finished movie alone.
    var mood = Performance.Mood.warm
    var pace = Performance.Pace.natural
    /// The performance has one woman's voice and one man's.
    var womanPlays = Actor.peach
    /// A generated take that no longer says this caption in this voice.
    func outdated(_ index: Int) -> Bool {
        guard cues.indices.contains(index) else { return false }
        if let performed = cues[index].recording?.performed { return performed != cues[index].words }
        guard let spoken = cues[index].recording?.spoken else { return false }
        return spoken.words != cues[index].words || spoken.voice != localVoice(for: cues[index].actor)
    }
    /// Lines the local voices may fill. Recordings the user chose, performed
    /// lines, and lines waiting for a missing file, are never among them.
    var linesToVoice: [Int] {
        cues.indices.filter {
            !cues[$0].words.isEmpty && cues[$0].missingName == nil &&
                (cues[$0].recording == nil || cues[$0].recording?.performed == nil && outdated($0))
        }
    }
    func name(for actor: Actor) -> String {
        let name = (actor == .peach ? peach : sky).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? actor.rawValue : String(name.prefix(18))
    }
    var ready: Bool { (2...Self.limit).contains(cues.count) && cues.allSatisfy(\.isReady) }
    /// Bring every line to a similar level and into the same quiet room.
    var blend = false
    var lengths: [Int] {
        cues.map { (($0.recording?.samples.count ?? 0) + Dialogue.perFrame - 1) / Dialogue.perFrame }
    }
    /// How far a line moves from the end of the take before it. An overlap
    /// covers at most half of either take, so two voices never become three.
    func shift(_ index: Int) -> Int {
        guard index > 0, cues.indices.contains(index), let pause = cues[index].pause,
              let before = cues[index-1].recording, let after = cues[index].recording else { return 0 }
        let sizes = lengths
        let wanted = min(max(pause, Cue.pauses.lowerBound), Cue.pauses.upperBound) - before.quiet.tail - after.quiet.lead
        return max(wanted, -(min(sizes[index-1], sizes[index]) / 2))
    }
    /// The pause someone hears before this line, in frames.
    func heard(_ index: Int) -> Int? {
        guard index > 0, cues.indices.contains(index),
              let before = cues[index-1].recording, let after = cues[index].recording else { return nil }
        return before.quiet.tail + after.quiet.lead + shift(index)
    }
    /// Each line's time on screen. It ends when the next line starts.
    var frames: [Int] {
        let sizes = lengths
        return sizes.indices.map { sizes[$0] + shift($0+1) }
    }
    /// Time every line by its words, without touching the takes.
    var naturalPauses: [Int?] {
        cues.indices.map { $0 == 0 ? nil : Story.pause(before: cues[$0], after: cues[$0-1]) }
    }
    var seconds: Double { Double(frames.reduce(0,+))/Double(Dialogue.fps) }
    func captionTiming(at index: Int) -> CaptionTiming? {
        let spans = frames
        guard spans.indices.contains(index), spans[index] > 0, cues[index].missingName == nil else {return nil}
        // One missing earlier take makes the start unknown, but this line's
        // own whole-frame duration and reading guide are still useful.
        let prior = spans.indices.prefix(index)
        let timed = prior.allSatisfy { spans[$0] > 0 && cues[$0].missingName == nil }
        let text = cues[index].words
        return CaptionTiming(startFrame: timed ? spans.prefix(index).reduce(0,+) : nil,
                             frames: spans[index], words: text.split(separator:" ").count,
                             characters: text.count)
    }
    func newEpisode() -> Scene {
        // Copy only the cast and its cues. A new identity per line keeps old
        // imports, text fields and undo operations out of the new episode.
        var next = Scene(peach:peach, sky:sky, cues:cues.map {
            Cue(actor:$0.actor, caption:"", voice:$0.voice)
        }, drawCaptions:drawCaptions)
        next.blend = blend
        next.cast(peachVoice, for:.peach)
        next.cast(skyVoice, for:.sky)
        next.mood = mood
        next.pace = pace
        next.womanPlays = womanPlays
        return next
    }
    mutating func add() {
        guard cues.count < Self.limit else { return }
        cues.append(Cue(actor: cues.last?.actor == .peach ? .sky : .peach, caption: "", voice: .natural))
    }
}

enum Dialogue {
    static let rate = 48000
    static let fps = 24
    static let perFrame = rate / fps
    static func milliseconds(atFrame frame: Int) -> Int { (frame * 1000 + fps/2) / fps }
    static let limit = 12 * rate
    static let invalid = StageFailure("Choose a readable mono or stereo recording, 0.25–12 seconds long, at 8–96 kHz.")
    static let incomplete = StageFailure("This recording appears incomplete. Finish copying it or export a fresh take and try again.")
    static let processing = StageFailure("Couldn’t process this clip. Try Original or replace the recording.")
    static var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)! }

    static func load(_ url: URL) throws -> Recording {
        Recording(filename: url.lastPathComponent, samples: try decode(url, upTo: 12, rate: rate, invalid: invalid))
    }

    /// A spoken story is only transcribed. It never becomes a take.
    static func loadStory(_ url: URL) throws -> [Float] {
        try decode(url, upTo: Story.spokenSeconds, rate: Story.hearingRate,
                   invalid: StageFailure("Choose a readable mono or stereo recording of up to \(Story.spokenSeconds) seconds, at 8–96 kHz."))
    }

    private static func decode(_ url: URL, upTo seconds: Int, rate: Int, invalid: StageFailure) throws -> [Float] {
        let limit = seconds * rate
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        guard url.isFileURL else { throw invalid }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let file: AVAudioFile
        do {
            let declared = try RecordingIntegrity.preflight(url)
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            try RecordingIntegrity.verify(url, declared:declared, file:file)
        } catch RecordingIntegrity.Failure.incomplete { throw incomplete }
        catch is CancellationError { throw CancellationError() }
        catch { throw invalid }
        defer { file.close() }
        let input = file.processingFormat
        guard (1...2).contains(input.channelCount), (8000...96000).contains(input.sampleRate),
              (0.25...Double(seconds)).contains(Double(file.length)/input.sampleRate),
              let converter = AVAudioConverter(from: input, to: format),
              let chunk = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(limit + 2048)) else { throw invalid }
        converter.downmix = true
        var readFailed = false
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { count, state in
            do {
                if file.framePosition < file.length {
                    try file.read(into: chunk, frameCount: min(chunk.frameCapacity, count))
                    if chunk.frameLength > 0 { state.pointee = .haveData; return chunk }
                }
            } catch { readFailed = true }
            state.pointee = .endOfStream
            return nil
        }
        guard status != .error, !readFailed, output.frameLength > 0,
              output.frameLength <= limit, let data = output.floatChannelData else { throw invalid }
        let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
        guard samples.allSatisfy(\.isFinite) else { throw invalid }
        return samples
    }

    private static func shift(_ samples: [Float], cents: Float) throws -> [Float] {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let unit = AVAudioUnitTimePitch()
        unit.pitch = cents
        engine.attach(player)
        engine.attach(unit)
        engine.connect(player, to: unit, format: format)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let lead = Int((unit.auAudioUnit.latency * Double(rate)).rounded())
        let count = samples.count + lead
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { throw processing }
        input.frameLength = input.frameCapacity
        input.floatChannelData![0].update(from: samples, count: samples.count)
        input.floatChannelData![0].advanced(by: samples.count).initialize(repeating: 0, count: lead)
        player.scheduleBuffer(input)
        try engine.start()
        defer { player.stop(); engine.stop() }
        player.play()
        var result: [Float] = []
        var retries = 0
        while result.count < count {
            try Task.checkCancellation()
            let n = AVAudioFrameCount(min(count - result.count, 4096))
            switch try engine.renderOffline(n, to: block) {
            case .success where block.frameLength > 0:
                result.append(contentsOf: UnsafeBufferPointer(start: block.floatChannelData![0], count: Int(block.frameLength)))
            case .cannotDoInCurrentContext where retries < 8: retries += 1
            default: throw processing
            }
        }
        return Array(result.dropFirst(lead))
    }

    static func process(_ samples: [Float], voice: Voice) throws -> [Float] {
        guard (1...limit).contains(samples.count), samples.allSatisfy(\.isFinite) else { throw invalid }
        try Task.checkCancellation()
        var result = try voice == .natural ? samples : shift(samples, cents: voice.cents)
        guard result.count == samples.count, result.allSatisfy(\.isFinite) else { throw processing }
        let peak = result.reduce(Float.zero) { max($0, abs($1)) }
        if peak > 0.98 {
            let gain = 0.98 / peak
            for i in result.indices { result[i] *= gain }
        }
        return result
    }

    // One signal path for the line player and the pre-encode movie track.
    static func lineSamples(_ cue:Cue) throws -> [Float] {
        guard let clip=cue.recording, cue.missingName == nil else { throw invalid }
        var samples=try process(clip.samples, voice:cue.voice)
        try Task.checkCancellation()
        let remainder=samples.count % perFrame
        if remainder != 0 { samples.append(contentsOf:repeatElement(0,count:perFrame-remainder)) }
        return samples
    }

    // AVAudioPlayer accepts a complete in-memory WAVE. Keep the 32-bit
    // floating point samples used by the movie, including the silent tail.
    static func lineWAV(_ cue:Cue,original:Bool=false) throws -> Data {
        var take=cue
        if original {take.voice = .natural}
        let samples=try lineSamples(take)
        let bytes=samples.count * MemoryLayout<Float>.size
        var data=Data(capacity:56+bytes)
        func tag(_ text:String) { data.append(contentsOf:text.utf8) }
        func number<T:FixedWidthInteger>(_ n:T) {
            withUnsafeBytes(of:n.littleEndian) { data.append(contentsOf:$0) }
        }
        tag("RIFF"); number(UInt32(48+bytes)); tag("WAVE")
        tag("fmt "); number(UInt32(16)); number(UInt16(3)); number(UInt16(1))
        number(UInt32(rate)); number(UInt32(rate*4)); number(UInt16(4)); number(UInt16(32))
        tag("fact"); number(UInt32(4)); number(UInt32(samples.count))
        tag("data"); number(UInt32(bytes))
        #if _endian(little)
        samples.withUnsafeBytes { data.append(contentsOf:$0) }
        #else
        for sample in samples { number(sample.bitPattern) }
        #endif
        return data
    }

    static func assemble(_ scene: Scene, at url: URL, onCreate: () throws -> Void) throws {
        guard scene.ready else { throw StageFailure("Add a caption and recording to each line.") }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        defer { file.close() }
        try onCreate()
        if scene.blend || scene.cues.indices.contains(where: { scene.shift($0) != 0 }) {
            let mix = try self.mix(scene)
            for start in stride(from: 0, to: mix.count, by: rate) {
                try Task.checkCancellation()
                let part = mix[start..<min(mix.count, start + rate)]
                guard let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(part.count)),
                      let pointer = audio.floatChannelData?[0] else { throw processing }
                audio.frameLength = audio.frameCapacity
                part.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: part.count) }
                try file.write(from: audio)
            }
            return
        }
        for cue in scene.cues {
            let samples = try lineSamples(cue)
            guard let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count)),
                  let pointer = audio.floatChannelData?[0] else { throw processing }
            audio.frameLength = audio.frameCapacity
            pointer.update(from: samples, count: samples.count)
            try file.write(from: audio)
        }
    }
}

extension Dialogue {
    /// The longest movie: full takes and the longest pause between each.
    static let longest = Double(Scene.limit * limit) / Double(rate) + Double((Scene.limit - 1) * Cue.pauses.upperBound) / Double(fps)

    /// One soundtrack for lines that pause, overlap or share a room.
    static func mix(_ scene: Scene) throws -> [Float] {
        let spans = scene.frames
        var mix = [Float](repeating: 0, count: spans.reduce(0, +) * perFrame)
        var frame = 0
        for (i, cue) in scene.cues.enumerated() {
            var line = try lineSamples(cue)
            if scene.blend { line = leveled(line) }
            let start = frame * perFrame
            guard start >= 0, start + line.count <= mix.count else { throw processing }
            let sum = vDSP.add(mix[start..<start + line.count], line)
            mix.replaceSubrange(start..<start + line.count, with: sum)
            frame += spans[i]
        }
        if scene.blend { try furnish(&mix) }
        let peak = vDSP.maximumMagnitude(mix)
        guard peak.isFinite else { throw processing }
        return peak > 0.98 ? vDSP.multiply(0.98 / peak, mix) : mix
    }

    /// Match the loudness of the speech itself, ignoring its silences, and
    /// round the take's edges so it can sit over another voice.
    static func leveled(_ line: [Float]) -> [Float] {
        let powers = stride(from: 0, to: line.count, by: rate/50).map {
            vDSP.meanSquare(line[$0..<min(line.count, $0 + rate/50)])
        }
        let loud = powers.max() ?? 0
        guard loud > 1e-7 else { return line }
        let speech = powers.filter { $0 > loud * 0.01 }
        let level = (speech.reduce(0, +) / Float(speech.count)).squareRoot()
        var result = vDSP.multiply(min(max(0.1 / level, 0.1), 6), line)
        let edge = min(rate/200, line.count/2)
        for i in 0..<edge {
            let gain = Float(i) / Float(edge)
            result[i] *= gain
            result[result.count - 1 - i] *= gain
        }
        return result
    }

    /// A few short reflections and a very quiet, repeatable room tone.
    private static func furnish(_ mix: inout [Float]) throws {
        let dry = mix
        for (time, gain) in [(11, 0.10), (19, 0.08), (31, 0.06), (47, 0.045), (71, 0.03)] as [(Int, Float)] {
            try Task.checkCancellation()
            let delay = time * rate / 1000
            guard delay < mix.count else { break }
            let late = vDSP.add(multiplication: (dry[0..<mix.count - delay], gain), mix[delay...])
            mix.replaceSubrange(delay..., with: late)
        }
        var seed: UInt32 = 2_463_534_242, last: Float = 0
        let tone = (0..<rate).map { _ -> Float in
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
            last = 0.93 * last + 0.07 * (Float(seed) / Float(UInt32.max) * 2 - 1)
            return last * 0.004
        }
        // Play the second forward, then backward, so it never clicks.
        let loop = tone + tone.reversed()
        for start in stride(from: 0, to: mix.count, by: loop.count) {
            let end = min(mix.count, start + loop.count)
            mix.replaceSubrange(start..<end, with: vDSP.add(mix[start..<end], loop[0..<end - start]))
        }
    }
}

/// Turns a story into lines for two characters. Dialogue the user already
/// wrote is kept word for word. Everything here runs without a model.
enum Story {
    static let limit = 4000
    static let byteLimit = 16_000
    static let spokenSeconds = 120
    static let hearingRate = 16_000
    struct Line: Identifiable, Equatable, Sendable {
        let id = UUID()
        var actor: Actor
        var text: String
        var words: String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var fits: Bool { !words.isEmpty && text.count <= 100 }
    }
    enum Source: Sendable { case script, quotes, model, narration }
    struct Draft: Sendable {
        var peach: String
        var sky: String
        var lines: [Line]
        let source: Source
        var notes: [String] = []
        var ready: Bool { (2...Scene.limit).contains(lines.count) && lines.allSatisfy(\.fits) }
    }
    /// Openers a person can put in front of a line.
    static let reactions = ["Hey!", "Oh no.", "Wait, what?", "Really?", "Ha!", "Oh!", "Aw.", "Well...", "Um...", "Hmm."]

    /// How long a listener waits before answering, in frames. These rules
    /// read only the words, so they work without a model and never vary.
    static func pause(before cue: Cue, after last: Cue) -> Int {
        let words = cue.words.lowercased(), prior = last.words
        let first = words.prefix { !".!?…,".contains($0) }
        let mark = words.dropFirst(first.count)
        func ends(_ marks: [String]) -> Bool { marks.contains { prior.hasSuffix($0) } }
        if ends(["—", "–", "-"]) { return -4 }
        if cue.actor == last.actor { return 9 }
        if ends(["...", "…"]) { return 15 }
        if mark.hasPrefix("...") || mark.hasPrefix("…") || ["um", "uh", "er", "hmm", "well"].contains(first) { return 15 }
        // "Hey!", "Wait, what?" and "Oh no." come straight back.
        let opener = words.prefix { !".!?…".contains($0) }
        if opener.split(separator: " ").count <= 2, opener.count < words.count { return words.dropFirst(opener.count).first == "." ? 3 : 0 }
        if prior.hasSuffix("?") { return 4 }
        return prior.count > 60 ? 10 : 6
    }

    /// Written English to spoken English. Only for words a model wrote.
    static func spoken(_ words: String) -> String {
        var text = words
        for (long, short) in [("do", "don’t"), ("does", "doesn’t"), ("did", "didn’t"), ("is", "isn’t"), ("are", "aren’t"),
                              ("was", "wasn’t"), ("will", "won’t"), ("would", "wouldn’t"), ("could", "couldn’t"), ("should", "shouldn’t")] {
            for upper in [false, true] {
                let find = upper ? long.capitalized : long
                text = text.replacing(try! Regex("\\b\(find) not(?= \\p{Ll})"), with: upper ? short.capitalized : short)
            }
        }
        text = text.replacing(#/\b([Cc])annot(?= \p{Ll})/#) { "\($0.output.1)an’t" }
        // Only at the start of a sentence, where the word after is never the stress.
        text = text.replacing(#/(^|[.!?] )(I|You|We|They|It|He|She|That) (am|are|is|will)(?= \p{Ll})/#) { match in
            let (_, before, who, verb) = match.output
            let fits = verb == "will" || (verb == "am") == (who == "I") && (verb == "are") == ["You", "We", "They"].contains(who)
            return fits ? "\(before)\(who)’\(verb == "am" ? "m" : verb == "are" ? "re" : verb == "will" ? "ll" : "s")" : String(match.output.0)
        }
        return text
    }

    /// Loosen a model's stiff scene. The person reviews every change.
    static func loosened(_ draft: Draft) -> Draft {
        guard draft.source == .model else { return draft }
        var next = draft
        for i in next.lines.indices { next.lines[i].text = spoken(next.lines[i].text) }
        let cues: [(String, String)] = [
            ("\\b(is mine|that’s mine|belongs to me)\\b", "Hey!"),
            ("\\b(don’t believe|joking|kidding|lying)\\b", "Really?"),
            ("\\b(broke|broken|crashed|lost|ruined|melted)\\b", "Oh no."),
            ("\\b(only (wanted|needed|tried|meant)|was (scared|afraid)|am sorry|’m sorry)\\b", "Well..."),
            ("\\b(told you|laugh\\w*)\\b", "Ha!"),
            ("\\b(share|help you|thank you)\\b", "Aw.")
        ]
        var used = Set<String>(), last = -2
        for i in next.lines.indices where i > 0 && i > last + 1 && used.count * 2 < next.lines.count {
            let text = next.lines[i].text
            guard let opener = cues.first(where: { !used.contains($0.1) && text.lowercased().range(of: $0.0, options: .regularExpression) != nil })?.1,
                  text.count + opener.count < 100, !reactions.contains(where: { text.hasPrefix($0) }) else { continue }
            next.lines[i].text = opener + " " + text
            used.insert(opener)
            last = i
        }
        if !used.isEmpty { next.notes.append("CastMe added short reactions, such as “\(reactions.first(where: used.contains)!)” Change or remove any that don’t fit.") }
        return next
    }
    /// Put a reaction in front of a line, replace the one there, or remove it.
    static func react(_ reaction: String?, to text: String) -> String {
        var rest = text
        if let old = reactions.first(where: { text.hasPrefix($0) }) { rest = String(text.dropFirst(old.count)).trimmingCharacters(in: .whitespaces) }
        return [reaction ?? "", rest].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static let short = StageFailure("Write at least two sentences, or two spoken lines.")

    /// Keeps project files within their fixed header size.
    static func clipped(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var bytes = 0
        var kept = String()
        for character in plain.prefix(limit) {
            guard character == "\n" || character == "\t" ||
                  !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\u{200D}" }) else { continue }
            bytes += character.utf8.count
            guard bytes <= byteLimit else { break }
            kept.append(character)
        }
        return kept
    }

    /// Dialogue already in the story, as "Name: words" or in quotation marks.
    static func written(_ text: String) -> Draft? {
        let rows = text.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        let script = rows.compactMap { scriptRow(String($0)) }
        if script.count >= 2, script.count * 5 >= rows.count * 3, Set(script.map { key($0.name) }).count >= 2,
           let draft = cast(script.map { ($0.name, $0.words) }, .script) { return draft }
        return quoted(text)
    }

    /// Reads a model's reply. Anything outside the requested form is ignored.
    static func parsed(_ reply: String) -> Draft? {
        let rows = reply.prefix(8000).split(whereSeparator: \.isNewline).compactMap { scriptRow(String($0)) }
        // "Juno: tried to hide the pieces" is the story again, not speech.
        guard rows.count(where: { $0.words.first?.isLowercase == true }) * 2 < max(rows.count, 1) else { return nil }
        return cast(rows.map { ($0.name, $0.words) }, .model).map(loosened)
    }

    /// Without a model, share the user's own sentences between two tellers.
    static func narrated(_ text: String) throws -> Draft {
        let all = sentences(text)
        guard all.count >= 2 else { throw short }
        let people = self.people(in: text).prefix(2).sorted {
            text.range(of: $0)!.lowerBound < text.range(of: $1)!.lowerBound
        }
        let names = [people.first ?? Actor.peach.rawValue, people.dropFirst().first ?? Actor.sky.rawValue]
        // Pack neighbors first. More lines than a scene holds would be lost.
        var parts = all.flatMap { pieces($0) }
        while parts.count > Scene.limit, let i = parts.indices.dropLast().first(where: { parts[$0].count + parts[$0+1].count < 100 }) {
            parts[i] += " " + parts.remove(at: i+1)
        }
        guard var draft = cast(parts.enumerated().map { (names[$0.offset % 2], $0.element) }, .narration) else { throw short }
        draft.notes.insert("These are your own sentences, shared between two tellers. Rewrite them as things the characters say.", at: 0)
        return draft
    }

    static func sentences(_ text: String) -> [String] {
        let tokens = NLTokenizer(unit: .sentence)
        tokens.string = text
        return tokens.tokens(for: text.startIndex..<text.endIndex).map { tidy(String(text[$0])) }.filter { !$0.isEmpty }
    }

    /// Captions hold 100 characters. Break at a sentence, then a clause, then a word.
    static func pieces(_ text: String, _ size: Int = 100) -> [String] {
        guard text.count > size else { return [text] }
        var parts = [String]()
        for sentence in sentences(text) {
            if let last = parts.last, last.count + sentence.count < size { parts[parts.count-1] += " " + sentence; continue }
            var rest = Substring(sentence)
            while rest.count > size {
                let head = rest.prefix(size)
                let clause = head.lastIndex(where: { ",;:—".contains($0) }).map { head.index(after: $0) }
                let word = head.lastIndex(where: \.isWhitespace)
                let cut = clause.flatMap { head.distance(from: head.startIndex, to: $0) >= size/3 ? $0 : nil } ?? word ?? head.endIndex
                parts.append(tidy(String(rest[..<cut])))
                rest = rest[cut...].drop(while: \.isWhitespace)
            }
            if !rest.isEmpty { parts.append(String(rest)) }
        }
        return parts.filter { !$0.isEmpty }
    }

    private static func tidy(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func key(_ name: String) -> String { tidy(name).lowercased() }

    private static func scriptRow(_ row: String) -> (name: String, words: String)? {
        guard let match = row.firstMatch(of: #/^\s*(?:[-*•]|\d+[.)])?\s*\**([\p{Lu}\p{Lo}][^:"“”.!?]{0,29}?)\**\s*:[:\s]*(.+)$/#) else { return nil }
        let name = tidy(String(match.1).replacingOccurrences(of: "*", with: "").replacing(#/\([^)]*\)/#, with: ""))
        var words = String(match.2)
        for aside in [#/\*+[^*]*\*+/#, #/\([^)]*\)/#, #/\[[^\]]*\]/#] { words = words.replacing(aside, with: " ") }
        words = tidy(words).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”* "))
        guard !name.isEmpty, name.split(separator: " ").count <= 3, words.contains(where: \.isLetter) else { return nil }
        return (name, words)
    }

    // Two characters perform. Extra speakers join whichever one is not
    // already talking, and the note asks for a check.
    private static func cast(_ spoken: [(name: String, words: String)], _ source: Source) -> Draft? {
        var order = [String](), title = [String: String](), count = [String: Int]()
        var keys = [String]()
        for turn in spoken {
            var id = key(turn.name)
            // "Captain Mabel" and "Mabel" are one character.
            let parts = Set(id.split(separator: " "))
            if let known = order.first(where: { let other = Set($0.split(separator: " ")); return other.isSubset(of: parts) || parts.isSubset(of: other) }) { id = known }
            if count[id] == nil { order.append(id); title[id] = turn.name }
            count[id, default: 0] += 1
            keys.append(id)
        }
        guard order.count >= 2 else { return nil }
        let leads = order.enumerated().sorted { (count[$0.element]!, -$0.offset) > (count[$1.element]!, -$1.offset) }.prefix(2)
            .sorted { $0.offset < $1.offset }.map(\.element)
        var notes = [String]()
        let extras = order.filter { !leads.contains($0) }
        if !extras.isEmpty {
            notes.append("CastMe has two characters. Check who should say the lines for \(extras.map { title[$0]! }.joined(separator: ", ")).")
        }
        var lines = [Line]()
        for (turn, id) in zip(spoken, keys) {
            let actor: Actor = leads.firstIndex(of: id).map { $0 == 0 ? .peach : .sky } ?? (lines.last?.actor == .peach ? .sky : .peach)
            lines += pieces(turn.words).map { Line(actor: actor, text: $0) }
        }
        while lines.count > Scene.limit, let i = lines.indices.dropLast().first(where: {
            lines[$0].actor == lines[$0+1].actor && lines[$0].text.count + lines[$0+1].text.count < 100
        }) { lines[i].text += " " + lines.remove(at: i+1).text }
        if lines.count > Scene.limit {
            notes.append("This makes \(lines.count) lines. The first \(Scene.limit) are here. Use a shorter part of the story for the rest.")
            lines = Array(lines.prefix(Scene.limit))
        }
        let anonymous = Set(["i", "me", "myself", "you", "narrator", "speaker", "character"])
        func name(_ id: String, _ actor: Actor) -> String {
            anonymous.contains(id) ? actor.rawValue : String(title[id]!.prefix(18))
        }
        let peach = name(leads[0], .peach)
        var sky = name(leads[1], .sky)
        if key(peach) == key(sky) { sky = Actor.sky.rawValue }
        if leads.contains(where: anonymous.contains) { notes.append("Name the character who tells this story.") }
        guard lines.count >= 2, Set(lines.map(\.actor)).count == 2 else { return nil }
        return Draft(peach: peach, sky: sky, lines: lines, source: source, notes: notes)
    }

    private static let verbs = "said|says|asked|asks|replied|replies|answered|shouted|yelled|whispered|cried|called|muttered|mumbled|laughed|sighed|added|admitted|agreed|explained|exclaimed|insisted|grumbled|giggled|begged|promised|snapped|gasped|groaned|announced|told|roared|squeaked|growled"
    private static let who = "(?:[Tt]he |[Hh]er |[Hh]is |[Mm]y )?(?:old |little |small |big )?(?:\\p{Lu}[\\p{L}'’-]+(?: \\p{Lu}[\\p{L}'’-]+)?|(?<=[Tt]he |[Hh]er |[Hh]is |[Mm]y )\\p{Ll}+|he|she|they|it|I)"
    private static let pronouns = Set(["he", "she", "they", "it", "i"])

    private static func capture(_ pattern: String, _ text: String) -> String? {
        guard let search = try? NSRegularExpression(pattern: pattern),
              let match = search.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        for i in 1..<match.numberOfRanges { if let range = Range(match.range(at: i), in: text) { return String(text[range]) } }
        return nil
    }
    private static func title(_ name: String) -> String? {
        var words = name.split(separator: " ").map(String.init)
        // "Then Pip said" names Pip. "Mr Fox" keeps both words.
        while let first = words.first, words.count > 1, ordinary.contains(first.lowercased()), !["mr", "mrs", "ms", "dr"].contains(first.lowercased()) { words.removeFirst() }
        let plain = words.joined(separator: " ")
        guard !plain.isEmpty, !pronouns.contains(plain.lowercased()) else { return nil }
        return plain.prefix(1).uppercased() + plain.dropFirst()
    }

    private static func quoted(_ text: String) -> Draft? {
        struct Piece { let speech: Bool; var text: String; let paragraph: Int }
        var pieces = [Piece]()
        for (n, paragraph) in text.split(separator: "\n").enumerated() {
            var inside = false
            var part = ""
            for character in paragraph {
                let mark = character == "\"" || (character == "“" && !inside) || (character == "”" && inside)
                guard mark else { part.append(character); continue }
                if !part.isEmpty { pieces.append(Piece(speech: inside, text: part, paragraph: n)) }
                part = ""
                inside.toggle()
            }
            // An unclosed mark is prose, or speech that runs to the paragraph's end.
            if !part.isEmpty { pieces.append(Piece(speech: inside, text: part, paragraph: n)) }
        }
        let known = people(in: pieces.filter { !$0.speech }.map(\.text).joined(separator: "\n"))
        struct Turn { var name: String?; var words: String }
        var turns = [Turn]()
        var last = -1
        for i in pieces.indices where pieces[i].speech && pieces[i].text.contains(where: \.isLetter) {
            func narration(_ j: Int) -> String? {
                pieces.indices.contains(j) && !pieces[j].speech && pieces[j].paragraph == pieces[i].paragraph ? pieces[j].text : nil
            }
            let after = narration(i+1) ?? "", before = narration(i-1) ?? ""
            let clause = String(after.prefix { !".!?".contains($0) })
            let tag = capture("^\\W*(?:\(verbs)) (\(who))|^\\W*(\(who)) (?:\(verbs))\\b", clause)
            let lead = capture("(\(who)) (?:\(verbs))(?: \\p{L}+){0,3}\\s*[,:]\\s*$", before)
            let beat = sentences(before).last.flatMap { sentence in known.first { sentence.hasPrefix($0) } }
            let same = last >= 0 && last == i-2 && pieces[last].paragraph == pieces[i].paragraph
            // "Wait," said Pip, "that is mine." is one turn.
            if same, !before.contains(where: { ".!?".contains($0) }), before.trimmingCharacters(in: .whitespaces).hasSuffix(","),
               lead == nil || lead.flatMap(title) == turns.last?.name {
                let first = turns[turns.count-1].words
                turns[turns.count-1].words = (first.hasSuffix(".") ? String(first.dropLast()) + "," : first) + " " + tidy(pieces[i].text)
                last = i
                continue
            }
            var name = tag.flatMap(title) ?? lead.flatMap(title) ?? beat
            // A second quotation in the paragraph, with only the tag between.
            if name == nil, tag == nil, same, sentences(before).count == 1 { name = turns.last?.name }
            var words = tidy(pieces[i].text)
            if words.hasSuffix(",") { words = words.dropLast() + "." }
            turns.append(Turn(name: name, words: words))
            last = i
        }
        for i in turns.indices where turns[i].words.hasSuffix(",") { turns[i].words = turns[i].words.dropLast() + "." }
        guard turns.count >= 2 else { return nil }
        var names = [String]()
        for name in turns.compactMap(\.name) + known where !names.contains(where: { key($0) == key(name) }) { names.append(name) }
        let guessed = turns.contains { $0.name == nil }
        for fallback in [Actor.peach.rawValue, Actor.sky.rawValue] where names.count < 2 && !names.contains(fallback) { names.append(fallback) }
        // Speakers normally take turns when the story does not say.
        for i in turns.indices where turns[i].name == nil {
            let neighbor = i > 0 ? turns[i-1].name : turns.dropFirst().first(where: { $0.name != nil })?.name
            turns[i].name = names.prefix(2).first { name in neighbor.map { key($0) != key(name) } ?? true }
        }
        guard var draft = cast(turns.map { ($0.name ?? names[0], $0.words) }, .quotes) else { return nil }
        if guessed { draft.notes.insert("The story doesn’t name every speaker. Check who says each line.", at: 0) }
        draft.notes.append("Only the quoted words are here. The narration stays in your story.")
        return draft
    }

    private static let ordinary = Set("a an and as at but by for from he her his how i if in it its later meanwhile my no not now of oh ok okay on once one or our she so some soon suddenly that the their then there they this to today tomorrow we well what when where who why with yes yesterday you your finally after before monday tuesday wednesday thursday friday saturday sunday january february march april may june july august september october november december mr mrs ms dr".split(separator: " ").map(String.init))
    /// Likely names, most frequent first. English capitalization only.
    static func people(in text: String) -> [String] {
        var count = [String: Int](), first = [String: Int](), certain = Set<String>()
        var position = 0
        for sentence in sentences(text) {
            for (i, word) in sentence.split(whereSeparator: { !($0.isLetter || $0 == "-") && $0 != "’" && $0 != "'" }).enumerated() {
                position += 1
                let name = String(word).replacing(#/['’]s$/#, with: "")
                guard name.first?.isUppercase == true, name.count > 1, !name.contains("’"), !name.contains("'"), !ordinary.contains(name.lowercased()) else { continue }
                count[name, default: 0] += 1
                if first[name] == nil { first[name] = position }
                if i > 0 { certain.insert(name) }
            }
        }
        return count.keys.filter { certain.contains($0) || count[$0]! > 1 }
            .sorted { (count[$0]!, -first[$0]!) > (count[$1]!, -first[$1]!) }
    }

    /// Share of the expected letters heard in order. Spacing is ignored, as
    /// in "moon cake" and "mooncake". This only suggests a listen.
    static let doubtful = 0.75
    static func resemblance(_ expected: String, _ heard: String) -> Double {
        func letters(_ text: String) -> [Character] { Array(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let a = letters(expected), b = letters(heard)
        guard !a.isEmpty, !b.isEmpty else { return a.count == b.count ? 1 : 0 }
        var row = [Int](repeating: 0, count: b.count+1)
        for letter in a {
            var corner = 0
            for j in b.indices {
                let above = row[j+1]
                row[j+1] = letter == b[j] ? corner+1 : max(above, row[j])
                corner = above
            }
        }
        return Double(row[b.count]) / Double(max(a.count, b.count))
    }
}

/// An optional model that the user already runs on this Mac. CastMe talks
/// only to the loopback address and never downloads or starts anything.
struct LocalStudio: Sendable {
    enum Failure: LocalizedError, Equatable {
        case closed, missing, remote, unreadable, silent
        var errorDescription: String? {
            switch self {
            case .closed: return "Ollama isn’t running on this Mac."
            case .missing: return "Ollama doesn’t have \(LocalStudio.model) on this Mac."
            case .remote: return "That model isn’t stored on this Mac, so CastMe won’t use it."
            case .unreadable: return "The local model gave an unusable answer. Try again."
            case .silent: return "The local voice came back silent or cut off. Try again."
            }
        }
    }
    static let model = "lfm3-omni:2b"
    static let credit = "LFM3 Omni 2B by Liquid AI"
    var check: @Sendable () async throws -> Void
    var write: @Sendable (_ story: String, _ again: Bool) async throws -> String
    var speak: @Sendable (_ words: String, _ voice: LocalVoice) async throws -> [Float]
    var hear: @Sendable (_ samples: [Float], _ rate: Int) async throws -> String
    /// Give the model's memory back before something larger needs it.
    var rest: @Sendable () async -> Void = {}

    static let direction = """
    Rewrite the story as a short spoken scene between its two main characters.
    Write 6 lines. Each line is the character's name, a colon, then what that character says out loud to the other one.
    Speak as "I" and "you". Never describe actions. Never narrate. Keep the story's events in order. Each line is one short sentence, at most 12 words. Use only the two names.
    """

    // A redirect could leave this Mac.
    private final class Still: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func ollama(_ configure: (URLSessionConfiguration) -> Void = { _ in }) -> LocalStudio {
        let settings = URLSessionConfiguration.ephemeral
        settings.connectionProxyDictionary = [:]
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 90
        settings.timeoutIntervalForResource = 180
        configure(settings)
        let session = URLSession(configuration: settings, delegate: Still(), delegateQueue: nil)
        @Sendable func send(_ path: String, _ body: Data?, _ type: String = "application/json", limit: Int = 1 << 20) async throws -> Data {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:11434" + path)!)
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue(type, forHTTPHeaderField: "Content-Type")
            }
            let data: Data, response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
                throw [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(error.code) ? Failure.closed : Failure.unreadable
            }
            try Task.checkCancellation()
            let code = (response as? HTTPURLResponse)?.statusCode
            if code == 404 { throw Failure.missing }
            guard code == 200, data.count <= limit else { throw Failure.unreadable }
            return data
        }
        @Sendable func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
        @Sendable func object(_ data: Data) throws -> [String: Any] {
            guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
            return value
        }
        @Sendable func check() async throws {
            let list = try object(await send("/api/tags", nil))["models"] as? [[String: Any]] ?? []
            guard let entry = list.first(where: { $0["name"] as? String == model }) else { throw Failure.missing }
            // Ollama can also list models that run on its servers.
            guard entry["remote_host"] == nil, entry["remote_model"] == nil, (entry["size"] as? Int ?? 0) > 1 << 20 else { throw Failure.remote }
            guard Set(entry["capabilities"] as? [String] ?? []).isSuperset(of: ["completion", "audio", "speech"]) else { throw Failure.missing }
        }
        return LocalStudio(check: { try await check() }, write: { story, again in
            try await check()
            let reply = try object(await send("/api/chat", try json([
                "model": model, "stream": false,
                "options": ["temperature": again ? 0.6 : 0, "num_predict": 300] as [String: Any],
                "messages": [["role": "system", "content": direction], ["role": "user", "content": story]]
            ])))
            guard let text = (reply["message"] as? [String: Any])?["content"] as? String else { throw Failure.unreadable }
            return text
        }, speak: { words, voice in
            try await check()
            let raw = try await send("/v1/audio/speech", try json([
                "model": model, "voice": voice.rawValue, "input": words, "response_format": "pcm"
            ]), limit: 8 << 20)
            return try take(raw)
        }, hear: { samples, rate in
            try await check()
            let edge = "castme-" + UUID().uuidString
            var form = Data()
            func field(_ name: String, _ value: String) {
                form.append(Data("--\(edge)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            field("model", model)
            field("language", "en")
            form.append(Data("--\(edge)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"story.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
            form.append(wave(samples, rate))
            form.append(Data("\r\n--\(edge)--\r\n".utf8))
            let reply = try object(await send("/v1/audio/transcriptions", form, "multipart/form-data; boundary=" + edge))
            guard let text = reply["text"] as? String else { throw Failure.unreadable }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }, rest: {
            if let body = try? json(["model": model, "keep_alive": 0]) { _ = try? await send("/api/generate", body) }
        })
    }

    static func wave(_ samples: [Float], _ rate: Int) -> Data {
        var data = Data(capacity: 44 + samples.count*2)
        func number<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); number(UInt32(36 + samples.count*2)); data.append(Data("WAVEfmt ".utf8))
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1)); number(UInt32(rate)); number(UInt32(rate*2)); number(UInt16(2)); number(UInt16(16))
        data.append(Data("data".utf8)); number(UInt32(samples.count*2))
        let whole = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
        whole.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// 24 kHz 16-bit mono in, a normal 48 kHz take out. Quiet edges go, and
    /// both characters start from the same peak level.
    static func take(_ raw: Data) throws -> [Float] {
        guard raw.count >= 2, raw.count % 2 == 0 else { throw Failure.silent }
        let source = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        let count = raw.count/2
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
              let output = AVAudioPCMBuffer(pcmFormat: Dialogue.format, frameCapacity: AVAudioFrameCount(count*2 + 4096)),
              let converter = AVAudioConverter(from: source, to: Dialogue.format) else { throw Failure.unreadable }
        input.frameLength = input.frameCapacity
        let target = input.floatChannelData![0]
        raw.withUnsafeBytes { bytes in
            for i in 0..<count { target[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i*2, as: Int16.self))) / 32768 }
        }
        var sent = false
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, state in
            if sent { state.pointee = .endOfStream; return nil }
            sent = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let data = output.floatChannelData?[0] else { throw Failure.unreadable }
        let all = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
        let peak = all.reduce(Float.zero) { max($0, abs($1)) }
        guard peak > 0.02, let first = all.firstIndex(where: { abs($0) > peak*0.02 }),
              let last = all.lastIndex(where: { abs($0) > peak*0.02 }) else { throw Failure.silent }
        let edge = Dialogue.rate/12
        let part = all[max(0, first-edge)..<min(all.count, last+edge*2)]
        guard part.count >= Dialogue.rate/4 else { throw Failure.silent }
        guard part.count <= Dialogue.limit else { throw StageFailure("The local voice ran past 12 seconds. Shorten this line.") }
        return part.map { $0 * 0.8/peak }
    }
}

/// A sound the performance engine can act before or after a line.
enum Act: String, CaseIterable, Sendable {
    case laughs, sighs, gasps, sniffs, sings, hums
    var title: String {
        switch self {
        case .laughs: return "Laugh"
        case .sighs: return "Sigh"
        case .gasps: return "Gasp"
        case .sniffs: return "Sniff"
        case .sings: return "Sing the line"
        case .hums: return "Hum the line"
        }
    }
    fileprivate var direction: String {
        switch self {
        case .sings: return "(singing)"
        case .hums: return "(humming)"
        default: return "(\(rawValue))"
        }
    }
    static let closings: [Act] = [.laughs, .sighs, .gasps, .sniffs]
}

/// Both characters acting a whole scene together, cut into its lines so that
/// captions, preview, export and projects work as they do for any take.
enum Performance {
    enum Mood: String, CaseIterable, Sendable { case warm = "Warm", heated = "Heated" }
    enum Pace: String, CaseIterable, Sendable { case unhurried = "Unhurried", natural = "Natural", quick = "Quick" }
    struct Line: Codable, Equatable, Sendable {
        let voice: Int
        let say: String
    }
    struct Request: Equatable, Sendable {
        let lines: [Line]
        let mood: Mood
        let pace: Pace
    }
    struct Take: Identifiable, Sendable {
        let id = UUID()
        let seed: Int
        /// One continuous scene in whole movie frames, and its lines.
        let samples: [Float]
        let frames: [Int]
        /// Lines whose words may be wrong. Nil until something has listened.
        var doubts: [Int]?
        var seconds: Double { Double(samples.count) / Double(Dialogue.rate) }
        func part(_ line: Int) -> [Float] {
            let start = frames.prefix(line).reduce(0, +) * Dialogue.perFrame
            return Array(samples[start..<start + frames[line] * Dialogue.perFrame])
        }
    }
    static let words = 60
    static let versions = 1...4
    /// More characters a second than anyone can follow.
    static let rushed = 25.0

    /// Plain letters and punctuation. Brackets would be read as directions.
    static func plain(_ text: String) -> String {
        var text = text
        for (from, to) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("…", "..."), ("—", ", "), ("–", ", "), ("(", ", "), (")", ", "), ("[", ""), ("]", "")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        text = text.applyingTransform(.stripDiacritics, reverse: false) ?? text
        text = String(text.filter { $0.isASCII && !($0.asciiValue! < 32) || $0.isWhitespace })
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: " ,", with: ",")
    }
    static func request(_ scene: Scene) -> Request {
        Request(lines: scene.cues.map { cue in
            Line(voice: cue.actor == scene.womanPlays ? 1 : 2,
                 say: [cue.opening?.direction, plain(cue.words), cue.closing?.direction].compactMap { $0 }.joined(separator: " "))
        }, mood: scene.mood, pace: scene.pace)
    }
    /// Why this script can't be performed yet, in words for the user.
    static func problem(_ scene: Scene) -> String? {
        guard (2...Scene.limit).contains(scene.cues.count) else { return "A performance needs 2 to \(Scene.limit) lines." }
        if let i = scene.cues.firstIndex(where: { cue in !plain(cue.words).contains { $0.isLetter || $0.isNumber } || cue.caption.count > 100 }) {
            return "Line \(i+1) needs up to 100 characters of English words."
        }
        guard Set(scene.cues.map(\.actor)).count == 2 else { return "Give each character at least one line." }
        let count = scene.cues.reduce(0) { $0 + $1.words.split(separator: " ").count }
        return count > words ? "This scene has \(count) words. Shorten it to \(words) or fewer to perform it in one take." : nil
    }
    /// The scene with a take's lines, exactly as performed.
    static func applied(_ take: Take, to scene: Scene) -> Scene? {
        guard take.frames.count == scene.cues.count, take.frames.allSatisfy({ $0 > 0 && $0 * Dialogue.perFrame <= Dialogue.limit }),
              take.frames.reduce(0, +) * Dialogue.perFrame == take.samples.count else { return nil }
        var next = scene
        next.blend = false
        for i in next.cues.indices {
            var clip = Recording(filename: "Performance · line \(i+1).wav", samples: take.part(i))
            clip.performed = next.cues[i].words
            next.cues[i].recording = clip
            next.cues[i].missingName = nil
            next.cues[i].voice = .natural
            next.cues[i].pause = nil
        }
        return next
    }
}

/// The separate voice engine. CastMe starts it for one take at a time, with
/// no network access and nowhere to write but one private folder.
struct Troupe: Sendable {
    enum Failure: LocalizedError, Equatable {
        case absent, damaged, processor, memory(Int), unusable, stopped
        var errorDescription: String? {
            switch self {
            case .absent: return "The CastMe Voices folder isn’t next to CastMe."
            case .damaged: return "This CastMe Voices folder is incomplete or from another version. Copy it again."
            case .processor: return "Performances need a Mac with Apple silicon."
            case .memory(let free): return "Not enough free memory (\(free)%). Close other apps, then try again."
            case .unusable: return "That take didn’t follow the script. Try again, or shorten the scene."
            case .stopped: return "The voice engine stopped early. Try again."
            }
        }
    }
    static let credit = "Dia 1.6B by Nari Labs"
    static let folderName = "CastMe Voices"
    var check: @Sendable () throws -> Void
    /// Free memory now, as a percentage, and the least a performance needs.
    var memory: @Sendable () -> (free: Int, needed: Int)
    var perform: @Sendable (_ request: Performance.Request, _ seed: Int, _ heard: @escaping @Sendable (Double) -> Void) async throws -> Performance.Take
}

extension Troupe {
    private static let version = 1
    private static let sizes = ["dia/model.safetensors": 3_222_361_673, "dac/model.safetensors": 306_644_869]
    private static let parts = ["python/bin/python3", "small.py", "dia/config.json", "dac/config.json"] +
        ["clean", "slow", "hot"].flatMap { ["samples/ref_\($0).wav", "samples/ref_\($0).txt"] }
    // Later rules win. The engine sees its own folder and its job, nothing
    // else of the user's, and cannot open a connection.
    private static let limits = """
    (version 1)(allow default)(deny network*)(deny file-write*)
    (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
    (allow file-read-data (subpath (param "VOICES")) (subpath (param "JOB")))
    (allow file-write* (subpath (param "JOB")) (subpath "/dev") (regex #"^/private/var/folders/.*metal"))
    """

    static func inspect(_ folder: URL) throws {
        func size(_ name: String) -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).resolvingSymlinksInPath().path))?[.size] as? Int
        }
        guard size("perform.py") != nil else { throw Failure.absent }
        guard let script = try? String(contentsOf: folder.appendingPathComponent("perform.py"), encoding: .utf8),
              script.contains("\nVERSION = \(version)\n"), parts.allSatisfy({ size($0) != nil }),
              sizes.allSatisfy({ size($0.key) == $0.value }) else { throw Failure.damaged }
    }

    /// The engine beside the app, or the folder the user chose.
    static func local(_ find: @escaping @Sendable () -> URL?) -> Troupe {
        @Sendable func home() throws -> URL {
            #if !arch(arm64)
            throw Failure.processor
            #else
            guard let folder = find() else { throw Failure.absent }
            try inspect(folder)
            return folder
            #endif
        }
        return Troupe(check: { _ = try home() }, memory: { (free(), needed) }, perform: { request, seed, heard in
            try await run(home(), request, seed, heard)
        })
    }
    static func free() -> Int {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? Int(level) : 100
    }
    /// A performance held 4.3 GB at most in tests. Leave the Mac a tenth.
    static var needed: Int { min(90, Int(4.3e9 / Double(ProcessInfo.processInfo.physicalMemory) * 100) + 10) }

    private struct Report: Decodable {
        var stage: String?
        var seconds: Double?
        var error: String?
        var free: Int?
        var done: Bool?
        var frames: [Int]?
    }
    // Cancel can arrive before the engine starts, or after it ends.
    private final class Player: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private var stopped = false, started = false
        init(_ process: Process) { self.process = process }
        func start() throws {
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                try process.run()
                started = true
            }
        }
        func stop() {
            lock.withLock {
                stopped = true
                guard started, process.isRunning else { return }
                process.terminate()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                lock.withLock { if started, process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            }
        }
    }
    private static let jobs = "castme-performance-"
    /// Remove folders whose CastMe is no longer running.
    static func tidy(_ root: URL = FileManager.default.temporaryDirectory) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(jobs) {
            guard let owner = name.dropFirst(jobs.count).split(separator: "-").first.flatMap({ pid_t($0) }),
                  kill(owner, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    private static func run(_ voices: URL, _ request: Performance.Request, _ seed: Int, _ heard: @escaping @Sendable (Double) -> Void) async throws -> Performance.Take {
        struct Ask: Encodable { let lines: [Performance.Line], mood: String, pace: String, seed: Int }
        let files = FileManager.default
        tidy()
        let folder = files.temporaryDirectory.appendingPathComponent("\(jobs)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder.appendingPathComponent("tmp"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try JSONEncoder().encode(Ask(lines: request.lines, mood: request.mood.rawValue, pace: request.pace.rawValue, seed: seed))
            .write(to: folder.appendingPathComponent("request.json"))
        // The limits match real paths, not links such as /var.
        guard let real = realpath(folder.path, nil), let place = realpath(voices.path, nil) else { throw Failure.stopped }
        defer { Darwin.free(real); Darwin.free(place) }
        let job = String(cString: real), engine = String(cString: place)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-D", "JOB=" + job, "-D", "VOICES=" + engine, "-p", limits,
                             engine + "/python/bin/python3", "-I", "-B", engine + "/perform.py", job]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": job, "TMPDIR": job + "/tmp", "LANG": "en_US.UTF-8"]
        process.currentDirectoryURL = URL(fileURLWithPath: job)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        let player = Player(process)
        var last = Report(), failure: Failure?
        try await withTaskCancellationHandler {
            try player.start()
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    guard let word = try? JSONDecoder().decode(Report.self, from: Data(line.utf8)) else { continue }
                    if word.stage == "performing", let seconds = word.seconds { heard(seconds) }
                    if word.error == "memory" { failure = .memory(word.free ?? free()) }
                    if word.error == "unusable" { failure = .unusable }
                    last = word
                }
            } catch { player.stop() }
            process.waitUntilExit()
        } onCancel: { player.stop() }
        try Task.checkCancellation()
        if let failure { throw failure }
        guard process.terminationStatus == 0, last.done == true, let frames = last.frames, frames.count == request.lines.count,
              let data = try? Data(contentsOf: folder.appendingPathComponent("take.wav")) else { throw Failure.stopped }
        return Performance.Take(seed: seed, samples: try samples(data, frames), frames: frames)
    }
    /// The engine writes a plain 44-byte header, then 48 kHz 16-bit mono.
    static func samples(_ data: Data, _ frames: [Int]) throws -> [Float] {
        let count = frames.reduce(0) { $0 + max(0, min($1, Dialogue.limit)) } * Dialogue.perFrame
        guard frames.allSatisfy({ $0 > 0 }), data.count == 44 + count * 2, data.prefix(4) == Data("RIFF".utf8) else { throw Failure.unusable }
        return data.withUnsafeBytes { bytes in
            (0..<count).map { Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 44 + $0 * 2, as: Int16.self))) / 32768 }
        }
    }
}
