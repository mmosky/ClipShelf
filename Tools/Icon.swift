import CoreGraphics
import ImageIO
import Foundation
import UniformTypeIdentifiers

let rgb = CGColorSpaceCreateDeviceRGB()
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red:r,green:g,blue:b,alpha:a)
}
for base in [16,32,128,256,512] {
    for factor in [1,2] {
        let width = base*factor
        let c = CGContext(data:nil,width:width,height:width,bitsPerComponent:8,bytesPerRow:0,space:rgb,
                          bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x:CGFloat(width)/1024,y:CGFloat(width)/1024)
        func layer(_ frame: CGRect, _ r: CGFloat, _ hi: CGColor, _ lo: CGColor) {
            let path = CGPath(roundedRect:frame,cornerWidth:r,cornerHeight:r,transform:nil)
            c.saveGState()
            c.setShadow(offset: CGSize(width:0,height:-17),blur:26,color:color(0,0.04,0.17,0.36))
            c.addPath(path);c.setFillColor(lo);c.fillPath()
            c.restoreGState()
            c.saveGState();c.addPath(path);c.clip()
            c.drawLinearGradient(CGGradient(colorsSpace:rgb,colors:[hi,lo] as CFArray,locations:nil)!,
                start:CGPoint(x:frame.minX,y:frame.maxY),end:CGPoint(x:frame.maxX,y:frame.minY),options:[])
            c.addPath(path);c.setStrokeColor(color(1,1,1,0.48));c.setLineWidth(12);c.strokePath()
            c.restoreGState()
        }
        layer(CGRect(x:92,y:92,width:840,height:840),192,color(0.14,0.86,0.94),color(0.1,0.2,0.74))
        c.saveGState()
        c.translateBy(x:512,y:512);c.rotate(by:0.18)
        layer(CGRect(x:-247,y:-249,width:420,height:543),64,color(0.64,1,0.99),color(0.06,0.72,0.81))
        c.restoreGState()
        layer(CGRect(x:324,y:225,width:445,height:530),74,color(1,1,1),color(0.79,0.9,1))
        layer(CGRect(x:439,y:699,width:215,height:88),41,color(0.29,0.83,0.98),color(0.13,0.39,0.87))
        for i in 0..<3 {
            c.addPath(CGPath(roundedRect:CGRect(x:408,y:560-i*95,width:i==2 ? 166 : 275,height:39),cornerWidth:19,cornerHeight:19,transform:nil))
            c.setFillColor(color(0.12,0.34,0.8,0.84));c.fillPath()
        }
        let name = "icon_\(base)x\(base)" + (factor == 2 ? "@2x" : "") + ".png"
        let dst = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(dst,c.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(dst))
    }
}

func block(_ label: String, _ data: Data) -> Data {
    var len = UInt32(data.count + 8).bigEndian
    return Data(label.utf8) + withUnsafeBytes(of: &len) { Data($0) } + data
}
var icons = Data()
for (base,small,retina) in [(16,"icp4","ic11"),(32,"icp5","ic12"),(128,"ic07","ic13"),(256,"ic08","ic14"),(512,"ic09","ic10")] {
    for (suffix,key) in [("",small),("@2x",retina)] {
        let file = dir.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
        icons.append(block(key,try Data(contentsOf:file)))
    }
}
try block("icns",icons).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))
