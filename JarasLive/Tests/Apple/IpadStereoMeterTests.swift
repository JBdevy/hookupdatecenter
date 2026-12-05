private let meter = MixerRailLayers(flipped: true)
let gradient = meter.layer.sublayers!.first as! CAGradientLayer
let channels = gradient.mask!.sublayers!
let colors = gradient.colors as! [CGColor]
precondition(MixerMeterStyle.railBackground(for: .lightDark) == MixerMeterStyle.cgColor(JarasTheme.lightDarkBackgroundHex))
precondition(MixerMeterStyle.railBackground(for: .dark) == MixerMeterStyle.cgColor(0x0a0a0a))
let unchanged = CGSize(width: 200, height: 14)
meter.update(size: unchanged, levels: .zero, theme: .lightDark)
precondition(meter.layer.backgroundColor == MixerMeterStyle.railBackground(for: .lightDark))
meter.update(size: unchanged, levels: .zero, theme: .dark)
precondition(meter.layer.backgroundColor == MixerMeterStyle.railBackground(for: .dark),
    "Changing theme updates a retained idle fader without a meter sample")
precondition(colors[0] == MixerMeterStyle.cgColor(0x239653)
    && colors[2] == MixerMeterStyle.cgColor(0xFFDC52)
    && meter.layer.sublayers![1].backgroundColor == MixerMeterStyle.cgColor(0xF44336))
let yellowStart = MixerMeterStyle.fraction(decibels: -9)
precondition(MixerMeterStyle.gradientStops[2] == yellowStart)
precondition(MixerMeterStyle.gradientStops[1] > MixerMeterStyle.fraction(decibels: -9.1))
precondition(MixerMeterStyle.signalLight(pow(10, -9.1 / 20)) == colors[0])
precondition(MixerMeterStyle.signalLight(pow(10, -9.0 / 20)) == colors[2])
precondition(MixerMeterStyle.gradientAxis(in: CGRect(x: 0, y: 0, width: 6, height: 100),
    vertical: true).start.y == 100, "Vertical rails grow from the bottom")

for width: CGFloat in [0, 1, 8, 9.5, 200] {
    let size = CGSize(width: width, height: MixerMeterStyle.railThickness)
    let channelHeight = (size.height - 1) / 2
    meter.update(size: size, levels: SIMD2(1, 0))
    precondition(abs(channels[0].frame.minX) < 0.001 && channels[0].frame.minY == 0 &&
                 abs(channels[0].frame.width - width * 60 / 72) < 0.001 && channels[0].frame.height == channelHeight)
    precondition(channels[1].frame == CGRect(x: 0, y: channelHeight + 1, width: 0, height: channelHeight))
    meter.update(size: size, levels: SIMD2(pow(10, -30.0 / 20), 1))
    precondition(abs(channels[0].frame.width - width * 30 / 72) < 0.001)
    precondition(channels[1].frame.minY - channels[0].frame.maxY == 1, "A one-point gap separates left and right")
    precondition(abs(channels[1].frame.width - width * 60 / 72) < 0.001)
}
meter.update(size: CGSize(width: 200, height: 6), levels: SIMD2(.nan, .infinity))
precondition(channels.allSatisfy { $0.frame.width == 0 })

let compact = CGSize(width: 9, height: 20)
meter.update(size: compact, levels: SIMD2(pow(10, -30.0 / 20), 1), compact: true)
precondition(meter.layer.frame == CGRect(x: 0.5, y: 0, width: 8, height: 20) && meter.layer.cornerRadius == 4)
precondition(gradient.startPoint.y == 1 && gradient.endPoint.y == 0)
precondition(channels[0].frame.minX == 0 && abs(channels[0].frame.height - 20 * 30.0 / 72) < 0.001)
precondition(channels[1].frame.minX == 4.5 && abs(channels[1].frame.height - 20 * 60.0 / 72) < 0.001)
precondition(channels.allSatisfy { $0.frame.width == 3.5 && abs($0.frame.maxY - 20) < 0.001 })
meter.update(size: CGSize(width: 7, height: 14), levels: .zero, compact: true)
precondition(meter.layer.frame.size == CGSize(width: 7, height: 14) && channels.allSatisfy { $0.frame.height == 0 })
meter.update(size: CGSize(width: 200, height: 6), levels: .zero, linked: true, fixedUpperSpan: true)
for tick in 0..<300 {
    meter.updateLevels(SIMD2(Double(tick % 2), Double((tick + 1) % 2)))
}
precondition(channels[0].frame.width == 168 && channels[1].frame.width == 0)
precondition(meter.layer.backgroundColor == MixerMeterStyle.linkedBackground)
meter.updateLevels(SIMD2(1.2, 0))
precondition(!meter.layer.sublayers![1].isHidden)
meter.updateLevels(.zero)
precondition(meter.layer.sublayers![1].isHidden && channels.allSatisfy { $0.frame.width == 0 })
precondition(zip(channels, gradient.mask!.sublayers!).allSatisfy { $0 === $1 })
precondition(gradient.startPoint.x == 0 && gradient.endPoint.x == 1)
precondition(channels.allSatisfy { $0.animationKeys()?.isEmpty != false })
print("IPAD_STEREO_FADER_AND_COMPACT_RAIL_OK")

// Reuse the skin across orientations, as happens when a mixer view is rebound.
private let console = MixerConsoleFaderLayers()
private func consolePixel(vertical: Bool, x: Int, y: Int) -> (Int, Int, Int) {
    let width = vertical ? 18 : 120, height = vertical ? 120 : 18
    console.update(frame: CGRect(x: 0, y: 0, width: width, height: height), vertical: vertical, fraction: 0.5)
    let bitmap = CGContext(data: nil, width: width * 2, height: height * 2, bitsPerComponent: 8,
        bytesPerRow: width * 8, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
    bitmap.scaleBy(x: 2, y: 2)
    console.root.render(in: bitmap)
    let rgb = bitmap.data!.assumingMemoryBound(to: UInt8.self) + (2 * y * width * 2 + 2 * x) * 4
    return (Int(rgb[0]), Int(rgb[1]), Int(rgb[2]))
}
for vertical in [false, true, false] {
    for position in [25, 95] {
        let (r, _, b) = consolePixel(vertical: vertical, x: vertical ? 9 : position, y: vertical ? position : 9)
        precondition(vertical ? r > b + 15 : abs(r - b) < 10, "Only the vertical groove has an amber guide")
        if !vertical {
            let background = consolePixel(vertical: false, x: position, y: 9)
            for y in [1, 4, 13, 16] {
                precondition(consolePixel(vertical: false, x: position, y: y) == background,
                             "The silent horizontal rail must be one flat colour across both meter lanes")
            }
        }
    }
    let (r, g, b) = consolePixel(vertical: vertical, x: vertical ? 9 : 60, y: vertical ? 60 : 9)
    precondition(r > g && g > b + 50, "The grip retains its amber position mark in either orientation")
}
