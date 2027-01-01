import SwiftUI
import AVKit
import UniformTypeIdentifiers
import Darwin

extension Scene {
    // The movie pads each take to whole frames. Rounded SRT milliseconds
    // and the unpadded audio lengths can both point at the wrong speaker.
    func movieLine(at time:CMTime) -> Int? {
        guard time.isNumeric,time.epoch==0,time.value>=0,ready else {return nil}
        let clock=CMTimeConvertScale(time,timescale:CMTimeScale(Dialogue.fps),method:.roundTowardNegativeInfinity)
        guard clock.isNumeric,clock.value>=0 else {return nil}
        var end:Int64=0
        for (index,count) in frames.enumerated() {
            end+=Int64(count)
            if clock.value<end {return index}
        }
        // At the natural end AVKit keeps the last picture on screen.
        // The checked audio track may extend less than one video frame.
        return clock.value==end ? cues.indices.last:nil
    }

    // Back returns to the first picture of this line. Already there?
    // Step back one line, even if the player reports a fractional frame.
    func movieCut(at time:CMTime,forward:Bool) -> (line:Int,time:CMTime)? {
        guard let current=movieLine(at:time) else {return nil}
        let spans=frames
        let scale=CMTimeScale(Dialogue.fps)
        let frame=CMTimeConvertScale(time,timescale:scale,method:.roundTowardNegativeInfinity).value
        let atStart=frame==Int64(spans.prefix(current).reduce(0,+))
        let line=forward ? current+1 : current-(atStart ? 1:0)
        guard spans.indices.contains(line) else {return nil}
        return (line,CMTime(value:Int64(spans.prefix(line).reduce(0,+)),timescale:scale))
    }

    // Follow the selected script role, even when the player is on the
    // other speaker. Identical names and character effects are allowed.
    func movieTurn(at time:CMTime,forward:Bool,selected:Int) -> (line:Int,time:CMTime)? {
        guard cues.indices.contains(selected),let current=movieLine(at:time) else {return nil}
        let actor=cues[selected].actor
        // Visit each line once, wrapping at either end. A solo turn
        // returns to its own first picture from anywhere in the movie.
        for step in 1...cues.count {
            let line=(current+(forward ? step : -step)+cues.count)%cues.count
            guard cues[line].actor==actor else {continue}
            let start=frames.prefix(line).reduce(0,+)
            return (line,CMTime(value:Int64(start),timescale:CMTimeScale(Dialogue.fps)))
        }
        return nil
    }
}

// Snapshot the selection before yielding to a worker. A file at the same
// path can be a different recording or a different, perfectly valid project.
private struct SelectedInput: Sendable {
    let url:URL
    private let device:dev_t, inode:ino_t, bytes:off_t
    private let modified:Int, modifiedNS:Int, changed:Int, changedNS:Int

    private static func inspect(_ url:URL) throws -> stat {
        let scoped=url.startAccessingSecurityScopedResource()
        defer {if scoped {url.stopAccessingSecurityScopedResource()}}
        var info=stat()
        guard url.isFileURL, !url.path.utf8.contains(0), lstat(url.path,&info)==0,
              info.st_mode & S_IFMT == S_IFREG else {
            throw StageFailure("Choose an available local file directly instead of a link.")
        }
        return info
    }
    init(_ url:URL) throws {
        let info=try Self.inspect(url)
        self.url=url
        device=info.st_dev
        inode=info.st_ino
        bytes=info.st_size
        modified=info.st_mtimespec.tv_sec
        modifiedNS=info.st_mtimespec.tv_nsec
        changed=info.st_ctimespec.tv_sec
        changedNS=info.st_ctimespec.tv_nsec
    }
    func verify() throws {
        guard let now=try? Self.inspect(url), device==now.st_dev, inode==now.st_ino,
              bytes==now.st_size, modified==now.st_mtimespec.tv_sec,
              modifiedNS==now.st_mtimespec.tv_nsec, changed==now.st_ctimespec.tv_sec,
              changedNS==now.st_ctimespec.tv_nsec else {
            throw StageFailure("The selected file changed or moved. Choose it again.")
        }
    }
}

