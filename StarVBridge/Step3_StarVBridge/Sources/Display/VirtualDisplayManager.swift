import Cocoa
import CoreGraphics
import Darwin

// MARK: - SkyLight Private HDR Bridge
enum SkyLightHDRBridge {
    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private typealias FnBool = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias FnSetBool = @convention(c) (CGDirectDisplayID, Bool) -> Void
    private typealias FnFloat = @convention(c) (CGDirectDisplayID) -> Float

    private static let fnSupportsHDR: FnBool? = handle.flatMap { dlsym($0, "SLSDisplaySupportsHDRMode") }.map { unsafeBitCast($0, to: FnBool.self) }
    private static let fnIsHDREnabled: FnBool? = handle.flatMap { dlsym($0, "SLSDisplayIsHDRModeEnabled") }.map { unsafeBitCast($0, to: FnBool.self) }
    private static let fnSetHDREnabled: FnSetBool? = handle.flatMap { dlsym($0, "SLSDisplaySetHDRModeEnabled") }.map { unsafeBitCast($0, to: FnSetBool.self) }
    private static let fnPotentialHeadroom: FnFloat? = handle.flatMap { dlsym($0, "SLSDisplayGetPotentialHeadroom") }.map { unsafeBitCast($0, to: FnFloat.self) }
    private static let fnCurrentHeadroom: FnFloat? = handle.flatMap { dlsym($0, "SLSDisplayGetCurrentHeadroom") }.map { unsafeBitCast($0, to: FnFloat.self) }

    static func configureHDR(displayID: CGDirectDisplayID, enabled: Bool) {
        guard displayID != 0 else { return }
        let supports = fnSupportsHDR?(displayID) ?? false
        if supports {
            fnSetHDREnabled?(displayID, enabled)
        }
        let isOn = fnIsHDREnabled?(displayID) ?? false
        let pot = fnPotentialHeadroom?(displayID) ?? 1.0
        let cur = fnCurrentHeadroom?(displayID) ?? 1.0
        DiagnosticsLog.shared.log(
            "HDR",
            String(format: "SkyLight display=%u supports=%@ enabled=%@ headroom=%.2fx/%.2fx",
                   displayID, supports ? "YES" : "NO", isOn ? "YES" : "NO", cur, pot)
        )
    }
}

