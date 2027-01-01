import SwiftUI
import CoreText

extension SceneTest {
    // Pixel checks deliberately use the target margins, independent of Stage's
    // constants. The background gradient is vertically uniform across each row.
    static func checkMargins(_ image:CGImage,_ layout:StageText,_ role:StageText,_ divisor:Int,decoded:Bool=false) {
        let w=image.width,h=image.height
        precondition(w==1080/divisor && h==1920/divisor)
        let context=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let p=context.data!.assumingMemoryBound(to:UInt8.self)
        var minX=w,maxX=0,maxY=0
        var performer=0,roleInk=0,rowInk=[Int](repeating:0,count:layout.rows.count)
        var top=1200-layout.height/2
        let bands=layout.rows.map { row -> Range<CGFloat> in
            defer {top += row.bounds.height + layout.gap}
            return top..<(top+row.bounds.height)
        }
        let nameWidth=max(190,role.rows.first!.bounds.width+68)
        for y in 0..<h {
            let base=y*w*4
            let py=CGFloat(y*divisor)+CGFloat(divisor)/2
            for x in 0..<w {
                let k=base+x*4
                let r=Int(p[k]),g=Int(p[k+1]),b=Int(p[k+2])
                // Movie.write paints a 12 px decorative playback bar at the bottom.
                // Skip that band and 4 px of codec bleed only for decoded frames.
                let contrast=abs(r-Int(p[base]))+abs(g-Int(p[base+1]))+abs(b-Int(p[base+2]))
                if (!decoded || py<1904) && contrast > (decoded ? 90:30) {
                    minX=min(minX,x);maxX=max(maxX,x);maxY=max(maxY,y)
                }
                let px=CGFloat(x*divisor)+CGFloat(divisor)/2
                if py>270 && py<895 && (r>155 || b>155) {performer+=1}
                if px>149 && px<114+nameWidth-35 && py>148 && py<202 && r+g+b<280 {roleInk+=1}
                if px>=148 && px<932 && py>=972 && py<1428 && r+g+b<500 {
                    if let i=bands.firstIndex(where:{$0.contains(py)}) {rowInk[i]+=1}
                }
            }
        }
        precondition(minX>=w/10 && maxX<w*9/10 && maxY<h*8/10,"Content outside safe margins")
        precondition(performer>w*h/20 && roleInk>10 && rowInk.allSatisfy{$0>8},"Missing character, role or caption row")
        print("  \(w)×\(h) measured left/right/bottom clearances \(minX)/\(w-1-maxX)/\(h-1-maxY)")
    }

    @MainActor static func margins() throws {
        var scene=Scene()
        let examples=[scene.cues[0].caption,scene.cues[1].caption,String(repeating:"W",count:100),
                      "Café\nBox saved. 🍕\nمرحبا بالعالم\nこんにちは",String(repeating:"🍕",count:100)]
        for (i,caption) in examples.enumerated() {
            let index=i%2
            if i==2 {scene.peach=String(repeating:"W",count:18)}
            if i==3 {scene.sky="Café 🍕"}
            scene.cues[index].caption=caption
            let cue=scene.cues[index]
            let lettering=StageText.caption(cue)
            let role=StageText.role(scene.name(for:cue.actor))
            precondition(lettering.fits && lettering.text==cue.words && lettering.height<=456)
            precondition(role.fits && role.rows.count==1 && role.height<=92)
            if i<2 {precondition(lettering.rows.count<=2 && !lettering.compact)}
            if i==2 || i==4 {precondition(lettering.compact && lettering.size>=36)}
            for layout in [lettering,role] {
                var cursor=0
                for row in layout.rows {
                    precondition(row.range.location==cursor && row.range.length>0)
                    let range=CTLineGetStringRange(row.line)
                    precondition(range.location==cursor && range.length==row.range.length)
                    precondition(row.bounds.width <= (layout.rows.count==1 && layout.text==role.text ? 542:786))
                    cursor+=row.range.length
                }
                precondition(cursor==layout.text.utf16.count)
            }
            print("Fixture",i,"rows",lettering.rows.count,"size",lettering.size)
            for divisor in [1,3] {
                let image=try Stage.still(scene,index,scale:1/CGFloat(divisor))
                checkMargins(image,lettering,role,divisor)
                if divisor==3 && i==3 {png(image,"UnicodePhone")}
            }
        }
        print("PASS typeset coverage and measured safe margins for both roles, long Latin, multiline Unicode and emoji")
    }
}
