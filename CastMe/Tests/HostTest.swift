import AppKit
import SwiftUI

// Run the actual app scene, its window and its Quit path. The window stays
// transparent, the app never activates and each mode ends its own process.
@main @MainActor enum HostTest {
    static var prompts=0
    static var offers=0
    static func copies() -> [String] {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("Recovery")
        return ((try? FileManager.default.contentsOfDirectory(atPath:root.path)) ?? []).filter {$0 != ".lock"}
    }
    static func copied() async throws {
        for _ in 0..<500 where copies().filter({$0.hasSuffix(".castme")}).isEmpty {try await Task.sleep(for:.milliseconds(10))}
        check(copies().count==1,"No recovery copy after 5 seconds")
    }
    static func fail(_ reason:String) -> Never {print("FAIL "+reason);exit(1)}
    static func check(_ ok:Bool,_ reason:String) {if !ok {fail(reason)}}
    static func main() {
        setbuf(stdout,nil)
        let center=NotificationCenter.default
        center.addObserver(forName:NSApplication.willFinishLaunchingNotification,object:nil,queue:nil){_ in
            MainActor.assumeIsolated {_=NSApp.setActivationPolicy(.prohibited)}
        }
        center.addObserver(forName:NSWindow.didUpdateNotification,object:nil,queue:nil){ note in
            MainActor.assumeIsolated {(note.object as? NSWindow)?.alphaValue=0}
        }
        center.addObserver(forName:NSApplication.didFinishLaunchingNotification,object:nil,queue:nil){_ in
            // The recovery prompt can arrive before the test's first step.
            MainActor.assumeIsolated {
                CastMeHost.current?.restoring={ prompt in
                    offers+=1
                    let mode=ProcessInfo.processInfo.environment["CASTME_HOST"]
                    check(["later","restored"].contains(mode) && offers==1 && prompt.readable && prompt.detail.contains("Before the crash"),"Unexpected recovery prompt")
                    return mode=="restored" ? .restore : .later
                }
            }
            Task { @MainActor in
                do {try await run()} catch {fail("\(error)")}
            }
        }
        CastMeApp.main()
    }
    static func ended(_ message:String) {
        NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
            print("PASS "+message)
        }
    }
    // A menu or Dock request arrives from the event loop, never from inside
    // a main queue block like this test.
    static func quit() {NSApp.perform(#selector(NSApplication.terminate(_:)),with:nil,afterDelay:0)}
    static func run() async throws {
        try await Task.sleep(for:.milliseconds(400))
        guard let host=CastMeHost.current,
              let window=NSApp.windows.first(where:{$0.styleMask.contains(.closable) && $0.contentView != nil}) else {fail("No app window")}
        let model=host.model
        guard let guardian=window.delegate as? CloseGuard else {fail("SwiftUI replaced the close guard: \(String(describing:window.delegate))")}
        check(guardian.original != nil,"The original window delegate was lost")
        check(window.isDocumentEdited==(offers==1 && model.dirty) && !NSApp.isActive,"Unexpected initial window state")
        let line=model.scene.cues[0].id
        switch ProcessInfo.processInfo.environment["CASTME_HOST"] {
        case "clean":
            host.answer={_ in fail("Clean script asked before closing")}
            ended("clean script closed its window and app without a prompt")
            window.performClose(nil)
        case "edited":
            model.typeCaption("Keep this",on:line)
            try await Task.sleep(for:.milliseconds(200))
            check(window.isDocumentEdited,"Unsaved dot missing")
            host.answer={prompt in prompts+=1;check(prompt.offersSave,"Save missing");return .stay}
            window.performClose(nil)
            try await Task.sleep(for:.milliseconds(200))
            quit()
            try await Task.sleep(for:.milliseconds(200))
            check(prompts==2 && window.isVisible && window.delegate === guardian,"Cancelled close or Quit did not keep the window")
            check(model.dirty && model.scene.cues[0].caption=="Keep this" && model.undoAction=="caption edit","Cancelled close lost the script")
            model.restoreLines()
            try await Task.sleep(for:.milliseconds(200))
            check(!model.dirty && !window.isDocumentEdited,"Undo left the unsaved dot")
            model.restoreLines(redo:true)
            try await copied()
            host.answer={_ in prompts+=1;return .discard}
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
                MainActor.assumeIsolated {check(prompts==3,"Closing asked \(prompts-2) times");check(copies().isEmpty,"Discard kept a recovery copy")}
                print("PASS cancelled close and Quit kept the script, unsaved dot followed Undo, one prompt before closing, discard deleted the recovery copy")
            }
            window.performClose(nil)
        case "story":
            // Open the desk from the script window's own shortcut.
            func press(_ target:NSWindow,_ character:String,_ code:UInt16,_ keys:NSEvent.ModifierFlags) -> Bool {
                target.performKeyEquivalent(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:keys,timestamp:0,
                    windowNumber:target.windowNumber,context:nil,characters:character,charactersIgnoringModifiers:character,isARepeat:false,keyCode:code)!)
            }
            check(press(window,"t",17,[.option,.command]),"Story shortcut was not handled")
            for _ in 0..<100 where window.attachedSheet==nil {try await Task.sleep(for:.milliseconds(30))}
            guard let desk=window.attachedSheet else {fail("The story desk did not open")}
            try await Task.sleep(for:.milliseconds(500))
            check(desk.frame.width>=900 && desk.frame.height>=660,"The story desk is \(desk.frame.size)")
            model.typeStory("“Who took my boat?” asked Fern. “The tide,” said Moss.")
            model.suggestDialogue()
            check(model.suggestion?.lines.count==2 && model.dirty,"The story isn't unsaved work")
            try await copied()
            check(press(desk,"\u{1b}",53,[]),"Escape was not handled")
            for _ in 0..<100 where window.attachedSheet != nil {try await Task.sleep(for:.milliseconds(30))}
            check(window.attachedSheet==nil && !model.scene.story.isEmpty && model.suggestion != nil && window.isDocumentEdited,"Closing the desk lost the story")
            host.answer={prompt in prompts+=1;check(prompt.offersSave,"Save missing");return .discard}
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
                MainActor.assumeIsolated {check(prompts==1 && copies().isEmpty,"Closing with a story kept \(copies())")}
                print("PASS story desk opened from its shortcut, Escape kept the story, and closing asked first")
            }
            window.performClose(nil)
        case "crashed":
            check(model.protection == .on && copies().isEmpty,"Recovery isn't ready")
            for i in model.scene.cues.indices {
                model.focus(i)
                model.replace(i,with:Recording(filename:"Line.wav",samples:Array(repeating:0.25,count:480000)))
            }
            model.focus(0)
            model.typeCaption("Before the crash",on:line)
            try await copied()
            print("PASS app made a recovery copy, then was killed")
            kill(getpid(),SIGKILL)
        case "later":
            check(offers==1 && !model.dirty && !window.isDocumentEdited,"Decide later changed the script")
            host.answer={_ in fail("Clean script asked before closing")}
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
                MainActor.assumeIsolated {check(copies().count==1,"Decide later lost the copy")}
                print("PASS reopened app offered the script, Decide later kept it through a normal close")
            }
            window.performClose(nil)
        case "restored":
            check(offers==1 && model.dirty && window.isDocumentEdited && model.projectName=="Recovered script","The script wasn't restored")
            check(model.scene.cues[0].caption=="Before the crash" && model.scene.cues.allSatisfy {$0.recording?.samples==Array(repeating:0.25,count:480000)},"Restored a different script")
            host.answer={prompt in prompts+=1;check(prompt.offersSave && prompt.detail.contains("recovery copy"),"Wrong close prompt");return .discard}
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
                MainActor.assumeIsolated {check(prompts==1 && copies().isEmpty,"Discard kept \(copies())")}
                print("PASS next launch restored the caption and both takes as unsaved work, discard deleted the copy")
            }
            window.performClose(nil)
        case "rendering","closing":
            for i in model.scene.cues.indices {
                model.focus(i)
                model.replace(i,with:Recording(filename:"Line.wav",samples:Array(repeating:0,count:480000)))
            }
            model.preview()
            while (model.progress ?? 0)<0.05 {
                check(model.busy,"Render ended early. "+model.status)
                try await Task.sleep(for:.milliseconds(10))
            }
            host.answer={prompt in check(!prompt.offersSave,"Busy prompt offered Save");return .discard}
            let closing=ProcessInfo.processInfo.environment["CASTME_HOST"]=="closing"
            let jobs=FileManager.default.temporaryDirectory.appendingPathComponent("dev.chrisoffline.castme.movies")
            func files() -> [String] {(FileManager.default.enumerator(atPath:jobs.path)?.allObjects as? [String] ?? []).filter{$0.hasSuffix(".mp4") || $0.hasSuffix(".caf")}}
            check(!files().isEmpty,"No private render to clean up")
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:nil){_ in
                MainActor.assumeIsolated {
                    check(files().isEmpty,"Quit left \(files())")
                }
                print("PASS \(closing ? "closing the window" : "Quit") during a render waited for cancellation and removed its private movie and audio")
            }
            if closing {window.performClose(nil)} else {quit()}
        default: fail("Choose a host test")
        }
        try await Task.sleep(for:.seconds(15))
        fail("The app did not finish closing")
    }
}
