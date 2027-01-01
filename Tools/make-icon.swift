import AppKit

let size = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let outer = NSBezierPath(roundedRect: CGRect(x: 42,y: 42,width: 940,height: 940),xRadius: 210,yRadius: 210)
NSGradient(starting: NSColor(calibratedRed: 0.18,green: 0.36,blue: 0.90,alpha: 1),
           ending: NSColor(calibratedRed: 0.06,green: 0.16,blue: 0.46,alpha: 1))!
    .draw(in: outer,angle: -55)
let frame = CGRect(x: 225,y: 242,width: 574,height: 540)
NSColor.white.setStroke()
let path = NSBezierPath()
path.lineWidth = 55
path.lineCapStyle = .round
let length: CGFloat = 126
for x in [frame.minX,frame.maxX] {
    for y in [frame.minY,frame.maxY] {
        path.move(to: CGPoint(x:x,y:y + (y == frame.minY ? length : -length)))
        path.line(to: CGPoint(x:x,y:y))
        path.line(to: CGPoint(x:x + (x == frame.minX ? length : -length),y:y))
    }
}
path.stroke()
let dot = NSBezierPath(ovalIn: CGRect(x: 450,y: 468,width: 124,height: 124))
NSColor(calibratedRed: 1,green: 0.72,blue: 0.34,alpha: 1).setFill()
dot.fill()
image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
let url = URL(fileURLWithPath: CommandLine.arguments[1])
try rep.representation(using: .png, properties: [:])!.write(to: url)
