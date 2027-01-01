import AVFoundation
import AudioToolbox
import Foundation

/// Inspect the selected local recording before decoding. Keep the file scope
/// open through both steps. Each editor applies its own duration and rate limits.
/// This check reads headers and packet boundaries, never a recording-sized buffer.
enum RecordingIntegrity {
    enum Failure: Error { case incomplete, unsupported, empty, unreadable }

    enum DeclaredAudio:Equatable {
        case wav(bytes:UInt64, frames:UInt64 = 0)
        case aiff(bytes:UInt64, frames:UInt64)
        case mpeg4(media:[Range<UInt64>])
    }

    /// The three sample tables are read in parallel, in bounded pages.
    /// A table's declared count never controls an allocation.
    private struct TableReader {
        let source:FileHandle
        var position:UInt64
        let end:UInt64
        private var page=Data()
        private var index=0

        init(_ source:FileHandle, _ bounds:Range<UInt64>) {
            self.source=source
            position=bounds.lowerBound
            end=bounds.upperBound
        }

        mutating func word(_ width:Int=4) throws -> UInt64 {
            guard end-position>=UInt64(width) else {throw Failure.incomplete}
            if page.count-index<width {
                try Task.checkCancellation()
                try source.seek(toOffset:position)
                let amount=Int(min(end-position,16384))
                guard let block=try source.read(upToCount:amount),block.count==amount else {throw Failure.incomplete}
                page=block
                index=0
            }
            let result=page[index..<(index+width)].reduce(UInt64.zero){($0<<8)|UInt64($1)}
            index+=width
            position+=UInt64(width)
            return result
        }

        mutating func count(stride:UInt64) throws -> UInt64 {
            let n=try word()
            guard n*stride==end-position else {throw Failure.incomplete}
            return n
        }
    }

    private struct SampleTable {
        var offsets:Range<UInt64>?
        var width=4
        var mapping:Range<UInt64>?
        var sizes:Range<UInt64>?
    }

    /// stsc assigns a number of samples to each chunk. stsz gives either
    /// one fixed sample size or a list of sizes. Account for every sample
    /// in its own chunk, even if another track has space left over.
    private struct ChunkSizes {
        private var mapping:TableReader
        private var sizes:TableReader
        private let fixed:UInt64
        private var samples:UInt64
        private var runs:UInt64
        private var nextRun:UInt64
        private var perChunk:UInt64=0

        init(_ source:FileHandle, mapping:Range<UInt64>, sizes:Range<UInt64>,
             chunks:UInt64, budget:inout UInt64) throws {
            var map=TableReader(source,mapping)
            var table=TableReader(source,sizes)
            _=try map.word()
            _=try table.word()
            let count=try map.count(stride:12)
            guard count>0,count<=chunks,try map.word()==1 else {throw Failure.incomplete}
            fixed=try table.word()
            samples=try table.count(stride:fixed==0 ? 4:0)
            if fixed==0 {
                guard samples<=budget else {throw Failure.unreadable}
                budget-=samples
            }
            self.mapping=map
            self.sizes=table
            runs=count
            nextRun=1
        }

        mutating func bytes(for chunk:UInt64) throws -> UInt64 {
            if chunk==nextRun {
                perChunk=try mapping.word()
                guard perChunk>0,try mapping.word()>0 else {throw Failure.incomplete}
                runs-=1
                nextRun=runs>0 ? try mapping.word():UInt64.max
                guard nextRun>chunk else {throw Failure.incomplete}
            }
            guard perChunk<=samples else {throw Failure.incomplete}
            samples-=perChunk
            if fixed>0 {return fixed*perChunk}
            var total:UInt64=0
            for _ in 0..<perChunk {total+=try sizes.word()}
            return total
        }

        func finish() throws {
            guard runs==0,samples==0 else {throw Failure.incomplete}
        }
    }

