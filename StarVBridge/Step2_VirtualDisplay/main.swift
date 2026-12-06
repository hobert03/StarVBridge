import Foundation
import CoreGraphics

enum VirtualDisplayConfig {
    static let width: UInt32 = 1920
    static let height: UInt32 = 1080
    static let refreshRate: Double = 60.0
    static let name = "StarV Virtual Display"
    static let vendorID: UInt32 = 0x2A45
    static let productID: UInt32 = 0x5633
    static let serialNum: UInt32 = 1
    static let sizeInMillimeters = CGSize(width: 597, height: 336)
}

func createVirtualDisplay() -> CGVirtualDisplay? {
    let desc = CGVirtualDisplayDescriptor()
    desc.name = VirtualDisplayConfig.name
    desc.maxPixelsWide = VirtualDisplayConfig.width
    desc.maxPixelsHigh = VirtualDisplayConfig.height
    desc.sizeInMillimeters = VirtualDisplayConfig.sizeInMillimeters
    desc.vendorID = VirtualDisplayConfig.vendorID
    desc.productID = VirtualDisplayConfig.productID
    desc.serialNum = VirtualDisplayConfig.serialNum
    desc.queue = DispatchQueue.main
    desc.terminationHandler = { _, error in
        if let error = error {
            print("Virtual display terminated with error: \(error)")
        } else {
            print("Virtual display terminated.")
        }
    }

    guard let display = CGVirtualDisplay(descriptor: desc), display.displayID != 0 else {
        fputs("Failed to create CGVirtualDisplay (displayID == 0)\n", stderr)
        return nil
    }

    let mode = CGVirtualDisplayMode(
        width: VirtualDisplayConfig.width,
        height: VirtualDisplayConfig.height,
        refreshRate: VirtualDisplayConfig.refreshRate
    )
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 0
    settings.modes = [mode]

    guard display.apply(settings) else {
        fputs("Failed to apply settings to CGVirtualDisplay id=\(display.displayID)\n", stderr)
        return nil
    }

    return display
}

func printDisplaySummary(targetID: CGDirectDisplayID) {
    let bounds = CGDisplayBounds(targetID)
    let pxW = CGDisplayPixelsWide(targetID)
    let pxH = CGDisplayPixelsHigh(targetID)
    let mode = CGDisplayCopyDisplayMode(targetID)
    let hz = mode?.refreshRate ?? 0
    let isActive = CGDisplayIsActive(targetID) != 0
    print("Created Virtual Display:")
    print("  displayID   = \(targetID)")
    print("  active      = \(isActive)")
    print("  bounds      = \(bounds)")
    print("  pixels      = \(pxW)x\(pxH) @ \(hz) Hz")

    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    print("Active CGDisplays (\(count)):")
    for did in ids.prefix(Int(count)) {
        let b = CGDisplayBounds(did)
        let m = CGDisplayCopyDisplayMode(did)
        let tag = (did == targetID) ? " [VIRTUAL]" : (CGDisplayIsBuiltin(did) != 0 ? " [BUILTIN]" : " [EXTERNAL]")
        print("  id=\(did)\(tag) \(Int(b.width))x\(Int(b.height)) @ \(m?.refreshRate ?? 0) Hz origin=(\(Int(b.origin.x)), \(Int(b.origin.y)))")
    }
}

guard let virtualDisplay = createVirtualDisplay() else {
    exit(1)
}

let vid = virtualDisplay.displayID
DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
    printDisplaySummary(targetID: vid)
    print("\nVirtual display is live. Check System Settings -> Displays.")
    print("Press Ctrl+C to destroy virtual display and exit.")
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

var keptDisplay: CGVirtualDisplay? = virtualDisplay
let shutdown: () -> Void = {
    print("\nReleasing virtual display \(vid)...")
    keptDisplay = nil
    exit(0)
}
sigintSrc.setEventHandler(handler: shutdown)
sigtermSrc.setEventHandler(handler: shutdown)
sigintSrc.resume()
sigtermSrc.resume()

dispatchMain()
