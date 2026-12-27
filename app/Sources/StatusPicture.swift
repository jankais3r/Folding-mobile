import AVFoundation
import UIKit

/// The picture in the small window (Background): what the Fold screen shows, readable at a third of its width.
/// Drawn by the processor, since iOS may refuse the GPU to an app in the background.
enum StatusPicture {
    struct Row: Equatable {
        let name: String, text: String
        var share: Double? = nil      // draws a bar
        var color: UIColor = .label   // of the text, or the bar
    }

    static let size = CGSize(width: 960, height: 540)
    private static let margin: CGFloat = 40, bar = CGRect(x: 440, y: 0, width: 340, height: 26)

    private static let back = UIColor.themed(light: UIColor(white: 0.97, alpha: 1), dark: UIColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1))
    /// Of the thermal states, dark enough on a light background
    static let heat: [UIColor] = [.themed(light: UIColor(red: 0.1, green: 0.5, blue: 0.22, alpha: 1), dark: .systemGreen),
                                  .themed(light: UIColor(red: 0.6, green: 0.43, blue: 0, alpha: 1), dark: .systemYellow),
                                  .themed(light: UIColor(red: 0.75, green: 0.35, blue: 0, alpha: 1), dark: .systemOrange),
                                  .themed(light: UIColor(red: 0.78, green: 0.12, blue: 0.1, alpha: 1), dark: .systemRed)]

    static func draw(_ rows: [Row], light: Bool) -> CMSampleBuffer? {
        guard let pool = pool else { return nil }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let pixels = made else { return nil }
        CVPixelBufferLockBaseAddress(pixels, [])
        if let c = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                             bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            c.translateBy(x: 0, y: size.height)
            c.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(c)
            UITraitCollection(userInterfaceStyle: light ? .light : .dark).performAsCurrent { draw(rows, in: CGRect(origin: .zero, size: size)) }
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return frame(pixels)
    }

    private static func draw(_ rows: [Row], in r: CGRect) {
        back.setFill()
        UIRectFill(r)
        let height = min(80, (r.height - 48) / CGFloat(max(rows.count, 1))), top = (r.height - height * CGFloat(rows.count)) / 2
        for (i, row) in rows.enumerated() {
            let middle = top + height * (CGFloat(i) + 0.5)
            let left = text(row.name, .label.withAlphaComponent(0.7), .medium, middle, from: margin, to: row.share == nil ? 560 : bar.minX - 20, right: false)
            if let share = row.share {
                let track = CGRect(x: bar.minX, y: middle - bar.height / 2, width: bar.width, height: bar.height)
                UIColor.label.withAlphaComponent(0.15).setFill()
                UIBezierPath(roundedRect: track, cornerRadius: bar.height / 2).fill()
                if share >= 0.005 {
                    row.color.setFill()
                    let filled = CGRect(x: track.minX, y: track.minY, width: max(bar.height, track.width * CGFloat(min(1, share))), height: bar.height)
                    UIBezierPath(roundedRect: filled, cornerRadius: bar.height / 2).fill()
                }
                _ = text(row.text, .label, .semibold, middle, from: bar.maxX + 16, to: r.width - margin, right: true)
            } else {
                _ = text(row.text, row.color, .semibold, middle, from: left + 24, to: r.width - margin, right: true)
            }
        }
    }

    /// One line, smaller if it would not fit. Returns where it ends.
    private static func text(_ s: String, _ color: UIColor, _ weight: UIFont.Weight, _ middle: CGFloat, from: CGFloat, to: CGFloat, right: Bool) -> CGFloat {
        var points: CGFloat = 44
        func line() -> NSAttributedString {
            NSAttributedString(string: s, attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: points, weight: weight), .foregroundColor: color])
        }
        var l = line(), size = l.size()
        if size.width > to - from { points = max(20, floor(points * (to - from) / size.width)); l = line(); size = l.size() }
        let x = right ? to - size.width : from
        l.draw(at: CGPoint(x: x, y: middle - size.height / 2))
        return x + size.width
    }

    private static let pool: CVPixelBufferPool? = {
        var p: CVPixelBufferPool?
        let what: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: Int(size.width),
                                     kCVPixelBufferHeightKey: Int(size.height), kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        CVPixelBufferPoolCreate(nil, nil, what as CFDictionary, &p)
        return p
    }()

    private static func frame(_ pixels: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?, sample: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let f = format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: f, sampleTiming: &timing, sampleBufferOut: &sample)
        if let s = sample, let all = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(all) > 0 {
            let one = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(one, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

extension CoreKind {
    /// Of its bars
    var color: UIColor { name == "Efficiency" ? .systemTeal : name == "Super" ? .systemIndigo : .systemBlue }
}
