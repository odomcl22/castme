import Foundation
import Darwin

// Private editing jobs hold a nonblocking file lock until the caller releases
// the preview or finishes an export. Each app owns a distinct namespace.
// Keep every source and final destination outside the recovery directory.
final class PrivateWorkspace: @unchecked Sendable {
    enum Application: String, CaseIterable {
        case cleanMicTracks, castme, captionpop, photomotion, stemlab, retake
        case soundsketchPreview, soundsketchExport
        case narrator, captionText = "captionpop-text", humstudio, podcastpocket

        var documents: Bool {
            switch self {
            case .narrator, .captionText, .humstudio, .podcastpocket: return true
            default: return false
            }
        }

        var privateFiles: Bool {
            documents || self == .cleanMicTracks || self == .stemlab || self == .soundsketchPreview || self == .soundsketchExport
        }

        // Preserve the original namespaces and locks across upgrades.
        var layout: (folder:String, marker:String) {
            switch self {
            case .retake: return ("retake.previews", ".retake-preview-v1")
            case .soundsketchPreview: return ("soundsketch.previews", ".playing")
            case .soundsketchExport: return ("soundsketch.exports", ".writing-v1")
            case .cleanMicTracks: return ("cleanmic.tracks", ".separation-v1")
            case .stemlab: return ("stemlab.mixes", ".mix-job-v1")
            case .castme, .captionpop, .photomotion: return (rawValue + ".movies", ".movie-job-v1")
            case .narrator, .captionText, .humstudio, .podcastpocket: return (rawValue + ".documents", ".document-job-v1")
            }
        }

        var files: Set<String> {
            switch self {
            case .castme: return ["mix.caf", "Dialogue.mp4", "Dialogue.srt", "Project.castme", ".ready"]
            case .captionpop: return ["Pictures.mov", "Finished.mov"]
            case .photomotion: return ["Loop.mp4"]
            case .cleanMicTracks: return ["vocals.wav", "drums.wav", "bass.wav", "other.wav", "backing.wav",
                "lead.wav", "harmonies.wav", "singer A.wav", "singer B.wav", "backing vocals.wav", "kick.wav", "snare.wav", "cymbals.wav", "piano.wav"]
            case .stemlab: return ["Mix.wav"]
            case .retake: return ["Retake.mov","edited.wav"]
            case .soundsketchPreview: return ["preview.wav"]
            case .soundsketchExport: return ["Cue.wav"]
            case .narrator, .captionText, .humstudio, .podcastpocket: return ["Document.tmp"]
            }
        }
    }

    struct Unavailable: LocalizedError {
        let errorDescription: String? = "Couldn’t prepare private temporary storage. Check free space and choose a writable local folder."
    }

    private let app: Application
    let root: URL
    private let marker: String
    private let lock = NSLock()
    private var live = [String:Job]()

    // A Finder copy can include every name, mode and byte of a job. Do not
    // recover a duplicate just because its copied marker has no active lock.
    // The original folder can still be renamed within the recovery root.
    private static func identity(_ directory:Int32, _ lease:Int32) throws -> Data {
        var folder = stat(), marker = stat()
        guard fstat(directory,&folder) == 0, fstat(lease,&marker) == 0,
              folder.st_dev == marker.st_dev else {throw Unavailable()}
        return Data("job-2/\(folder.st_ino)/\(marker.st_ino)".utf8)
    }

    private static func recognized(_ directory:Int32, _ lease:Int32, _ size:off_t, legacy:Bool = false) -> Bool {
        if size == 0 {return legacy}
        guard let expected = try? identity(directory,lease), size == expected.count else {return false}
        var stored = [UInt8](repeating:0,count:expected.count)
        return pread(lease,&stored,expected.count,0) == expected.count && expected.elementsEqual(stored)
    }