@MainActor
final class Director: ObservableObject {
    @Published var scene=Scene() {
        didSet {
            if quietly {
                // Story text and voice choices are not in the movie.
                sceneRevision += 1
                dirty=savedScene != SavedScene(scene)
                protect()
                return
            }
            if renderURL != nil || progress != nil { previewStale=true }
            retire()
            status=""
            sceneRevision += 1
            if oldValue.cues.map(\.id) != scene.cues.map(\.id) { controlsID=UUID() }
            if !arranging {
                // A new script has different IDs. For edits to an existing
                // line keep Undo, but never redo a deletion over fresh work.
                if oldValue.cues.map(\.id) != scene.cues.map(\.id) {
                    undoStack.removeAll()
                    draftCaption=nil
                }
                redoStack.removeAll()
            }
            dirty=savedScene != SavedScene(scene)
            protect()
        }
    }
    private var quietly=false
    @Published private(set) var previewStale=false
    var previewTitle:String { renderURL != nil ? "Replay" : previewStale ? "Update preview" : "Make preview" }
    var missingLines:[Int] {
        scene.cues.indices.filter {scene.cues[$0].missingName != nil}.map {$0+1}
    }
    var recoveryNotice:String? {
        let lines=missingLines
        guard !lines.isEmpty else {return nil}
        let list=lines.map(String.init).joined(separator:", ")
        return "Audio missing on " + (lines.count==1 ? "line " : "lines ") + list + ". Select a line and choose Relink."
    }
    // A new draft ends the name fields' shared AppKit editing session,
    // including undo. Line fields already use their cue UUID for this.
    @Published private(set) var scriptID=UUID()
    @Published private(set) var dirty=false
    @Published private(set) var projectName="Untitled"
    // A shortcut may still dispatch before SwiftUI replaces the previous row.
    // Retire its actions on selection, order and job boundaries, not on typing.
    private(set) var controlsID=UUID()
    func accepts(_ id:UUID) -> Bool { !busy && id==controlsID }
    struct Draft: Hashable {
        fileprivate let choice:UUID
        fileprivate let controls:UUID
        fileprivate let revision:Int
        fileprivate let line:UUID?
    }
    var draft:Draft {
        Draft(choice:choiceID,controls:controlsID,revision:sceneRevision,
              line:scene.cues.indices.contains(index) ? scene.cues[index].id : nil)
    }
    // A nested dialog can be cancelled without changing the scene, selected
    // line or project path. Retire earlier answers as each new choice begins.
    @Published private var choiceID=UUID()
    func beginChoice() -> Draft? {
        guard !busy else {return nil}
        cancelCut()
        stopListening()
        choiceID=UUID()
        return draft
    }
    func answer(_ target:Draft, then action:()->Void) {
        guard !busy, draft==target else {return}
        choiceID=UUID()
        action()
    }
    @Published private var projectTask: UUID? {didSet {stopListening(); controlsID=UUID()}}
    @Published var index=0 {didSet {if index != oldValue {stopListening(); controlsID=UUID()}}}
    @Published var player: AVPlayer? {
        willSet {
            if newValue !== player {
                cancelCut()
                playbackID=UUID()
            }
        }
    }
    private var playbackID=UUID()
    @Published private(set) var seekingCut=false
    struct MovieTarget:Hashable {
        fileprivate let draft:Draft
        fileprivate let playback:UUID
    }
    var movieTarget:MovieTarget? {
        guard !busy,player != nil,renderURL != nil,!previewStale else {return nil}
        return MovieTarget(draft:draft,playback:playbackID)
    }
    private func cancelCut() {
        guard seekingCut else {return}
        playbackID=UUID()
        seekingCut=false
        player?.currentItem?.cancelPendingSeeks()
    }
    @discardableResult func jumpCut(forward:Bool,speakerOnly:Bool=false,for target:MovieTarget) -> Bool {
        guard !seekingCut,target==movieTarget,let player else {return false}
        guard let item=player.currentItem,item.status == .readyToPlay else {
            status="Wait for playback to start, then try again."
            return false
        }
        player.pause()
        let time=player.currentTime()
        let destination=speakerOnly ? scene.movieTurn(at:time,forward:forward,selected:index)
                                    : scene.movieCut(at:time,forward:forward)
        guard let cut=destination else {
            if speakerOnly {status="Wait for playback to start, then try again."}
            else {status=forward ? "Already on the last line." : "Already at the start."}
            return false
        }
        seekingCut=true
        player.seek(to:cut.time,toleranceBefore:.zero,toleranceAfter:.zero) { [weak self,weak item] landed in
            Task { @MainActor in
                // An earlier seek may complete after Replay or even after
                // a second seek on a newly rendered version of this scene.
                guard let self,self.seekingCut,self.playbackID==target.playback else {return}
                let current=self.movieTarget==target && item != nil && self.player?.currentItem === item
                self.playbackID=UUID()
                self.seekingCut=false
                guard current,landed,let player=self.player,player.rate==0,
                      player.currentTime()==cut.time else {return}
                let start=speakerOnly ? self.scene.name(for:self.scene.cues[cut.line].actor)+" · Line" : "Jumped to line"
                self.status="\(start) \(cut.line+1) of \(self.scene.cues.count)."
            }
        }
        return true
    }
    @discardableResult func selectAtPlayhead(_ target:MovieTarget) -> Bool {
        guard !seekingCut,target==movieTarget,let player else {return false}
        guard player.currentItem?.status == .readyToPlay,
              let selected=scene.movieLine(at:player.currentTime()) else {
            status="Wait for playback to start, then select the line again."
            return false
        }
        // Sample on dispatch, even if the user scrubbed since this button
        // appeared. Selection keeps the verified movie and all saved files.
        choiceID=UUID()
        focus(selected)
        status="Selected line \(selected+1) of \(scene.cues.count)."
        return true
    }
    @Published var renderURL: URL?
    @Published var status=""
    @Published var progress: Double? {didSet {if (progress == nil) != (oldValue == nil) {stopListening(); controlsID=UUID()}}}
    @Published var importing=false {didSet {if importing != oldValue {stopListening(); controlsID=UUID()}}}
    var rendering: Task<Void,Never>?
    private var renderID: UUID?
    @Published private(set) var savedMovie: URL?
    @Published private(set) var savingMovie=false {didSet {if savingMovie != oldValue {stopListening(); controlsID=UUID()}}}
    private var saveID: UUID?
    private var movieTask: Task<Void,Never>?
    private var importingID: UUID?
    #if CASTME_TEST
    var afterInputRead:(() throws -> Void)?
    var inspectEpisodePrompt:((Draft) -> Void)?
    #endif
    var busy: Bool { progress != nil || importing || projectTask != nil || savingMovie || storyWork != nil }
    private enum LineMode { case selected, original }
    @Published private var lineMode:LineMode?
    var listening:Bool { lineMode != nil }
    var listeningOriginal:Bool { lineMode == .original }
    var listeningSelected:Bool { lineMode == .selected }
    var canCompareOriginal:Bool { canListen && scene.cues[index].voice != .natural }
    private var linePlayer:AVAudioPlayer?
    private var listenTask:Task<Void,Never>?
    #if CASTME_TEST
    var linePlayhead:TimeInterval? { linePlayer?.currentTime }
    var pendingListen:Task<Void,Never>? { listenTask }
    var beforeListenDelivery:(() async -> Void)?
    #endif
    var canListen:Bool {
        guard !busy,scene.cues.indices.contains(index) else {return false}
        let line=scene.cues[index]
        return line.recording != nil && line.missingName == nil
    }
    var listenTitle:String { listeningSelected ? "Stop line" : "Play line" }
    var originalTitle:String { listeningOriginal ? "Stop original" : "Hear original" }
    func stopListening() {
        guard listening else {return}
        listenTask?.cancel()
        listenTask=nil
        linePlayer?.stop()
        linePlayer=nil
        lineMode=nil
        choiceID=UUID()
    }
    func listen(for target:Draft) { audition(.selected,for:target) }
    func listenOriginal(for target:Draft) { audition(.original,for:target) }
    private func audition(_ mode:LineMode,for target:Draft) {
        guard target==draft,canListen, mode == .selected || canCompareOriginal else {return}
        if let active=lineMode {
            stopListening()
            if active==mode {return}
        }
        // Both choices start at the beginning of this take. Never write a
        // comparison voice into the scene or invalidate the reviewed movie.
        player?.pause()
        player=nil
        choiceID=UUID()
        let request=draft, cue=scene.cues[index]
        lineMode=mode
        #if CASTME_TEST
        let delivery=beforeListenDelivery
        #endif
        listenTask=Task { [weak self] in
            defer {
                if self?.draft==request {self?.stopListening()}
            }
            do {
                let worker=Task.detached(priority:.userInitiated) {try Dialogue.lineWAV(cue,original:mode == .original)}
                let data=try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {worker.cancel()}
                #if CASTME_TEST
                await delivery?()
                #endif
                try Task.checkCancellation()
                guard self?.draft==request, self?.canListen==true else {return}
                let audio=try AVAudioPlayer(data:data)
                self?.linePlayer=audio
                guard audio.play() else {throw Dialogue.processing}
                while audio.isPlaying {try await Task.sleep(for:.milliseconds(40))}
            } catch {
                if !Task.isCancelled,self?.draft==request {
                    self?.status="Couldn’t play this line. Check the audio output or try Original."
                }
            }
        }
    }
    var next: String {
        if !status.isEmpty { return status }
        if let recoveryNotice {return recoveryNotice}
        if let line=scene.cues.firstIndex(where:{!$0.isReady}) {
            return scene.cues[line].words.isEmpty ? "Write a caption for line \(line+1)." : "Choose a recording for line \(line+1)."
        }
        if let line=scene.cues.indices.first(where:{scene.outdated($0)}) {
            return scene.cues[line].recording?.performed != nil ?
                "Line \(line+1) changed after it was performed. Perform the scene again, or keep it." :
                "Line \(line+1) was voiced before you changed it. Choose New voice, or keep it."
        }
        if previewStale {return "Update the preview to save your changes in a movie."}
        return scene.drawCaptions ? "Ready to make your scene." : "Dialogue will stay out of the picture. Save the SRT after the MP4."
    }
    func retire(){
        stopListening()
        renderID=nil
        rendering?.cancel()
        rendering=nil
        progress=nil
        saveID=nil
        movieTask?.cancel()
        movieTask=nil
        savingMovie=false
        savedMovie=nil
        player?.pause()
        player=nil
        Movie.discard(renderURL)
        renderURL=nil
    }
    func stop(){
        importingID=nil
        projectTask=nil
        importing=false
        endStory()
        index=0
        scriptID=UUID()
        scene=Scene()
        previewStale=false
        projectName="Untitled"
        markSaved()
    }
    // Closing the only window ends the app, and drafts live in memory.
    // The prompt runs its own event loop, so a finished import may have
    // changed the script behind it. Keep that work and let the user ask again.
    enum Leaving { case stay, save, discard }
    struct LeavePrompt {
        let title:String, detail:String
        let offersSave:Bool
        @MainActor func ask() -> Leaving {
            let alert=NSAlert()
            alert.alertStyle = .warning
            alert.messageText=title
            alert.informativeText=detail
            if offersSave {alert.addButton(withTitle:"Save a copy…")}
            // AppKit assigns Escape to Cancel only, so set it here.
            alert.addButton(withTitle:"Keep working").keyEquivalent=offersSave ? "\u{1b}" : "\r"
            alert.addButton(withTitle:offersSave ? "Discard and close" : "Stop and close").hasDestructiveAction=true
            switch (alert.runModal(),offersSave) {
            case (.alertFirstButtonReturn,true): return .save
            case (.alertThirdButtonReturn,true),(.alertSecondButtonReturn,false): return .discard
            default: return .stay
            }
        }
    }
    private var askingToLeave=false
    var leavePrompt:LeavePrompt? {
        if busy {
            return LeavePrompt(title:"Stop the current job and close CastMe?",
                detail:dirty ? "This script also has unsaved changes. Keep working to finish and save a copy." :
                               "Saved projects and movies stay intact.",offersSave:false)
        }
        guard dirty else {return nil}
        return LeavePrompt(title:"Save this script before closing?",
            detail:recoveryRoot==nil ?
                "Your lines, captions and recordings are only in this session. Saved projects, movies and original files stay intact." :
                "Discarding also deletes this script’s recovery copy. Saved projects, movies and original files stay intact.",
            offersSave:true)
    }
    func mayLeave(ask:((LeavePrompt)->Leaving)?=nil,save:(()->Void)?=nil) -> Bool {
        guard !askingToLeave else {return false}
        commitCaption()
        guard let prompt=leavePrompt else {return true}
        askingToLeave=true
        defer {askingToLeave=false}
        let shown=sceneRevision, script=scriptID, choice=choiceID
        let answer=ask?(prompt) ?? prompt.ask()
        guard shown==sceneRevision,script==scriptID else {
            status="The script changed while closing. Check it, then close again."
            return false
        }
        switch answer {
        case .stay: return false
        case .discard: return true
        case .save:
            // Return to the event loop first. AppKit is waiting for an answer.
            RunLoop.main.perform { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,self.sceneRevision==shown,self.scriptID==script,self.choiceID==choice else {return}
                    if let save {save()} else {self.saveCopy()}
                }
            }
            return false
        }
    }
    // Cancel media jobs and let them remove their private files.
    func finishJobs() -> Task<Void,Never>? {
        let jobs=[rendering,movieTask,storyTask].compactMap {$0}
        stop()
        return jobs.isEmpty ? nil : Task {for job in jobs {await job.value}}
    }
    // Crash recovery starts only in the running app. While a script has
    // unsaved changes, a private copy follows it by a couple of seconds.
    // Saving, discarding or undoing back to the saved script deletes it.
    enum Protection:Equatable { case off, on, failed(String) }
    @Published private(set) var protection=Protection.off
    private var recoveryRoot:URL?
    private var recovery:RecoveryStore?
    private var protecting:Task<Void,Never>?
    var recoveryDelay=Duration.seconds(2)
    var recoveryRetry=Duration.seconds(10)
    private func clearRecovery() {
        do {try recovery?.clear()}
        catch {report(error)}
    }
    private func report(_ error:Error) {
        let next=Protection.failed(error.localizedDescription)
        if protection != next {protection=next}
    }
    func recoveryUnavailable() {report(RecoveryStore.Failure.unavailable)}
    private func openRecovery() throws -> RecoveryStore {
        if let recovery,recovery.attached {return recovery}
        guard let recoveryRoot else {throw RecoveryStore.Failure.unavailable}
        recovery=nil
        let store=try RecoveryStore(recoveryRoot)
        recovery=store
        return store
    }
    private func protect() {
        guard recoveryRoot != nil else {return}
        guard dirty else {
            protecting?.cancel()
            protecting=nil
            clearRecovery()
            return
        }
        guard protecting==nil else {return}
        protecting=Task {
            var delay=recoveryDelay
            while true {
                try? await Task.sleep(for:delay)
                // Whoever cancelled this task has already replaced it.
                guard !Task.isCancelled else {return}
                let copied=sceneRevision
                do {
                    let store=try openRecovery()
                    let current=scene, selected=index, ticket=store.ticket
                    try await Task.detached(priority:.utility) {
                        _=try store.write(current,selection:selected,ticket:ticket)
                    }.value
                    guard !Task.isCancelled else {return}
                    if protection != .on {protection = .on}
                    guard sceneRevision != copied else {break}
                    delay=recoveryDelay
                } catch {
                    guard !Task.isCancelled else {return}
                    report(error)
                    delay=recoveryRetry
                }
            }
            protecting=nil
        }
    }

    enum Restoring { case restore, later, delete }
    struct RestorePrompt {
        let title:String, detail:String
        let readable:Bool
        // Return restores, Escape decides later. Deleting has no shortcut.
        @MainActor var alert:NSAlert {
            let alert=NSAlert()
            alert.messageText=title
            alert.informativeText=detail
            if readable {alert.addButton(withTitle:"Restore script")}
            alert.addButton(withTitle:readable ? "Decide later" : "Keep the copy").keyEquivalent=readable ? "\u{1b}" : "\r"
            alert.addButton(withTitle:"Delete it").hasDestructiveAction=true
            return alert
        }
        @MainActor func ask() -> Restoring {
            switch (alert.runModal(),readable) {
            case (.alertFirstButtonReturn,true): return .restore
            case (.alertThirdButtonReturn,true),(.alertSecondButtonReturn,false): return .delete
            default: return .later
            }
        }
        init(_ copy:RecoveryStore.Copy,_ opened:Project.Opened?) {
            readable=opened != nil
            let when=copy.saved.formatted(date:.abbreviated,time:.shortened)
            guard let opened else {
                title="An unsaved script can’t be restored"
                detail="The recovery copy from \(when) is damaged or unreadable. If you keep it, CastMe will ask again next time."
                return
            }
            title="Restore your unsaved script?"
            let words=opened.scene.cues.lazy.map(\.words).first(where:{!$0.isEmpty})
            let missing=opened.missing.map {String($0+1)}.joined(separator:", ")
            detail="CastMe closed unexpectedly before this \(opened.scene.cues.count)-line script was saved. This copy is from \(when)." +
                (words.map {" It begins “\($0)”"} ?? "") +
                (opened.scene.story.isEmpty ? "" : " It includes the story you were working on.") +
                (missing.isEmpty ? "" : "\n\nAudio is missing on line\(opened.missing.count==1 ? "" : "s") \(missing).") +
                "\n\nThe copy stays on this Mac until you save or delete the script."
        }
    }
    /// Look for work from an earlier session, then protect this one. Copies
    /// are only removed when the user says so.
    @discardableResult
    func startRecovery(at root:URL,ask:((RestorePrompt)->Restoring)?=nil) -> Task<Void,Never> {
        recoveryRoot=root
        return Task {
            // A crashed process can take a moment to release its lock.
            for attempt in 0..<10 {
                do {_=try openRecovery();protection = .on;break}
                catch RecoveryStore.Failure.busy where attempt<9 {try? await Task.sleep(for:.milliseconds(300))}
                catch {report(error);break}
            }
            if dirty {protect()}
            guard let store=recovery else {return}
            for copy in store.waiting() {
                let opened=await Task.detached(priority:.userInitiated) {try? Project.open(copy.url)}.value
                // Never put an old script over work that has already begun.
                guard !busy,!dirty else {
                    if !busy {status="An earlier unsaved script is waiting. Save this one and reopen CastMe to restore it."}
                    return
                }
                let shown=draft
                let prompt=RestorePrompt(copy,opened)
                // An alert inside a main queue block would hold up that queue.
                let answer=await withCheckedContinuation { reply in
                    RunLoop.main.perform {
                        MainActor.assumeIsolated {reply.resume(returning:ask?(prompt) ?? prompt.ask())}
                    }
                }
                switch answer {
                case .later:
                    if !dirty,!busy {status="Your unsaved script is kept. CastMe will ask again next time."}
                    return
                case .delete:
                    do {try store.delete(copy)}
                    catch {report(error);return}
                case .restore:
                    guard let opened,draft==shown,!busy,!dirty else {return}
                    restore(opened,from:copy,in:store)
                    return
                }
            }
        }
    }
    private func restore(_ opened:Project.Opened,from copy:RecoveryStore.Copy,in store:RecoveryStore) {
        store.adopt(copy)
        // Nothing has been saved yet, including after Undo.
        savedScene=nil
        endStory()
        index=0
        scriptID=UUID()
        scene=opened.scene
        previewStale=false
        index=opened.missing.first ?? opened.selection
        projectName="Recovered script"
        status=opened.missing.isEmpty ? "Script restored. Save a copy to keep it." :
            "Script restored without audio on line\(opened.missing.count==1 ? "" : "s") \(opened.missing.map{String($0+1)}.joined(separator:", ")). Choose Relink to supply a new take."
    }
    var unprotected:Bool { if case .failed=protection {return true}; return false }
    var safetyNote:String {
        switch protection {
        case .off: return "Use your own recordings, 0.25–12 seconds each. Save a copy before closing."
        case .on: return "Use your own recordings, 0.25–12 seconds each. Until you save, a private recovery copy stays on this Mac."
        case .failed(let reason): return "Crash recovery is off. \(reason) Save a copy often."
        }
    }
    func requestEpisode() -> Draft? {
        guard let target=beginChoice() else {return nil}
        player?.pause()
        return target
    }
    func startEpisode(for target:Draft) {
        answer(target) {
            let next=scene.newEpisode()
            // The confirmed discard includes the last episode's copy.
            clearRecovery()
            endStory()
            index=0
            scriptID=UUID()
            // Replacing all cue IDs clears line history. The scene observer
            // also removes the private render and detaches any saved movie.
            scene=next
            previewStale=false
            projectName="Untitled"
        }
    }
    func focus(_ i:Int){
        guard !busy,scene.cues.indices.contains(i) else {return}
        if i != index {commitCaption()}
        index=i
        player?.pause()
        player=nil
    }
    // Everything a saved project contains except its selected line. Undoing
    // back to these values leaves nothing new to save.
    private struct SavedScene:Equatable {
        struct Line:Equatable {
            let id:UUID
            let actor:Actor
            let voice:Voice
            let caption:String
            let recording:UUID?
            let missing:String?
            let pause:Int?
            let opening:Act?, closing:Act?
        }
        let mood:Performance.Mood, pace:Performance.Pace, womanPlays:Actor
        let peach:String, sky:String
        let drawCaptions:Bool, blend:Bool
        let story:String, voices:[LocalVoice]
        let lines:[Line]
        init(_ scene:Scene) {
            story=scene.story
            mood=scene.mood
            pace=scene.pace
            womanPlays=scene.womanPlays
            voices=[scene.peachVoice,scene.skyVoice]
            peach=scene.peach
            sky=scene.sky
            drawCaptions=scene.drawCaptions
            blend=scene.blend
            lines=scene.cues.map {
                Line(id:$0.id,actor:$0.actor,voice:$0.voice,caption:$0.caption,
                     recording:$0.recording?.identity,missing:$0.missingName,pause:$0.pause,
                     opening:$0.opening,closing:$0.closing)
            }
        }
    }
    // Hold only removed lines or the previous take on a replaced line.
    // Current words, speaker and treatment survive a take change.
    private struct Take {
        let id:UUID
        let recording:Recording?
        let missing:String?
        init(_ cue:Cue) {
            id=cue.id
            recording=cue.recording
            missing=cue.missingName
        }
    }
    private struct Arrangement {
        let action:String
        let order:[UUID]
        let selection:Int
        let removed:Cue?
        let take:Take?
        var edit:Edit?=nil
        var pauses:[Int?]?=nil
        // Every line and the blend before a performance took their place.
        var whole:(cues:[Cue],blend:Bool)?=nil
        var holdsTake:Bool { removed != nil || take != nil || whole != nil }
    }
    // One property of one line. Restoring it leaves the others alone.
    private enum Value:Equatable {
        case speaker(Actor), voice(Voice), caption(String), pause(Int?)
        var action:String {
            switch self {
            case .speaker: return "speaker change"
            case .voice: return "voice change"
            case .caption: return "caption edit"
            case .pause: return "pause change"
            }
        }
        var isCaption:Bool { if case .caption=self {return true}; return false }
        func current(in cue:Cue) -> Value {
            switch self {
            case .speaker: return .speaker(cue.actor)
            case .voice: return .voice(cue.voice)
            case .caption: return .caption(cue.caption)
            case .pause: return .pause(cue.pause)
            }
        }
        func apply(to cue:inout Cue) {
            switch self {
            case .speaker(let actor): cue.actor=actor
            case .voice(let voice): cue.voice=voice
            case .caption(let words): cue.caption=words
            case .pause(let pause): cue.pause=pause
            }
        }
    }
    private struct Edit:Equatable {
        let id:UUID
        let value:Value
    }
    // The words before the current typing session. ⌘Z covers individual
    // keystrokes, and the whole session becomes one line change afterward.
    private var draftCaption:(id:UUID,words:String)?
    private var openCaption:Edit? {
        guard let draftCaption,let line=scene.cues.first(where:{$0.id==draftCaption.id}),
              line.caption != draftCaption.words else {return nil}
        return Edit(id:line.id,value:.caption(draftCaption.words))
    }
    private var undoStack=[Arrangement]()
    private var redoStack=[Arrangement]()
    private var arranging=false
    private var savedScene:SavedScene?
    private var sceneRevision=0
    // Small edits are cheap. Limit removed and replaced audio separately.
    static let undoLimit=64
    static let takeLimit=16
    var undoAction:String? {undoStack.last?.action ?? openCaption?.value.action}
    var redoAction:String? {redoStack.last?.action}

    private let studio:LocalStudio
    private let troupe:Troupe
    init(studio:LocalStudio = .ollama(),troupe:Troupe = .local({Director.voicesFolder})) {
        self.studio=studio
        self.troupe=troupe
        markSaved()
    }
    private func markSaved(){
        savedScene=SavedScene(scene)
        dirty=false
        protect()
    }
    private func inverse(_ action:String, of lines:[Cue],replacing id:UUID?) -> Arrangement {
        let removed=scene.cues.first { old in !lines.contains(where:{$0.id==old.id}) }
        return Arrangement(action:action,order:scene.cues.map(\.id),selection:index,removed:removed,
                           take:scene.cues.first(where:{$0.id==id}).map(Take.init))
    }
    private func arrange(_ lines:[Cue], select:Int, action:String?=nil,replacing id:UUID?=nil) {
        if let action {
            commitCaption()
            remember(inverse(action,of:lines,replacing:id))
        }
        arranging=true
        defer {arranging=false}
        if id != nil {controlsID=UUID()}
        // Keep the selected index valid as the list shrinks or grows.
        if select < index { index=select }
        scene.cues=lines
        index=select
    }
    private func remember(_ change:Arrangement) {
        undoStack.append(change)
        while undoStack.count > Self.undoLimit || undoStack.filter(\.holdsTake).count > Self.takeLimit {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
    }
    // Undo and Redo show the edited line, even if another one is selected.
    private func change(_ edit:Edit,order:[UUID]) -> Arrangement? {
        guard let line=order.firstIndex(of:edit.id) else {return nil}
        return Arrangement(action:edit.value.action,order:order,selection:line,removed:nil,take:nil,edit:edit)
    }
    func setSpeaker(_ actor:Actor,on line:UUID) { edit(line,to:.speaker(actor)) }
    func setVoice(_ voice:Voice,on line:UUID) { edit(line,to:.voice(voice)) }
    func setPause(_ frames:Int?,on line:UUID) {
        edit(line,to:.pause(frames.map {min(max($0,Cue.pauses.lowerBound),Cue.pauses.upperBound)}))
    }
    /// Time every line at once, as one undoable step.
    func setTiming(natural:Bool) {
        let next=natural ? scene.naturalPauses : scene.cues.map {_ in nil}
        guard !busy,next != scene.cues.map(\.pause) else {return}
        commitCaption()
        remember(timing("timing change"))
        time(next)
    }
    func setBlend(_ on:Bool) {if !busy,scene.blend != on {scene.blend=on}}
    private func timing(_ action:String) -> Arrangement {
        Arrangement(action:action,order:scene.cues.map(\.id),selection:index,removed:nil,take:nil,pauses:scene.cues.map(\.pause))
    }
    private func time(_ pauses:[Int?]) {
        var next=scene
        for (i,pause) in pauses.enumerated() {next.cues[i].pause=pause}
        arranging=true
        defer {arranging=false}
        scene=next
    }
    private func snapshot(_ action:String) -> Arrangement {
        Arrangement(action:action,order:scene.cues.map(\.id),selection:index,removed:nil,take:nil,whole:(scene.cues,scene.blend))
    }
    private func swap(_ cues:[Cue],blend:Bool) {
        var next=scene
        next.blend=blend
        next.cues=zip(cues,scene.cues).map { cue,now in
            // Directions are choices for the next performance, not part of a take.
            var cue=cue
            cue.opening=now.opening
            cue.closing=now.closing
            return cue
        }
        controlsID=UUID()
        arranging=true
        defer {arranging=false}
        scene=next
    }
    // Only the selected line has controls. A late answer from another line's
    // field or menu must not change this one. Choosing the current value
    // again keeps the reviewed movie.
    private func edit(_ line:UUID,to value:Value) {
        guard !busy,scene.cues.indices.contains(index),scene.cues[index].id==line,
              value.current(in:scene.cues[index]) != value else {return}
        commitCaption()
        let prior=Edit(id:line,value:value.current(in:scene.cues[index]))
        guard let change=change(prior,order:scene.cues.map(\.id)) else {return}
        remember(change)
        value.apply(to:&scene.cues[index])
    }
    func typeCaption(_ words:String,on line:UUID) {
        guard !busy,scene.cues.indices.contains(index),scene.cues[index].id==line,
              scene.cues[index].caption != words else {return}
        if draftCaption?.id != line {
            commitCaption()
            draftCaption=(line,scene.cues[index].caption)
        }
        scene.cues[index].caption=words
    }
    // Finish a typing session. Words that ended where they began, for
    // example after ⌘Z, leave no step behind.
    func commitCaption() {
        let edit=openCaption
        draftCaption=nil
        guard let edit,let change=change(edit,order:scene.cues.map(\.id)) else {return}
        objectWillChange.send()
        remember(change)
    }
    // Focus can leave a field during a view update. Publish afterward.
    func endCaption(on line:UUID) {
        guard draftCaption?.id==line else {return}
        DispatchQueue.main.async { [weak self] in
            guard let self,self.draftCaption?.id==line else {return}
            self.commitCaption()
        }
    }
    func restoreLines(redo:Bool=false) {
        guard !busy else {return}
        if !redo,let open=openCaption {
            let top=undoStack.last
            if top==nil || (top?.edit?.id==open.id && top?.edit?.value.isCaption==true) {
                commitCaption()
            } else if let top,let change=change(open,order:top.order) {
                // The line change goes first and keeps the words being typed.
                // They stay undoable as the step before it.
                draftCaption=nil
                undoStack.insert(change,at:undoStack.count-1)
            } else {
                // Undoing the line itself. Redo returns it with these words.
                draftCaption=nil
            }
        }
        guard let target=(redo ? redoStack : undoStack).last else {return}
        var lines=target.order.compactMap { id in
            scene.cues.first(where:{$0.id==id}) ?? (target.removed?.id==id ? target.removed : nil)
        }
        guard lines.count==target.order.count,lines.indices.contains(target.selection) else { return }
        if let pauses=target.pauses {
            // Every later step is undone first, so the lines match.
            guard pauses.count==scene.cues.count,scene.cues.map(\.id)==target.order else {return}
            let reverse=timing(target.action)
            if redo {redoStack.removeLast(); undoStack.append(reverse)}
            else {undoStack.removeLast(); redoStack.append(reverse)}
            controlsID=UUID()
            time(pauses)
            return
        }
        if let whole=target.whole {
            guard scene.cues.map(\.id)==target.order,whole.cues.map(\.id)==target.order else {return}
            let reverse=snapshot(target.action)
            if redo {redoStack.removeLast(); undoStack.append(reverse)}
            else {undoStack.removeLast(); redoStack.append(reverse)}
            swap(whole.cues,blend:whole.blend)
            return
        }
        if let take=target.take {
            guard let i=lines.firstIndex(where:{$0.id==take.id}) else {return}
            lines[i].recording=take.recording
            lines[i].missingName=take.missing
        }
        var reverse=inverse(target.action,of:lines,replacing:target.take?.id)
        if let edit=target.edit {
            guard let i=lines.firstIndex(where:{$0.id==edit.id}),
                  let back=change(Edit(id:edit.id,value:edit.value.current(in:lines[i])),order:target.order) else {return}
            reverse=back
            edit.value.apply(to:&lines[i])
            controlsID=UUID()
        }
        if redo {
            redoStack.removeLast()
            undoStack.append(reverse)
        } else {
            undoStack.removeLast()
            redoStack.append(reverse)
        }
        arrange(lines,select:target.selection,replacing:target.take?.id)
    }
    func add(){
        guard !busy, scene.cues.count<Scene.limit else {return}
        var next=scene
        next.add()
        arrange(next.cues,select:next.cues.count-1,action:"added line")
    }
    func drop(_ i:Int){
        guard !busy, scene.cues.count>2, scene.cues.indices.contains(i) else {return}
        var lines=scene.cues
        lines.remove(at:i)
        arrange(lines,select:i<index ? index-1 : min(index,lines.count-1),action:"line removal")
    }
    func move(_ i:Int,_ delta:Int){
        guard !busy,scene.cues.indices.contains(i),(delta == -1 || delta == 1),scene.cues.indices.contains(i+delta) else {return}
        var lines=scene.cues
        lines.swapAt(i,i+delta)
        arrange(lines,select:i+delta,action:"line move")
    }
    func choose(_ i:Int, line:UUID) {
        guard index==i, draft.line==line, let target=beginChoice() else {return}
        player?.pause()
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.audio]
        panel.canChooseDirectories=false
        panel.allowsMultipleSelection=false
        panel.prompt="Use recording"
        panel.message="Choose your own 0.25–12 second audio file for line \(i+1)."
        guard panel.runModal() == .OK, let url=panel.url else {return}
        importTake(url,for:target)
    }
    @discardableResult
    func importTake(_ url:URL,for target:Draft) -> Task<Void,Never>? {
        guard !busy, draft==target, let line=target.line else {return nil}
        let token=UUID()
        let input:SelectedInput
        do {input=try SelectedInput(url)}
        catch {status=error.localizedDescription; return nil}
        importingID=token
        importing=true
        let pending=draft
        status="Reading line \(index+1)…"
        return Task {
            defer {
                if importingID==token { importing=false; importingID=nil }
            }
            do {
                let recording=try await Task.detached(priority:.userInitiated) {
                    try input.verify()
                    return try Dialogue.load(input.url)
                }.value
                #if CASTME_TEST
                try afterInputRead?()
                #endif
                guard importingID==token, draft==pending, draft.line==line else {return}
                try input.verify()
                apply(index,with:recording)
            } catch { if importingID==token, draft==pending { status=error.localizedDescription } }
        }
    }
    func replace(_ i:Int,with recording:Recording) {
        guard !busy,scene.cues.indices.contains(i) else {return}
        apply(i,with:recording)
    }
    private func apply(_ i:Int,with recording:Recording) {
        let prior=scene.cues[i]
        if prior.recording != nil || prior.missingName != nil {
            var lines=scene.cues
            lines[i].recording=recording
            lines[i].missingName=nil
            arrange(lines,select:i,action:prior.missingName==nil ? "take replacement":"relink",replacing:prior.id)
        } else {
            scene.cues[i].recording=recording
            index=i
        }
        if recording.samples.allSatisfy({abs($0)<0.00001}) {status="Line \(i+1) sounds silent. You can replace it."}
    }

    // Story to script. The suggestion stays apart from the script until the
    // user accepts it. Every model call is a job that Cancel can stop.
    enum StoryWork:Equatable {
        case drafting, hearing, sampling, voicing(line:Int,done:Int,of:Int)
        case performing(version:Int,of:Int,seconds:Int), checking(version:Int,of:Int)
        var title:String {
            switch self {
            case .drafting: return "Suggesting dialogue on this Mac…"
            case .hearing: return "Listening to your story on this Mac…"
            case .sampling: return "Making a sample on this Mac…"
            case .voicing(let line,let done,let total): return "Voicing line \(line) · \(done) of \(total) done"
            case .performing(let version,let total,let seconds):
                return "Performing version \(version) of \(total) · " + (seconds>0 ? "\(seconds) s acted so far" : "getting ready")
            case .checking(let version,let total): return "Listening to the words · version \(version) of \(total)"
            }
        }
    }
    @Published private(set) var storyWork:StoryWork? {
        didSet {if (storyWork==nil) != (oldValue==nil) {stopListening(); controlsID=UUID()}}
    }
    @Published private(set) var suggestion:Story.Draft?
    @Published private(set) var storyStatus=""
    enum Studio:Equatable { case unchecked, ready, unavailable(String) }
    @Published private(set) var studioState=Studio.unchecked
    private(set) var storyTask:Task<Void,Never>?
    private var storyID:UUID?
    private var samplePlayer:AVAudioPlayer?
    // Accept the take that was just heard as a sample.
    private var samples=[LocalVoice:(words:String,audio:[Float])]()
    private func endStory() {
        storyTask?.cancel()
        storyTask=nil
        storyID=nil
        storyWork=nil
        suggestion=nil
        storyStatus=""
        stopSample()
        samples.removeAll()
        versions.removeAll()
    }
    func cancelStory() {storyTask?.cancel()}
    func stopSample() {samplePlayer?.stop(); samplePlayer=nil; playing=nil; playEnd?.cancel()}
    func checkStudio() async {
        do {try await studio.check(); studioState = .ready}
        catch is CancellationError {}
        catch {studioState = .unavailable(error.localizedDescription)}
    }
    private func beginStory(_ work:StoryWork,_ body:@escaping @MainActor (_ live:@MainActor () throws->Void) async throws->Void) -> Task<Void,Never>? {
        guard !busy else {return nil}
        commitCaption()
        cancelCut()
        player?.pause()
        stopSample()
        choiceID=UUID()
        let token=UUID()
        storyID=token
        storyWork=work
        storyStatus=""
        let task=Task { [self] in
            defer {if storyID==token {storyID=nil; storyWork=nil; storyTask=nil}}
            @MainActor func tell(_ text:String) {if storyID==token {storyStatus=text; status=text}}
            do {
                try await body {
                    try Task.checkCancellation()
                    guard storyID==token else {throw CancellationError()}
                }
            } catch is CancellationError {tell("Stopped. Everything finished so far is kept.")}
            catch {
                if storyID==token,let failure=error as? LocalStudio.Failure,[.closed,.missing,.remote].contains(failure) {
                    studioState = .unavailable(failure.localizedDescription)
                }
                tell(error.localizedDescription)
            }
        }
        storyTask=task
        return task
    }
    func typeStory(_ text:String) {
        guard !busy else {return}
        let kept=Story.clipped(text)
        guard kept != scene.story else {return}
        quietly=true
        defer {quietly=false}
        scene.story=kept
        storyStatus=kept.count<text.count && text.count>Story.limit ? "Only the first \(Story.limit) characters fit." : ""
    }
    func setLocalVoice(_ voice:LocalVoice,for actor:Actor) {
        guard !busy,scene.localVoice(for:actor) != voice else {return}
        stopSample()
        quietly=true
        defer {quietly=false}
        scene.cast(voice,for:actor)
    }
    @discardableResult
    func suggestDialogue(again:Bool=false) -> Task<Void,Never>? {
        guard !busy else {return nil}
        let story=scene.story
        guard story.count(where:{!$0.isWhitespace})>=12 else {storyStatus=Story.short.localizedDescription; return nil}
        // Never rewrite dialogue the user already wrote.
        if let own=Story.written(story) {
            suggestion=own
            storyStatus="Your own dialogue, word for word."
            return nil
        }
        return beginStory(.drafting) { [self] live in
            var reason=""
            do {
                let reply=try await studio.write(story,again)
                try live()
                studioState = .ready
                if let draft=Story.parsed(reply) {
                    suggestion=draft
                    storyStatus="Suggested by a small model. It can mix up who did what, so check each line."
                    return
                }
                reason="The model’s answer wasn’t a two-character scene."
            } catch let failure as LocalStudio.Failure {
                try live()
                if [.closed,.missing,.remote].contains(failure) {studioState = .unavailable(failure.localizedDescription)}
                reason=failure.localizedDescription
            }
            suggestion=try Story.narrated(story)
            storyStatus=reason+" CastMe split your story with its own rules instead."
        }
    }
    func editSuggestion(_ change:(inout Story.Draft)->Void) {
        guard !busy,var draft=suggestion else {return}
        change(&draft)
        draft.peach=String(draft.peach.prefix(18))
        draft.sky=String(draft.sky.prefix(18))
        for i in draft.lines.indices where draft.lines[i].text.count>100 {draft.lines[i].text=String(draft.lines[i].text.prefix(100))}
        guard draft.lines.count<=Scene.limit else {return}
        suggestion=draft
    }
    func discardSuggestion() {if !busy {suggestion=nil; storyStatus=""}}
    var replacesWork:Bool {
        let blank=Scene()
        return scene.cues.contains {$0.recording != nil || $0.missingName != nil} ||
            scene.cues.map(\.caption) != blank.cues.map(\.caption) && scene.cues.contains {!$0.words.isEmpty}
    }
    /// Replace the script with the reviewed lines. Takes come next.
    @discardableResult
    func acceptSuggestion() -> Bool {
        guard !busy,let draft=suggestion,draft.ready else {return false}
        stopSample()
        var next=Scene(peach:draft.peach,sky:draft.sky,cues:draft.lines.map {
            Cue(actor:$0.actor,caption:$0.words,voice:.natural)
        },drawCaptions:scene.drawCaptions)
        next.story=scene.story
        // A new scene starts as a conversation. Both can be turned off.
        for (i,pause) in next.naturalPauses.enumerated() {next.cues[i].pause=pause}
        next.blend=true
        next.cast(scene.peachVoice,for:.peach)
        next.cast(scene.skyVoice,for:.sky)
        index=0
        scriptID=UUID()
        scene=next
        previewStale=false
        suggestion=nil
        storyStatus=""
        status="Lines are in your script. Perform the scene, make voices, or import your own recordings."
        return true
    }
    /// Voice every line that has no take, or only an outdated generated one.
    @discardableResult
    func makeVoices() -> Task<Void,Never>? {voice(scene.linesToVoice)}
    /// A fresh take for one line. The previous take stays in line history.
    @discardableResult
    func makeVoice(for target:Draft) -> Task<Void,Never>? {
        guard target==draft,scene.cues.indices.contains(index),!scene.cues[index].words.isEmpty else {return nil}
        return voice([index],fresh:true)
    }
    private func voice(_ lines:[Int],fresh:Bool=false) -> Task<Void,Never>? {
        guard let start=lines.first else {return nil}
        return beginStory(.voicing(line:start+1,done:0,of:lines.count)) { [self] live in
            let ids=lines.map {scene.cues[$0].id}
            var doubtful=[Int]()
            for (done,line) in lines.enumerated() {
                storyWork = .voicing(line:line+1,done:done,of:lines.count)
                let cue=scene.cues[line], words=cue.words, chosen=scene.localVoice(for:cue.actor)
                let audio:[Float]
                if !fresh,let heard=samples[chosen],heard.words==words {audio=heard.audio}
                else {audio=try await studio.speak(words,chosen)}
                try live()
                guard scene.cues.indices.contains(line),scene.cues[line].id==ids[done] else {throw CancellationError()}
                apply(line,with:Recording(filename:"AI voice · \(chosen.title).wav",samples:audio,
                                          spoken:Recording.Spoken(voice:chosen,words:words)))
                studioState = .ready
                // Ask the same model what it hears. It is a hint, not a review.
                let heard=try? await studio.hear(audio,Dialogue.rate)
                try live()
                if let heard,Story.resemblance(words,heard)<Story.doubtful {doubtful.append(line+1)}
            }
            index=start
            let check=doubtful.isEmpty ? "Listen to each line before you make a preview." :
                "Listen to line\(doubtful.count==1 ? "" : "s") \(doubtful.map(String.init).joined(separator:", ")) first. The words may be wrong."
            storyStatus=(lines.count==1 ? "New voice ready. " : "\(lines.count) voices ready. ")+check
            status=storyStatus
        }
    }
    /// Hear a character say its first line. Accepting keeps this same take.
    @discardableResult
    func sample(_ actor:Actor,playing:Bool=true) -> Task<Void,Never>? {
        let words=suggestion?.lines.first(where:{$0.actor==actor && $0.fits})?.words ??
            scene.cues.first(where:{$0.actor==actor && !$0.words.isEmpty})?.words ?? "Hello. This is how I sound."
        let voice=scene.localVoice(for:actor)
        return beginStory(.sampling) { [self] live in
            var audio=samples[voice]?.words==words ? samples[voice]?.audio : nil
            if audio==nil {audio=try await studio.speak(words,voice)}
            try live()
            guard let audio else {return}
            studioState = .ready
            samples[voice]=(words,audio)
            storyStatus="\(voice.title) · “\(words)”"
            guard playing else {return}
            let sound=try AVAudioPlayer(data:LocalStudio.wave(audio,Dialogue.rate))
            samplePlayer=sound
            guard sound.play() else {throw Dialogue.processing}
        }
    }
    // Whole-scene performances. Each version waits beside the script until
    // the user picks one. Picking is one step that Undo can take back.
    struct Version:Identifiable {
        let id=UUID()
        let number:Int
        var take:Performance.Take
        let request:Performance.Request
    }
    static let versionLimit=6
    @Published private(set) var versions=[Version]()
    @Published private(set) var playing:UUID?
    private var playEnd:Task<Void,Never>?
    private var numbered=0
    private nonisolated static let folderKey="CastMe.voicesFolder"
    nonisolated static var voicesFolder:URL? {
        let beside=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(Troupe.folderName,isDirectory:true)
        if FileManager.default.fileExists(atPath:beside.path) {return beside}
        return UserDefaults.standard.string(forKey:folderKey).map {URL(fileURLWithPath:$0,isDirectory:true)}
    }
    var troupeProblem:String? {
        do {try troupe.check(); return nil} catch {return error.localizedDescription}
    }
    /// Said before a performance starts. The engine also stops by itself if
    /// memory runs out while it works.
    var memoryWarning:String? {
        let now=troupe.memory()
        return now.free<now.needed ? "\(now.free)% of this Mac’s memory is free. A performance works best with \(now.needed)%. Close other apps first, or it may stop early." : nil
    }
    func chooseVoicesFolder() {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.prompt="Use folder"
        panel.message="Choose the CastMe Voices folder. CastMe runs the voice engine inside it, so only choose the one that came with CastMe."
        guard panel.runModal() == .OK,let url=panel.url else {return}
        do {
            try Troupe.inspect(url)
            UserDefaults.standard.set(url.path,forKey:Self.folderKey)
            storyStatus="Voice engine found."
        } catch {storyStatus=error.localizedDescription}
        objectWillChange.send()
    }
    /// Choices for the next performance. The finished movie stays as it is.
    func direct(_ change:(inout Scene)->Void) {
        guard !busy else {return}
        var next=scene
        change(&next)
        guard SavedScene(next) != SavedScene(scene) else {return}
        quietly=true
        defer {quietly=false}
        scene=next
    }
    func fits(_ version:Version) -> Bool {version.request.lines==Performance.request(scene).lines}
    /// The script holds a recording the user chose, or waits for one.
    var performanceReplacesRecordings:Bool {
        scene.cues.contains {$0.missingName != nil || $0.recording.map {$0.spoken==nil && $0.performed==nil} == true}
    }
    @discardableResult
    func perform(_ count:Int) -> Task<Void,Never>? {
        guard !busy,Performance.versions.contains(count) else {return nil}
        if let problem=Performance.problem(scene) {storyStatus=problem; return nil}
        let request=Performance.request(scene), words=scene.cues.map(\.words)
        return beginStory(.performing(version:1,of:count,seconds:0)) { [self] live in
            try troupe.check()
            await studio.rest()
            try live()
            var made=[UUID](), trouble:Error?
            for n in 1...count {
                storyWork = .performing(version:n,of:count,seconds:0)
                let turn=storyID
                do {
                    let take=try await troupe.perform(request,Int.random(in:1...999_999)) { seconds in
                        Task {@MainActor [weak self] in
                            guard let self,self.storyID==turn,case .performing(n,_,let shown)=self.storyWork,Int(seconds)>shown else {return}
                            self.storyWork = .performing(version:n,of:count,seconds:Int(seconds))
                        }
                    }
                    try live()
                    numbered += 1
                    versions.append(Version(number:numbered,take:take,request:request))
                    if versions.count>Self.versionLimit {versions.removeFirst(versions.count-Self.versionLimit)}
                    made.append(versions.last!.id)
                } catch Troupe.Failure.unusable {
                    // One bad take doesn’t end the others.
                    try live()
                    trouble=Troupe.Failure.unusable
                } catch let failure as Troupe.Failure {
                    try live()
                    trouble=failure
                    break
                }
            }
            guard !made.isEmpty else {throw trouble ?? Troupe.Failure.stopped}
            var checked=true
            for (n,id) in made.enumerated() {
                storyWork = .checking(version:n+1,of:made.count)
                guard let at=versions.firstIndex(where:{$0.id==id}) else {continue}
                do {
                    let doubts=try await doubts(versions[at].take,words)
                    try live()
                    if let at=versions.firstIndex(where:{$0.id==id}) {versions[at].take.doubts=doubts}
                } catch is CancellationError {throw CancellationError()}
                catch {checked=false; break}
            }
            // The next performance needs this memory.
            await studio.rest()
            try live()
            storyStatus=(made.count==1 ? "1 version is ready. " : "\(made.count) versions are ready. ") +
                (made.count<count ? "Another one failed: \(trouble?.localizedDescription ?? "") " : "") +
                (checked ? "Listen, then use your favorite." : "Their words weren’t checked, because the local model isn’t available. Listen closely.")
            status=storyStatus
        }
    }
    /// Lines the local model hears differently, or that rush by. A hint to
    /// listen, not a review.
    private func doubts(_ take:Performance.Take,_ words:[String]) async throws -> [Int] {
        try await studio.check()
        var found=[Int]()
        for line in words.indices {
            let part=take.part(line)
            let fast=Double(words[line].count)/(Double(part.count)/Double(Dialogue.rate))>Performance.rushed
            var heard=""
            do {heard=try await studio.hear(part,Dialogue.rate)}
            catch LocalStudio.Failure.unreadable {}
            if fast || Story.resemblance(words[line],heard)<Story.doubtful {found.append(line)}
        }
        return found
    }
    func toggle(_ version:Version) {
        let was=playing
        stopSample()
        guard !busy,was != version.id,let sound=try? AVAudioPlayer(data:LocalStudio.wave(version.take.samples,Dialogue.rate)) else {return}
        player?.pause()
        stopListening()
        samplePlayer=sound
        guard sound.play() else {samplePlayer=nil; return}
        playing=version.id
        playEnd=Task { [weak self] in
            try? await Task.sleep(for:.seconds(sound.duration+0.1))
            guard !Task.isCancelled,self?.playing==version.id else {return}
            self?.stopSample()
        }
    }
    func drop(_ version:Version) {
        guard !busy else {return}
        if playing==version.id {stopSample()}
        versions.removeAll {$0.id==version.id}
    }
    /// Put one version into the script, exactly as it was performed.
    @discardableResult
    func use(_ version:Version) -> Bool {
        guard !busy,fits(version),let next=Performance.applied(version.take,to:scene) else {return false}
        stopSample()
        commitCaption()
        player?.pause()
        remember(snapshot("performance"))
        swap(next.cues,blend:next.blend)
        status="Version \(version.number) is in your script. Make a preview to see it."
        storyStatus=status
        return true
    }
    func chooseSpokenStory() {
        guard let target=beginChoice() else {return}
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.audio]
        panel.canChooseDirectories=false
        panel.allowsMultipleSelection=false
        panel.prompt="Transcribe"
        panel.message="Choose a spoken English story of up to \(Story.spokenSeconds/60) minutes. It is transcribed on this Mac."
        guard panel.runModal() == .OK,let url=panel.url,target==draft else {return}
        importStory(url)
    }
    @discardableResult
    func importStory(_ url:URL) -> Task<Void,Never>? {
        guard !busy else {return nil}
        let input:SelectedInput
        do {input=try SelectedInput(url)}
        catch {storyStatus=error.localizedDescription; return nil}
        return beginStory(.hearing) { [self] live in
            let audio=try await Task.detached(priority:.userInitiated) {
                try input.verify()
                return try Dialogue.loadStory(input.url)
            }.value
            try live()
            try input.verify()
            let text=Story.clipped(try await studio.hear(audio,Story.hearingRate))
            try live()
            studioState = .ready
            guard text.contains(where:\.isLetter) else {throw StageFailure("No English words were heard in that recording.")}
            quietly=true
            // Add below typed text instead of replacing it.
            scene.story=Story.clipped(scene.story.isEmpty ? text : scene.story+"\n"+text)
            quietly=false
            storyStatus="Check the transcript, then suggest dialogue."
        }
    }

    private static let projectType=UTType(exportedAs:"dev.chrisoffline.castme.project",conformingTo:.data)
    func chooseProject() {
        chooseProject {
            let panel=NSOpenPanel()
            panel.allowedContentTypes=[Self.projectType]
            panel.allowsMultipleSelection=false
            panel.canChooseDirectories=false
            panel.prompt="Open project"
            panel.message="Choose a saved CastMe project."
            return panel.runModal() == .OK ? panel.url : nil
        }
    }
    @discardableResult
    func chooseProject(choosing:()->URL?) -> Task<Void,Never>? {
        guard let target=beginChoice() else {return nil}
        player?.pause()
        guard let url=choosing() else {return nil}
        return queueProject(url,for:target)
    }
    func saveCopy() {
        saveCopy {
            let panel=NSSavePanel()
            panel.allowedContentTypes=[Self.projectType]
            panel.nameFieldStringValue="CastMe-\(UUID().uuidString.prefix(5)).castme"
            panel.message="Save a new project with the script and unpitched mono audio. Existing files are protected."
            return panel.runModal() == .OK ? panel.url : nil
        }
    }
    @discardableResult
    func saveCopy(choosing:()->URL?) -> Task<Void,Never>? {
        guard let target=beginChoice() else {return nil}
        player?.pause()
        guard let url=choosing(), target==draft, !busy, let location=selectedOutput(url) else {return nil}
        return Task {await saveProject(to:location,for:target)}
    }
    // Capture the folder in the same main actor turn as the panel response.
    // An equally named directory may replace it before a worker starts.
    private func selectedOutput(_ url:URL) -> ExportDestination? {
        do {return try ExportDestination(url)}
        catch {status=error.localizedDescription; return nil}
    }
    func saveProject(to url:URL,for target:Draft?=nil) async {
        guard !busy, target==nil || target==draft, let location=selectedOutput(url) else {return}
        await saveProject(to:location,for:target)
    }
    private func saveProject(to location:ExportDestination,for target:Draft?) async {
        guard !busy, target==nil || target==draft else {return}
        let token=UUID()
        projectTask=token
        status="Saving a new project…"
        defer {if projectTask==token {projectTask=nil}}
        let current=scene, selected=index, savingRevision=sceneRevision
        do {
            try await Task.detached(priority:.userInitiated){
                try Project.save(current,selection:selected,to:location)
            }.value
            guard projectTask==token else {return}
            guard sceneRevision==savingRevision else {
                status="Saved a copy. Later changes are still in this draft."
                return
            }
            projectName=location.url.lastPathComponent
            markSaved()
            status="Saved \(projectName)"
        } catch {
            if projectTask==token {status=error.localizedDescription}
        }
    }
    func openProject(_ url:URL,for target:Draft?=nil) async {
        await queueProject(url,for:target ?? draft)?.value
    }
    @discardableResult
    func queueProject(_ url:URL,for target:Draft) -> Task<Void,Never>? {
        guard !busy, target==draft else {return nil}
        let input:SelectedInput
        do {input=try SelectedInput(url)}
        catch {status=error.localizedDescription; return nil}
        let token=UUID()
        projectTask=token
        let pending=draft
        status="Checking project and takes…"
        return Task {
            defer {if projectTask==token {projectTask=nil}}
            do {
                let result=try await Task.detached(priority:.userInitiated) {
                    try input.verify()
                    return try Project.open(input.url)
                }.value
                #if CASTME_TEST
                try afterInputRead?()
                #endif
                guard projectTask==token, draft==pending else {return}
                try input.verify()
                // Commit the replacement only after validation. A failed open keeps
                // the current draft, its playhead selection and any movie intact.
                endStory()
                index=0
                scriptID=UUID()
                scene=result.scene
                previewStale=false
                index=result.missing.first ?? result.selection
                projectName=url.lastPathComponent
                markSaved()
                if result.missing.isEmpty {
                    status=scene.ready ? "Project opened. Ready to preview." : ""
                } else {
                    let lines=result.missing.map{String($0+1)}.joined(separator:", ")
                    status="Audio missing or damaged on lines \(lines). Choose Relink to supply a new take."
                }
            } catch {
                if projectTask==token, draft==pending {status=error.localizedDescription}
            }
        }
    }
    private func invalidatePreview() {
        retire()
        previewStale=true
        status=Movie.ChangedPreview().localizedDescription
    }
    func play(_ url:URL){
        stopListening()
        do {try Movie.checkPreview(url)}
        catch {invalidatePreview(); return}
        player?.pause()
        let preview=AVPlayer(url:url)
        player=preview
        preview.play()
        status="Your movie is ready to save."
    }
    func preview(){
        guard scene.ready,!busy else {return}
        if let url=renderURL {play(url); return}
        progress=0
        status="Preparing voices…"
        let current=scene
        let token=UUID()
        renderID=token
        let spans=current.frames
        rendering=Task {
            defer {
                if renderID==token {progress=nil; rendering=nil; renderID=nil}
            }
            do {
                let url=try await Movie.render(current) { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, self.renderID==token, let last=self.progress, value>last else {return}
                        self.progress=value
                        self.status=Self.renderStatus(value, spans:spans)
                    }
                }
                guard !Task.isCancelled, renderID==token else {
                    Movie.discard(url)
                    if renderID==token {status="Render cancelled."}
                    return
                }
                previewStale=false
                renderURL=url
                play(url)
            } catch is CancellationError {
                if renderID==token {status="Render cancelled. Your lines are intact."}
            } catch {if renderID==token {status=error.localizedDescription}}
        }
    }
    static func renderStatus(_ fraction:Double, spans:[Int]) -> String {
        guard fraction < 1 else {return "Finishing and checking your movie…"}
        let written=Int((fraction * Double(spans.reduce(0,+))).rounded())
        var limit=0
        for i in spans.indices {
            limit+=spans[i]
            if written < limit {return "Rendering line \(i+1) of \(spans.count) · \(Int(fraction*100))%"}
        }
        return "Finishing and checking your movie…"
    }
    func save(){
        guard renderURL != nil, !busy else {return}
        guard let target=beginChoice() else {return}
        player?.pause()
        let panel=NSSavePanel()
        panel.allowedContentTypes=[.mpeg4Movie]
        panel.nameFieldStringValue="CastMe-\(UUID().uuidString.prefix(5)).mp4"
        panel.message=scene.drawCaptions ? "Dialogue captions will be permanent in the new movie." :
            "This movie keeps the speaker names and audio. Choose Save SRT afterward for the dialogue captions."
        guard panel.runModal() == .OK,let url=panel.url else { return }
        guard draft==target else {return}
        saveMovie(to:url)
    }
    func saveMovie(to url:URL) {
        guard let movie=renderURL, !busy, let location=selectedOutput(url) else {return}
        player?.pause()
        let token=UUID()
        saveID=token
        savingMovie=true
        // A second copy can fail. Keep the last confirmed movie available
        // for subtitles until a new copy succeeds or the preview changes.
        status="Saving and checking your movie…"
        movieTask=Task {
            defer {
                if saveID==token {saveID=nil; savingMovie=false; movieTask=nil}
            }
            do {
                try Task.checkCancellation()
                let job=Task.detached(priority:.userInitiated) {try Movie.save(movie,to:location)}
                try await withTaskCancellationHandler(operation:{try await job.value},onCancel:{job.cancel()})
                guard saveID==token else {return}
                savedMovie=url
                status="Movie saved · " + url.lastPathComponent
            } catch is CancellationError {
                if saveID==token {status="Save cancelled. Your preview is ready."}
            } catch is Movie.ChangedPreview {
                if saveID==token {invalidatePreview()}
            } catch {if saveID==token {status=error.localizedDescription}}
        }
    }
    func cancelSave() {movieTask?.cancel()}
    func chooseSubtitles() {
        guard let savedMovie, renderURL != nil, !busy else {return}
        guard let target=beginChoice() else {return}
        player?.pause()
        let panel=NSSavePanel()
        panel.nameFieldStringValue=savedMovie.deletingPathExtension().lastPathComponent+".srt"
        if let type=UTType(filenameExtension:"srt") { panel.allowedContentTypes=[type] }
        panel.message=scene.drawCaptions ? "This MP4 already displays these captions. Use the SRT to edit the script." :
            "Open this SRT in CaptionPop and choose Find clip to link the MP4."
        guard panel.runModal() == .OK, let destination=panel.url else {return}
        guard draft==target else {return}
        saveSubtitles(to:destination)
    }
    func saveSubtitles(to destination:URL) {
        guard savedMovie != nil, let movie=renderURL, !busy else {return}
        do {
            try Movie.checkPreview(movie)
            try Movie.saveSubtitles(scene,to:destination)
            status="Captions saved · " + destination.lastPathComponent
        } catch is Movie.ChangedPreview {invalidatePreview()}
        catch {status=error.localizedDescription}
    }
    func revealMovie() {
        guard let savedMovie, FileManager.default.fileExists(atPath:savedMovie.path) else {
            self.savedMovie=nil
            status="The saved movie was moved or removed."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([savedMovie])
    }
}

