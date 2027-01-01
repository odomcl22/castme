import SwiftUI
import ImageIO
import UniformTypeIdentifiers

@main
enum Badge {
    @MainActor static func main() {
        let artwork=ZStack {
            LinearGradient(colors:[Color.velvet,Color.wine],startPoint:.topLeading,endPoint:.bottomTrailing)
            Performer(actor:.sky).rotationEffect(.degrees(9)).scaleEffect(0.86).offset(x:166,y:-150)
            Performer(actor:.peach).rotationEffect(.degrees(-10)).scaleEffect(0.92).offset(x:-169,y:140)
        }.frame(width:824,height:824)
         .clipShape(RoundedRectangle(cornerRadius:185,style:.continuous))
         .shadow(color:.black.opacity(0.26),radius:13,y:13)
         .frame(width:1024,height:1024)
        let renderer=ImageRenderer(content:artwork)
        for size in [16,32,128,256,512] {
            for scale in 1...2 {
                renderer.scale=CGFloat(size*scale)/1024
                let image=renderer.cgImage!
                precondition(image.width==size*scale && image.height==size*scale)
                let name="icon_\(size)x\(size)"+(scale==1 ? "" : "@2x")+".png"
                let url=URL(fileURLWithPath:"build/CastMe.iconset/"+name)
                let dest=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil)!
                CGImageDestinationAddImage(dest,image,nil)
                precondition(CGImageDestinationFinalize(dest))
            }
        }
    }
}
