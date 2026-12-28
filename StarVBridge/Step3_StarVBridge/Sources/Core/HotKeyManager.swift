import Foundation
import Carbon

enum HotKeyAction: UInt32, CaseIterable {
    case recenter = 1
    case mode16x9 = 2
    case mode21x9 = 3
    case modeTriple = 4
    case toggleHDR = 5
    case toggleAudio = 6
    case cycleStab = 7
    case recalibrateIMU = 8
}

final class HotKeyManager {
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private let onAction: (HotKeyAction) -> Void

    init(onAction: @escaping (HotKeyAction) -> Void) {
        self.onAction = onAction
    }

    deinit {
        unregisterAll()
    }

    func registerAll() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event = event, let userData = userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return err }
                let mgr = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                if let action = HotKeyAction(rawValue: hkID.id) {
                    DispatchQueue.main.async {
                        mgr.onAction(action)
                    }
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            DiagnosticsLog.shared.log("HotKey", "InstallEventHandler failed: \(installStatus)", level: .warn)
            return
        }

        let bindings: [(HotKeyAction, Int)] = [
            (.recenter,       kVK_ANSI_R),
            (.mode16x9,       kVK_ANSI_1),
            (.mode21x9,       kVK_ANSI_2),
            (.modeTriple,     kVK_ANSI_3),
            (.toggleHDR,      kVK_ANSI_H),
            (.toggleAudio,    kVK_ANSI_A),
            (.cycleStab,      kVK_ANSI_M),
            (.recalibrateIMU, kVK_ANSI_C),
        ]
        for (action, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: 0x53545652, id: action.rawValue)
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                UInt32(controlKey | optionKey),
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref = ref {
                hotKeyRefs.append(ref)
            }
        }
        DiagnosticsLog.shared.log("HotKey", "Registered Ctrl+Opt+[R/1/2/3/H/A/M/C] global hotkeys")
    }

    func unregisterAll() {
        for hk in hotKeyRefs {
            UnregisterEventHotKey(hk)
        }
        hotKeyRefs.removeAll()
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
    }
}