// Mount the native Mac movie surface explicitly, including its transport.
// Referencing AVPlayerView also links the system AVKit framework in CLI builds.
private struct MovieScreen:NSViewRepresentable {
    let player:AVPlayer
    func makeNSView(context:Context) -> AVPlayerView {
        let view=AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.player=player
        return view
    }
    func updateNSView(_ view:AVPlayerView,context:Context) {
        if view.player !== player {view.player=player}
    }
    static func dismantleNSView(_ view:AVPlayerView,coordinator:()) {
        view.player=nil
    }
}

// SwiftUI owns this window and its delegate. Answer the close request and
// forward everything else to the original delegate.
final class CloseGuard: NSObject, NSWindowDelegate {
    private(set) weak var original:NSWindowDelegate?
    var mayClose:() -> Bool = {true}
    func attach(to window:NSWindow) {
        guard window.delegate !== self else {return}
        original=window.delegate
        window.delegate=self
    }
    func detach(from window:NSWindow) {
        if window.delegate === self {window.delegate=original}
    }
    func windowShouldClose(_ sender:NSWindow) -> Bool {
        guard mayClose() else {return false}
        return original?.windowShouldClose?(sender) ?? true
    }
    override func responds(to selector:Selector!) -> Bool {
        super.responds(to:selector) || original?.responds(to:selector)==true
    }
    override func forwardingTarget(for selector:Selector!) -> Any? {
        original?.responds(to:selector)==true ? original : super.forwardingTarget(for:selector)
    }
}