// MARK: - Screen & Virtual Display Helpers
enum DisplayHelper {
    private static let virtualDisplayNames: Set<String> = [
        "StarV 16:9", "StarV 21:9", "StarV Left", "StarV Center", "StarV Right"
    ]

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return CGDirectDisplayID(num?.uint32Value ?? 0)
    }

    static func isOwnVirtualDisplay(_ did: CGDirectDisplayID, screen: NSScreen?, excludingVirtualIDs: Set<CGDirectDisplayID>) -> Bool {
        if excludingVirtualIDs.contains(did) { return true }
        if CGDisplayVendorNumber(did) == 0x2A45 && CGDisplayModelNumber(did) == 0x5633 { return true }
        if let name = screen?.localizedName, virtualDisplayNames.contains(name) { return true }
        return false
    }

    /// Queries the connected physical display's active refresh rate (StarV View XGG010C supports 120Hz).
    static func physicalRefreshRate(of screen: NSScreen) -> Double {
        let did = displayID(of: screen)
        if let mode = CGDisplayCopyDisplayMode(did), mode.refreshRate > 20.0 {
            return mode.refreshRate
        }
        if screen.maximumFramesPerSecond > 20 {
            return Double(screen.maximumFramesPerSecond)
        }
        return 60.0
    }

    static func resolveRefreshRate(preference: RefreshRatePreference, glassesScreen: NSScreen) -> Double {
        switch preference {
        case .auto:
            let native = physicalRefreshRate(of: glassesScreen)
            return min(120.0, max(60.0, round(native)))
        case .hz120: return 120.0
        case .hz90:  return 90.0
        case .hz60:  return 60.0
        }
    }

    @discardableResult
    static func ensureExternalDisplaysUnmirrored(excludingVirtualIDs: Set<CGDirectDisplayID>) -> Bool {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return false }
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &onlineIDs, &count)

        var toUnmirror: [CGDirectDisplayID] = []
        for did in onlineIDs.prefix(Int(count)) {
            if isOwnVirtualDisplay(did, screen: nil, excludingVirtualIDs: excludingVirtualIDs) { continue }
            if CGDisplayIsBuiltin(did) != 0 { continue }
            if CGDisplayIsInMirrorSet(did) != 0 && CGDisplayMirrorsDisplay(did) != kCGNullDirectDisplay {
                toUnmirror.append(did)
            }
        }
        guard !toUnmirror.isEmpty else { return false }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg = cfg else { return false }
        for did in toUnmirror {
            CGConfigureDisplayMirrorOfDisplay(cfg, did, kCGNullDirectDisplay)
            DiagnosticsLog.shared.log("Display", "Auto-unmirrored external glasses display id=\(did) to Extended mode")
        }
        CGCompleteDisplayConfiguration(cfg, .forSession)
        return true
    }

    static func findExternalGlassesScreen(
        excludingVirtualIDs: Set<CGDirectDisplayID>,
        preferredDisplayID: CGDirectDisplayID? = nil
    ) -> (screen: NSScreen, isExternal: Bool) {
        let screens = NSScreen.screens
        if let prefID = preferredDisplayID {
            if let match = screens.first(where: { displayID(of: $0) == prefID && !isOwnVirtualDisplay(prefID, screen: $0, excludingVirtualIDs: excludingVirtualIDs) }) {
                let isExt = CGDisplayIsBuiltin(prefID) == 0
                return (match, isExt)
            }
        }

        var candidates: [(NSScreen, CGDirectDisplayID)] = []
        for scr in screens {
            let did = displayID(of: scr)
            if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
            let isBuiltin = CGDisplayIsBuiltin(did) != 0
            let isMirror = CGDisplayIsInMirrorSet(did) != 0
            if !isBuiltin && !isMirror {
                candidates.append((scr, did))
            }
        }
        for (scr, _) in candidates {
            if ViewConfig.preferredExternalNames.contains(where: { scr.localizedName.localizedCaseInsensitiveContains($0) }) {
                return (scr, true)
            }
        }
        if let firstExternal = candidates.first {
            return (firstExternal.0, true)
        }
        if let builtin = screens.first(where: { CGDisplayIsBuiltin(displayID(of: $0)) != 0 }) {
            return (builtin, false)
        }
        return (screens[0], false)
    }

    static func findHostControlScreen(
        excludingVirtualIDs: Set<CGDirectDisplayID>,
        glassesScreen: NSScreen,
        isGlassesExternal: Bool
    ) -> NSScreen {
        let glassesID = displayID(of: glassesScreen)
        for scr in NSScreen.screens {
            let did = displayID(of: scr)
            if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
            if CGDisplayIsBuiltin(did) != 0 { return scr }
        }
        for scr in NSScreen.screens {
            let did = displayID(of: scr)
            if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
            if !isGlassesExternal || did != glassesID { return scr }
        }
        return NSScreen.screens[0]
    }

    static func createVirtualDisplay(
        name: String,
        width: UInt32,
        height: UInt32,
        refreshHz: Double,
        serial: UInt32,
        hdrEnabled: Bool
    ) -> CGVirtualDisplay? {
        let desc = CGVirtualDisplayDescriptor()
        desc.name = name
        desc.maxPixelsWide = width
        desc.maxPixelsHigh = height
        desc.sizeInMillimeters = CGSize(width: Double(width) * 0.31, height: Double(height) * 0.31)
        desc.vendorID = 0x2A45
        desc.productID = 0x5633
        desc.serialNum = serial + (hdrEnabled ? 100 : 0) + (refreshHz >= 100 ? 10 : 0)
        if hdrEnabled {
            // Display P3 wide-gamut primaries + D65 white point for HDR600 / 700 nits Max output
            desc.redPrimary = CGPoint(x: 0.680, y: 0.320)
            desc.greenPrimary = CGPoint(x: 0.265, y: 0.690)
            desc.bluePrimary = CGPoint(x: 0.150, y: 0.060)
            desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
            desc.setDisplayInfoValue(NSNumber(value: 700.0), forKey: "ReferencePeakHDRLuminance")
            desc.setDisplayInfoValue(NSNumber(value: 700.0), forKey: "DisplayMaxLuminance")
            desc.setDisplayInfoValue(NSNumber(value: 700.0), forKey: "ReferenceMaxLuminance")
            desc.setDisplayInfoValue(NSNumber(value: 600.0), forKey: "MaxFrameAverageLuminance")
            desc.setDisplayInfoValue(NSNumber(value: 0.0001), forKey: "DisplayMinLuminance")
            desc.setDisplayInfoValue(NSNumber(value: true), forKey: "SupportsHDR")
        }
        desc.queue = DispatchQueue.main

        guard let display = CGVirtualDisplay(descriptor: desc), display.displayID != 0 else {
            return nil
        }

        let tf: UInt32 = hdrEnabled ? 1 : 0
        var modes: [CGVirtualDisplayMode] = [
            CGVirtualDisplayMode(width: width, height: height, refreshRate: refreshHz, transferFunction: tf)
        ]
        if abs(refreshHz - 60.0) > 1.0 {
            modes.append(CGVirtualDisplayMode(width: width, height: height, refreshRate: 60.0, transferFunction: tf))
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = modes
        guard display.apply(settings) else {
            return nil
        }
        if hdrEnabled {
            SkyLightHDRBridge.configureHDR(displayID: display.displayID, enabled: true)
        }
        return display
    }

    static func arrangeVirtualDisplaysSideBySide(
        _ displays: [(id: CGDirectDisplayID, width: UInt32)],
        excludingVirtualIDs: Set<CGDirectDisplayID>
    ) {
        guard !displays.isEmpty else { return }

        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &activeIDs, &count)

        var maxPhysicalX: Int32 = 1920
        for did in activeIDs.prefix(Int(count)) where !isOwnVirtualDisplay(did, screen: nil, excludingVirtualIDs: excludingVirtualIDs) {
            let b = CGDisplayBounds(did)
            let rightEdge = Int32(b.maxX)
            if rightEdge > maxPhysicalX { maxPhysicalX = rightEdge }
        }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg = cfg else { return }
        var cursorX = maxPhysicalX
        for d in displays {
            CGConfigureDisplayOrigin(cfg, d.id, cursorX, 0)
            cursorX += Int32(d.width)
        }
        CGCompleteDisplayConfiguration(cfg, .forSession)
    }
}
