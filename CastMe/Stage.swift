import SwiftUI
import CoreText

extension Color {
    static let wine = Color(red: 0.13, green: 0.067, blue: 0.17)
    static let velvet = Color(red: 0.22, green: 0.13, blue: 0.27)
    static let warmCue = Color(red: 1, green: 0.655, blue: 0.48)
    static let coolCue = Color(red: 0.48, green: 0.82, blue: 1)
    static let cream = Color(red: 1, green: 0.966, blue: 0.91)
}
extension Actor {
    var tint: Color { self == .peach ? .warmCue : .coolCue }
}

// Original vector characters. No camera, uploaded faces or lip tracking.
struct Performer: View {
    let actor: Actor
    private var cat: Bool { actor == .peach }
    var body: some View {
        Canvas { c,_ in
            let ink = Color.wine
            func shape(_ p: Path, _ color: Color, _ stroke: CGFloat = 0) {
                c.fill(p, with: .color(color))
                if stroke > 0 { c.stroke(p, with: .color(ink), style: StrokeStyle(lineWidth: stroke, lineJoin: .round)) }
            }
            func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color, _ stroke: CGFloat = 0) {
                shape(Path(ellipseIn: CGRect(x:x,y:y,width:w,height:h)),color,stroke)
            }
            func line(_ a: CGPoint, _ b: CGPoint, _ width: CGFloat) {
                var p=Path();p.move(to:a);p.addLine(to:b)
                c.stroke(p,with:.color(ink),style:StrokeStyle(lineWidth:width,lineCap:.round))
            }
            oval(54,135,592,592,actor.tint.opacity(0.18))
            oval(84,165,532,532,actor.tint.opacity(0.22))
            if cat {
                // One continuous silhouette avoids seams at the base of each ear.
                var face=Path()
                face.move(to:CGPoint(x:94,y:372))
                face.addLine(to:CGPoint(x:100,y:134))
                face.addLine(to:CGPoint(x:251,y:220))
                face.addQuadCurve(to:CGPoint(x:449,y:220),control:CGPoint(x:350,y:184))
                face.addLine(to:CGPoint(x:600,y:134))
                face.addLine(to:CGPoint(x:606,y:372))
                face.addCurve(to:CGPoint(x:350,y:655),control1:CGPoint(x:673,y:554),control2:CGPoint(x:508,y:655))
                face.addCurve(to:CGPoint(x:94,y:372),control1:CGPoint(x:192,y:655),control2:CGPoint(x:27,y:554))
                shape(face,actor.tint,20)
                for x:CGFloat in [0,1] {
                    var ear=Path()
                    ear.move(to:CGPoint(x:136+428*x,y:198))
                    ear.addLine(to:CGPoint(x:136+428*x,y:291))
                    ear.addLine(to:CGPoint(x:205+290*x,y:241))
                    ear.closeSubpath()
                    shape(ear,.pink.opacity(0.38))
                }
            } else {
                for x: CGFloat in [0,1] {
                    oval(159+222*x,13,160,382,actor.tint,20)
                    oval(202+222*x,54,74,227,.cream)
                }
                oval(79,198,542,457,actor.tint,20)
            }
            oval(204,433,292,189,.cream)
            for x: CGFloat in [0,1] {
                let cx=242+x*216
                oval(cx-35,329,70,100,ink)
                oval(cx-15,343,25,25,.white)
                oval(129+x*335,443,107,49,.pink.opacity(0.35))
                if cat {
                    line(CGPoint(x:cx-31,y:278+24*x),CGPoint(x:cx+31,y:302-24*x),17)
                    for k:CGFloat in [0,1] {
                        line(CGPoint(x:153+394*x,y:505+28*k),CGPoint(x:38+624*x,y:485+88*k),13)
                    }
                }
            }
            oval(322,463,56,35,ink)
            line(CGPoint(x:350,y:490),CGPoint(x:350,y:515),13)
            var smile=Path()
            smile.move(to:CGPoint(x:274,y:534))
            smile.addQuadCurve(to:CGPoint(x:350,y:515),control:CGPoint(x:318,y:577))
            smile.addQuadCurve(to:CGPoint(x:426,y:534),control:CGPoint(x:382,y:577))
            c.stroke(smile,with:.color(ink),style:StrokeStyle(lineWidth:14,lineCap:.round))
        }.frame(width:700,height:750)
    }
}