private struct WindowGuard: NSViewRepresentable {
    let edited:Bool
    let mayClose:() -> Bool
    final class Anchor:NSView {
        let closing=CloseGuard()
        var edited=false {didSet {window?.isDocumentEdited=edited}}
        override func viewWillMove(toWindow next:NSWindow?) {
            if let window,window !== next {closing.detach(from:window)}
        }
        override func viewDidMoveToWindow() {
            guard let window else {return}
            closing.attach(to:window)
            window.isDocumentEdited=edited
        }
    }
    func makeNSView(context:Context) -> Anchor {
        let view=Anchor()
        view.setAccessibilityElement(false)
        return view
    }
    func updateNSView(_ view:Anchor,context:Context) {
        view.closing.mayClose=mayClose
        view.edited=edited
        if let window=view.window {view.closing.attach(to:window)}
    }
}

// Validate the whole proposed change before it replaces any existing suffix.
// Character counts are grapheme clusters, just like project validation.
private final class ScriptLimit: Formatter {
    let maximum: Int
    init(_ maximum: Int) { self.maximum = maximum; super.init() }
    required init?(coder: NSCoder) { nil }
    override func string(for obj: Any?) -> String? { obj as? String }
    override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?,
                                 for string: String, errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        obj?.pointee = string as NSString
        return string.count <= maximum
    }
    override func isPartialStringValid(_ text: String, newEditingString: AutoreleasingUnsafeMutablePointer<NSString?>?,
                                       errorDescription: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        text.count <= maximum
    }
}

