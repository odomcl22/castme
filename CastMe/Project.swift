import Foundation
import CryptoKit
import Accelerate
import Darwin

/// A project is a self-contained local snapshot. Source URLs are never serialized.
/// Apple silicon and Intel Macs both store Float32 samples little endian.
enum Project {
    struct Opened: Sendable {
        var scene: Scene
        var selection: Int
        var missing: [Int] { scene.cues.indices.filter { scene.cues[$0].missingName != nil } }
    }

    private struct Manifest: Codable {
        let version: Int
        let peach: String
        let sky: String
        let selection: Int
        let lines: [Line]
        // Older v1 projects always rendered captions into the picture.
        let drawCaptions: Bool?
        // Build 30. Earlier builds ignore these and still open the project.
        let story: String?
        let peachVoice: String?
        let skyVoice: String?
        // Build 31. Earlier builds play these projects without the timing.
        let blend: Bool?
        // Build 32. Earlier builds keep the takes and ignore these.
        let mood: String?
        let pace: String?
        let womanPlays: String?
    }
    private struct Line: Codable {
        let actor: String
        let voice: String
        let caption: String
        let filename: String?
        let count: Int
        let digest: Data?
        let spokenVoice: String?
        let spokenWords: String?
        let pause: Int?
        let performedWords: String?
        let opening: String?
        let closing: String?
    }

    private static let magic=Data("CASTME01".utf8)
    private static let headerSize=8+4+32
    private static let manifestLimit=64*1024
    private static let limit=headerSize + manifestLimit + Scene.limit * Dialogue.limit * MemoryLayout<Float>.size
    private static let broken=StageFailure("The project header or script is damaged or unsupported. Your current script hasn’t changed.")
    private static let collision=StageFailure("That name is already in use. Save the project under a new name.")
    private static let unreadable=StageFailure("Choose a local .castme project file.")
    private static let invalid=StageFailure("Check your speaker names, captions and audio lengths before saving.")

