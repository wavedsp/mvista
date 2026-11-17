import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
let icons = files.filter { $0.pathExtension == "png" }
precondition(icons.count == 10, "Expected all ten icon representations")
for file in icons {
    guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: file)) else {
        fatalError("Could not read \(file.lastPathComponent)")
    }
    let width = bitmap.pixelsWide
    let height = bitmap.pixelsHigh
    precondition(width == height && bitmap.hasAlpha, "Icon must be square with transparency")
    var left = width
    var right = -1
    var top = height
    var bottom = -1
    for y in 0..<height {
        for x in 0..<width where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
            left = min(left, x)
            right = max(right, x)
            top = min(top, y)
            bottom = max(bottom, y)
        }
    }
    precondition(abs(left - (width - 1 - right)) <= 1, "Icon must be horizontally centered")
    precondition(abs(top - (height - 1 - bottom)) <= 1, "Icon must be vertically centered")
    // The rounded-square body must fill macOS's 824/1024 grid, or the system shrinks it onto a grey tile.
    let body = Double(width) * 824 / 1024
    precondition(abs(Double(right - left + 1) - body) <= 2 && abs(Double(bottom - top + 1) - body) <= 2,
                 "Icon body must use the macOS 824/1024 grid")
    precondition(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0, "Icon corners must be transparent")
    let edge = max(1, width / 32)
    precondition((bitmap.colorAt(x: left + edge, y: height / 2)?.alphaComponent ?? 0) > 0.9 &&
                 (bitmap.colorAt(x: width / 2, y: top + edge)?.alphaComponent ?? 0) > 0.9,
                 "Icon body must be an opaque full-bleed tile")
    print("PASS: \(file.lastPathComponent), \(width)x\(height), bounds \(left),\(top)-\(right),\(bottom)")
}