private struct ScriptField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let label: String
    let maximum: Int
    var multiline = false
    let finished: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ placeholder:String, text: Binding<String>, label:String, maximum:Int, multiline:Bool = false,
         finished:@escaping () -> Void = {}) {
        self.placeholder = placeholder
        _text = text
        self.label = label
        self.maximum = maximum
        self.multiline = multiline
        self.finished = finished
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<String>
        var finished: () -> Void
        init(_ value: Binding<String>, finished:@escaping () -> Void) { self.value = value; self.finished = finished }
        private weak var active: NSTextField?
        func controlTextDidBeginEditing(_ notification: Notification) {
            stop()
            active = notification.object as? NSTextField
            // AppKit can restore the field editor without sending the control
            // a text change. Observe only this session's native undo manager.
            guard let manager = active?.currentEditor()?.undoManager else { return }
            for event in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector:#selector(sync), name:event, object:manager)
            }
        }
        func stop() {
            for event in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.removeObserver(self,name:event,object:nil)
            }
            active = nil
        }
        func controlTextDidEndEditing(_ notification: Notification) { stop(); finished() }
        func controlTextDidChange(_ notification: Notification) { sync() }
        @objc private func sync() {
            guard let field = active, field.isEnabled,
                  let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(),
                  let limit = field.formatter as? ScriptLimit, editor.string.count <= limit.maximum else { return }
            if value.wrappedValue != editor.string { value.wrappedValue = editor.string }
        }
        // Line Undo can change these words while the field has focus. Show
        // them before the next keystroke writes the old ones back, and drop
        // text steps that describe the replaced wording.
        func refresh(_ field:NSTextField, with text:String) {
            guard let editor = field.currentEditor() as? NSTextView else {
                if field.stringValue != text { field.stringValue = text }
                return
            }
            guard editor.string != text, !editor.hasMarkedText() else { return }
            editor.string = text
            editor.setSelectedRange(NSRange(location:text.utf16.count,length:0))
            editor.undoManager?.removeAllActions()
        }
    }
    static func dismantleNSView(_ field:NSTextField, coordinator:Coordinator) {
        coordinator.stop()
        field.delegate = nil
    }
    func makeCoordinator() -> Coordinator { Coordinator($text, finished:finished) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.formatter = ScriptLimit(maximum)
        field.placeholderString = placeholder
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.isBezeled = !multiline
        field.drawsBackground = !multiline
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = !multiline
        field.cell?.isScrollable = !multiline
        field.cell?.wraps = multiline
        field.maximumNumberOfLines = multiline ? 4 : 1
        if multiline { field.font = .systemFont(ofSize:18,weight:.semibold) }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.value = $text
        context.coordinator.finished = finished
        field.setAccessibilityLabel(label)
        field.isEnabled = enabled
        context.coordinator.refresh(field, with:text)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        guard multiline, let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let bounds = NSRect(x:0,y:0,width:width,height:1000)
        let height = nsView.cell?.cellSize(forBounds:bounds).height ?? 24
        return CGSize(width:width,height:min(92,max(24,ceil(height))))
    }
}

