// Draws the app icon (1024x1024 PNG). Usage: swift scripts/make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// macOS icon grid: 824pt body inside 1024 canvas
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bg = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.addPath(bg)
ctx.setFillColor(NSColor(srgbRed: 0.13, green: 0.15, blue: 0.17, alpha: 1).cgColor)
ctx.fillPath()

// phone outline
let phone = CGRect(x: 352, y: 250, width: 320, height: 540)
ctx.addPath(CGPath(roundedRect: phone, cornerWidth: 56, cornerHeight: 56, transform: nil))
ctx.setStrokeColor(NSColor(white: 0.95, alpha: 1).cgColor)
ctx.setLineWidth(34)
ctx.strokePath()
// speaker slot
ctx.setFillColor(NSColor(white: 0.95, alpha: 1).cgColor)
ctx.addPath(CGPath(roundedRect: CGRect(x: 467, y: 715, width: 90, height: 22), cornerWidth: 11, cornerHeight: 11, transform: nil))
ctx.fillPath()

// green arrow out of the phone, into a tray
let green = NSColor(srgbRed: 0.24, green: 0.86, blue: 0.52, alpha: 1).cgColor
ctx.setStrokeColor(green)
ctx.setLineWidth(40)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: 512, y: 610)); ctx.addLine(to: CGPoint(x: 512, y: 400))
ctx.move(to: CGPoint(x: 432, y: 480)); ctx.addLine(to: CGPoint(x: 512, y: 400)); ctx.addLine(to: CGPoint(x: 592, y: 480))
ctx.strokePath()
ctx.move(to: CGPoint(x: 420, y: 330)); ctx.addLine(to: CGPoint(x: 604, y: 330))
ctx.strokePath()

img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
