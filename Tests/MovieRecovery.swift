import Foundation
import Darwin

// Called only from the three private test executables. A second process ends
// inside the real renderer/save callback, without running Swift cleanup.
enum MovieRecovery {
    static var child:Bool {CommandLine.arguments.last == "--interrupt-movie"}
    static func breakCopy(_ preview:URL,_ stage:URL) throws -> Void {
        let bytes=try Data(contentsOf:preview)
        precondition(bytes.count>128)
        try bytes.prefix(128).write(to:stage,options:.withoutOverwriting)
        _exit(59)
    }

    static func verify(_ workspace:PrivateWorkspace,root:URL,filename:String,final:URL,jobs:Int) throws {
        let fm=FileManager.default
        guard root.resolvingSymlinksInPath().path==fm.temporaryDirectory.resolvingSymlinksInPath().path,
              !workspace.occupied else {throw PrivateWorkspace.Unavailable()}
        let live=try workspace.begin()
        let kept=live.appendingPathComponent(filename)
        let data=Data("Other open session".utf8)
        try data.write(to:kept,options:.withoutOverwriting)
        let child=Process()
        child.executableURL=Bundle.main.executableURL!
        child.arguments=[root.path,"--interrupt-movie"]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationReason == .exit && child.terminationStatus==59)
        let entries=try fm.contentsOfDirectory(at:workspace.root,includingPropertiesForKeys:nil)
        let abandoned=entries.filter{$0.lastPathComponent != live.lastPathComponent}
        precondition(abandoned.count==jobs)
        let sizes=try abandoned.map {try $0.appendingPathComponent(filename).resourceValues(forKeys:[.fileSizeKey]).fileSize!}
        precondition(sizes.max()!>128 && (jobs==1 || sizes.min()==128))
        precondition(!fm.fileExists(atPath:final.path))
        workspace.recover()
        let retained=try Data(contentsOf:kept)
        let left=try fm.contentsOfDirectory(atPath:workspace.root.path)
        precondition(retained==data && left==[live.lastPathComponent] && !fm.fileExists(atPath:final.path))
        workspace.finish(live)
        precondition(!workspace.occupied)
        print("PASS forced exit with",jobs,"abandoned movie jobs, removed",sizes.reduce(0,+),"bytes. No publication and another session survived.")

        // Both finish and next-launch recovery must refuse unfamiliar content.
        // Restrict these intentionally nonconforming cases to a disposable root.
        let isolated=root.appendingPathComponent("isolation")
        try fm.createDirectory(at:isolated,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:isolated)}
        let store=PrivateWorkspace(.photomotion,temporary:isolated)
        let other=isolated.appendingPathComponent("Other")
        try data.write(to:other)
        let alien=try store.begin()
        let touch=alien.appendingPathComponent("unrelated.txt")
        try data.write(to:touch)
        store.finish(alien)
        let linked=try store.begin()
        let symlink=linked.appendingPathComponent("Loop.mp4")
        try fm.createSymbolicLink(at:symlink,withDestinationURL:other)
        store.finish(linked)
        let foreign=store.root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:foreign,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let independent=foreign.appendingPathComponent("Loop.mp4")
        try data.write(to:independent)
        store.finish(foreign)
        store.recover()
        let target=try fm.destinationOfSymbolicLink(atPath:symlink.path)
        let copies=try [other,touch,independent].map{try Data(contentsOf:$0)}
        precondition(target==other.path && copies.allSatisfy{$0==data})
        print("PASS unknown files, links, unmarked directories and unowned discard retained")
    }
}