struct Editor: View {
    @StateObject private var model:Director
    private let mayClose:(() -> Bool)?
    init(model:Director?=nil,mayClose:(() -> Bool)?=nil) {
        _model=StateObject(wrappedValue:model ?? Director())
        self.mayClose=mayClose
    }
    var body: some View {
        let controls=model.controlsID
        return VStack(spacing:0) {
            HStack(spacing:14){
                Image(systemName:"theatermasks.fill").font(.system(size:30)).foregroundStyle(Color.warmCue)
                Text("CastMe").font(.system(size:31,weight:.black,design:.rounded)).tracking(-1)
                Spacer()
                VStack(alignment:.trailing,spacing:2){
                    Text(model.projectName).font(.headline).lineLimit(1).truncationMode(.middle).frame(maxWidth:166,alignment:.trailing)
                        .help(model.projectName)
                    Text(model.dirty ? "Unsaved changes" : "Local session")
                        .font(.caption).foregroundStyle(model.dirty ? Color.warmCue : Color.white.opacity(0.75))
                }
                HStack(spacing:8){
                    Button {
                        guard model.accepts(controls), let target=model.requestEpisode() else {return}
                        #if CASTME_TEST
                        // Hidden windows can exercise the shortcut without presenting a system sheet.
                        if let inspect=model.inspectEpisodePrompt {inspect(target);return}
                        #endif
                        episodeTarget=target
                        episodeWarning=true
                    } label:{Label("New episode",systemImage:"plus.rectangle.on.rectangle")}
                    .keyboardShortcut("n",modifiers:[.option,.command])
                    .help("Start a new script with the current cast, line order and voices (⌥⌘N)")
                    Button {
                        guard model.accepts(controls) else {return}
                        if model.dirty { openTarget=model.beginChoice(); openWarning=true } else {model.chooseProject()}
                    } label:{Label("Open project",systemImage:"folder")}
                    .keyboardShortcut("o")
                    Button { if model.accepts(controls) {model.saveCopy()} } label:{Label("Save a copy",systemImage:"square.and.arrow.down")}
                    .keyboardShortcut("s")
                    Button("Start over"){ if model.accepts(controls) {clearTarget=model.beginChoice(); reset=true} }
                }.fixedSize().id(controls).disabled(model.busy)
            }.padding(.horizontal,28).frame(height:78)
            Divider()
            HStack(spacing:0){
                script
                Divider()
                preview.frame(width:380)
            }
        }.frame(minWidth:920,minHeight:735)
        .background(Color.wine)
        .background(WindowGuard(edited:model.dirty,mayClose:mayClose ?? {model.mayLeave()}))
        .foregroundStyle(Color.cream)
        .preferredColorScheme(.dark)
        .tint(Color.warmCue)
        .onDisappear {model.stop()}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)){_ in model.stop()}
        .sheet(isPresented:$storyOpen){StoryDesk(model:model){storyOpen=false}}
        .sheet(isPresented:$performOpen){PerformDesk(model:model){performOpen=false}}
        .confirmationDialog("Start a new episode with this cast?",isPresented:$episodeWarning,titleVisibility:.visible,presenting:episodeTarget){ target in
            Button("Start new episode",role:.destructive){model.startEpisode(for:target)}
            Button("Cancel",role:.cancel){model.answer(target){}}
        } message:{_ in
            Text("Keep names, speakers, voices, line order and the Captions in MP4 setting. The new script starts without captions or recordings. " +
                 (model.dirty ? "Unsaved edits will be lost. Cancel and choose Save a copy to keep this episode." :
                                "Saved projects and movies stay intact."))
        }
        .confirmationDialog("Clear all imported lines and edits?",isPresented:$reset,presenting:clearTarget){ target in
            Button("Start over",role:.destructive){model.answer(target){model.stop()}}
            Button("Cancel",role:.cancel){model.answer(target){}}
        } message:{_ in Text("Your saved projects, movies and original files will stay intact.")}
        .confirmationDialog("Replace your unsaved script?",isPresented:$openWarning,titleVisibility:.visible,presenting:openTarget){ target in
            Button("Choose another project",role:.destructive){model.answer(target){model.chooseProject()}}
            Button("Cancel",role:.cancel){model.answer(target){}}
        } message:{_ in Text("Opening a project replaces this draft. Cancel and choose Save a copy first to keep it.")}
    }
    @State private var storyOpen=false
    @State private var performOpen=false
    @State private var episodeTarget:Director.Draft?
    @State private var episodeWarning=false
    @State private var clearTarget:Director.Draft?
    @State private var openTarget:Director.Draft?
    @State private var openWarning=false
    @State private var reset=false
    private var script: some View {
        let controls=model.controlsID
        return VStack(alignment:.leading,spacing:14){
            HStack{
                Text("Script").font(.system(size:25,weight:.bold)).fixedSize()
                Text("\(model.scene.cues.count) / \(Scene.limit)").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                Spacer(minLength:4)
                Button { if model.accepts(controls) {model.commitCaption(); storyOpen=true} } label:{Label("Story",systemImage:"book")}
                    .keyboardShortcut("t",modifiers:[.option,.command])
                    .help("Turn a story into lines for two characters (⌥⌘T)")
                Button { if model.accepts(controls) {model.commitCaption(); performOpen=true} } label:{Label("Perform",systemImage:"theatermasks").fixedSize()}
                    .keyboardShortcut("p",modifiers:[.option,.command])
                    .help("Have both characters act the whole scene together (⌥⌘P)")
                Button { if model.accepts(controls) {model.restoreLines()} } label:{Image(systemName:"arrow.uturn.backward")}
                    .accessibilityLabel("Undo " + (model.undoAction ?? "line change"))
                    .help("Undo " + (model.undoAction ?? "line change") + " (⌥⌘Z)")
                    .keyboardShortcut("z",modifiers:[.option,.command])
                    .disabled(model.undoAction==nil)
                Button { if model.accepts(controls) {model.restoreLines(redo:true)} } label:{Image(systemName:"arrow.uturn.forward")}
                    .accessibilityLabel("Redo " + (model.redoAction ?? "line change"))
                    .help("Redo " + (model.redoAction ?? "line change") + " (⌥⌘Y)")
                    .keyboardShortcut("y",modifiers:[.option,.command])
                    .disabled(model.redoAction==nil)
                Button { if model.accepts(controls) {model.add()} } label:{ Label("Add line",systemImage:"plus") }
                    .keyboardShortcut("l").help("Add line (⌘L)")
                    .disabled(model.scene.cues.count==Scene.limit)
            }.id(controls)
            HStack(spacing:18){
                name(.peach,$model.scene.peach)
                name(.sky,$model.scene.sky)
            }.id(model.scriptID)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing:6){
                        ForEach(Array(model.scene.cues.enumerated()),id:\.element.id) { i,line in
                            summary(i,line).id(line.id)
                        }
                    }.padding(.trailing,6)
                    .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { _ in
                        scrollToSelection(reader)
                    }
                }
                .onChange(of:model.index,initial:true){ _,_ in scrollToSelection(reader) }
                .onChange(of:model.scene.cues.map(\.id)){ _,_ in scrollToSelection(reader) }
            }.frame(minHeight:128)
            if model.scene.cues.indices.contains(model.index) {
                let line=model.scene.cues[model.index]
                row(model.index,line).id(line.id)
            }
            Text(model.safetyNote)
                .foregroundStyle(model.unprotected ? Color.warmCue : .white.opacity(0.69)).font(.callout).fixedSize(horizontal:false,vertical:true)
        }.padding(24).disabled(model.busy)
    }
    private func scrollToSelection(_ reader:ScrollViewProxy){
        guard model.scene.cues.indices.contains(model.index) else {return}
        let id=model.scene.cues[model.index].id
        // A restored script can change both the selection and the scroll
        // extent in one pass. Wait for layout and ignore stale selections.
        DispatchQueue.main.async {
            guard model.scene.cues.indices.contains(model.index),
                  model.scene.cues[model.index].id==id else {return}
            let edge:UnitPoint? = model.index==0 ? .top : model.index==model.scene.cues.count-1 ? .bottom : nil
            reader.scrollTo(id,anchor:edge)
        }
    }
    private func summary(_ i:Int,_ line:Cue)->some View {
        let controls=model.controlsID
        let selected=model.index==i
        let tint=line.actor.tint
        let actor=model.scene.name(for:line.actor)
        let take=line.missingName != nil ? "Missing" : line.recording.map {String(format:"%.2f s",$0.seconds)} ?? "No audio"
        let words=line.words.isEmpty ? "Add a caption" : line.words
        return Button { if model.accepts(controls) {model.focus(i)} } label:{
            HStack(spacing:12){
                Text(String(format:"%02d",i+1)).font(.system(.headline,design:.monospaced))
                    .foregroundStyle(Color.wine).frame(width:36,height:27).background(tint,in:Capsule())
                VStack(alignment:.leading,spacing:3){
                    HStack(spacing:8){
                        Text(actor).font(.headline).foregroundStyle(tint).lineLimit(2).fixedSize(horizontal:false,vertical:true)
                        Text(line.voice.rawValue).font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(words).lineLimit(1).foregroundStyle(line.words.isEmpty ? Color.warmCue:Color.cream)
                }.frame(maxWidth:.infinity,alignment:.leading)
                Text(take).font(.callout).monospacedDigit().fixedSize()
                    .foregroundStyle(line.recording==nil ? Color.warmCue : Color.cream.opacity(0.72))
            }
            .padding(.horizontal,12).padding(.vertical,9).contentShape(Rectangle())
            .background(selected ? tint.opacity(0.13) : Color.velvet,in:RoundedRectangle(cornerRadius:11))
            .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(selected ? tint : Color.clear,lineWidth:1.5))
        }.buttonStyle(.plain).id(controls)
        .keyboardShortcut(KeyEquivalent(Character(String(i+1))),modifiers:.command)
        .help("Select line \(i+1) (⌘\(i+1))")
        .accessibilityLabel("Line \(i+1), \(actor), \(line.voice.rawValue), \(words), \(take)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func name(_ actor:Actor,_ value:Binding<String>)->some View{
        let session=model.scriptID
        let current=Binding(get:{value.wrappedValue},set:{newName in
            guard model.scriptID==session, !model.busy, value.wrappedValue != newName else {return}
            value.wrappedValue=newName
        })
        return HStack {
            Image(systemName:actor == .peach ? "cat.fill" : "hare.fill").foregroundStyle(actor.tint).font(.title2)
            ScriptField(actor.rawValue,text:current,label:actor.rawValue+" character name",maximum:18)
                .help("Use up to 18 characters per name.")
        }
    }
    // Bind by UUID so a stale field cannot change its new neighbor during reordering.
    private func edit<T>(_ line:Cue,_ property:KeyPath<Cue,T>,_ change:@escaping (T,UUID)->Void)->Binding<T>{
        Binding(get:{
            (model.scene.cues.first(where:{$0.id==line.id}) ?? line)[keyPath:property]
        },set:{change($0,line.id)})
    }
    private func readingGuide(_ timing:CaptionTiming)->some View {
        let clock:String
        let interval:String
        if let start=timing.startMS, let end=timing.endMS {
            clock=String(format:"%.3f–%.3f s",Double(start)/1000,Double(end)/1000)
            interval=String(format:"From %.3f to %.3f seconds.",Double(start)/1000,Double(end)/1000)
        } else {
            clock=String(format:"%.3f s long",Double(timing.frames)/Double(Dialogue.fps))
            interval="\(clock). Add the earlier recordings to see the start time."
        }
        let words=timing.words==1 ? "1 word" : "\(timing.words) words"
        let advice:String
        switch (timing.short,timing.fast) {
        case (true,true): advice="Short and fast · Try a longer take"
        case (true,false): advice="Short · Try at least 1 second"
        case (false,true): advice="Fast · Try \(timing.target) characters or fewer"
        case (false,false): advice=""
        }
        let characters=timing.characters==1 ? "1 character" : "\(timing.characters) characters"
        let detail="Caption timing. \(interval) \(timing.frames) frames. \(words), \(characters). \(advice)"
        let guide="Aim for at least 1 second and up to \(CaptionTiming.charactersPerSecond) characters per second, including spaces. This guide does not affect export."
        return HStack(spacing:7) {
            Label(clock,systemImage:"clock").monospacedDigit()
            Text("\(timing.frames) frames · \(words)").foregroundStyle(.white.opacity(0.8))
            Spacer(minLength:0)
            if !advice.isEmpty { Text(advice).foregroundStyle(Color.warmCue) }
        }
        .font(.callout).fixedSize(horizontal:false,vertical:true)
        .help("\(detail)\n\(guide)")
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("\(detail) \(guide)")
    }
    /// How long to wait before this line, and how the voices sit together.
    private func pacing(_ i:Int,_ line:Cue)->some View {
        let controls=model.controlsID
        let now=model.scene.heard(i) ?? line.pause
        let time=String(format:"%.2f s",Double(abs(now ?? 0))/Double(Dialogue.fps))
        let title=i==0 ? "Opens the scene" : now.map {$0<0 ? "Overlaps by \(time)" : $0==0 ? "No pause before" : "\(time) pause before"} ?? "Pause as recorded"
        func step(_ by:Int) {if model.accepts(controls) {model.setPause((now ?? 6)+by,on:line.id)}}
        return HStack(spacing:10) {
            if i>0 {
                Stepper(title) {step(2)} onDecrement:{step(-2)}
                    .monospacedDigit().fixedSize()
                    .help("How long to wait after the previous line. Go below zero to talk over it.")
                    .accessibilityLabel("Pause before line \(i+1)").accessibilityValue(title)
            } else {Text(title).foregroundStyle(.white.opacity(0.72))}
            Spacer()
            Menu("Timing") {
                Button("Natural timing for all lines") {if model.accepts(controls) {model.setTiming(natural:true)}}
                Button("As recorded for all lines") {if model.accepts(controls) {model.setTiming(natural:false)}}
                Divider()
                Toggle("Match voices and room",isOn:Binding(get:{model.scene.blend},set:{ on in if model.accepts(controls) {model.setBlend(on)} }))
            }.menuStyle(.button).buttonStyle(.bordered).fixedSize().help("Time every line by its words, or bring all lines to one loudness and room")
        }.id(controls)
    }
    private func row(_ i:Int,_ line:Cue)->some View{
        let controls=model.controlsID
        let target=model.draft
        let color=line.actor.tint
        let caption=edit(line,\.caption){model.typeCaption($0,on:$1)}
        let lettering=StageText.caption(line)
        return VStack(alignment:.leading,spacing:8){
            HStack(spacing:10){
                Text("Line \(i+1)").font(.headline).foregroundStyle(color)
                Picker("Speaker",selection:edit(line,\.actor){model.setSpeaker($0,on:$1)}){
                    ForEach(Actor.allCases,id:\.self){actor in
                        Text(model.scene.name(for:actor)).tag(actor)
                    }
                }.labelsHidden().frame(maxWidth:.infinity)
                .help(model.scene.name(for:line.actor))
                Button { if model.accepts(controls) {model.move(i,-1)} } label:{ Image(systemName:"arrow.up") }
                    .keyboardShortcut(.upArrow,modifiers:[.command,.option]).help("Move line up (⌥⌘↑)")
                    .accessibilityLabel("Move line up").disabled(i==0)
                Button { if model.accepts(controls) {model.move(i,1)} } label:{ Image(systemName:"arrow.down") }
                    .keyboardShortcut(.downArrow,modifiers:[.command,.option]).help("Move line down (⌥⌘↓)")
                    .accessibilityLabel("Move line down").disabled(i==model.scene.cues.count-1)
                Button { if model.accepts(controls) {model.drop(i)} } label:{Image(systemName:"trash")}.accessibilityLabel("Remove line")
                    .disabled(model.scene.cues.count<=2)
            }.id(controls)
            ScriptField("Write the caption",text:caption,label:"Caption for line \(i+1)",maximum:100,multiline:true,
                        finished:{model.endCaption(on:line.id)})
                .padding(12).background(Color.wine.opacity(0.78),in:RoundedRectangle(cornerRadius:10))
                .help("Use up to 100 characters per caption.").onTapGesture{ if model.accepts(controls) {model.focus(i)} }
            if let timing=model.scene.captionTiming(at:i) { readingGuide(timing) }
            if let issue=Stage.issue(model.scene,i) {
                Label(issue,systemImage:"exclamationmark.triangle.fill").foregroundStyle(Color.warmCue)
            } else if model.scene.drawCaptions && lettering.compact {
                Text("Compact caption · \(lettering.rows.count) rows. Shorten it for easier reading.")
                    .font(.callout).foregroundStyle(Color.warmCue)
            }
            HStack(spacing:10) {
                Picker("Voice",selection:edit(line,\.voice){model.setVoice($0,on:$1)}){
                    ForEach(Voice.allCases,id:\.self){ voice in Text(voice.rawValue).tag(voice) }
                }.pickerStyle(.segmented).labelsHidden()
                if line.voice != .natural {
                    Button {model.listenOriginal(for:target)} label:{
                        Label(model.originalTitle,systemImage:model.listeningOriginal ? "stop.fill" : "waveform")
                    }.fixedSize().disabled(!model.canCompareOriginal)
                        .keyboardShortcut("b",modifiers:[.option,.command])
                        .help("Hear this take from the start without changing its voice or your movie (⌥⌘B)")
                        .accessibilityIdentifier("CastMe.originalPreview")
                        .id(target)
                }
                Button {model.listen(for:target)} label:{
                    Label(model.listenTitle,systemImage:model.listeningSelected ? "stop.fill" : "play.fill")
                }.fixedSize().disabled(!model.canListen)
                    .keyboardShortcut("l",modifiers:[.option,.command])
                    .help("Play or stop this line with the selected voice (⌥⌘L)")
                    .accessibilityIdentifier("CastMe.linePreview")
                    .id(target)
            }
            pacing(i,line)
            HStack(spacing:10){
                Button { if model.accepts(controls) {model.choose(i,line:line.id)} } label:{
                    Label(line.missingName != nil ? "Relink" : line.recording == nil ? "Import audio" : "Replace",systemImage:"waveform")
                }
                Button { if model.accepts(controls) {model.makeVoice(for:target)} } label:{
                    Label(line.recording?.spoken==nil ? "AI voice" : "New voice",systemImage:"sparkles")
                }.fixedSize().disabled(line.words.isEmpty || line.missingName != nil)
                .help("Generate this line on this Mac with \(model.scene.localVoice(for:line.actor).title). Choose voices under Story.")
                if let clip=line.recording {
                    Text(clip.filename).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(String(format:"Take %.2f s",clip.seconds)).monospacedDigit().fixedSize()
                        .help("Original take length. The movie rounds each take up to a whole frame at 24 frames per second.")
                } else if let missing=line.missingName {
                    Text("Missing · \(missing)").lineLimit(1).truncationMode(.middle).foregroundStyle(Color.warmCue)
                } else { Text("No audio yet").foregroundStyle(.white.opacity(0.72)) }
                Spacer(minLength:2)
                Text("\(line.caption.count)/100").font(.caption).foregroundStyle(.white.opacity(0.7))
            }.id(controls)
        }
        .padding(17).background(Color.velvet,in:RoundedRectangle(cornerRadius:16))
        .overlay(RoundedRectangle(cornerRadius:16).strokeBorder(model.index==i ? color : .white.opacity(0.14),lineWidth:1.5))
    }
    private func speakerJumps(_ target:Director.MovieTarget,actor:Actor) -> some View {
        let name=model.scene.name(for:actor)
        let role=name==actor.rawValue ? name : name+" ("+actor.rawValue+")"
        return HStack(spacing:12) {
            Button("Previous") {model.jumpCut(forward:false,speakerOnly:true,for:target)}
                .keyboardShortcut("[",modifiers:[.option,.command])
                .accessibilityLabel("Previous line for "+role)
                .accessibilityHint("Pauses at this speaker’s previous line, wrapping to the last.")
                .help("Previous line for "+role+" (⌥⌘[)")
            Label(name,systemImage:actor == .peach ? "cat.fill" : "hare.fill")
                .foregroundStyle(actor.tint).font(.headline).lineLimit(1)
                .frame(maxWidth:.infinity)
                .help("Selected speaker · "+role)
                .accessibilityLabel("Selected speaker, "+role)
            Button("Next") {model.jumpCut(forward:true,speakerOnly:true,for:target)}
                .keyboardShortcut("]",modifiers:[.option,.command])
                .accessibilityLabel("Next line for "+role)
                .accessibilityHint("Pauses at this speaker’s next line, wrapping to the first.")
                .help("Next line for "+role+" (⌥⌘])")
        }
        .disabled(model.seekingCut)
        .id(target)
    }
    private var preview: some View {
        let controls=model.controlsID
        return VStack(spacing:13) {
            HStack {
                Text(model.player == nil ? "Stage" : "Preview").font(.title2.bold())
                Spacer()
                Toggle("Captions in MP4",isOn:Binding(get:{model.scene.drawCaptions},set:{ value in
                    guard model.accepts(controls), model.scene.drawCaptions != value else {return}
                    model.scene.drawCaptions=value
                })).id(controls)
                    .toggleStyle(.switch).controlSize(.small).fixedSize()
                    .keyboardShortcut("k",modifiers:[.option,.command])
                    .disabled(model.busy)
                    .help("Turn off to add captions in another editor. The script is still available as SRT.")
                Spacer()
                Text(String(format:"%.2f s",model.scene.seconds)).monospacedDigit()
            }
            GeometryReader{geo in
                let scale=min(geo.size.width/1080,geo.size.height/1920)
                Group {
                    if let player=model.player {
                        MovieScreen(player:player)
                            .frame(width:1080*scale,height:1920*scale)
                    } else {
                        Stage(scene:model.scene,index:model.index)
                            .scaleEffect(scale).frame(width:1080*scale,height:1920*scale)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius:19))
                .overlay(RoundedRectangle(cornerRadius:19).stroke(.white.opacity(0.15)))
                .position(x:geo.size.width/2,y:geo.size.height/2)
            }
            if let target=model.movieTarget {
                HStack(spacing:16) {
                    Button("Previous cut",systemImage:"backward.end.fill") {
                        model.jumpCut(forward:false,for:target)
                    }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.leftArrow,modifiers:[.option,.command])
                    .help("Pause at the start of this line, or the previous line if already there (⌥⌘←)")
                    .accessibilityHint("Pauses at the start of this line. Press again for the previous line.")
                    Button {model.selectAtPlayhead(target)} label:{
                        Label("Select line at playhead",systemImage:"arrow.right.to.line")
                    }
                    .keyboardShortcut("j",modifiers:[.option,.command])
                    .help("Pause and select the script line at the current movie frame (⌥⌘J)")
                    .accessibilityHint("Pauses the movie and opens its current line in the script.")
                    Button("Next cut",systemImage:"forward.end.fill") {
                        model.jumpCut(forward:true,for:target)
                    }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.rightArrow,modifiers:[.option,.command])
                    .help("Pause on the first picture of the next line (⌥⌘→)")
                    .accessibilityHint("Pauses at the start of the next line.")
                }
                .disabled(model.seekingCut)
                .id(target)
                if model.scene.cues.indices.contains(model.index) {
                    speakerJumps(target,actor:model.scene.cues[model.index].actor)
                }
            } else {
                Text("1080 × 1920   ·   MP4   ·   Mono").font(.system(.caption,design:.monospaced)).foregroundStyle(.white.opacity(0.68))
            }
            if model.previewStale && model.progress==nil {
                Label("Preview out of date",systemImage:"arrow.clockwise").font(.callout.bold()).foregroundStyle(Color.warmCue)
            }
            let note=model.storyWork?.title ?? model.next
            Text(note).lineLimit(3).multilineTextAlignment(.center).frame(minHeight:36).accessibilityLabel("Status. "+note)
            if model.savingMovie {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel save") {if model.controlsID==controls {model.cancelSave()}}
                }
            } else if let work=model.storyWork {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel voices") {if model.controlsID==controls {model.cancelStory()}}
                }.help(work.title)
            } else if let progress=model.progress {
                ProgressView(value:progress)
                Button("Cancel render"){ if model.controlsID==controls {model.rendering?.cancel()} }
            } else {
                // Finish a story's voices after a cancel, an edit or a new voice.
                let waiting=model.scene.linesToVoice.count
                if waiting>0,!model.scene.story.isEmpty {
                    Button("Make \(waiting) AI voice\(waiting==1 ? "" : "s")",systemImage:"sparkles") { if model.accepts(controls) {model.makeVoices()} }
                        .id(controls).help("Voice the lines that have no take or an outdated AI voice. Your own recordings stay as they are.")
                }
                HStack {
                    Button { if model.accepts(controls) {model.preview()} } label:{
                        Label(model.previewTitle,systemImage:"play.fill")
                    }.disabled(!model.scene.ready || model.busy)
                    Button { if model.accepts(controls) {model.save()} } label:{
                        Label("Save MP4",systemImage:"square.and.arrow.down")
                    }.buttonStyle(.borderedProminent).disabled(model.renderURL==nil || model.busy)
                }.id(controls).controlSize(.large)
                if model.savedMovie != nil {
                    HStack {
                        Button("Show in Finder",systemImage:"folder") { if model.accepts(controls) {model.revealMovie()} }
                            .help("Show the exported movie in Finder")
                        Button("Save SRT…",systemImage:"captions.bubble") { if model.accepts(controls) {model.chooseSubtitles()} }
                            .help("Export the script with the same timing as the movie")
                    }.id(controls).disabled(model.busy)
                }
            }
        }.padding(24).background(Color.black.opacity(0.15))
    }
}

