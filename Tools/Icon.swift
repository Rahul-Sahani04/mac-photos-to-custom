import CoreGraphics
import ImageIO
import Foundation

// Draw the layered photo and export arrow at each native icon size.
let output = URL(fileURLWithPath: CommandLine.arguments[1])
func chunk(_ type:String, _ payload:Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    return Data(type.utf8) + Data(bytes:&length,count:4) + payload
}
var icons = Data()
let tags = [["icp4","ic11"],["icp5","ic12"],["ic07","ic13"],["ic08","ic14"],["ic09","ic10"]]
for (index,point) in [16,32,128,256,512].enumerated() {
    for scale in [1,2] {
        let n = point * scale
        let rgb = CGColorSpaceCreateDeviceRGB()
        let c = CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:0,space:rgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x:CGFloat(n)/1024,y:CGFloat(n)/1024)
        func color(_ r: CGFloat,_ g: CGFloat,_ b: CGFloat) -> CGColor { CGColor(red:r,green:g,blue:b,alpha:1) }
        func rect(_ x: CGFloat,_ y: CGFloat,_ w: CGFloat,_ h: CGFloat,_ radius: CGFloat) {
            c.addPath(CGPath(roundedRect:CGRect(x:x,y:y,width:w,height:h),cornerWidth:radius,cornerHeight:radius,transform:nil))
        }
        rect(85,85,854,854,194)
        c.clip()
        let gradient = CGGradient(colorsSpace:rgb,colors:[color(0.04,0.26,0.38),color(0.03,0.79,0.69)] as CFArray,locations:nil)!
        c.drawLinearGradient(gradient,start:CGPoint(x:340,y:55),end:CGPoint(x:580,y:950),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        c.saveGState()
        c.translateBy(x:481,y:538)
        c.rotate(by:0.16)
        rect(-255,-175,510,385,48)
        c.setFillColor(color(0.55,0.95,0.86))
        c.fillPath()
        c.restoreGState()
        rect(245,315,530,390,56)
        c.setFillColor(color(1,1,1))
        c.fillPath()
        c.setFillColor(color(1,0.68,0.18))
        c.fillEllipse(in:CGRect(x:330,y:515,width:95,height:95))
        c.setFillColor(color(0.04,0.56,0.56))
        c.addLines(between:[CGPoint(x:283,y:362),CGPoint(x:397,y:481),CGPoint(x:460,y:425),CGPoint(x:587,y:562),CGPoint(x:738,y:362)])
        c.fillPath()
        c.setFillColor(color(0.02,0.27,0.36))
        c.fillEllipse(in:CGRect(x:526,y:181,width:338,height:338))
        c.setStrokeColor(color(1,1,1))
        c.setLineWidth(42)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        c.addLines(between:[CGPoint(x:695,y:441),CGPoint(x:695,y:266)])
        c.addLines(between:[CGPoint(x:618,y:338),CGPoint(x:695,y:261),CGPoint(x:772,y:338)])
        c.strokePath()
        let png = NSMutableData()
        let d = CGImageDestinationCreateWithData(png,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(d,c.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(d))
        icons.append(chunk(tags[index][scale - 1],png as Data))
    }
}
try chunk("icns",icons).write(to:output,options:.atomic)
