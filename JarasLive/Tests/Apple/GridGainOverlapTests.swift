import AppKit
// Every visible point in an overlap has a single gain control, including its touch target.
do {
    var a = GridSelectionItem(id: UUID(), rect: CGRect(x: 10, y: 0, width: 70, height: 60))
    var b = GridSelectionItem(id: UUID(), rect: CGRect(x: 30, y: 0, width: 30, height: 60))
    var c = GridSelectionItem(id: UUID(), rect: CGRect(x: 30, y: 60, width: 30, height: 60))
    a.viewOptions = .volumeLine; b.viewOptions = .volumeLine; c.viewOptions = .volumeLine
    let upper = GridSelectionItem.gainVisibility([a,b,c], selected: [])
    precondition(upper[a.id] == [0..<20, 50..<70] && upper[b.id] == nil && upper[c.id] == nil)
    let lower = GridSelectionItem.gainVisibility([a,b,c], selected: [a.id])
    precondition(lower[a.id] == nil && lower[b.id] == [] && lower[c.id] == nil)
    b.exposedGainRanges = lower[b.id]
    let line = b.gainLine!
    precondition(!b.gainLineContains(CGPoint(x: line.midX, y: line.midY)))
    print("GRID_OVERLAP_GAIN_OWNER_AND_TOUCH_OK")
}

do {
    let width = 100, height = 80, stride = width * 4
    var front = GridSelectionItem(id: UUID(), rect: CGRect(x: 25, y: 0, width: 30, height: height), gain: 4)
    var back = GridSelectionItem(id: UUID(), rect: CGRect(x: 5, y: 0, width: 80, height: height), gain: 0.5)
    back.viewOptions = .volumeLine; front.viewOptions = .volumeLine
    let ink = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
    func image(_ items: [GridSelectionItem], selected: Set<UUID>) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: stride * height)
        let ranges = GridSelectionItem.gainVisibility(items, selected: selected)
        data.withUnsafeMutableBytes { bytes in
            let c = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for var item in items {
                item.exposedGainRanges = ranges[item.id]
                item.drawGainLine(in: c, color: ink)
            }
        }
        return data
    }
    let backOnly = image([back], selected: []), frontOnly = image([front], selected: [])
    let cases: [(Set<UUID>, [UInt8])] = [([], frontOnly), ([back.id], backOnly), ([back.id,front.id], frontOnly)]
    for (selection, reference) in cases {
        let combined = image([back,front], selected: selection)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = y * stride + x * 4
                let expected = (25..<55).contains(x) ? reference : backOnly
                precondition(combined[pixel..<(pixel+4)] == expected[pixel..<(pixel+4)], "Wrong gain line or fill at \(x) / \(y)")
            }
        }
    }
    print("GRID_OVERLAP_GAIN_PIXELS_BOTH_EDGES_AND_SELECTED_ITEM_OK")
}