// Type or import a story, check who says what, choose two voices, and only
// then replace the script.
struct StoryDesk: View {
    @ObservedObject var model:Director
    let close:()->Void
    @State private var replacing=false
    @State private var thenVoice=false
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(alignment:.top,spacing:24) {
                source.frame(width:330)
                Divider()
                review.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
            }.frame(maxHeight:.infinity)
            Divider()
            footer
        }
        .padding(24).frame(width:900,height:660)
        .background(Color.wine).foregroundStyle(Color.cream).tint(Color.warmCue).preferredColorScheme(.dark)
        .task {await model.checkStudio()}
        .onDisappear {model.stopSample()}
        .confirmationDialog("Replace the lines in your script?",isPresented:$replacing,titleVisibility:.visible) {
            Button("Replace lines",role:.destructive) {accept(thenVoice)}
            Button("Cancel",role:.cancel) {}
        } message:{Text("The current lines and their recordings leave this script. Saved projects, movies and original files stay intact. Cancel and choose Save a copy to keep them.")}
    }
    private var source: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Your story").font(.title2.bold())
            TextEditor(text:Binding(get:{model.scene.story},set:{model.typeStory($0)}))
                .font(.system(size:15)).scrollContentBackground(.hidden).padding(8)
                .background(Color.velvet,in:RoundedRectangle(cornerRadius:10))
                .disabled(model.busy).accessibilityLabel("Story")
                .overlay(alignment:.topLeading) {
                    if model.scene.story.isEmpty {
                        Text("Tell what happened between two characters. Lines you put in quotation marks are kept word for word.")
                            .foregroundStyle(.white.opacity(0.6)).padding(.horizontal,13).padding(.top,8).allowsHitTesting(false)
                    }
                }
            HStack {
                Button("Import spoken story",systemImage:"waveform") {model.chooseSpokenStory()}
                    .disabled(model.busy || !available)
                    .help("Transcribe your own English recording, up to \(Story.spokenSeconds/60) minutes")
                Spacer()
                Text("\(model.scene.story.count) / \(Story.limit)").monospacedDigit().font(.callout).foregroundStyle(.white.opacity(0.7))
            }
            Text(engine).font(.callout).foregroundStyle(unavailable==nil ? .white.opacity(0.7) : Color.warmCue)
                .fixedSize(horizontal:false,vertical:true)
        }
    }
    private var available:Bool {unavailable==nil}
    private var unavailable:String? {if case .unavailable(let reason)=model.studioState {return reason}; return nil}
    private var engine:String {
        guard let unavailable else {
            return "Dialogue, voices and transcripts come from \(LocalStudio.credit), running in Ollama on this Mac. Nothing is uploaded."
        }
        return "\(unavailable) CastMe can still split your story, and you can record the lines yourself. For AI dialogue and voices, open Ollama with \(LocalStudio.model)."
    }
    @ViewBuilder private var review: some View {
        if let draft=model.suggestion {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text("Check each line").font(.title2.bold())
                    Text("\(draft.lines.count) / \(Scene.limit)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Add line",systemImage:"plus") {
                        model.editSuggestion {$0.lines.append(Story.Line(actor:$0.lines.last?.actor == .peach ? .sky : .peach,text:""))}
                    }.disabled(draft.lines.count>=Scene.limit)
                }
                HStack(alignment:.top,spacing:16) {role(.peach); role(.sky)}
                ForEach(draft.notes,id:\.self) { note in
                    Label(note,systemImage:"exclamationmark.triangle.fill").font(.callout).foregroundStyle(Color.warmCue)
                        .fixedSize(horizontal:false,vertical:true)
                }
                ScrollView {
                    VStack(spacing:8) {
                        ForEach(Array(draft.lines.enumerated()),id:\.element.id) { i,line in row(i,line,draft) }
                    }.padding(.trailing,8)
                }
            }.disabled(model.busy)
        } else {
            VStack(alignment:.leading,spacing:14) {
                Text("Two characters will act it out").font(.title2.bold())
                HStack(spacing:24) {
                    ForEach(Actor.allCases,id:\.self) { actor in
                        Performer(actor:actor).scaleEffect(0.3).frame(width:210,height:225).accessibilityHidden(true)
                    }
                }
                Text("Suggest dialogue, then change any line, speaker, name or voice. Your current script stays as it is until you use the new lines.")
                    .foregroundStyle(.white.opacity(0.8)).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
    private func role(_ actor:Actor) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Image(systemName:actor == .peach ? "cat.fill" : "hare.fill").foregroundStyle(actor.tint)
                TextField(actor.rawValue,text:Binding(get:{(actor == .peach ? model.suggestion?.peach : model.suggestion?.sky) ?? ""},
                    set:{ name in model.editSuggestion {if actor == .peach {$0.peach=name} else {$0.sky=name}} }))
                    .textFieldStyle(.roundedBorder).accessibilityLabel(actor.rawValue+" character name")
            }
            HStack {
                Picker("Voice",selection:Binding(get:{model.scene.localVoice(for:actor)},set:{model.setLocalVoice($0,for:actor)})) {
                    ForEach(LocalVoice.allCases,id:\.self) {Text($0.title).tag($0)}
                }.labelsHidden().accessibilityLabel("Voice for "+actor.rawValue)
                Button("Hear",systemImage:"play.fill") {model.sample(actor)}
                    .help("Hear this voice say the character’s first line").fixedSize()
            }.disabled(!available)
        }.frame(maxWidth:.infinity)
    }
    private func row(_ i:Int,_ line:Story.Line,_ draft:Story.Draft) -> some View {
        func change(_ edit:@escaping (inout Story.Line)->Void) {
            model.editSuggestion { draft in
                if let at=draft.lines.firstIndex(where:{$0.id==line.id}) {edit(&draft.lines[at])}
            }
        }
        func shift(_ by:Int) {
            model.editSuggestion { draft in
                guard let at=draft.lines.firstIndex(where:{$0.id==line.id}),draft.lines.indices.contains(at+by) else {return}
                draft.lines.swapAt(at,at+by)
            }
        }
        let names:[Actor:String]=[.peach:draft.peach.isEmpty ? "Peach" : draft.peach,.sky:draft.sky.isEmpty ? "Sky" : draft.sky]
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:8) {
                Text("\(i+1)").font(.headline).monospacedDigit().foregroundStyle(line.actor.tint).frame(width:18)
                Picker("Speaker",selection:Binding(get:{line.actor},set:{ actor in change {$0.actor=actor} })) {
                    ForEach(Actor.allCases,id:\.self) {Text(names[$0]!).tag($0)}
                }.labelsHidden().frame(maxWidth:190).accessibilityLabel("Speaker for line \(i+1)")
                Spacer()
                Menu("Reaction") {
                    ForEach(Story.reactions,id:\.self) { word in Button(word) {change {$0.text=Story.react(word,to:$0.text)}} }
                    Divider()
                    Button("None") {change {$0.text=Story.react(nil,to:$0.text)}}
                }.menuStyle(.button).buttonStyle(.bordered).fixedSize().accessibilityLabel("Reaction for line \(i+1)").help("Start this line with a short reaction")
                Text("\(line.text.count)/100").font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.7))
                Button {shift(-1)} label:{Image(systemName:"arrow.up")}.accessibilityLabel("Move line \(i+1) up").disabled(i==0)
                Button {shift(1)} label:{Image(systemName:"arrow.down")}.accessibilityLabel("Move line \(i+1) down").disabled(i==draft.lines.count-1)
                Button {model.editSuggestion {$0.lines.removeAll {$0.id==line.id}}} label:{Image(systemName:"trash")}
                    .accessibilityLabel("Remove line \(i+1)").disabled(draft.lines.count<=2)
            }
            TextField("What does \(names[line.actor]!) say?",text:Binding(get:{line.text},set:{ text in change {$0.text=text} }),axis:.vertical)
                .textFieldStyle(.plain).font(.system(size:16,weight:.semibold)).lineLimit(1...4)
                .accessibilityLabel("Line \(i+1)")
        }
        .padding(12).background(Color.velvet,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(line.fits ? line.actor.tint.opacity(0.35) : Color.warmCue,lineWidth:1.5))
    }
    private var footer: some View {
        HStack(spacing:12) {
            if model.busy {
                ProgressView().controlSize(.small)
                Text(model.storyWork?.title ?? "Working…")
                Button("Cancel") {model.cancelStory()}
            } else {
                Text(model.storyStatus).font(.callout).lineLimit(3).fixedSize(horizontal:false,vertical:true)
                    .accessibilityLabel(model.storyStatus.isEmpty ? "" : "Status. "+model.storyStatus)
            }
            Spacer(minLength:8)
            Button("Close",role:.cancel) {close()}.keyboardShortcut(.cancelAction).disabled(model.busy)
            if let draft=model.suggestion {
                Button(draft.source == .model ? "Suggest again" : "Read story again") {model.suggestDialogue(again:draft.source == .model)}
                    .disabled(model.busy)
                Button("Use lines") {use(false)}.disabled(model.busy || !draft.ready)
                Button("Use lines and make voices",systemImage:"sparkles") {use(true)}
                    .buttonStyle(.borderedProminent).disabled(model.busy || !draft.ready || !available)
            } else {
                Button("Suggest dialogue",systemImage:"sparkles") {model.suggestDialogue()}
                    .buttonStyle(.borderedProminent).disabled(model.busy || model.scene.story.isEmpty)
            }
        }.frame(minHeight:44)
    }
    private func use(_ voices:Bool) {
        guard !model.busy else {return}
        thenVoice=voices
        if model.replacesWork {replacing=true} else {accept(voices)}
    }
    private func accept(_ voices:Bool) {
        guard model.acceptSuggestion() else {return}
        if voices {model.makeVoices()}
        close()
    }
}