    private static func allowedName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count<=1024 && !name.contains("/") && name != "." && name != ".." &&
          name.rangeOfCharacter(from:.controlCharacters)==nil
    }
    private static func valid(_ model: Manifest) -> Bool {
        (2...Scene.limit).contains(model.lines.count) && model.lines.indices.contains(model.selection) &&
        model.peach.count<=18 && model.sky.count<=18 &&
        (model.story.map {$0.count<=Story.limit && $0.utf8.count<=Story.byteLimit} ?? true) &&
        model.lines.allSatisfy { line in
            guard Actor(rawValue:line.actor) != nil, Voice(rawValue:line.voice) != nil,
                  line.caption.count<=100, line.filename.map(allowedName) ?? true,
                  line.pause.map(Cue.pauses.contains) ?? true else { return false }
            if line.count==0 {return line.digest==nil}
            return line.filename != nil && line.digest?.count==32 && (1...Dialogue.limit).contains(line.count)
        }
    }

    // Zero times any finite sample is zero. NaN and infinity survive the sum.
    // Recovery repeats this while someone types, so it has to be quick.
    static func finite(_ samples: [Float]) -> Bool {
        vDSP.sum(vDSP.multiply(0,samples)).isFinite
    }
    static func encode(_ scene: Scene, selection: Int) throws -> Data {
        guard (2...Scene.limit).contains(scene.cues.count) else { throw invalid }
        var payload=Data()
        let records=try scene.cues.map { cue -> Line in
            try Task.checkCancellation()
            var hash: Data?
            var count=0
            var label=cue.missingName
            if let take=cue.recording {
                count=take.samples.count
                guard (1...Dialogue.limit).contains(count),finite(take.samples) else {throw invalid}
                let bytes=take.samples.withUnsafeBytes { Data($0) }
                hash=Data(SHA256.hash(data:bytes))
                label=allowedName(take.filename) ? take.filename : "Audio take"
                payload.append(bytes)
            }
            return Line(actor:cue.actor.rawValue,voice:cue.voice.rawValue,caption:cue.caption,
                        filename:label,count:count,digest:hash,
                        spokenVoice:cue.recording?.spoken?.voice.rawValue,spokenWords:cue.recording?.spoken?.words,pause:cue.pause,
                        performedWords:cue.recording?.performed,opening:cue.opening?.rawValue,closing:cue.closing?.rawValue)
        }
        let metadata=Manifest(version:1,peach:scene.peach,sky:scene.sky,selection:selection,lines:records,drawCaptions:scene.drawCaptions,
                              story:scene.story.isEmpty ? nil : scene.story,
                              peachVoice:scene.peachVoice.rawValue,skyVoice:scene.skyVoice.rawValue,blend:scene.blend ? true : nil,
                              mood:scene.mood == .warm ? nil : scene.mood.rawValue,pace:scene.pace == .natural ? nil : scene.pace.rawValue,
                              womanPlays:scene.womanPlays == .peach ? nil : scene.womanPlays.rawValue)
        guard valid(metadata) else {throw invalid}
        let encoder=JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json=try encoder.encode(metadata)
        guard json.count<=manifestLimit else {throw invalid}
        var result=magic
        var length=UInt32(json.count).bigEndian
        withUnsafeBytes(of:&length){result.append(contentsOf:$0)}
        result.append(contentsOf:SHA256.hash(data:json))
        result.append(json)
        result.append(payload)
        return result
    }

    /// Save a verified project in a private folder on the destination volume. The exclusive final rename refuses both
    /// ordinary files and links, even if created after the save panel closed.
    static func save(_ scene:Scene, selection:Int, to url:URL) throws {
        guard url.isFileURL,url.pathExtension.lowercased()=="castme" else {throw unreadable}
        try save(scene,selection:selection,to:ExportDestination(url))
    }

    static func save(_ scene:Scene, selection:Int, to location:ExportDestination,
                     afterStaging:(URL)throws->Void = { _ in }) throws {
        let url=location.url
        guard url.pathExtension.lowercased()=="castme" else {throw unreadable}
        try location.check()
        let bytes=try encode(scene,selection:selection)
        try location.check()
        let job=try Movie.workspace.begin(for:url)
        defer {Movie.workspace.finish(job)}
        let temp=job.appendingPathComponent("Project.castme")
        try Movie.workspace.check(job)
        let fd=Darwin.open(temp.path,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw StageFailure("Choose a writable folder with enough free space.")}
        let writer=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        let ticket=try Movie.workspace.pin(temp)
        try writer.write(contentsOf:bytes)
        try writer.synchronize()
        try writer.close()
        try afterStaging(temp)
        try Task.checkCancellation()
        try ticket.check()
        guard try Data(contentsOf:temp,options:.mappedIfSafe)==bytes else {
            throw StageFailure("Couldn’t verify the new project. Try saving a new copy.")
        }
        try Task.checkCancellation()
        do {try ticket.publish(to:location)}
        catch ExportDestination.Failure.occupied {throw collision}
    }

    static func open(_ url:URL) throws -> Opened {
        guard url.isFileURL,url.pathExtension.lowercased()=="castme" else {throw unreadable}
        let scoped=url.startAccessingSecurityScopedResource()
        defer {if scoped {url.stopAccessingSecurityScopedResource()}}
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else {throw unreadable}
        let reader=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? reader.close()}
        var info=stat()
        guard fstat(fd,&info)==0,(info.st_mode & S_IFMT)==S_IFREG,
              info.st_size>=headerSize,info.st_size<=limit else {throw broken}
        var file=Data()
        while let chunk=try reader.read(upToCount:256*1024),!chunk.isEmpty {
            try Task.checkCancellation()
            guard file.count+chunk.count<=limit else {throw broken}
            file.append(chunk)
        }
        guard file.count==info.st_size,file.prefix(magic.count)==magic else {throw broken}
        let length=file[8..<12].reduce(0){$0*256+Int($1)}
        var offset=headerSize+length
        guard length>0,length<=manifestLimit,offset<=file.count else {throw broken}
        let json=file.subdata(in:headerSize..<offset)
        guard Data(SHA256.hash(data:json))==file[12..<headerSize],
              let metadata=try? JSONDecoder().decode(Manifest.self,from:json),
              metadata.version==1,valid(metadata) else {throw broken}
        var cues:[Cue]=[]
        for record in metadata.lines {
            try Task.checkCancellation()
            guard let actor=Actor(rawValue:record.actor),let voice=Voice(rawValue:record.voice) else {throw broken}
            var cue=Cue(actor:actor,caption:record.caption,voice:voice,missingName:record.filename,pause:record.pause,
                        opening:record.opening.flatMap(Act.init),closing:record.closing.flatMap(Act.init))
            let end=offset+record.count*MemoryLayout<Float>.size
            if let name=record.filename,let hash=record.digest,end<=file.count {
                let bytes=file[offset..<end]
                if Data(SHA256.hash(data:bytes))==hash {
                    var values=[Float](repeating:0,count:record.count)
                    _=values.withUnsafeMutableBytes { bytes.copyBytes(to:$0) }
                    if finite(values) {
                        cue.recording=Recording(filename:name,samples:values)
                        if let voice=record.spokenVoice.flatMap(LocalVoice.init),let words=record.spokenWords {
                            cue.recording?.spoken=Recording.Spoken(voice:voice,words:words)
                        }
                        cue.recording?.performed=record.performedWords
                        cue.missingName=nil
                    }
                }
            }
            cues.append(cue)
            offset=end
        }
        guard file.count<=offset else {throw broken}
        var scene=Scene(peach:metadata.peach,sky:metadata.sky,cues:cues,drawCaptions:metadata.drawCaptions ?? true)
        scene.story=metadata.story ?? ""
        scene.blend=metadata.blend ?? false
        scene.mood=metadata.mood.flatMap(Performance.Mood.init) ?? .warm
        scene.pace=metadata.pace.flatMap(Performance.Pace.init) ?? .natural
        scene.womanPlays=metadata.womanPlays.flatMap(Actor.init) ?? .peach
        // A voice from a later build falls back to the usual pair.
        if let peach=metadata.peachVoice.flatMap(LocalVoice.init),let sky=metadata.skyVoice.flatMap(LocalVoice.init),peach != sky {
            scene.cast(peach,for:.peach)
            scene.cast(sky,for:.sky)
        }
        return Opened(scene:scene,selection:metadata.selection)
    }
}

