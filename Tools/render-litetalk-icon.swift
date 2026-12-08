// swift Tools/render-litetalk-icon.swift App/Assets.xcassets/AppIcon.appiconset/AppIcon.png
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let field = CGRect(x: 0, y: 0, width: 1024, height: 1024)
let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                    bytesPerRow: 4096, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}
func gradient(_ colors: CGColor...) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
}
ctx.translateBy(x: 0, y: 1024)
ctx.scaleBy(x: 1, y: -1)
ctx.drawLinearGradient(gradient(color(0x0E453A), color(0x092A27), color(0x071E21)),
                       start: .init(x: 40, y: 40), end: .init(x: 925, y: 985),
                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.drawRadialGradient(gradient(color(0x37CEA5, 0.28), color(0x20AF90, 0)),
                       startCenter: .init(x: 310, y: 260), startRadius: 0,
                       endCenter: .init(x: 310, y: 260), endRadius: 655, options: [])

// A small reply bubble and one bold speech bubble, with an L for LiteTalk.
let echo = CGMutablePath()
echo.addRoundedRect(in: CGRect(x: 449, y: 446, width: 365, height: 288),
                    cornerWidth: 90, cornerHeight: 90)
ctx.setFillColor(color(0x3DC49E))
ctx.addPath(echo)
ctx.fillPath()
ctx.beginPath()
ctx.move(to: .init(x: 644, y: 728))
ctx.addLine(to: .init(x: 753, y: 809))
ctx.addQuadCurve(to: .init(x: 772, y: 800), control: .init(x: 772, y: 821))
ctx.addLine(to: .init(x: 772, y: 695))
ctx.closePath()
ctx.fillPath()

let primary = CGMutablePath()
primary.move(to: .init(x: 350, y: 237))
primary.addLine(to: .init(x: 608, y: 237))
primary.addQuadCurve(to: .init(x: 727, y: 356), control: .init(x: 727, y: 237))
primary.addLine(to: .init(x: 727, y: 514))
primary.addQuadCurve(to: .init(x: 608, y: 633), control: .init(x: 727, y: 633))
primary.addLine(to: .init(x: 436, y: 633))
primary.addLine(to: .init(x: 317, y: 721))
primary.addQuadCurve(to: .init(x: 294, y: 709), control: .init(x: 294, y: 738))
primary.addLine(to: .init(x: 294, y: 621))
primary.addQuadCurve(to: .init(x: 231, y: 514), control: .init(x: 231, y: 591))
primary.addLine(to: .init(x: 231, y: 356))
primary.addQuadCurve(to: .init(x: 350, y: 237), control: .init(x: 231, y: 237))
primary.closeSubpath()
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 4, height: 18), blur: 28, color: color(0x05221A, 0.35))
ctx.setFillColor(color(0xF7FFF9))
ctx.addPath(primary)
ctx.fillPath()
ctx.restoreGState()
ctx.setStrokeColor(color(0x0A4C3F))
ctx.setLineWidth(57)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.beginPath()
ctx.move(to: .init(x: 420, y: 352))
ctx.addLine(to: .init(x: 420, y: 503))
ctx.addLine(to: .init(x: 551, y: 503))
ctx.strokePath()
ctx.setFillColor(color(0x1A9D79))
ctx.fillEllipse(in: CGRect(x: 514, y: 345, width: 56, height: 56))

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(output, ctx.makeImage()!, nil)
precondition(CGImageDestinationFinalize(output))
