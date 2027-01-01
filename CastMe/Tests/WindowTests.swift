import AppKit
import SwiftUI
import AVKit

// Only local, unordered windows and in-memory digital silence.
@main @MainActor struct WindowTests {
    static func settle(_ host:NSView) async throws {
        try await Task.sleep(for:.milliseconds(100))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
    }

    static func mounted(_ model:Director, size:NSSize, type:DynamicTypeSize) -> NSWindow {
        let bounds=NSRect(origin:.zero,size:size)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        let host=NSHostingView(rootView:Editor(model:model).dynamicTypeSize(type))
        window.contentView=host
        host.frame=bounds
        return window
    }

    static func stress(_ model:Director) {
        var scene=Scene()
        for _ in 0..<6 {scene.add()}
        scene.peach=String(repeating:"W",count:18)
        scene.sky=String(repeating:"🐇",count:18)
        for i in scene.cues.indices {
            scene.cues[i].caption=String(repeating:"W",count:100)
            let name="\(i)-" + String(repeating:"Wide",count:36) + ".wav"
            scene.cues[i].recording=Recording(filename:name,samples:Array(repeating:0,count:48000))
            scene.cues[i].voice=Voice.allCases[i%3]
        }
        model.scene=scene
        model.focus(7)
    }

    static func press(_ window:NSWindow,_ char:String,_ code:UInt16,
                      _ mods:NSEvent.ModifierFlags = [.command]) async throws -> Bool {
        precondition(!window.isVisible)
        let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:mods,
            timestamp:0,windowNumber:window.windowNumber,context:nil,characters:char,
            charactersIgnoringModifiers:char,isARepeat:false,keyCode:code)!
        let handled=window.performKeyEquivalent(with:event)
        try await settle(window.contentView!)
        precondition(!window.isVisible)
        return handled
    }
    static func descendants(_ view:NSView) -> [NSView] {
        [view]+view.subviews.flatMap(descendants)
    }

    // Send a local key equivalent to the mounted editor only. A plain ⌘L
    // would add a line, so also verify selection and order on every toggle.
    static func listenKey(_ window:NSWindow,_ model:Director,playing:Bool,original:Bool=false) async throws {
        let ids=model.scene.cues.map(\.id), index=model.index
        let voices=model.scene.cues.map(\.voice)
        let before=model.draft
        let start=ContinuousClock.now
        let handled=try await press(window,original ? "b" : "l",original ? 11 : 37,[.option,.command])
        guard handled,
              model.listening==playing, model.listeningOriginal==(playing && original),
              model.listenTitle==(playing && !original ? "Stop line" : "Play line"),
              model.originalTitle==(playing && original ? "Stop original" : "Hear original"),
              model.index==index, model.scene.cues.map(\.id)==ids, model.scene.cues.map(\.voice)==voices else {
            throw StageFailure("Line shortcut expected playing \(playing), original \(original), handled \(handled), changed \(model.draft != before), allowed \(model.canListen), elapsed \(start.duration(to:.now)). \(model.listenTitle), \(model.originalTitle). \(model.status)")
        }
    }

    static func controls(_ window:NSWindow,_ model:Director,size:NSSize) -> NSScrollView {
        precondition(!window.isVisible && model.player==nil && !model.busy)
        let root=window.contentView!
        precondition(root.bounds.size==size)
        let tree=descendants(root)
        let fields=tree.compactMap{$0 as? NSTextField}.filter{$0.isEditable}
        let buttons=tree.compactMap{$0 as? NSButton}.filter{!($0 is NSPopUpButton)}
        let lineActions=buttons.filter{$0.keyEquivalent=="l" && $0.keyEquivalentModifierMask.contains([.command,.option])}
        let originals=buttons.filter{$0.keyEquivalent=="b" && $0.keyEquivalentModifierMask.contains([.command,.option])}
        let speakers=tree.compactMap{$0 as? NSPopUpButton}.filter{!$0.pullsDown}
        let timing=tree.compactMap{$0 as? NSPopUpButton}.filter(\.pullsDown)
        let voices=tree.compactMap{$0 as? NSSegmentedControl}
        guard let list=tree.compactMap({$0 as? NSScrollView}).first,let content=list.documentView
            else {fatalError("No script list")}
        precondition(list.bounds.height>=128 && content.frame.width<=list.bounds.width+1)
        precondition(fields.count==3 && buttons.count>=10 && voices.count==1 && speakers.count==1 && timing.count==1)
        precondition(lineActions.count==1 && lineActions[0].isEnabled==model.canListen,"Missing or unavailable line control")
        let action=lineActions[0].convert(lineActions[0].bounds,to:root)
        let picker=voices[0].convert(voices[0].bounds,to:root)
        precondition(action.width>=90 && abs(action.midY-picker.midY)<=4 && action.minX>=picker.maxX-5,
                     "Line control and voice picker out of alignment \(action), \(picker)")
        let line=model.scene.cues[model.index]
        if line.voice == .natural {
            precondition(originals.isEmpty && !model.canCompareOriginal,"A natural voice has no comparison")
        } else {
            precondition(originals.count==1 && originals[0].isEnabled==model.canCompareOriginal,
                         "Missing or unavailable original control")
            let original=originals[0].convert(originals[0].bounds,to:root)
            precondition(original.width>=100 && abs(original.midY-action.midY)<=4 &&
                         original.minX>=picker.maxX-5 && action.minX>=original.maxX-5,
                         "Original control out of alignment \(original), \(action)")
            let font=voices[0].font ?? NSFont.systemFont(ofSize:NSFont.systemFontSize)
            let longest=Voice.allCases.map {($0.rawValue as NSString).size(withAttributes:[.font:font]).width}.max()!
            precondition(picker.width>=3*(longest+12),"Voice labels squeezed at \(picker.width) points")
        }
        precondition(fields.contains{$0.stringValue==line.caption})
        precondition(voices[0].segmentCount==3 && voices[0].selectedSegment==Voice.allCases.firstIndex(of:line.voice))
        precondition(speakers[0].title==model.scene.name(for:line.actor))
        let controls:[NSView]=fields + buttons + speakers + voices + [list]
        var frames=[NSRect]()
        for control in controls {
            let rect=control.convert(control.bounds,to:root)
            precondition(!control.isHiddenOrHasHiddenAncestor && root.bounds.contains(rect) && rect.width>=20 && rect.height>=16)
            // Button focus rings extend beyond the clickable interior.
            let interior=rect.insetBy(dx:5,dy:4)
            precondition(frames.allSatisfy{!$0.intersects(interior)},"Overlapping controls at \(rect)")
            frames.append(interior)
        }
        return list
    }

    // SwiftUI can finish a restored list's layout after the first display
    // pass. Wait for the actual viewport, without scrolling it from the test.
    static func waitForEdge(_ list:NSScrollView, bottom:Bool) async throws {
        let deadline=ContinuousClock.now.advanced(by:.seconds(3))
        while true {
            let visible=list.documentVisibleRect
            let height=list.documentView!.frame.height
            if bottom ? visible.maxY >= height-1 : visible.minY <= 1 {return}
            guard ContinuousClock.now < deadline else {
                fatalError("Scroll timeout. Visible \(visible) of \(height), bottom \(bottom)")
            }
            try await Task.sleep(for:.milliseconds(30))
            list.window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    static func exerciseLayout(_ size:NSSize, _ type:DynamicTypeSize) async throws {
        let model=Director()
        let window=mounted(model,size:size,type:type)
        defer {model.stop();window.close()}
        let host=window.contentView!
        try await settle(host)
        _=controls(window,model,size:size)
        precondition(!model.canListen && !model.listening && !model.canCompareOriginal)
        stress(model)
        try await settle(host)
        let list=controls(window,model,size:size)
        try await waitForEdge(list,bottom:true)
        print("Layout",size,type,"script viewport",list.bounds.size,"last visible",list.documentVisibleRect.maxY,"document",list.documentView!.frame.height)
        precondition(list.documentView!.frame.height>list.bounds.height)
        precondition(list.documentVisibleRect.maxY>=list.documentView!.frame.height-1)
        let timing=model.scene.captionTiming(at:7)!
        precondition(timing.fast && !timing.short && timing.startMS==7000)
        precondition(model.canListen && model.listenTitle=="Play line")
        try await listenKey(window,model,playing:true)
        _=controls(window,model,size:size)
        try await listenKey(window,model,playing:true,original:true)
        _=controls(window,model,size:size)
        try await listenKey(window,model,playing:true)
        try await listenKey(window,model,playing:false)
        _=controls(window,model,size:size)
        model.scene.cues[7].recording=Recording(filename:"Short.wav",samples:Array(repeating:0,count:12001))
        model.scene.cues[6].recording=nil
        try await settle(host)
        _=controls(window,model,size:size)
        let partial=model.scene.captionTiming(at:7)!
        precondition(partial.fast && partial.short && partial.startMS==nil && partial.frames==7)
        precondition(model.canListen && !model.scene.ready)
        model.scene.cues[6].recording=model.scene.cues[5].recording
        model.scene.cues[7].missingName=model.scene.cues[7].recording!.filename
        model.scene.cues[7].recording=nil
        try await settle(host)
        _=controls(window,model,size:size)
        precondition(!model.scene.ready && model.missingLines==[8])
        precondition(model.scene.captionTiming(at:7)==nil)
        precondition(!model.canListen && !model.listening && !model.canCompareOriginal)
    }

    static func auditionKeys() async throws {
        let model=Director()
        let size=NSSize(width:920,height:735)
        let window=mounted(model,size:size,type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func ignored(_ reason:String) async throws {
            let ids=model.scene.cues.map(\.id), index=model.index
            _=try await press(window,"l",37,[.option,.command])
            guard !model.listening, model.index==index, model.scene.cues.map(\.id)==ids else {
                throw StageFailure("Line shortcut should be unavailable during \(reason).")
            }
        }
        try await settle(host)
        try await ignored("a draft without recordings")
        var scene=Scene()
        for i in scene.cues.indices {
            scene.cues[i].voice = .natural
            scene.cues[i].recording=Recording(filename:"Line \(i+1).wav",samples:Array(repeating:0,count:144000))
        }
        model.scene=scene
        try await settle(host)
        // The previous row can still have a mounted shortcut until redraw.
        let old=model.draft
        model.focus(1)
        try await ignored("a selection change before redraw")
        model.focus(0)
        try await settle(host)
        model.listen(for:old)
        precondition(!model.listening)
        model.importing=true
        try await ignored("an import")
        model.importing=false
        try await settle(host)
        model.progress=0.25
        try await ignored("a render")
        model.progress=nil
        model.scene.cues[1].recording=nil
        model.scene.cues[1].missingName="Missing.wav"
        try await settle(host)
        let editor=try fieldEditor(window,scene.cues[0].caption)
        let plain=try await press(window,"l",37,[])
        precondition(!plain && !model.listening && model.canListen && !model.scene.ready)
        try await listenKey(window,model,playing:true)
        precondition(window.firstResponder===editor && editor.string==scene.cues[0].caption)
        try await listenKey(window,model,playing:false)
        precondition(window.firstResponder===editor && model.renderURL==nil && !model.previewStale)
        try await listenKey(window,model,playing:true)
        replaceText(editor,"A shorter line.")
        try await settle(host)
        precondition(!model.listening && model.scene.cues[0].caption=="A shorter line.")
        try await listenKey(window,model,playing:true)
        let changed=try await press(window,"2",19)
        precondition(changed && model.index==1 && !model.listening && !model.canListen)
        try await ignored("a missing take")
        let back=try await press(window,"1",18)
        precondition(back && model.index==0 && model.canListen)
        model.replace(0,with:Recording(filename:"Short.wav",samples:Array(repeating:0,count:36000)))
        try await settle(host)
        try await listenKey(window,model,playing:true)
        let deadline=ContinuousClock.now.advanced(by:.seconds(8))
        let originalStatus=model.status
        var played=model.linePlayhead ?? 0
        while model.listening && ContinuousClock.now<deadline {
            try await settle(host)
            played=max(played,model.linePlayhead ?? 0)
        }
        guard played>0.1, !model.listening, model.canListen, model.listenTitle=="Play line",
              model.status==originalStatus else {
            throw StageFailure("Silent line did not return to Play line. \(model.status)")
        }
        _=controls(window,model,size:size)
        print("PASS line shortcut with focused caption and incomplete scene, plain L, retired selection, busy controls, missing audio, Stop, edit, selection and natural completion")
    }

    static func originalKeys() async throws {
        let model=Director()
        let size=NSSize(width:920,height:735)
        let window=mounted(model,size:size,type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func blocked(_ reason:String) async throws {
            let before=model.draft
            _=try await press(window,"b",11,[.option,.command])
            guard !model.listening, !model.listeningOriginal, before==model.draft else {
                throw StageFailure("Original shortcut reached \(reason).")
            }
        }
        func waitForPlayhead(_ threshold:Double) async throws -> Double {
            let deadline=ContinuousClock.now.advanced(by:.seconds(8))
            while model.listening && ContinuousClock.now<deadline {
                if let position=model.linePlayhead, position>threshold {return position}
                try await settle(host)
            }
            throw StageFailure("No advance during silent voice comparison. \(model.status)")
        }
        try await settle(host)
        try await blocked("a missing recording")
        var scene=Scene()
        for i in scene.cues.indices {
            scene.cues[i].recording=Recording(filename:"Blank \(i+1).wav",samples:Array(repeating:0,count:144000))
        }
        model.scene=scene
        try await settle(host)
        let held=model.draft
        model.focus(1)
        try await blocked("a different cue before redraw")
        model.focus(0)
        try await settle(host)
        model.listenOriginal(for:held)
        precondition(!model.listening && model.canCompareOriginal)
        model.importing=true
        try await blocked("a busy import")
        model.importing=false
        try await settle(host)
        let changed=model.draft
        model.scene.cues[0].voice = .natural
        try await settle(host)
        _=controls(window,model,size:size)
        try await blocked("a natural voice")
        model.listenOriginal(for:model.draft)
        precondition(!model.listening && model.canListen)
        model.scene.cues[0].voice = .boss
        try await settle(host)
        model.listenOriginal(for:changed)
        precondition(!model.listening && model.canCompareOriginal)
        let editor=try fieldEditor(window,scene.cues[0].caption)
        let plain=try await press(window,"b",11,[])
        precondition(!plain && !model.listening)
        try await listenKey(window,model,playing:true,original:true)
        let stopOriginal=model.draft
        let oldPosition=try await waitForPlayhead(0.65)
        try await listenKey(window,model,playing:true)
        model.listenOriginal(for:stopOriginal)
        precondition(model.listening && !model.listeningOriginal)
        let effectStart=try await waitForPlayhead(0.1)
        precondition(effectStart<oldPosition,"Effect did not start at the beginning")
        let effectPosition=try await waitForPlayhead(0.65)
        let stopEffect=model.draft
        try await listenKey(window,model,playing:true,original:true)
        model.listen(for:stopEffect)
        precondition(model.listeningOriginal && window.firstResponder===editor)
        let originalStart=try await waitForPlayhead(0.1)
        precondition(originalStart<effectPosition,"Original did not start at the beginning")
        try await listenKey(window,model,playing:false,original:true)
        precondition(model.linePlayhead==nil && editor.string==scene.cues[0].caption)
        try await listenKey(window,model,playing:true,original:true)
        replaceText(editor,"Open the gate.")
        try await settle(host)
        precondition(!model.listening && !model.listeningOriginal && model.scene.cues[0].caption=="Open the gate.")
        try await listenKey(window,model,playing:true,original:true)
        let moved=try await press(window,"2",19)
        precondition(moved && !model.listening && !model.listeningOriginal && model.index==1)
        model.replace(1,with:Recording(filename:"New take.wav",samples:Array(repeating:0,count:36000)))
        try await settle(host)
        try await listenKey(window,model,playing:true,original:true)
        _=try await waitForPlayhead(0.1)
        let deadline=ContinuousClock.now.advanced(by:.seconds(8))
        while model.listening && ContinuousClock.now<deadline {try await settle(host)}
        precondition(!model.listening && !model.listeningOriginal && model.originalTitle=="Hear original")
        precondition(model.scene.cues[1].voice == .squeaky && model.linePlayhead==nil && model.renderURL==nil)
        print("PASS original shortcut, two-way silent switch, restart, Stop, natural voice unavailable, stale selection and voice edits, focused typing, replacement and completion")
    }

    static func exerciseKeys() async throws {
        let model=Director()
        let size=NSSize(width:920,height:735)
        let window=mounted(model,size:size,type:.large)
        defer {window.close()}
        try await settle(window.contentView!)
        let add=try await press(window,"l",37)
        precondition(add && model.scene.cues.count==3 && model.index==2)
        stress(model)
        try await settle(window.contentView!)
        let codes:[UInt16]=[18,19,20,21,23,22,26,28]
        for i in 0..<8 {
            let handled=try await press(window,String(i+1),codes[i])
            precondition(handled && model.index==i)
            let list=controls(window,model,size:size)
            if i==0 || i==7 {try await waitForEdge(list,bottom:i==7)}
            if i==0 {precondition(list.documentVisibleRect.minY<=1)}
            if i==7 {precondition(list.documentVisibleRect.maxY>=list.documentView!.frame.height-1)}
        }
        let selected=model.scene.cues[7]
        let arrow:NSEvent.ModifierFlags=[.command,.option,.numericPad,.function]
        let up=String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down=String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let moved=try await press(window,up,126,arrow)
        precondition(moved && model.index==6 && model.scene.cues[6].id==selected.id)
        precondition(model.scene.cues[6].recording?.filename==selected.recording?.filename)
        _=controls(window,model,size:size)
        let back=try await press(window,down,125,arrow)
        precondition(back && model.index==7 && model.scene.cues[7].id==selected.id)
        _=try await press(window,down,125,arrow)
        _=try await press(window,"l",37)
        precondition(model.index==7 && model.scene.cues.count==8)
        model.importing=true
        try await settle(window.contentView!)
        _=try await press(window,"1",18)
        _=try await press(window,up,126,arrow)
        precondition(model.index==7 && model.scene.cues[7].id==selected.id)
        model.importing=false
        print("PASS add, select all eight lines, scroll both ends, move up/down, end bounds and busy lock")
    }

    static func movieClock() {
        var scene=Scene()
        precondition(scene.movieLine(at:.zero)==nil)
        let samples=[12001,16000,14999,18001,19999,48000,48001,576000]
        for i in samples.indices {
            if i>=scene.cues.count {scene.add()}
            scene.cues[i].caption="Line \(i+1)"
            scene.cues[i].recording=Recording(filename:"Take.wav",samples:Array(repeating:0,count:samples[i]))
        }
        var frame=0
        var previous:Int?
        for (i,span) in [7,8,8,10,10,24,25,288].enumerated() {
            for offset in 0..<span {
                let begin=CMTime(value:Int64(frame+offset),timescale:24)
                let end=CMTime(value:Int64((frame+offset+1)*2000-1),timescale:48000)
                precondition(scene.movieLine(at:begin)==i && scene.movieLine(at:end)==i)
                for time in [begin,end] {
                    let earlier=scene.movieCut(at:time,forward:false)
                    let later=scene.movieCut(at:time,forward:true)
                    let back=offset==0 ? previous:frame
                    precondition(earlier?.time==back.map{CMTime(value:Int64($0),timescale:24)})
                    precondition(earlier?.line==back.map{_ in offset==0 ? i-1:i})
                    if i==7 {precondition(later==nil)}
                    else {
                        precondition(later?.line==i+1 && later?.time==CMTime(value:Int64(frame+span),timescale:24))
                    }
                }
            }
            previous=frame
            frame+=span
        }
        precondition(frame==380 && scene.movieLine(at:CMTime(value:380,timescale:24))==7)
        let end=CMTime(value:380,timescale:24)
        precondition(scene.movieCut(at:end,forward:false)?.time==CMTime(value:92,timescale:24))
        precondition(scene.movieCut(at:end,forward:true)==nil)
        for time:CMTime in [.invalid,.indefinite,.positiveInfinity,.negativeInfinity,
                            CMTime(value:-1,timescale:48000),CMTime(value:381,timescale:24)] {
            precondition(scene.movieLine(at:time)==nil)
        }
        // SRT cuts are rounded independently. 958 ms is still inside frame 22.
        precondition(scene.movieLine(at:CMTime(value:958,timescale:1000))==2)
        precondition(scene.movieLine(at:CMTime(value:23,timescale:24))==3)
        print("PASS 380 complete movie frames at both ends, seven cuts, rounded SRT disagreement and exact endpoint")
        print("PASS 1520 previous and next cut checks, first and last picture of each line and movie end")
    }

    static func speakerClock() {
        var scene=Scene()
        precondition(scene.movieTurn(at:.zero,forward:true,selected:0)==nil)
        while scene.cues.count<8 {scene.add()}
        let samples=[12001,16000,14999,18001,19999,48000,48001,576000]
        let start=[0,7,15,23,33,43,67,92,380]
        for i in samples.indices {
            scene.cues[i].caption="Same"
            scene.cues[i].recording=Recording(filename:"Take.wav",samples:Array(repeating:0,count:samples[i]))
        }
        scene.sky=scene.peach
        var checks=0
        for mask in 0..<256 {
            for i in samples.indices {scene.cues[i].actor=(mask & (1<<i))==0 ? .sky:.peach}
            for selection in samples.indices {
                let role=scene.cues[selection].actor
                let turns=samples.indices.filter {scene.cues[$0].actor==role}
                for i in samples.indices {
                    let next=turns.first(where:{$0>i}) ?? turns.first!
                    let prior=turns.last(where:{$0<i}) ?? turns.last!
                    for tick in [start[i]*2000,start[i+1]*2000-1] {
                        let current=CMTime(value:Int64(tick),timescale:48000)
                        for (forward,expected) in [(true,next),(false,prior)] {
                            let cut=scene.movieTurn(at:current,forward:forward,selected:selection)
                            precondition(cut?.line==expected && cut?.time==CMTime(value:Int64(start[expected]),timescale:24))
                            checks+=1
                        }
                    }
                }
            }
        }
        let end=CMTime(value:380,timescale:24)
        precondition(scene.movieTurn(at:end,forward:true,selected:5)?.line==0)
        precondition(scene.movieTurn(at:end,forward:false,selected:0)?.line==6)
        precondition(scene.movieTurn(at:.invalid,forward:true,selected:0)==nil)
        precondition(scene.movieTurn(at:.zero,forward:false,selected:8)==nil)
        precondition(scene.movieTurn(at:.zero,forward:true,selected:-1)==nil)
        precondition(checks==65536)
        print("PASS 65536 speaker jumps across all 256 eight-line role assignments, shared names, solo turns, boundaries and wrapping")
    }

    static func speakerPreview() async throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let folder=root.appendingPathComponent("Studio",isDirectory:true)
        let moved=root.appendingPathComponent("Moved",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:root)}
        let model=Director()
        var scene=Scene()
        scene.drawCaptions=false
        scene.peach="Kai"
        scene.sky="Kai"
        let actors:[Actor]=[.peach,.sky,.sky,.peach,.peach]
        for (i,count) in [36000,12001,16000,12000,14000].enumerated() {
            if i>=scene.cues.count {scene.add()}
            scene.cues[i]=Cue(actor:actors[i],caption:"Turn \(i+1)",voice:.natural,
                              recording:Recording(filename:"Same.wav",samples:Array(repeating:0,count:count)))
        }
        try Project.save(scene,selection:0,to:folder.appendingPathComponent("Episode.castme"))
        try fm.moveItem(at:folder,to:moved)
        let file=moved.appendingPathComponent("Episode.castme")
        let original=try Data(contentsOf:file)
        await model.openProject(file)
        precondition(model.scene.ready && model.index==0 && !model.dirty)
        let window=mounted(model,size:NSSize(width:920,height:735),type:.accessibility5)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func wait(_ check:()->Bool) async throws {
            let deadline=ContinuousClock.now.advanced(by:.seconds(60))
            repeat {
                try await settle(host)
                if check() {return}
            } while ContinuousClock.now<deadline
            throw StageFailure("Timed out waiting for the speaker preview. "+model.status)
        }
        func review(selection:Int=0) async throws {
            model.preview()
            try await wait {!model.busy && model.player?.currentItem?.status == .readyToPlay}
            let player=model.player!
            player.pause()
            let ok=await player.seek(to:.zero,toleranceBefore:.zero,toleranceAfter:.zero)
            precondition(ok && model.index==selection && model.scene.cues.map(\.actor)==actors && !window.isVisible)
            try await settle(host)
            let buttons=descendants(host).compactMap{$0 as? NSButton}
            let controls=buttons.filter{["[","]"].contains($0.keyEquivalent) && $0.keyEquivalentModifierMask.contains([.option,.command])}
            let rects=controls.map{$0.convert($0.bounds,to:host)}.sorted{$0.minX<$1.minX}
            guard rects.count==2,rects.allSatisfy({host.bounds.contains($0) && $0.width>35}),
                  rects[1].minX-rects[0].maxX>60,abs(rects[0].midY-rects[1].midY)<3 else {
                throw StageFailure("Speaker controls out of bounds. \(rects)")
            }
        }
        func step(_ forward:Bool,_ frame:Int64,_ line:Int) async throws {
            let retired=model.movieTarget!, selection=model.index, dirty=model.dirty, render=model.renderURL
            let handled=try await press(window,forward ? "]":"[",forward ? 30:33,[.command,.option])
            try await wait {!model.seekingCut}
            let name=model.scene.name(for:actors[selection])
            guard handled,model.player?.rate==0,model.player?.currentTime()==CMTime(value:frame,timescale:24),
                  model.status=="\(name) · Line \(line) of 5.",model.dirty==dirty,model.index==selection,model.renderURL==render
                  else {throw StageFailure("Speaker key handled \(handled), expected frame \(frame). "+model.status)}
            precondition(!model.jumpCut(forward:!forward,speakerOnly:true,for:retired))
        }
        try await review()
        try await step(true,33,4)
        try await step(true,39,5)
        try await step(true,0,1)
        try await step(false,39,5)
        let scrubbed=await model.player!.seek(to:CMTime(value:19,timescale:24),toleranceBefore:.zero,toleranceAfter:.zero)
        precondition(scrubbed)
        try await step(true,33,4)
        let old=model.movieTarget!
        precondition(model.jumpCut(forward:false,speakerOnly:true,for:old))
        precondition(!model.jumpCut(forward:true,speakerOnly:true,for:old))
        let picker=model.beginChoice()!
        model.answer(picker){}
        precondition(!model.seekingCut && !model.jumpCut(forward:true,speakerOnly:true,for:old))
        print("PASS hidden speaker keys reached frames 33, 39, 0, 39 and 33 from a moved episode, identical names, intervening scrub and cancelled pending jump")

        // A damaged embedded take cannot borrow its neighbor's role or timing.
        let damaged=root.appendingPathComponent("Episode.castme")
        let offset=44+original[8..<12].reduce(0){$0*256+Int($1)}
        var broken=original
        broken[offset+1] ^= 1
        try broken.write(to:damaged)
        await model.openProject(damaged)
        precondition(model.missingLines==[1] && !model.scene.ready && model.movieTarget==nil)
        var shorter=scene.cues[0]
        shorter.recording=Recording(filename:"Same.wav",samples:Array(repeating:0,count:12000))
        let wav=root.appendingPathComponent("Same.wav")
        try Dialogue.lineWAV(shorter,original:true).write(to:wav)
        await model.importTake(wav,for:model.draft)?.value
        precondition(model.scene.frames==[6,7,8,6,7] && model.undoAction=="relink")
        try await review()
        precondition(!model.jumpCut(forward:false,speakerOnly:true,for:old))
        try await step(true,21,4)
        let relinked=model.movieTarget!
        model.restoreLines()
        precondition(model.missingLines==[1] && model.player==nil && !model.scene.ready)
        model.restoreLines(redo:true)
        precondition(model.scene.ready && model.scene.cues.map(\.actor)==actors)
        let repaired=root.appendingPathComponent("Repaired.castme")
        await model.saveProject(to:repaired)
        await model.openProject(repaired)
        precondition(!model.dirty && model.missingLines.isEmpty && model.scene.frames==[6,7,8,6,7])
        try await review()
        precondition(!model.jumpCut(forward:true,speakerOnly:true,for:relinked))
        try await step(true,21,4)
        let mp4=root.appendingPathComponent("Repaired.mp4"), srt=root.appendingPathComponent("Repaired.srt")
        let checked=try Data(contentsOf:model.renderURL!)
        model.saveMovie(to:mp4)
        try await wait {!model.busy}
        precondition(model.savedMovie==mp4)
        try await step(false,0,1)
        try await step(false,27,5)
        model.saveSubtitles(to:srt)
        let exports=try Data(contentsOf:mp4), text=try String(contentsOf:srt,encoding:.utf8)
        let untouched=try Data(contentsOf:file),unrepaired=try Data(contentsOf:damaged)
        precondition(checked==exports && untouched==original && unrepaired==broken)
        precondition(text.contains("00:00:00,875 --> 00:00:01,125\r\nTurn 4"))
        let beforeEdit=model.movieTarget!
        let selected=try await press(window,"j",38,[.option,.command])
        precondition(selected && model.index==4 && model.scene.cues[4].actor == .peach && model.savedMovie==mp4)
        print("PASS shorter relink, Undo, Redo and reopening, speaker cut 33 to 21, old requests refused, exact reviewed MP4 and SRT at 875 ms, both input projects intact")
        model.focus(1)
        model.scene.cues[1].caption="New reply."
        model.scene.sky=String(repeating:"W",count:18)
        precondition(model.previewStale && model.savedMovie==nil && model.renderURL==nil)
        let revision=root.appendingPathComponent("Revision.castme")
        await model.saveProject(to:revision)
        await model.openProject(revision)
        try await review(selection:1)
        precondition(!model.jumpCut(forward:true,speakerOnly:true,for:beforeEdit))
        try await step(true,6,2)
        try await step(true,13,3)
        try await step(true,6,2)
        try await step(false,13,3)
        let newMovie=root.appendingPathComponent("Revision.mp4"),newSRT=root.appendingPathComponent("Revision.srt")
        let newRender=try Data(contentsOf:model.renderURL!)
        model.saveMovie(to:newMovie)
        try await wait {!model.busy}
        model.saveSubtitles(to:newSRT)
        let revised=try String(contentsOf:newSRT,encoding:.utf8)
        let final=try Data(contentsOf:newMovie),oldMovie=try Data(contentsOf:mp4),oldText=try String(contentsOf:srt,encoding:.utf8)
        precondition(newRender==final && oldMovie==checked && oldText==text)
        precondition(revised==text.replacingOccurrences(of:"Turn 2",with:"New reply."))
        print("PASS reopened revised caption on the other speaker, 18-character name, cuts 6, 13, 6 and 13, unchanged old MP4 and SRT and exact fresh exports")
    }

    static func changedCut() async throws {
        let model=Director()
        defer {model.stop()}
        func take(_ samples:Int)->Recording {
            Recording(filename:"Take.wav",samples:Array(repeating:0,count:samples))
        }
        model.replace(0,with:take(12001))
        model.replace(1,with:take(48000))
        model.scene.drawCaptions=false
        var retired=[Director.MovieTarget]()
        for (step,expected) in [1,0,1,0].enumerated() {
            switch step {
            case 1:model.replace(0,with:take(36000))
            case 2:model.restoreLines()
            case 3:model.restoreLines(redo:true)
            default:break
            }
            precondition(model.scene.frames[0]==(expected==1 ? 7:18))
            model.preview()
            let deadline=ContinuousClock.now.advanced(by:.seconds(40))
            while model.busy || model.player?.currentItem?.status != .readyToPlay {
                if (!model.busy && model.player==nil) || ContinuousClock.now>deadline {
                    throw StageFailure("Revised movie did not start. "+model.status)
                }
                try await Task.sleep(for:.milliseconds(20))
            }
            let player=model.player!,beforeJump=model.movieTarget!
            player.pause()
            let ok=await player.seek(to:CMTime(value:12,timescale:24),toleranceBefore:.zero,toleranceAfter:.zero)
            precondition(ok && retired.allSatisfy{!model.selectAtPlayhead($0)})
            precondition(model.jumpCut(forward:expected==0,for:beforeJump) && model.seekingCut)
            precondition(!model.selectAtPlayhead(beforeJump) && !model.jumpCut(forward:false,for:beforeJump))
            while model.seekingCut {
                guard ContinuousClock.now<deadline else {throw StageFailure("Cut seek timed out")}
                try await Task.sleep(for:.milliseconds(10))
            }
            let target=model.movieTarget!
            precondition(target != beforeJump && !model.selectAtPlayhead(beforeJump))
            let cut=CMTime(value:expected==1 ? 7:18,timescale:24)
            guard player.currentTime()==cut,player.rate==0,model.status=="Jumped to line 2 of 2." else {
                throw StageFailure("Landed at \(player.currentTime().seconds), expected \(cut.seconds)")
            }
            let back=await player.seek(to:CMTime(value:12,timescale:24),toleranceBefore:.zero,toleranceAfter:.zero)
            precondition(back)
            let action=model.undoAction,dirty=model.dirty
            precondition(model.selectAtPlayhead(target) && model.index==expected)
            precondition(!model.selectAtPlayhead(target) && model.player==nil && model.movieTarget==nil)
            precondition(model.renderURL != nil && !model.previewStale && !model.scene.drawCaptions)
            precondition(model.undoAction==action && model.dirty==dirty)
            retired.append(target)
        }
        print("PASS frame 12 selected lines 2, 1, 2, 1 after same-name replacement, Undo and Redo without baked captions")
        print("PASS paused at cuts 7, 18, 7, 18, pending jump and expired selection refused, no caption rounding")
    }

    static func retiredSeeks() async throws {
        let model=Director()
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer {model.stop();try? FileManager.default.removeItem(at:root)}
        func take(_ samples:Int)->Recording {
            Recording(filename:"Take.wav",samples:Array(repeating:0,count:samples))
        }
        model.replace(0,with:take(12001))
        model.replace(1,with:take(48000))
        var other=model.scene
        other.peach="New cast"
        other.cues[0].caption="The next episode."
        let project=root.appendingPathComponent("Scene.castme")
        try Project.save(other,selection:1,to:project)
        let source=try Data(contentsOf:project)
        func start() async throws -> Director.MovieTarget {
            model.preview()
            let deadline=ContinuousClock.now.advanced(by:.seconds(60))
            while model.busy || model.player?.currentItem?.status != .readyToPlay {
                if (!model.busy && model.player==nil) || ContinuousClock.now>deadline {
                    throw StageFailure("Timed out waiting for silent preview. "+model.status)
                }
                try await Task.sleep(for:.milliseconds(20))
            }
            let player=model.player!,target=model.movieTarget!
            player.pause()
            let ok=await player.seek(to:.zero,toleranceBefore:.zero,toleranceAfter:.zero)
            precondition(ok && model.jumpCut(forward:true,for:target) && model.seekingCut)
            return target
        }
        let first=try await start()
        // These retirements happen before control yields to a seek callback.
        model.replace(0,with:take(36000))
        let note=model.status
        try await Task.sleep(for:.milliseconds(75))
        precondition(!model.seekingCut && model.status==note && !model.selectAtPlayhead(first))
        precondition(model.player==nil && model.previewStale && model.scene.frames[0]==18)
        let second=try await start()
        model.preview()
        precondition(!model.seekingCut && !model.jumpCut(forward:true,for:second))
        let replay=model.movieTarget
        try await Task.sleep(for:.milliseconds(100))
        precondition(replay != nil && replay==model.movieTarget && model.status=="Your movie is ready to save.")
        let cancelled=try await start()
        let old=model.renderURL
        let nothing=model.chooseProject { nil }
        precondition(nothing==nil && !model.seekingCut && !model.selectAtPlayhead(cancelled))
        precondition(old != nil && model.renderURL==old && model.player?.rate==0)
        // AVKit's own scrub wins if it starts before the keyboard jump
        // completes. The user can only select the picture actually reached.
        let stale=try await start()
        let player=model.player!
        let scrub=CMTime(value:17,timescale:24)
        let scrubbed=await player.seek(to:scrub,toleranceBefore:.zero,toleranceAfter:.zero)
        let deadline=ContinuousClock.now.advanced(by:.seconds(15))
        while model.seekingCut {
            guard ContinuousClock.now<deadline else {throw StageFailure("Scrub superseded jump but selection stayed disabled")}
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(scrubbed && player.currentTime()==scrub && !model.selectAtPlayhead(stale))
        precondition(model.selectAtPlayhead(model.movieTarget!) && model.index==0)
        precondition(model.renderURL==old && !model.previewStale)
        print("PASS native scrub to frame 17 superseded the pending cut at 18. Fresh selection kept the reviewed movie.")
        let third=try await start()
        let job=model.chooseProject { project }
        precondition(job != nil && !model.seekingCut)
        await job?.value
        try await Task.sleep(for:.milliseconds(100))
        precondition(!model.selectAtPlayhead(third) && model.index==1 && model.player==nil && model.renderURL==nil)
        precondition(model.scene.peach==other.peach && model.scene.frames[0]==7 && model.undoAction==nil)
        let reopened=try Data(contentsOf:project)
        precondition(source==reopened && model.status=="Project opened. Ready to preview." && !model.dirty)
        let last=try await start()
        model.startEpisode(for:model.requestEpisode()!)
        try await Task.sleep(for:.milliseconds(100))
        precondition(!model.seekingCut && !model.selectAtPlayhead(last) && model.status.isEmpty)
        precondition(model.scene.cues.allSatisfy{$0.caption.isEmpty && $0.recording==nil})
        print("PASS pending seek retired by same-name replacement, Replay, cancelled Open, project switch and New episode")
    }

    static func exercisePreview() async throws {
        let model=Director()
        var scene=Scene()
        for index in scene.cues.indices {
            scene.cues[index].recording=Recording(filename:"Silent.wav",samples:Array(repeating:0,count:48000))
        }
        model.scene=scene
        let window=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        try await settle(host)
        func surface() -> AVPlayerView? {descendants(host).compactMap{$0 as? AVPlayerView}.first}
        func wait(_ seconds:Int=20,_ check:() -> Bool) async throws {
            let deadline=ContinuousClock.now.advanced(by:.seconds(seconds))
            repeat {
                try await settle(host)
                if check() {return}
            } while ContinuousClock.now < deadline
            fatalError("Preview did not settle. " + model.status + " at " + String(model.progress ?? -1))
        }
        model.move(0,1)
        let fast=model.scene.captionTiming(at:model.index)!
        precondition(fast.fast && fast.startMS==1000 && fast.endMS==2000)
        let started=ContinuousClock.now
        model.preview()
        try await wait(90) {model.progress == nil}
        precondition(model.renderURL != nil,model.status)
        print("Rendered in mounted editor",started.duration(to:.now))
        try await wait {surface() != nil && (model.player?.currentTime().seconds ?? 0)>0.1}
        let first=model.player!
        let movie=model.renderURL!
        precondition(surface()!.player === first && surface()!.bounds.height > 300)
        precondition(surface()!.controlsStyle == .inline && !window.isVisible)
        let arrow:NSEvent.ModifierFlags=[.command,.option,.numericPad,.function]
        let left=String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right=String(UnicodeScalar(NSRightArrowFunctionKey)!)
        func cut(_ forward:Bool,frame:Int64) async throws {
            let pressed=try await press(window,forward ? right:left,forward ? 124:123,arrow)
            try await wait { !model.seekingCut }
            guard pressed,first.rate==0,first.currentTime()==CMTime(value:frame,timescale:24),
                  model.index==1,model.renderURL==movie,model.player===first else {
                throw StageFailure("Cut key handled \(pressed), expected frame \(frame), got \(first.currentTime().seconds) s. "+model.status)
            }
        }
        let prior=model.movieTarget!
        try await cut(false,frame:0)
        try await cut(false,frame:0)
        try await cut(true,frame:24)
        try await cut(true,frame:24)
        try await cut(false,frame:0)
        precondition(!model.selectAtPlayhead(prior))
        guard first.currentItem?.presentationSize==CGSize(width:1080,height:1920),
              surface()?.videoGravity == .resizeAspect else {throw StageFailure("Expected portrait display")}
        print("PASS five Option-Command-arrow actions including both limits, 1080×1920 portrait AVPlayerItem")
        let firstAction=model.movieTarget!
        let native=descendants(host).compactMap{$0 as? NSButton}
        let buttons=native.filter{$0.keyEquivalent=="j"}
        guard buttons.count==1,let button=buttons.first,button.isEnabled,button.keyEquivalentModifierMask.contains([.option,.command]),
              host.bounds.contains(button.convert(button.bounds,to:host)) else {throw StageFailure("Missing selection shortcut")}
        let jumps=native.filter{[left,right].contains($0.keyEquivalent) && $0.keyEquivalentModifierMask.contains([.option,.command])}
        let rects=jumps.map{$0.convert($0.bounds,to:host)}.sorted{$0.minX<$1.minX}
        let middle=button.convert(button.bounds,to:host)
        guard rects.count==2,rects.allSatisfy({host.bounds.contains($0) && $0.width>=22 && abs($0.midY-middle.midY)<=3}),
              rects[0].maxX<=middle.minX,rects[1].minX>=middle.maxX else {
            throw StageFailure("Cut controls out of bounds. \(rects), \(middle)")
        }
        print("PASS cut buttons inside the editor, gaps \(middle.minX-rects[0].maxX) and \(rects[1].minX-middle.maxX) points")
        let oldDraft=model.draft
        first.pause()
        let moved=await first.seek(to:CMTime(value:23,timescale:24),toleranceBefore:.zero,toleranceAfter:.zero)
        precondition(moved && model.index==1)
        let selected=try await press(window,"j",38,[.option,.command])
        precondition(selected && model.index==0 && model.movieTarget==nil && model.draft != oldDraft)
        precondition(!model.selectAtPlayhead(firstAction))
        try await wait {surface()==nil && first.rate==0}
        let firstLine=model.scene.captionTiming(at:model.index)!
        precondition(!firstLine.fast && firstLine.endMS==fast.startMS && model.renderURL==movie)
        let reviewed=try Data(contentsOf:movie)
        let dirty=model.dirty, undo=model.undoAction, redo=model.redoAction
        let voices=model.scene.cues.map(\.voice)
        try await listenKey(window,model,playing:true,original:true)
        try await listenKey(window,model,playing:true)
        try await listenKey(window,model,playing:false)
        let kept=try Data(contentsOf:movie)
        precondition(model.renderURL==movie && reviewed==kept && !model.previewStale)
        precondition(model.dirty==dirty && model.undoAction==undo && model.redoAction==redo)
        precondition(model.scene.cues.map(\.voice)==voices && model.previewTitle=="Replay")
        model.preview()
        try await wait {surface() != nil && (model.player?.currentTime().seconds ?? 0)>0.1}
        precondition(model.renderURL==movie && model.player !== first && surface()!.player === model.player)
        let second=model.player!,secondAction=model.movieTarget!
        second.pause()
        let landed=await second.seek(to:CMTime(value:24,timescale:24),toleranceBefore:.zero,toleranceAfter:.zero)
        precondition(landed && !model.selectAtPlayhead(firstAction) && model.player===second)
        let other=try await press(window,"j",38,[.option,.command])
        precondition(other && model.player==nil && model.index==1 && model.renderURL==movie)
        let afterSeek=try Data(contentsOf:movie)
        precondition(afterSeek==reviewed && model.dirty==dirty && model.undoAction==undo && model.redoAction==redo)
        model.preview()
        try await wait {surface()?.player===model.player && (model.player?.currentTime().seconds ?? 0)>0.1}
        let beforeReplay=model.movieTarget!
        model.preview()
        try await wait {surface()?.player===model.player && (model.player?.currentTime().seconds ?? 0)>0.1}
        precondition(!model.selectAtPlayhead(secondAction) && !model.selectAtPlayhead(beforeReplay))
        let beforeUndo=model.movieTarget!
        let undone=try await press(window,"z",6,[.option,.command])
        try await wait {surface()==nil && !FileManager.default.fileExists(atPath:movie.path)}
        precondition(undone && model.scene.cues[0].id==scene.cues[0].id && model.previewStale && model.renderURL==nil)
        model.preview()
        try await wait(90) {model.progress==nil && model.renderURL != nil}
        let updated=model.renderURL!
        precondition(model.scene.captionTiming(at:0)!.fast)
        precondition(!model.selectAtPlayhead(beforeUndo))
        let editor=try fieldEditor(window,model.scene.cues[model.index].caption)
        replaceText(editor,"A new take.")
        try await wait {surface()==nil && !FileManager.default.fileExists(atPath:updated.path)}
        precondition(model.previewStale && model.renderURL==nil && model.player==nil)
        precondition(!model.scene.captionTiming(at:model.index)!.fast)
        model.preview()
        try await wait(90) {model.progress==nil && model.renderURL != nil}
        let previous=model.renderURL!
        let toggled=try await press(window,"k",40,[.command,.option])
        try await wait {surface()==nil && !FileManager.default.fileExists(atPath:previous.path)}
        precondition(toggled && !model.scene.drawCaptions && model.previewStale && model.savedMovie==nil && model.dirty)
        model.importing=true
        try await settle(host)
        _=try await press(window,"k",40,[.command,.option])
        precondition(!model.scene.drawCaptions)
        model.importing=false
        print("PASS mounted AVKit player, silent advance, selection, replay, edit and caption switch invalidation")
        print("PASS Option-Command-J at frames 23 and 24, stale action during replay and after Undo, byte-identical MP4")
        print("PASS line audition kept the reviewed MP4 byte for byte, with history, dirty state and replay intact")
        print("PASS original and treated comparison preserved the reviewed clip, selected effect and subsequent line Undo")
        print("PASS reading advice follows reorder, selection, Undo and typing without blocking a fast caption or retiring a reviewed movie on selection")
    }

    static func fieldEditor(_ window:NSWindow, _ value:String) throws -> NSTextView {
        guard !window.isVisible, let host=window.contentView,
              let field=descendants(host).compactMap({$0 as? NSTextField}).first(where:{$0.isEditable && $0.stringValue == value}),
              window.makeFirstResponder(field), let editor=field.currentEditor() as? NSTextView else {
            throw StageFailure("Could not focus the expected text field.")
        }
        return editor
    }
    static func replaceText(_ editor:NSTextView, _ value:String) {
        editor.insertText(value,replacementRange:NSRange(location:0,length:editor.string.utf16.count))
        editor.breakUndoCoalescing()
    }
    static func typing() async throws {
        let model=Director()
        let w=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer { w.close() }
        let host=w.contentView!
        try await settle(host)
        func check(_ ok:Bool,_ reason:String) throws {
            guard ok && !w.isVisible else { throw StageFailure(reason) }
        }
        let first=model.scene.cues[0], second=model.scene.cues[1]
        let e=try fieldEditor(w,first.caption)
        for (key,code) in [("l",UInt16(37)),("2",19),("k",40)] {
            let intercepted=try await press(w,key,code,[])
            try check(!intercepted && model.index==0 && model.scene.cues.count==2 && model.scene.drawCaptions,
                      "Plain typing invoked a line or caption command")
        }
        let line="l2k · A café on Mars 🪐"
        replaceText(e,line)
        try await settle(host)
        try check(e.string==line && model.scene.cues[0].caption==line && model.dirty,"Lost caption")
        e.undoManager?.undo()
        try await settle(host)
        try check(e.string==first.caption && model.scene.cues[0].caption==first.caption,"Undo disagrees with script")
        e.undoManager?.redo()
        try await settle(host)
        try check(e.string==line && model.scene.cues[0].caption==line,"Redo disagrees with script")
        let full=String(repeating:"é",count:99)+"🐇"
        replaceText(e,full)
        e.insertText("AB",replacementRange:NSRange(location:0,length:0))
        try await settle(host)
        try check(e.string==full && model.scene.cues[0].caption==full,"Over-limit edit discarded caption suffix")
        replaceText(e,line)
        let down=String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let arrow:NSEvent.ModifierFlags=[.command,.option,.numericPad,.function]
        let moved=try await press(w,down,125,arrow)
        try check(moved && model.index==1 && model.scene.cues[1].id==first.id && w.firstResponder===e,"Reorder lost focus")
        e.insertText("A ",replacementRange:NSRange(location:0,length:0))
        try await settle(host)
        try check(model.scene.cues[1].caption=="A "+line && model.scene.cues[0].caption==second.caption,"Reordered edit reached neighbor")
        _=try await press(w,"1",18)
        try check(model.index==0 && w.firstResponder !== e,"Old field kept focus after selection changed")
        let next=try fieldEditor(w,second.caption)
        try check(next.undoManager?.canUndo != true,"Undo crossed into a different line")
        replaceText(next,"A second moon")
        _=try await press(w,"l",37)
        try check(model.index==2 && model.scene.cues.count==3 && model.scene.cues[0].caption=="A second moon" &&
                  model.scene.cues[1].caption=="A "+line && model.scene.cues[2].caption.isEmpty,"Add lost an in-progress edit")
        let name=try fieldEditor(w,model.scene.peach)
        let long=String(repeating:"🐇",count:18)
        replaceText(name,long)
        name.insertText("X",replacementRange:NSRange(location:0,length:0))
        try await settle(host)
        try check(name.string==long && model.scene.peach==long && model.scene.sky=="Sky","Name limit dropped an existing character")
        replaceText(name,"Mira")
        try await settle(host)
        name.undoManager?.undo()
        try await settle(host)
        try check(name.string==long && model.scene.peach==long,"Speaker undo disagrees with script")
        model.stop()
        try await settle(host)
        let names=descendants(host).compactMap{$0 as? NSTextField}.map{$0.stringValue}
        try check((w.firstResponder !== name || name.string=="Peach") && names.contains("Peach") && model.scene.peach=="Peach" && !model.dirty,"Focused name survived a reset")
        print("PASS focused typing, native undo and redo, grapheme limits, reorder continuity, line selection and add")
    }

    static func lineHistory() async throws {
        let model=Director()
        let window=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func key(_ forward:Bool=false) async throws {
            guard try await press(window,forward ? "y" : "z",forward ? 16 : 6,[.option,.command]) else {throw StageFailure("Missing line history shortcut")}
        }
        try await settle(host)
        let original=model.scene.cues.map(\.id)
        model.add()
        try await settle(host)
        try await key()
        precondition(!model.dirty && model.scene.cues.map(\.id)==original && model.index==0)
        try await key(true)
        precondition(model.dirty && model.index==2)
        let third=model.scene.cues[2].id
        model.replace(2,with:Recording(filename:"Third.wav",samples:Array(repeating:0,count:24000)))
        model.scene.cues[2].caption="We found it."
        model.scene.cues[2].voice = .squeaky
        try await settle(host)
        let field=try fieldEditor(window,"We found it.")
        model.move(2,-1)
        try await settle(host)
        replaceText(field,"Found the key.")
        try await settle(host)
        try await key()
        precondition(model.index==2 && model.scene.cues[2].id==third && model.scene.cues[2].caption=="Found the key.")
        precondition(window.firstResponder === field)
        try await key(true)
        precondition(model.index==1 && model.scene.cues[1].id==third && model.scene.cues[1].caption=="Found the key.")
        model.drop(1)
        try await settle(host)
        precondition(model.scene.cues.map(\.id)==original && window.firstResponder !== field)
        try await key()
        let restored=model.scene.cues[1]
        precondition(model.index==1 && restored.id==third && restored.voice == .squeaky &&
                     restored.caption=="Found the key." && restored.recording?.samples.count==24000)
        model.importing=true
        try await settle(host)
        _=try await press(window,"y",16,[.option,.command])
        precondition(model.scene.cues.count==3 && model.redoAction != nil)
        model.importing=false
        try await settle(host)
        try await key(true)
        precondition(model.scene.cues.count==2)
        try await key()
        let recovered=try fieldEditor(window,"Found the key.")
        replaceText(recovered,"New ending.")
        try await settle(host)
        precondition(model.redoAction==nil && model.scene.cues[1].caption=="New ending.")
        recovered.undoManager?.undo()
        try await settle(host)
        precondition(model.scene.cues[1].caption=="Found the key." && model.scene.cues.count==3)
        let previous=model.draft
        model.replace(1,with:Recording(filename:"Third.wav",samples:Array(repeating:0,count:36000)))
        try await settle(host)
        precondition(model.undoAction=="take replacement" && model.scene.frames[1]==18)
        let latest=model.draft
        try await key()
        precondition(model.scene.frames[1]==12 && model.index==1 && model.redoAction=="take replacement")
        model.listenOriginal(for:latest)
        model.listen(for:previous)
        precondition(!model.listening && model.scene.cues[1].caption=="Found the key.")
        try await key(true)
        precondition(model.scene.frames[1]==18 && model.scene.cues[1].voice == .squeaky)
        print("PASS native take history shortcuts, 12 to 18 frames, current words and voice, stale auditions ignored")
        model.stop()
        try await settle(host)
        precondition(model.undoAction==nil && model.redoAction==nil && !model.dirty)
        print("PASS line history keys, focused caption, intact restored take, busy lock, text undo and reset")
    }

    // Drive the mounted speaker menu and voice segments, then the line keys.
    static func editKeys() async throws {
        let model=Director()
        let window=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func key(_ forward:Bool=false) async throws {
            guard try await press(window,forward ? "y" : "z",forward ? 16 : 6,[.option,.command]) else {throw StageFailure("Missing line history shortcut")}
        }
        func require(_ ok:Bool,_ reason:String) throws {
            guard ok && !window.isVisible else {throw StageFailure(reason+". Undo \(model.undoAction ?? "none"), line \(model.index+1)")}
        }
        func pickSpeaker(_ i:Int) async throws {
            guard let menu=descendants(host).compactMap({$0 as? NSPopUpButton}).first(where:{$0.numberOfItems==2}) else {throw StageFailure("Missing speaker menu")}
            menu.menu!.performActionForItem(at:i)
            try await settle(host)
        }
        func pickVoice(_ i:Int) async throws {
            guard let voices=descendants(host).compactMap({$0 as? NSSegmentedControl}).first(where:{$0.segmentCount==3}) else {throw StageFailure("Missing voice control")}
            voices.selectedSegment=i
            _=voices.sendAction(voices.action,to:voices.target)
            try await settle(host)
        }
        try await settle(host)
        let first=model.scene.cues[0].caption, second=model.scene.cues[1].caption
        try await pickSpeaker(1)
        try require(model.scene.cues[0].actor == .sky && model.undoAction=="speaker change" && model.dirty,"Speaker menu")
        try await pickVoice(0)
        try require(model.scene.cues[0].voice == .natural && model.undoAction=="voice change","Voice control")
        // Choosing the current value again is not an edit.
        let revision=model.draft
        try await pickSpeaker(1)
        try await pickVoice(0)
        try require(model.draft==revision && model.undoAction=="voice change","Repeated choice became an edit")
        _=try await press(window,"2",19)
        try require(model.index==1,"Selection")
        try await key()
        try require(model.index==0 && model.scene.cues[0].voice == .boss && model.scene.cues[0].actor == .sky,"Voice Undo did not return to its line")
        try await key()
        try require(model.scene.cues[0].actor == .peach && !model.dirty && model.undoAction==nil,"Speaker Undo")
        try await key(true)
        try await key(true)
        try require(model.scene.cues[0].actor == .sky && model.scene.cues[0].voice == .natural && model.redoAction==nil,"Speaker and voice Redo")
        try await key()
        try await key()

        // A finished caption is one step. Undo under a focused field shows
        // the restored words before another key can write the old ones back.
        let field=try fieldEditor(window,first)
        replaceText(field,"Did you hide the pizza?")
        replaceText(field,"Did you hide the cake?")
        try await settle(host)
        _=try await press(window,"2",19)
        try require(model.index==1 && model.undoAction=="caption edit","Caption commit on selection")
        _=try await press(window,"1",18)
        let again=try fieldEditor(window,"Did you hide the cake?")
        try await key()
        try require(model.scene.cues[0].caption==first && again.string==first && !model.dirty,"Focused caption Undo. Field shows "+again.string)
        try require(again.undoManager?.canUndo != true,"Text Undo kept steps for replaced words")
        again.insertText("!",replacementRange:NSRange(location:again.string.utf16.count,length:0))
        try await settle(host)
        try require(model.scene.cues[0].caption==first+"!" && model.redoAction==nil,"Typing after Undo")
        try await key()
        try require(model.scene.cues[0].caption==first && again.string==first && model.redoAction=="caption edit","Undo of open typing")
        try await key(true)
        try require(model.scene.cues[0].caption==first+"!" && again.string==first+"!","Redo of open typing")
        try await key()

        // Leaving the field commits it, without needing a new selection.
        let left=try fieldEditor(window,first)
        replaceText(left,"Who ate it?")
        _=window.makeFirstResponder(nil)
        try await settle(host)
        try await settle(host)
        try require(model.undoAction=="caption edit" && model.scene.cues[0].caption=="Who ate it?","Caption commit on blur")
        try await key()
        // Native Undo back to the start leaves no line step.
        let native=try fieldEditor(window,first)
        replaceText(native,"Temporary")
        try await settle(host)
        native.undoManager?.undo()
        try await settle(host)
        _=try await press(window,"2",19)
        try require(model.undoAction==nil && model.scene.cues[0].caption==first && model.scene.cues[1].caption==second && !model.dirty,"Reverted typing left a step")
        // Busy controls keep both history and the scene.
        try await pickSpeaker(0)
        model.importing=true
        try await settle(host)
        _=try await press(window,"z",6,[.option,.command])
        try require(model.scene.cues[1].actor == .peach && model.undoAction=="speaker change","Busy Undo")
        model.importing=false
        try await settle(host)
        try await key()
        try require(model.scene.cues[1].actor == .sky && !model.dirty,"Undo after busy")
        print("PASS mounted speaker menu, voice control and caption history, selection follows Undo, focused field refresh, repeated choices, blur, native text Undo and busy lock")
    }

    // Two roles share the same reply. Move one repeat to the other role,
    // shorten it and follow the cuts through history, a reopened project,
    // the mounted player and both exports.
    static func castChange() async throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:root)}
        func silence(_ n:Int)->Recording {Recording(filename:"Reply.wav",samples:Array(repeating:0,count:n))}
        let model=Director()
        var scene=Scene()
        let actors:[Actor]=[.peach,.sky,.peach,.sky]
        for (i,count) in [12000,24000,14000,24000].enumerated() {
            if i>=scene.cues.count {scene.add()}
            scene.cues[i]=Cue(actor:actors[i],caption:i%2==0 ? "Again?" : "Same reply.",voice:.natural,recording:silence(count))
        }
        let before=root.appendingPathComponent("Before.castme")
        try Project.save(scene,selection:3,to:before)
        let input=try Data(contentsOf:before)
        await model.openProject(before)
        let window=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        func wait(_ check:()->Bool) async throws {
            let deadline=ContinuousClock.now.advanced(by:.seconds(20))
            repeat {
                try await settle(host)
                if check() {return}
            } while ContinuousClock.now<deadline
            throw StageFailure("Timed out in the cast change. "+model.status)
        }
        func review() async throws {
            model.preview()
            try await wait {!model.busy && model.player?.currentItem?.status == .readyToPlay}
            model.player!.pause()
            let ok=await model.player!.seek(to:.zero,toleranceBefore:.zero,toleranceAfter:.zero)
            precondition(ok)
            try await settle(host)
        }
        func cut(_ forward:Bool,_ frame:Int64,_ status:String) async throws {
            _=try await press(window,forward ? "]":"[",forward ? 30:33,[.command,.option])
            try await wait {!model.seekingCut}
            guard model.player?.currentTime()==CMTime(value:frame,timescale:24),model.status==status else {
                throw StageFailure("Expected frame \(frame), "+status+" Found "+model.status)
            }
        }
        precondition(model.index==3 && model.scene.frames==[6,12,7,12])
        try await review()
        try await cut(true,6,"Sky · Line 2 of 4.")
        try await cut(true,25,"Sky · Line 4 of 4.")
        // Picking the same speaker again keeps this reviewed movie.
        let movie=model.renderURL, line=model.scene.cues[3].id
        model.setSpeaker(.sky,on:line)
        model.setVoice(.natural,on:line)
        model.typeCaption("Same reply.",on:line)
        precondition(model.renderURL==movie && movie != nil && !model.dirty && model.undoAction==nil)
        let stale=model.movieTarget!

        model.setSpeaker(.peach,on:line)
        precondition(model.renderURL==nil && model.previewStale && !model.jumpCut(forward:true,speakerOnly:true,for:stale))
        let wav=root.appendingPathComponent("Reply.wav")
        var shorter=model.scene.cues[3]
        shorter.recording=silence(12000)
        try Dialogue.lineWAV(shorter,original:true).write(to:wav)
        await model.importTake(wav,for:model.draft)?.value
        model.typeCaption("My reply.",on:line)
        model.focus(1)
        model.move(1,1)
        func edited() {
            precondition(model.scene.frames==[6,7,12,6] && model.scene.cues.map(\.actor)==[.peach,.peach,.sky,.peach])
            precondition(model.scene.cues.map(\.caption)==["Again?","Again?","Same reply.","My reply."])
        }
        edited()
        let new=try Movie.subtitles(model.scene)
        for (action,selected) in [("line move",1),("caption edit",3),("take replacement",3),("speaker change",3)] {
            precondition(model.undoAction==action)
            model.restoreLines()
            precondition(model.index==selected && model.redoAction==action)
        }
        let restored=try Movie.subtitles(model.scene),started=try Movie.subtitles(scene)
        precondition(restored==started && !model.dirty && model.scene.cues.map(\.actor)==actors && model.undoAction==nil)
        try await review()
        try await cut(true,6,"Sky · Line 2 of 4.")
        for _ in 0..<4 {model.restoreLines(redo:true)}
        edited()
        let redone=try Movie.subtitles(model.scene)
        precondition(redone==new && model.redoAction==nil && model.renderURL==nil)

        model.focus(3)
        let after=root.appendingPathComponent("After.castme")
        await model.saveProject(to:after)
        await model.openProject(after)
        edited()
        precondition(!model.dirty && model.undoAction==nil && model.index==3)
        try await review()
        try await cut(true,6,"Peach · Line 2 of 4.")
        try await cut(true,25,"Peach · Line 4 of 4.")
        try await cut(true,0,"Peach · Line 1 of 4.")
        try await cut(false,25,"Peach · Line 4 of 4.")
        let mp4=root.appendingPathComponent("After.mp4"),srt=root.appendingPathComponent("After.srt")
        let checked=try Data(contentsOf:model.renderURL!)
        model.saveMovie(to:mp4)
        try await wait {!model.busy}
        model.saveSubtitles(to:srt)
        let saved=try Data(contentsOf:mp4),captions=try Data(contentsOf:srt),untouched=try Data(contentsOf:before)
        precondition(saved==checked && captions==new && untouched==input)
        let text=String(decoding:captions,as:UTF8.self)
        precondition(text.contains("4\r\n00:00:01,042 --> 00:00:01,292\r\nMy reply."))
        print("PASS repeated reply moved to the other role, shorter take, new words and order through Undo, Redo, reopening, speaker cuts, exact MP4 and SRT")
    }

    static func captureHistory() async throws {
        let model=Director()
        let script=["You bought a telescope?", "I wanted a closer look.", "At the moon?", "At the dessert menu."]
        var scene=Scene()
        scene.add()
        scene.add()
        for (i,text) in script.enumerated() {
            scene.cues[i].caption=text
            scene.cues[i].voice = i==1 ? .squeaky : .natural
            scene.cues[i].recording=Recording(filename:"Line \(i+1).wav",samples:Array(repeating:0,count:i==1 ? 48001 : 96000))
        }
        model.scene=scene
        model.focus(1)
        model.move(1,1)
        precondition(model.scene.captionTiming(at:model.index)?.startMS==4000)
        model.move(2,-1)
        model.drop(1)
        model.restoreLines()
        let timing=model.scene.captionTiming(at:model.index)!
        precondition(timing.startMS==2000 && timing.endMS==3042 && timing.fast && timing.words==5)
        let window=mounted(model,size:NSSize(width:1080,height:820),type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        try await settle(host)
        try await settle(host)
        precondition(!NSApp.isActive && !window.isVisible && model.undoAction != nil && model.redoAction != nil)
        precondition(model.canListen && !model.listening && model.listenTitle=="Play line")
        precondition(model.canCompareOriginal && model.originalTitle=="Hear original")
        _=controls(window,model,size:NSSize(width:1080,height:820))
        guard let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) else {throw StageFailure("Missing editor render")}
        host.cacheDisplay(in:host.bounds,to:image)
        guard let data=image.representation(using:.png,properties:[:]) else {throw StageFailure("Cannot encode editor render")}
        try data.write(to:URL(fileURLWithPath:"Tests/History.png"),options:.atomic)
        print("PASS fictional four-line editor screenshot after undo")
    }

    // The recovery notes are longer than the standard one. Every control
    // must still fit, at both window sizes and text settings.
    static func recoveryNotes() async throws {
        let folder=FileManager.default.temporaryDirectory
        for size in [NSSize(width:920,height:735),NSSize(width:1024,height:810)] {
            for type in [DynamicTypeSize.large,.accessibility5] {
                for failed in [false,true] {
                    let model=Director()
                    model.scene.cues[0].caption="A very long line for the longest reading guide in the smallest window we support, twice over, here."
                    for i in model.scene.cues.indices {model.scene.cues[i].recording=Recording(filename:"Line.wav",samples:Array(repeating:0,count:24000))}
                    model.recoveryDelay = .seconds(60)
                    if failed {model.recoveryUnavailable()}
                    else {
                        await model.startRecovery(at:folder.appendingPathComponent(UUID().uuidString)) {_ in fatalError("Unexpected prompt")}.value
                    }
                    precondition(model.unprotected==failed && model.safetyNote.contains(failed ? "Crash recovery is off" : "private recovery copy"))
                    let window=mounted(model,size:size,type:type)
                    defer {model.stop();window.close()}
                    let host=window.contentView!
                    try await settle(host)
                    try await settle(host)
                    _=controls(window,model,size:size)
                    if let folder=ProcessInfo.processInfo.environment["CASTME_NOTES_PNG"],let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                        host.cacheDisplay(in:host.bounds,to:image)
                        try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:folder+"/Note-\(Int(size.width))-\(type == .large ? "large" : "ax5")-\(failed ? "failed" : "on").png"))
                    }
                }
            }
        }
        print("PASS recovery notes, on and failed, with every control in bounds at two sizes and two text settings")
    }

    static func episodeKeys() async throws {
        let model=Director()
        let size=NSSize(width:920,height:735)
        let window=mounted(model,size:size,type:.large)
        defer {model.stop();window.close()}
        let host=window.contentView!
        var pending:Director.Draft?
        model.inspectEpisodePrompt={pending=$0}
        func request() async throws -> Director.Draft {
            pending=nil
            guard try await press(window,"n",45,[.option,.command]), let pending else {
                throw StageFailure("No new episode confirmation requested")
            }
            return pending
        }
        stress(model)
        model.move(7,-1)
        try await settle(host)
        let original=model.scene.cues.map(\.id)
        // Dispatch a retired shortcut before SwiftUI has updated the header.
        model.focus(0)
        _=try await press(window,"n",45,[.option,.command])
        precondition(pending==nil)
        model.importing=true
        try await settle(host)
        _=try await press(window,"n",45,[.option,.command])
        precondition(pending==nil)
        model.importing=false
        try await settle(host)
        let field=try fieldEditor(window,model.scene.cues[0].caption)
        replaceText(field,"Before the next episode.")
        try await settle(host)
        let cancelled=try await request()
        model.answer(cancelled){}
        model.startEpisode(for:cancelled)
        precondition(model.scene.cues.map(\.id)==original && model.scene.cues[0].caption=="Before the next episode.")
        let approved=try await request()
        model.startEpisode(for:approved)
        try await settle(host)
        precondition(model.dirty && model.index==0 && model.scene.cues.count==8 && model.undoAction==nil)
        precondition(model.scene.cues.allSatisfy{$0.caption.isEmpty && $0.recording==nil && !original.contains($0.id)})
        _=controls(window,model,size:size)
        let blank=try fieldEditor(window,"")
        replaceText(blank,"Episode two.")
        try await settle(host)
        blank.undoManager?.undo()
        try await settle(host)
        precondition(model.scene.cues[0].caption=="" && blank.string.isEmpty)
        let down=String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let first=model.scene.cues[0].id
        _=try await press(window,down,125,[.command,.option,.numericPad,.function])
        precondition(model.index==1 && model.scene.cues[1].id==first)
        _=try await press(window,"z",6,[.option,.command])
        precondition(model.index==0 && model.scene.cues[0].id==first && model.undoAction==nil)
        print("PASS New episode shortcut, busy and retired keys, cancelled prompt, eight empty lines, isolated text and line Undo")
    }

    static func delayedKeys() async throws {
        let model=Director()
        model.add()
        let window=mounted(model,size:NSSize(width:920,height:735),type:.large)
        defer {model.stop();window.close()}
        try await settle(window.contentView!)
        // Change scripts before the previous set of keyboard shortcuts unmounts.
        model.stop()
        model.add()
        model.move(2,-1)
        let order=model.scene.cues.map(\.id)
        let handled=try await press(window,"z",6,[.option,.command])
        precondition(handled && model.scene.cues.map(\.id)==order && model.undoAction=="line move")
        model.focus(0)
        let up=String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let moved=try await press(window,up,126,[.command,.option,.numericPad,.function])
        precondition(moved && model.index==0 && model.scene.cues.map(\.id)==order)
        model.progress=0.1
        _=try await press(window,"k",40,[.option,.command])
        precondition(model.scene.drawCaptions && model.progress==0.1)
        model.progress=nil
        try await settle(window.contentView!)
        _=try await press(window,"z",6,[.option,.command])
        precondition(model.scene.cues.map(\.id) != order && model.redoAction=="line move")
        print("PASS stale Undo, move and caption shortcuts ignored after reset, selection and render start, current Undo works")
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        setbuf(stdout,nil)
        movieClock()
        if ProcessInfo.processInfo.environment["CASTME_NOTES"]=="1" {try await recoveryNotes();return}
        if ProcessInfo.processInfo.environment["CASTME_TYPING_ONLY"] != "1" &&
           ProcessInfo.processInfo.environment["CASTME_AUDITION_ONLY"] != "1" {
            speakerClock()
            try await speakerPreview()
            try await castChange()
            if ProcessInfo.processInfo.environment["CASTME_SPEAKER"]=="1" {return}
            try await changedCut()
            try await retiredSeeks()
        }
        if ProcessInfo.processInfo.environment["CASTME_PLAYHEAD"]=="1" {
            try await exercisePreview()
            return
        }
        let typingOnly=ProcessInfo.processInfo.environment["CASTME_TYPING_ONLY"]=="1"
        let auditionOnly = !typingOnly && ProcessInfo.processInfo.environment["CASTME_AUDITION_ONLY"]=="1"
        if !auditionOnly {
            try await episodeKeys()
            try await delayedKeys()
            try await typing()
            try await lineHistory()
            try await editKeys()
        }
        if ProcessInfo.processInfo.environment["CASTME_HISTORY_PNG"] == "1" {try await captureHistory()}
        if typingOnly {return}
        if !auditionOnly {try await recoveryNotes()}
        try await auditionKeys()
        try await originalKeys()
        for size in [NSSize(width:920,height:735),NSSize(width:1024,height:810)] {
            for type in [DynamicTypeSize.large,.accessibility5] {
                try await exerciseLayout(size,type)
            }
        }
        print("PASS 12 layouts, control bounds, field values, selected speaker and voice, missing-take recovery")
        print("PASS four additional short and fast layouts with an incomplete timeline")
        print("PASS Play line and Stop line control bounds at two widths and two text settings")
        print("PASS Hear original and Stop original beside both voice and playback controls at two widths and text settings")
        if auditionOnly {return}
        try await exerciseKeys()
        try await exercisePreview()
    }
}