// Direct both characters, make a few versions, and pick the best one.
struct PerformDesk: View {
    @ObservedObject var model:Director
    let close:()->Void
    @State private var count=2
    @State private var chosen:Director.Version?
    @State private var replacing=false
    @State private var tight:String?
    @State private var warning=false
    // Read once per opening and after each job, not on every redraw.
    @State private var absent:String?
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(alignment:.top,spacing:24) {
                script.frame(width:430)
                Divider()
                direction.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
            }.frame(maxHeight:.infinity)
            Divider()
            footer
        }
        .padding(24).frame(width:900,height:660)
        .background(Color.wine).foregroundStyle(Color.cream).tint(Color.warmCue).preferredColorScheme(.dark)
        .onAppear {absent=model.troupeProblem}
        .onDisappear {model.stopSample()}
        .confirmationDialog("Replace the recordings in your script?",isPresented:$replacing,titleVisibility:.visible,presenting:chosen) { version in
            Button("Use version \(version.number)",role:.destructive) {accept(version)}
            Button("Cancel",role:.cancel) {}
        } message:{_ in Text("Your own recordings leave these lines. Undo brings them back, and your original files stay intact.")}
        .confirmationDialog("This Mac is low on free memory",isPresented:$warning,titleVisibility:.visible,presenting:tight) { _ in
            Button("Perform anyway") {model.perform(count)}
            Button("Cancel",role:.cancel) {}
        } message:{Text($0)}
    }
    private var script: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Direct the scene").font(.title2.bold())
            ScrollView {
                VStack(spacing:8) {
                    ForEach(Array(model.scene.cues.enumerated()),id:\.element.id) { i,line in row(i,line) }
                }.padding(.trailing,8)
            }.disabled(model.busy)
            Text("Sounds are acted, never written in the captions. For a natural read, use commas, “...” and “!” where someone would pause or push.")
                .font(.callout).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal:false,vertical:true)
        }
    }
    private func row(_ i:Int,_ line:Cue) -> some View {
        func change(_ edit:@escaping (inout Cue)->Void) {
            model.direct { scene in if let at=scene.cues.firstIndex(where:{$0.id==line.id}) {edit(&scene.cues[at])} }
        }
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:8) {
                Text("\(i+1)").font(.headline).monospacedDigit().foregroundStyle(line.actor.tint)
                Text(model.scene.name(for:line.actor)).font(.headline).foregroundStyle(line.actor.tint).lineLimit(1)
                Spacer(minLength:4)
                sound("Before",line.opening,Act.allCases,"Sound before line \(i+1)") {act in change {$0.opening=act}}
                sound("After",line.closing,Act.closings,"Sound after line \(i+1)") {act in change {$0.closing=act}}
            }
            Text(line.words.isEmpty ? "No caption yet" : line.words).font(.system(size:15,weight:.semibold))
                .foregroundStyle(line.words.isEmpty ? Color.warmCue : Color.cream).fixedSize(horizontal:false,vertical:true)
        }
        .frame(maxWidth:.infinity,alignment:.leading).padding(12)
        .background(Color.velvet,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(line.actor.tint.opacity(0.35),lineWidth:1.5))
    }
    private func sound(_ title:String,_ now:Act?,_ choices:[Act],_ label:String,_ set:@escaping (Act?)->Void) -> some View {
        Menu(now?.title ?? title) {
            ForEach(choices,id:\.self) { act in Button(act.title) {set(act)} }
            Divider()
            Button("None") {set(nil)}
        }.menuStyle(.button).buttonStyle(.bordered).fixedSize().tint(now==nil ? nil : Color.warmCue)
            .accessibilityLabel(label).accessibilityValue(now?.title ?? "None").help(label)
    }
    private var direction: some View {
        let woman=Binding(get:{model.scene.womanPlays},set:{ actor in model.direct {$0.womanPlays=actor} })
        return VStack(alignment:.leading,spacing:14) {
            VStack(alignment:.leading,spacing:12) {
                Picker("Mood",selection:Binding(get:{model.scene.mood},set:{ mood in model.direct {$0.mood=mood} })) {
                    ForEach(Performance.Mood.allCases,id:\.self) {Text($0.rawValue).tag($0)}
                }.pickerStyle(.segmented)
                Picker("Pace",selection:Binding(get:{model.scene.pace},set:{ pace in model.direct {$0.pace=pace} })) {
                    ForEach(Performance.Pace.allCases,id:\.self) {Text($0.rawValue).tag($0)}
                }.pickerStyle(.segmented)
                Picker("Woman’s voice",selection:woman) {
                    ForEach(Actor.allCases,id:\.self) {Text(model.scene.name(for:$0)).tag($0)}
                }.help("The other character gets the man’s voice")
                Stepper("Make \(count) version\(count==1 ? "" : "s")",value:$count,in:Performance.versions).monospacedDigit()
            }.disabled(model.busy)
            Text("Each version is acted fresh, so they differ. Allow a minute or two for each.")
                .font(.callout).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal:false,vertical:true)
            Divider()
            if let absent {
                Label(absent,systemImage:"exclamationmark.triangle.fill").foregroundStyle(Color.warmCue).fixedSize(horizontal:false,vertical:true)
                Button("Choose CastMe Voices folder…",systemImage:"folder") {model.chooseVoicesFolder(); self.absent=model.troupeProblem}
                    .disabled(model.busy)
                Text("Performances use a separate 4 GB voice engine that stays on this Mac. Everything else in CastMe works without it.")
                    .font(.callout).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal:false,vertical:true)
            } else if model.versions.isEmpty {
                Text("Your versions appear here. Your script stays as it is until you use one.")
                    .foregroundStyle(.white.opacity(0.8)).fixedSize(horizontal:false,vertical:true)
            } else {
                ScrollView {VStack(spacing:8) {ForEach(model.versions.reversed()) {version($0)}}.padding(.trailing,8)}
            }
            Spacer(minLength:0)
            Text("Voices from \(Troupe.credit), made on this Mac with no network access. They are synthetic, so say so when you share.")
                .font(.callout).foregroundStyle(.white.opacity(0.7)).fixedSize(horizontal:false,vertical:true)
        }
    }
    private func version(_ version:Director.Version) -> some View {
        let fits=model.fits(version), playing=model.playing==version.id
        let words:String
        switch version.take.doubts {
        case _ where !fits: words="The script changed after this version."
        case nil: words="Words not checked"
        case .some(let lines) where lines.isEmpty: words="Words match the script"
        case .some(let lines): words="Check line\(lines.count==1 ? "" : "s") \(lines.map {String($0+1)}.joined(separator:", "))"
        }
        let sure=fits && version.take.doubts?.isEmpty==true
        return HStack(spacing:10) {
            Button(playing ? "Stop" : "Play",systemImage:playing ? "stop.fill" : "play.fill") {model.toggle(version)}
                .labelStyle(.iconOnly).accessibilityLabel((playing ? "Stop version " : "Play version ")+String(version.number))
            VStack(alignment:.leading,spacing:3) {
                Text("Version \(version.number)").font(.headline)
                Text(version.request.mood.rawValue+" · "+version.request.pace.rawValue+String(format:" · %.1f s",version.take.seconds))
                    .font(.callout).monospacedDigit().foregroundStyle(.white.opacity(0.75))
                Label(words,systemImage:sure ? "checkmark.circle.fill" : "ear").font(.callout)
                    .foregroundStyle(sure ? Color.cream : Color.warmCue).fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:4)
            Button {model.drop(version)} label:{Image(systemName:"trash")}.accessibilityLabel("Remove version \(version.number)")
            Button("Use") {
                chosen=version
                if model.performanceReplacesRecordings {replacing=true} else {accept(version)}
            }.buttonStyle(.borderedProminent).disabled(!fits).accessibilityLabel("Use version \(version.number)")
        }
        .disabled(model.busy).padding(12).background(Color.velvet,in:RoundedRectangle(cornerRadius:12))
    }
    private var footer: some View {
        let problem=Performance.problem(model.scene)
        return HStack(spacing:12) {
            if model.busy {
                ProgressView().controlSize(.small)
                Text(model.storyWork?.title ?? "Working…").monospacedDigit()
                Button("Cancel") {model.cancelStory()}
            } else {
                let note=problem ?? model.storyStatus
                Text(note).font(.callout).lineLimit(3).fixedSize(horizontal:false,vertical:true)
                    .foregroundStyle(problem==nil ? Color.cream : Color.warmCue).accessibilityLabel(note.isEmpty ? "" : "Status. "+note)
            }
            Spacer(minLength:8)
            Button("Close",role:.cancel) {close()}.keyboardShortcut(.cancelAction).disabled(model.busy)
            Button(model.versions.isEmpty ? "Perform the scene" : "Perform again",systemImage:"theatermasks.fill") {
                tight=model.memoryWarning
                if tight != nil {warning=true} else {model.perform(count)}
            }.buttonStyle(.borderedProminent).disabled(model.busy || absent != nil || problem != nil)
        }.frame(minHeight:44)
    }
    private func accept(_ version:Director.Version) {if model.use(version) {close()}}
}

@MainActor
final class CastMeHost: NSObject, NSApplicationDelegate {
    let model=Director()
    private var approved=false
    #if CASTME_TEST
    static weak var current:CastMeHost?
    var answer:((Director.LeavePrompt) -> Director.Leaving)?
    var restoring:((Director.RestorePrompt) -> Director.Restoring)?
    override init() {super.init(); Self.current=self}
    #endif
    private func mayLeave() -> Bool {
        #if CASTME_TEST
        if let answer {return model.mayLeave(ask:answer)}
        fatalError("Unexpected prompt")
        #else
        return model.mayLeave()
        #endif
    }
    func applicationDidFinishLaunching(_ notification:Notification) {
        #if CASTME_TEST
        // Tests never use the account's own recovery folder.
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("Recovery",isDirectory:true)
        model.startRecovery(at:root) { [unowned self] prompt in
            guard let restoring else {fatalError("Unexpected recovery prompt")}
            return restoring(prompt)
        }
        #else
        do {model.startRecovery(at:try RecoveryStore.home())}
        catch {model.recoveryUnavailable()}
        #endif
    }
    // One question covers both the window and the app it ends.
    func mayClose() -> Bool {
        guard model.leavePrompt != nil else {return true}
        guard mayLeave() else {return false}
        approved=true
        // Quit from the event loop. Inside a main queue block AppKit would
        // wait for media cleanup that needs the same queue to finish.
        NSApp.perform(#selector(NSApplication.terminate(_:)),with:nil,afterDelay:0)
        return false
    }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard approved || mayLeave() else {return .terminateCancel}
        guard let jobs=model.finishJobs() else {return .terminateNow}
        Task {
            await jobs.value
            sender.reply(toApplicationShouldTerminate:true)
        }
        return .terminateLater
    }
}

#if !CASTME_TEST
@main
#endif
struct CastMeApp: App {
    @NSApplicationDelegateAdaptor(CastMeHost.self) private var host
    init() { Movie.workspace.recover() }
    var body: some SwiftUI.Scene {
        Window("CastMe",id:"studio") { Editor(model:host.model,mayClose:{host.mayClose()}) }
        .defaultSize(width:1024,height:810)
        .windowResizability(.contentMinSize)
    }
}