// All measurements use 1080 × 1920 export coordinates. Preview and export
// paint exactly the CTLines that were measured, with no second fitting pass.
struct StageText {
    struct Row {
        let line: CTLine
        let bounds: CGRect
        let range: NSRange
    }
    let text:String
    let rows:[Row]
    let size:CGFloat
    let height:CGFloat
    let gap:CGFloat
    let fits:Bool
    var compact:Bool { rows.count>2 || size<64 }
    static func caption(_ cue:Cue) -> StageText {
        // Project captions have always collapsed whitespace, including hard returns.
        let words=cue.words.isEmpty ? "Your line here" : cue.words
        return fit(words,width:784,height:456,role:false)
    }
    static func role(_ name:String) -> StageText {
        fit(name.split(whereSeparator:\.isWhitespace).joined(separator:" "),width:540,height:92,role:true)
    }
    private static func fit(_ text:String,width:CGFloat,height:CGFloat,role:Bool) -> StageText {
        let sizes:[CGFloat]=role ? [60,54,48,42,36,32,28,26] : [96,88,80,72,64,60,56,52,48,44,40,36]
        var fallback:StageText?
        for size in sizes {
            let base=NSFont.systemFont(ofSize:size,weight:role ? .black:.heavy)
            let font=base.fontDescriptor.withDesign(.rounded).flatMap{NSFont(descriptor:$0,size:size)} ?? base
            let ink=CGColor(srgbRed:0.13,green:0.067,blue:0.17,alpha:1)
            let input=NSAttributedString(string:text,attributes:[.font:font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):ink])
            let setter=CTTypesetterCreateWithAttributedString(input)
            var rows=[Row]()
            var cursor=0
            var valid=true
            let gap=ceil(size*0.075)
            var total:CGFloat=0
            while cursor<input.length {
                let count=CTTypesetterSuggestLineBreak(setter,cursor,width)
                guard count>0 else {valid=false;break}
                let line=CTTypesetterCreateLine(setter,CFRange(location:cursor,length:count))
                var ascent:CGFloat=0, descent:CGFloat=0
                let advance=CGFloat(CTLineGetTypographicBounds(line,&ascent,&descent,nil))
                let logical=CGRect(x:0,y:-descent,width:advance-CTLineGetTrailingWhitespaceWidth(line),height:ascent+descent)
                let glyphs=CTLineGetBoundsWithOptions(line,.useGlyphPathBounds)
                let bounds=glyphs.isEmpty ? logical:logical.union(glyphs)
                total += bounds.height + (rows.isEmpty ? 0:gap)
                rows.append(Row(line:line,bounds:bounds,range:NSRange(location:cursor,length:count)))
                cursor+=count
                if bounds.width>width+2 || total>height || (role && rows.count>1) {valid=false;break}
            }
            guard valid,!rows.isEmpty,cursor==input.length else {continue}
            let layout=StageText(text:text,rows:rows,size:size,height:total,gap:gap,fits:true)
            if role || rows.count<=2 {return layout}
            if fallback==nil {fallback=layout}
            if size<=64 {break}
        }
        if let fallback {return fallback}
        // Preserve the draft. Never publish a clipped or incomplete caption.
        return StageText(text:text,rows:[],size:0,height:0,gap:0,fits:false)
    }
}

private struct Lettering:View {
    let layout:StageText
    var body:some View {
        Canvas { context,size in
            context.withCGContext { c in
                c.textMatrix = .identity
                c.translateBy(x:0,y:size.height)
                c.scaleBy(x:1,y:-1)
                var top=(size.height+layout.height)/2
                for row in layout.rows {
                    c.textPosition=CGPoint(x:size.width/2-row.bounds.midX,y:top-row.bounds.maxY)
                    CTLineDraw(row.line,c)
                    top -= row.bounds.height+layout.gap
                }
            }
        }
    }
}

struct Stage: View {
    var scene: Scene
    var index: Int
    private var cue: Cue { scene.cues[index] }
    private var accent: Color { cue.actor.tint }
    static func issue(_ scene:Scene,_ index:Int) -> String? {
        let line=scene.cues[index]
        if !StageText.role(scene.name(for:line.actor)).fits {return "Shorten the speaker name on line \(index+1)."}
        if scene.drawCaptions && !StageText.caption(line).fits {return "Shorten the caption on line \(index+1)."}
        return nil
    }

    var body: some View {
        let name=StageText.role(scene.name(for:cue.actor))
        let caption=StageText.caption(cue)
        ZStack {
            LinearGradient(colors:[Color.velvet,.wine],startPoint:.top,endPoint:.bottom)
            HStack(spacing:24) {
                Lettering(layout:name)
                    .frame(width:min(608,max(190,(name.rows.first?.bounds.width ?? 0)+68)),height:110)
                    .background(accent,in:Capsule())
                Spacer(minLength:0)
                Text(String(format:"%02d / %02d",index+1,scene.cues.count))
                    .font(.system(size:40,weight:.bold,design:.monospaced))
                    .foregroundStyle(.white).fixedSize()
            }.frame(width:852,height:110).position(x:540,y:175)
            Performer(actor:cue.actor)
                .rotationEffect(.degrees(cue.actor == .peach ? -6 : 6))
                .scaleEffect(0.815).position(x:540,y:575)
            if scene.drawCaptions {
                Lettering(layout:caption)
                    .frame(width:784,height:456)
                    .frame(width:852,height:528)
                    .background(Color.cream,in:RoundedRectangle(cornerRadius:74))
                    .background(RoundedRectangle(cornerRadius:74).fill(accent).offset(y:18))
                    .position(x:540,y:1200)
            }
            HStack(spacing:20) {
                ForEach(scene.cues.indices,id:\.self){ i in
                    Capsule().fill(i==index ? accent : .white.opacity(i<index ? 0.57 : 0.18)).frame(height:16)
                }
            }.frame(width:852).position(x:540,y:1520)
        }.frame(width:1080,height:1920).clipped()
         .accessibilityElement(children:.ignore).accessibilityLabel("\(scene.name(for:cue.actor)). \(cue.words)")
    }

    @MainActor static func still(_ scene: Scene, _ index: Int, scale:CGFloat=1) throws -> CGImage {
        if let issue=issue(scene,index) {throw StageFailure(issue)}
        let renderer=ImageRenderer(content:Stage(scene:scene,index:index))
        renderer.scale=scale
        guard let image=renderer.cgImage else {throw StageFailure("Couldn’t render the caption.")}
        return image
    }
}
