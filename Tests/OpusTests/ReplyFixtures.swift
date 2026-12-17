import AppKit
import XCTest
@testable import Opus

enum ReplyFixtures {
    static func landscape(night: Bool, at url: URL) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 960, height: 428, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        func color(_ rgb: Int) -> CGColor {
            CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        let sky = night ? [color(0xf49785), color(0x563e98), color(0x182755)]
                        : [color(0xffe6a8), color(0xff9865), color(0xd94e56)]
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: space, colors: sky as CFArray, locations: nil))
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 120), end: CGPoint(x: 0, y: 428),
                                   options: .drawsBeforeStartLocation)
        context.setFillColor(color(0xffedb5))
        context.fillEllipse(in: night ? CGRect(x: 218, y: 243, width: 110, height: 110)
                                    : CGRect(x: 570, y: 125, width: 224, height: 224))
        if night {
            for i in 1...72 {
                context.fillEllipse(in: CGRect(x: (i * 181) % 950, y: 210 + (i * i * 19) % 216, width: 3, height: 3))
            }
        }
        let hills = night ? [0x514082, 0x323365, 0x1d214b, 0x0e1630] : [0xdc6355, 0x993551, 0x562643, 0x291e36]
        for (i, shade) in hills.enumerated() {
            context.setFillColor(color(shade))
            context.move(to: .zero)
            for x in stride(from: 0, through: 960, by: 12) {
                let t = Double(x) / 100 + Double(i) * 2.2
                let y = Double(210 - i * 53) + 40 * cos(t) + 15 * sin(2 * t) + 6 * sin(t * 8)
                context.addLine(to: CGPoint(x: Double(x), y: y))
            }
            context.addLine(to: CGPoint(x: 960, y: 0))
            context.fillPath()
        }
        let image = try XCTUnwrap(context.makeImage())
        try Attachment.save(image, to: url, type: .png)
        return image
    }

    static func pdf(at url: URL, image: CGImage) throws {
        var box = CGRect(x: 0, y: 0, width: 560, height: 320)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for page in 1...2 {
            context.beginPDFPage(nil)
            context.draw(image, in: CGRect(x: 20, y: 20, width: 520, height: 232))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            ("LUMIÈRE    /    ÉTUDE   0\(page)" as NSString).draw(at: CGPoint(x: 20, y: 270),
                withAttributes: [.font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
    }
}