    // A marker locks out recovery. It cannot by itself prove that a path
    // still points to the directory originally returned to the encoder.
    fileprivate final class Job: @unchecked Sendable {
        let folder: URL
        let marker: String
        let directory: FileHandle
        let lease: FileHandle
        let lock = NSLock()
        var active = true
        var files: [String:FileHandle] = [:]
        var fd: Int32 { directory.fileDescriptor }

        init(_ folder:URL, _ marker:String) throws {
            self.folder = folder
            self.marker = marker
            let fd = Darwin.open(folder.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {throw Unavailable()}
            directory = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            let key = openat(fd,marker,O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW,0o600)
            guard key >= 0 else {throw Unavailable()}
            lease = FileHandle(fileDescriptor:key,closeOnDealloc:true)
            try lease.write(contentsOf:PrivateWorkspace.identity(fd,key))
            try validate()
        }

        // Called under lock except during initialization.
        func validate() throws {
            var held = stat(), path = stat(), key = stat(), mark = stat()
            guard active, fstat(fd,&held) == 0, lstat(folder.path,&path) == 0,
                  held.st_dev == path.st_dev, held.st_ino == path.st_ino,
                  held.st_uid == geteuid(), held.st_mode & S_IFMT == S_IFDIR,
                  held.st_mode & 0o077 == 0,
                  fstat(lease.fileDescriptor,&key) == 0,
                  fstatat(fd,marker,&mark,AT_SYMLINK_NOFOLLOW) == 0,
                  mark.st_dev == key.st_dev, mark.st_ino == key.st_ino,
                  mark.st_uid == geteuid(), mark.st_mode & S_IFMT == S_IFREG,
                  mark.st_mode & 0o077 == 0, mark.st_nlink == 1,
                  PrivateWorkspace.recognized(fd,lease.fileDescriptor,mark.st_size) else {throw Unavailable()}
        }

        func matches(_ name:String, _ file:FileHandle) -> Bool {
            var held = stat(), item = stat()
            return fstat(file.fileDescriptor,&held) == 0 &&
                fstatat(fd,name,&item,AT_SYMLINK_NOFOLLOW) == 0 &&
                held.st_dev == item.st_dev && held.st_ino == item.st_ino &&
                item.st_mode & S_IFMT == S_IFREG && item.st_uid == geteuid() && item.st_nlink == 1
        }
    }

    /// Keep the inode open even while a writer is adding frames. Timing and
    /// content checks still belong to the encoder. Never reopen by path at
    /// publication or use a ticket after its job has been released.
    struct Ticket: Sendable {
        fileprivate let job: Job
        fileprivate let name: String
        fileprivate let file: FileHandle

        private func withOriginal<T>(_ operation: () throws -> T) throws -> T {
            try job.lock.withLock {
                try job.validate()
                guard job.files[name] === file, job.matches(name,file) else {throw Unavailable()}
                return try operation()
            }
        }

        func check() throws {try withOriginal {}}

        // AVAudioFile chooses permissions when opening the encoder. Tighten
        // them on the held file before the first audio frame is written.
        func makePrivate() throws {
            try withOriginal {
                guard fchmod(file.fileDescriptor,0o600) == 0 else {throw Unavailable()}
            }
        }

        func publish(to destination: ExportDestination) throws {
            try withOriginal {try destination.publish(from:job.fd,path:name)}
        }

        func remove() throws {
            try withOriginal {
                guard unlinkat(job.fd,name,0) == 0 else {throw Unavailable()}
            }
        }
    }

    private func job(_ directory:URL) throws -> Job {
        guard directory.isFileURL, let job = lock.withLock({live[directory.path]}) else {throw Unavailable()}
        return job
    }

    func check(_ directory:URL) throws {
        let job = try job(directory)
        try job.lock.withLock {try job.validate()}
    }

    func pin(_ file:URL) throws -> Ticket {
        let name = file.lastPathComponent
        guard app.files.contains(name), !file.hasDirectoryPath else {throw Unavailable()}
        let job = try job(file.deletingLastPathComponent())
        return try job.lock.withLock {
            try job.validate()
            let handle: FileHandle
            if let held = job.files[name] {
                handle = held
            } else {
                let fd = openat(job.fd,name,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else {throw Unavailable()}
                handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            }
            guard job.matches(name,handle) else {throw Unavailable()}
            job.files[name] = handle
            return Ticket(job:job,name:name,file:handle)
        }
    }

    init(_ app: Application, temporary: URL = FileManager.default.temporaryDirectory) {
        self.app = app
        marker = app.layout.marker
        root = temporary.appendingPathComponent("dev.chrisoffline." + app.layout.folder, isDirectory:true)
    }

    private func privateDirectory(_ url: URL) -> Bool {
        var item = stat()
        return lstat(url.path,&item) == 0 && item.st_uid == geteuid() &&
            item.st_mode & S_IFMT == S_IFDIR && item.st_mode & 0o077 == 0
    }

    // A marker is installed and locked atomically before any files are written.
    // An interrupted mkdir with no marker can never hold a staged file.
    func begin(for destination: URL? = nil) throws -> URL {
        let fm = FileManager.default
        guard mkdir(root.path,0o700) == 0 || errno == EEXIST, privateDirectory(root) else {
            throw Unavailable()
        }
        var parent = root
        if let destination {
            guard destination.isFileURL else {throw Unavailable()}
            let folder = destination.deletingLastPathComponent()
            var sourceInfo = stat(), targetInfo = stat()
            guard stat(root.path,&sourceInfo)==0 else {throw Unavailable()}
            if stat(folder.path,&targetInfo)==0 && targetInfo.st_dev != sourceInfo.st_dev {
                // Exclusive rename must stay on the destination volume. Never
                // crawl external storage at launch. The OS owns this location.
                parent = try fm.url(for:.itemReplacementDirectory,in:.userDomainMask,
                                    appropriateFor:folder,create:true)
                try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:parent.path)
            }
        }
        let directory = parent == root ? root.appendingPathComponent(UUID().uuidString,isDirectory:true) : parent
        if parent == root && mkdir(directory.path,0o700) != 0 {throw Unavailable()}
        guard privateDirectory(directory) else {throw Unavailable()}
        let job = try Job(directory,marker)
        lock.withLock {live[directory.path] = job}
        return directory
    }

    // A random path passed to discard, including a previous export in a
    // similarly named directory, conveys no authority to remove it.
    func finish(_ directory: URL) {
        guard let job = lock.withLock({live.removeValue(forKey:directory.path)}) else {return}
        job.lock.withLock {
            defer {
                job.active = false
                job.files.removeAll()
                try? job.lease.close()
                try? job.directory.close()
            }
            guard (try? job.validate()) != nil else {return}
            // Leave an unexpected replacement alone, including when the
            // next process looks for abandoned jobs under this name.
            for (name,file) in job.files where !job.matches(name,file) {
                var info = stat()
                if fstatat(job.fd,name,&info,AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT {continue}
                unlinkat(job.fd,marker,0)
                return
            }
            clear(directory,fd:job.fd,locked:job.lease.fileDescriptor)
        }
    }

    func recover() {
        guard privateDirectory(root),
              let entries = try? FileManager.default.contentsOfDirectory(atPath:root.path) else {return}
        for name in entries where UUID(uuidString:name)?.uuidString == name {
            let folder = root.appendingPathComponent(name,isDirectory:true)
            guard privateDirectory(folder) else {continue}
            let fd = Darwin.open(folder.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {continue}
            defer {Darwin.close(fd)}
            let lease = openat(fd,marker,O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_EXLOCK | O_CLOEXEC)
            guard lease >= 0 else {continue}
            defer {Darwin.close(lease)}
            clear(folder,fd:fd,locked:lease)
        }
    }

    private func clear(_ folder: URL, fd: Int32, locked: Int32) {
        func current() -> Bool {
            var named = stat(), opened = stat()
            return lstat(folder.path,&named) == 0 && fstat(fd,&opened) == 0 &&
                named.st_dev == opened.st_dev && named.st_ino == opened.st_ino &&
                opened.st_uid == geteuid() && opened.st_mode & S_IFMT == S_IFDIR &&
                opened.st_mode & 0o077 == 0
        }
        var mark = stat(), held = stat()
        guard current(), fstat(locked,&held)==0, fstatat(fd,marker,&mark,AT_SYMLINK_NOFOLLOW)==0,
              mark.st_dev == held.st_dev, mark.st_ino == held.st_ino, mark.st_uid == geteuid(),
              mark.st_mode & S_IFMT == S_IFREG, mark.st_mode & 0o077 == 0,
              mark.st_nlink == 1, Self.recognized(fd,locked,mark.st_size,legacy:true),
              let names = try? FileManager.default.contentsOfDirectory(atPath:folder.path) else {return}
        let items = names.filter {$0 != marker}
        for name in items {
            var file = stat()
            guard app.files.contains(name), fstatat(fd,name,&file,AT_SYMLINK_NOFOLLOW)==0,
                  file.st_uid == geteuid(), file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
                  !app.privateFiles || file.st_mode & 0o077 == 0 else {return}
        }
        guard current() else {return}
        for name in items {
            if unlinkat(fd,name,0) != 0 && errno != ENOENT {return}
        }
        if unlinkat(fd,marker,0)==0 && current() {rmdir(folder.path)}
    }

    // The test harness also inspects disk state after termination. Empty
    // app-owned parent directories are expected to survive between jobs.
    var occupied: Bool {
        let names = try? FileManager.default.contentsOfDirectory(atPath:root.path)
        return !(names ?? []).isEmpty
    }
}