/// Unsaved work, kept only for the next launch after a crash, forced quit or
/// power loss. Copies use the checksummed project format and hold original
/// recordings, so only this account can read them and backups skip them.
/// One running CastMe owns the folder. Its lock ends with the process.
final class RecoveryStore: @unchecked Sendable {
    enum Failure: LocalizedError {
        case busy, unavailable
        var errorDescription: String? {
            self == .busy ? "Another CastMe is open." : "Couldn’t write to this Mac. Check its free space."
        }
    }
    struct Copy: Sendable {
        let id: UUID
        let url: URL
        let saved: Date
    }

    static func home() throws -> URL {
        try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("dev.chrisoffline.castme.recovery",isDirectory:true)
    }

    let root: URL
    private let fd: Int32
    private let lease: Int32
    // Guards the values below, and every rename or removal of a copy.
    private let lock=NSLock()
    private var current=UUID()
    private var edition=0
    private var staged=Set<String>()

    init(_ root:URL) throws {
        self.root=root
        guard mkdir(root.path,0o700)==0 || errno==EEXIST else {throw Failure.unavailable}
        let folder=Darwin.open(root.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard folder>=0 else {throw Failure.unavailable}
        var info=stat()
        guard fstat(folder,&info)==0,info.st_uid==geteuid(),fchmod(folder,0o700)==0 else {
            Darwin.close(folder)
            throw Failure.unavailable
        }
        let key=openat(folder,".lock",O_RDWR|O_CREAT|O_EXLOCK|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard key>=0 else {
            let reason=errno
            Darwin.close(folder)
            throw reason==EWOULDBLOCK ? Failure.busy : Failure.unavailable
        }
        fd=folder
        lease=key
        var place=root
        var values=URLResourceValues()
        values.isExcludedFromBackup=true
        try? place.setResourceValues(values)
        // An interrupted write never became a copy.
        for name in names(".partial") {unlinkat(fd,name,0)}
    }
    deinit {
        Darwin.close(lease)
        Darwin.close(fd)
    }

    private static func filename(_ id:UUID) -> String {id.uuidString+".castme"}
    // Only plain files that this class could have made. Leave others alone.
    private func names(_ suffix:String) -> [String] {
        let all=(try? FileManager.default.contentsOfDirectory(atPath:root.path)) ?? []
        return all.filter { name in
            guard name.hasSuffix(suffix) else {return false}
            let stem=String(name.dropLast(suffix.count))
            var info=stat()
            return UUID(uuidString:stem)?.uuidString==stem && fstatat(fd,name,&info,AT_SYMLINK_NOFOLLOW)==0 &&
                info.st_uid==geteuid() && info.st_mode & S_IFMT==S_IFREG && info.st_nlink==1
        }
    }
    /// False after the folder is moved, replaced or removed.
    var attached: Bool {
        var held=stat(), named=stat()
        return fstat(fd,&held)==0 && lstat(root.path,&named)==0 &&
            held.st_dev==named.st_dev && held.st_ino==named.st_ino
    }

    /// Copies left by earlier sessions, newest first.
    func waiting() -> [Copy] {
        let mine=lock.withLock {Self.filename(current)}
        return names(".castme").filter {$0 != mine}.compactMap { name -> Copy? in
            var info=stat()
            guard let id=UUID(uuidString:String(name.dropLast(7))),
                  fstatat(fd,name,&info,AT_SYMLINK_NOFOLLOW)==0 else {return nil}
            let date=Date(timeIntervalSince1970:Double(info.st_mtimespec.tv_sec)+Double(info.st_mtimespec.tv_nsec)/1e9)
            return Copy(id:id,url:root.appendingPathComponent(name),saved:date)
        }.sorted {$0.saved>$1.saved}
    }

    /// Continue a restored script in its existing copy, so it is never
    /// without one.
    func adopt(_ copy:Copy) {lock.withLock {current=copy.id}}

    func delete(_ copy:Copy) throws {
        guard unlinkat(fd,Self.filename(copy.id),0)==0 || errno==ENOENT else {throw Failure.unavailable}
        fsync(fd)
    }

    /// Identifies the script being written. Clearing it retires late writes.
    var ticket: Int {lock.withLock {edition}}

    /// Replace this session's copy in one step. An interruption leaves the
    /// previous copy complete. Returns false if the script was cleared.
    @discardableResult
    func write(_ scene:Scene,selection:Int,ticket:Int,beforePublishing:()->Void={}) throws -> Bool {
        let bytes=try Project.encode(scene,selection:selection)
        guard attached else {throw Failure.unavailable}
        let temp=UUID().uuidString+".partial"
        let opened=try lock.withLock { () throws -> Int32? in
            guard edition==ticket else {return nil}
            let file=openat(fd,temp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard file>=0 else {throw Failure.unavailable}
            staged.insert(temp)
            return file
        }
        guard let file=opened else {return false}
        defer {
            Darwin.close(file)
            lock.withLock {if staged.remove(temp) != nil {unlinkat(fd,temp,0)}}
        }
        try bytes.withUnsafeBytes { data in
            var offset=0
            while offset<data.count {
                let count=Darwin.write(file,data.baseAddress!+offset,min(data.count-offset,1<<20))
                if count<0 && errno==EINTR {continue}
                guard count>0 else {throw Failure.unavailable}
                offset+=count
            }
        }
        // Reach the disk before the rename, so power loss can't expose an
        // empty file under the final name.
        guard fcntl(file,F_FULLFSYNC)==0 || fsync(file)==0 else {throw Failure.unavailable}
        beforePublishing()
        let published=try lock.withLock { () throws -> Bool in
            guard edition==ticket else {return false}
            guard renameat(fd,temp,fd,Self.filename(current))==0 else {throw Failure.unavailable}
            staged.remove(temp)
            return true
        }
        if published {fsync(fd)}
        return published
    }

    /// The script was saved or discarded. Also remove a copy still being
    /// written, because the app may end before its writer does.
    func clear() throws {
        try lock.withLock {
            edition+=1
            for name in staged {unlinkat(fd,name,0)}
            staged.removeAll()
            if unlinkat(fd,Self.filename(current),0)==0 {fsync(fd)}
            else if errno != ENOENT {throw Failure.unavailable}
        }
    }
}