    // A partial download can still decode when the last atom carries
    // the encoder delay and trim. The resulting duration is then wrong.
    // Follow headers down the Apple trim metadata path, never allocating
    // a buffer based on a file-supplied atom size or reading tag contents.
    private static func movieBounds(_ source:FileHandle, size:UInt64) throws -> DeclaredAudio {
        var media=[Range<UInt64>]()
        var tables=[SampleTable]()
        var fragmented=false
        var sawMovie=false
        var remaining=4096
        enum Parent { case file, movie, track, trackMedia, mediaInfo, samples, userData, metadata, itemList, freeform }
        func scan(_ bounds:Range<UInt64>, parent:Parent) throws {
            var offset=bounds.lowerBound
            while offset < bounds.upperBound {
                try Task.checkCancellation()
                guard remaining>0 else {throw Failure.unreadable}
                remaining-=1
                let available=bounds.upperBound-offset
                try source.seek(toOffset:offset)
                // QuickTime user data may end with a four-byte terminator.
                if parent == .userData && available==4 {
                    guard try source.read(upToCount:4)==Data(count:4) else {throw Failure.incomplete}
                    break
                }
                guard available>=8, let box=try source.read(upToCount:8),
                      box.count==8 else {throw Failure.incomplete}
                var header:UInt64=8
                var count=box.prefix(4).reduce(UInt64.zero){($0<<8)|UInt64($1)}
                if count==1 {
                    guard available>=16, let large=try source.read(upToCount:8),
                          large.count==8 else {throw Failure.incomplete}
                    header=16
                    count=large.reduce(UInt64.zero){($0<<8)|UInt64($1)}
                } else if count==0 {
                    guard bounds.upperBound==size else {throw Failure.incomplete}
                    count=available
                }
                guard count>=header, count<=available else {throw Failure.incomplete}
                let payload=(offset+header)..<(offset+count)
                let kind=String(decoding:box.suffix(4),as:UTF8.self)
                switch (parent,kind) {
                case (.file,"moov"):
                    guard !payload.isEmpty else {throw Failure.incomplete}
                    sawMovie=true
                    try scan(payload,parent:.movie)
                case (.file,"mdat"):
                    if !payload.isEmpty {media.append(payload)}
                case (.file,"moof"):
                    fragmented=true
                case (.movie,"trak"):
                    try scan(payload,parent:.track)
                case (.track,"mdia"):
                    try scan(payload,parent:.trackMedia)
                case (.trackMedia,"minf"):
                    try scan(payload,parent:.mediaInfo)
                case (.mediaInfo,"stbl"):
                    tables.append(SampleTable())
                    try scan(payload,parent:.samples)
                case (.samples,"stco"),(.samples,"co64"):
                    let i=tables.count-1
                    guard tables[i].offsets==nil else {throw Failure.incomplete}
                    tables[i].offsets=payload
                    tables[i].width=kind=="stco" ? 4:8
                case (.samples,"stsc"):
                    let i=tables.count-1
                    guard tables[i].mapping==nil else {throw Failure.incomplete}
                    tables[i].mapping=payload
                case (.samples,"stsz"):
                    let i=tables.count-1
                    guard tables[i].sizes==nil else {throw Failure.incomplete}
                    tables[i].sizes=payload
                case (.movie,"udta"):
                    try scan(payload,parent:.userData)
                case (.movie,"meta"),(.userData,"meta"):
                    // A version-zero FullBox begins with version and flags.
                    // Leave other vendor-specific metadata layouts opaque.
                    guard count-header>=4, let flags=try source.read(upToCount:4),
                          flags.count==4 else {throw Failure.incomplete}
                    if flags==Data(count:4) {
                        try scan((payload.lowerBound+4)..<payload.upperBound,parent:.metadata)
                    }
                case (.metadata,"ilst"):
                    try scan(payload,parent:.itemList)
                case (.itemList,"----"):
                    try scan(payload,parent:.freeform)
                default: break
                }
                offset+=count
            }
        }
        try scan(0..<size,parent:.file)
        guard !media.isEmpty else {throw Failure.incomplete}
        guard sawMovie else {throw Failure.incomplete}
        // A later, unused mdat must not cover for a shortened packet. Only
        // count bytes from the first chunk in each referenced media box.
        // Fragmented movies locate samples in their own fragment headers.
        if !fragmented && !tables.isEmpty {
            var starts=media.map(\.upperBound)
            var offsetBudget:UInt64=1_048_576
            var sizeBudget:UInt64=1_048_576
            for table in tables {
                guard let bounds=table.offsets else {continue}
                var offsets=TableReader(source,bounds)
                _=try offsets.word()
                let count=try offsets.count(stride:UInt64(table.width))
                guard count<=offsetBudget else {throw Failure.unreadable}
                offsetBudget-=count
                if count==0 {continue}
                var sizes:ChunkSizes?
                // Compact stz2 tables keep the offset and aggregate checks.
                if let data=table.sizes {
                    guard let mapping=table.mapping else {throw Failure.incomplete}
                    sizes=try ChunkSizes(source,mapping:mapping,sizes:data,chunks:count,budget:&sizeBudget)
                }
                var previous:Range<UInt64>?
                for chunk in 1...count {
                    let offset=try offsets.word(table.width)
                    var low=0, high=media.count
                    while low<high {
                        let mid=(low+high)/2
                        if media[mid].upperBound<=offset {low=mid+1} else {high=mid}
                    }
                    guard low<media.count,media[low].contains(offset) else {throw Failure.incomplete}
                    if let length=try sizes?.bytes(for:chunk) {
                        guard length<=media[low].upperBound-offset else {throw Failure.incomplete}
                        let current=offset..<(offset+length)
                        guard previous?.overlaps(current) != true else {throw Failure.incomplete}
                        previous=current
                    }
                    starts[low]=min(starts[low],offset)
                }
                try sizes?.finish()
            }
            media=media.indices.compactMap { starts[$0]<media[$0].upperBound ? starts[$0]..<media[$0].upperBound:nil }
            guard !media.isEmpty else {throw Failure.incomplete}
        }
        return .mpeg4(media:media)
    }
    /// Core Audio can silently shorten a damaged recording. Check the
    /// container bounds and read the independent size of the audio without
    /// loading potentially large metadata chunks into memory.
    static func preflight(_ url: URL) throws -> DeclaredAudio? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard try fresh.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw Failure.unreadable }
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        // A URL can cache a stale fileSize after replacement at the same path.
        let size = try source.seekToEnd()
        guard size > 0 else { throw Failure.empty }
        try source.seek(toOffset: 0)
        guard size >= 12, let header = try source.read(upToCount: 12), header.count == 12 else { throw Failure.unreadable }
        let kind = String(decoding: header.prefix(4), as: UTF8.self)
        let type = String(decoding: header.suffix(4), as: UTF8.self)
        if header[4..<8].elementsEqual("ftyp".utf8) {
            return try movieBounds(source,size:size)
        }
        let aiff = kind == "FORM" && (type == "AIFF" || type == "AIFC")
        let extended = (kind == "RF64" || kind == "BW64") && type == "WAVE"
        guard extended || aiff || (kind == "RIFF" && type == "WAVE") else { return nil }
        func length(_ bytes: Data) -> UInt64 {
            let value = bytes.suffix(4)
            if aiff { return value.reduce(UInt64.zero) { ($0 << 8) | UInt64($1) } }
            return value.reversed().reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
        }
        let marker = UInt64(UInt32.max)
        let headerSize = length(header.prefix(8))
        var end = headerSize + 8
        var offset: UInt64 = 12
        var audioBytes: UInt64?
        var frames: UInt64 = 0
        func resolvedSize(_ field: UInt64, _ large: UInt64) throws -> UInt64 {
            if field == marker { return large }
            // Some small files contain an explicit 32-bit length instead.
            guard large == 0 || large == field else { throw Failure.incomplete }
            return field
        }
        if extended {
            // These recorders put the actual 64-bit sizes in the leading ds64.
            // The decoder can round a cut-off recording down to whole frames.
            guard let ds = try source.read(upToCount:36),
                  ds.count == 36, ds.prefix(4).elementsEqual("ds64".utf8) else { throw Failure.incomplete }
            func little64(_ start:Int) -> UInt64 {
                ds[start..<(start + 8)].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
            }
            let chunkSize = length(ds.prefix(8))
            let riffSize = try resolvedSize(headerSize, little64(8))
            let tableCount = length(ds)
            guard riffSize <= size - 8, chunkSize >= 28 + tableCount * 12 else { throw Failure.incomplete }
            end = riffSize + 8
            offset += 8 + chunkSize + chunkSize % 2
            audioBytes = little64(16)
            frames = little64(24)
        }
        guard offset <= end, end <= size else { throw Failure.incomplete }
        // Check through the last declared chunk. Returning at COMM or data
        // lets a decoder borrow a pad or the next tag as the last sample.
        var payload: UInt64?
        var commonFrames: UInt64?
        var hasWaveFormat=false
        for _ in 0..<1024 {
            try Task.checkCancellation()
            if offset == end { break }
            guard offset <= end, end - offset >= 8 else { throw Failure.incomplete }
            try source.seek(toOffset: offset)
            guard let item = try source.read(upToCount: 8), item.count == 8 else { throw Failure.incomplete }
            let isData = item.prefix(4).elementsEqual("data".utf8)
            var bytes = length(item)
            if let audioBytes, isData {
                bytes = try resolvedSize(bytes, audioBytes)
            } else if extended && bytes == marker {
                // This reader does not resolve multi-gigabyte metadata via the ds64 table.
                throw Failure.unsupported
            }
            let available = end - offset - 8
            // Header sizes exclude the alignment byte. Bound the size
            // before arithmetic, since ds64 can hold UInt64.max.
            guard bytes <= available, bytes % 2 <= available - bytes else { throw Failure.incomplete }
            if aiff {
                if item.prefix(4).elementsEqual("COMM".utf8) {
                    // numSampleFrames follows the two-byte channel count.
                    // Unlike the decoder it does not infer duration from SSND.
                    guard commonFrames == nil, bytes >= 18, let common = try source.read(upToCount:6),
                          common.count == 6 else { throw Failure.incomplete }
                    commonFrames = length(common)
                } else if item.prefix(4).elementsEqual("SSND".utf8) {
                    // Offset and block size precede any bytes skipped by
                    // the recorder. Neither belongs to the sampled signal.
                    guard payload == nil, bytes >= 8, let skip = try source.read(upToCount:4),
                          skip.count == 4, length(skip) <= bytes - 8 else { throw Failure.incomplete }
                    payload = bytes - 8 - length(skip)
                }
            } else if item.prefix(4).elementsEqual("fmt ".utf8) {
                // Core Audio can adopt a second format after the samples
                // and silently reinterpret the take at another speed.
                guard !hasWaveFormat,bytes>=16 else {throw Failure.incomplete}
                hasWaveFormat=true
            } else if isData {
                guard payload == nil else { throw Failure.incomplete }
                payload = bytes
            }
            offset += 8 + bytes + bytes % 2
        }
        guard offset == end else { throw Failure.unreadable }
        guard let payload else { throw Failure.incomplete }
        if aiff {
            guard let commonFrames else { throw Failure.incomplete }
            return .aiff(bytes:payload, frames:commonFrames)
        }
        guard hasWaveFormat else {throw Failure.incomplete}
        return .wav(bytes:payload, frames:frames)
    }

    /// The decoder rounds down to whole frames even when a container
    /// ends halfway through a sample. Ask the file reader for bytes separately.
    private static func checkPacketTail(_ url: URL, source: AudioStreamBasicDescription, frames: Int64,
                                        rate: Double, media:[Range<UInt64>]? = nil) throws {
        var handle: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &handle) == noErr,
              let file = handle else { throw Failure.unreadable }
        defer { AudioFileClose(file) }
        func property<T>(_ key: AudioFilePropertyID, _ value: inout T) -> Bool {
            withUnsafeMutableBytes(of: &value) { bytes in
                var size = UInt32(bytes.count)
                return AudioFileGetProperty(file, key, &size, bytes.baseAddress!) == noErr && size == bytes.count
            }
        }
        var type: AudioFileTypeID = 0
        var packets: UInt64 = 0, bytes: UInt64 = 0
        guard property(kAudioFilePropertyFileFormat, &type) else { throw Failure.unreadable }
        if let media {
            // Check the packet table against media bytes only. Appended
            // artwork, tags and free space must not mask a shortened mdat.
            var start:Int64=0
            guard property(kAudioFilePropertyAudioDataByteCount,&bytes),bytes>0 else {throw Failure.incomplete}
            let hasOffset=property(kAudioFilePropertyDataOffset,&start) && start>0
            let first=hasOffset ? UInt64(start):0
            var capacity:UInt64=0
            for span in media where span.upperBound>first {
                capacity+=span.upperBound-max(first,span.lowerBound)
            }
            guard bytes<=capacity else {throw Failure.incomplete}
            return
        }
        if source.mFormatID == kAudioFormatLinearPCM {
            // This count excludes the AIFF alignment byte and CAF metadata.
            // RIFF has a separate on-disk bounds check in preflight.
            guard [kAudioFileAIFFType, kAudioFileAIFCType, kAudioFileCAFType].contains(type) else { return }
            guard source.mBytesPerFrame > 0, property(kAudioFilePropertyAudioDataByteCount, &bytes),
                  bytes == UInt64(frames) * UInt64(source.mBytesPerFrame) else { throw Failure.incomplete }
            return
        }
        // Core Audio can drop a partial last MP3 packet. Only a matching
        // Layer III header after a known packet boundary is evidence.
        guard type == kAudioFileMP3Type,
              property(kAudioFilePropertyAudioDataPacketCount, &packets), packets > 0,
              packets <= Int64.max, property(kAudioFilePropertyAudioDataByteCount, &bytes) else { return }
        var last = AudioBytePacketTranslation()
        last.mPacket = Int64(packets - 1)
        guard property(kAudioFilePropertyPacketToByte, &last),
              last.mFlags.rawValue == 0, last.mByte >= 0 else { return }
        var packet = AudioStreamPacketDescription()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var size = UInt32(buffer.count), count: UInt32 = 1
        guard AudioFileReadPacketData(file, false, &size, &packet, last.mPacket, &count, &buffer) == noErr,
              count == 1, size >= 4, size == packet.mDataByteSize else { return }
        let next = UInt64(last.mByte) + UInt64(size)
        guard next <= Int64.max, bytes >= next + 4, bytes - next < 4096 else { return }
        var header = [UInt8](repeating: 0, count: 4)
        size = 4
        guard AudioFileReadBytes(file, false, Int64(next), &size, &header) == noErr, size == 4,
              header[0] == 0xff, header[1] & 0xe6 == 0xe2,
              header[1] & 0xfe == buffer[1] & 0xfe, header[2] & 0x0c == buffer[2] & 0x0c else { return }
        // The next packet may have a different bitrate or padding bit.
        let version = (header[1] >> 3) & 3
        let index = Int(header[2] >> 4)
        guard version != 1, (1...14).contains(index) else { return }
        let kbps = version == 3
            ? [0,32,40,48,56,64,80,96,112,128,160,192,224,256,320][index]
            : [0,8,16,24,32,40,48,56,64,80,96,112,128,144,160][index]
        let frameBytes = (version == 3 ? 144000 : 72000) * kbps / Int(rate) + Int((header[2] >> 1) & 1)
        guard bytes - next >= UInt64(frameBytes) else { throw Failure.incomplete }
    }

    /// Check the source before mixing or converting it to another sample rate.
    static func verify(_ url: URL, declared: DeclaredAudio?, file: AVAudioFile) throws {
        let length = file.length
        let rate = file.processingFormat.sampleRate
        guard length > 0 else { throw Failure.empty }
        guard length <= Int64(UInt32.max), (8000...96000).contains(rate) else { throw Failure.unsupported }
        let source = file.fileFormat.streamDescription.pointee
        if case .mpeg4(let media) = declared {
            try checkPacketTail(url, source:source, frames:length, rate:rate, media:media)
        } else if source.mFormatID == kAudioFormatLinearPCM {
            if case .wav(let bytes, let frames) = declared {
                guard source.mBytesPerFrame > 0,
                      frames == 0 || frames == UInt64(length),
                      UInt64(source.mBytesPerFrame) * UInt64(length) == bytes else { throw Failure.incomplete }
            } else {
                if case .aiff(let bytes, let frames) = declared {
                    guard frames == UInt64(length), source.mBytesPerFrame > 0,
                          bytes == UInt64(source.mBytesPerFrame) * frames else { throw Failure.incomplete }
                }
                try checkPacketTail(url, source: source, frames: length, rate: rate)
            }
        } else if source.mFormatID == kAudioFormatMPEGLayer3 {
            try checkPacketTail(url, source: source, frames: length, rate: rate)
        }
    }
}
