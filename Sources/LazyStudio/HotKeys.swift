import Carbon.HIToolbox
import AppKit

/// System-wide hotkeys — founders record from wherever they are:
///   ⌘⇧R  start / stop recording
///   ⌘⇧X  retake marker while recording ("that take was bad, cut it")
@MainActor
enum HotKeys {
    static var onRecordToggle: (() -> Void)?
    static var onRetakeMarker: (() -> Void)?
    static var onAnnotateToggle: (() -> Void)?
    static var onProblem: ((String) -> Void)?

    private static let signature = OSType(0x4C_5A_53_54) // "LZST"
    private static var refs: [EventHotKeyRef] = []
    private static var handlerRef: EventHandlerRef?

    static func install() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        // Dispatcher target, NOT application target — application target only
        // sees events while we're frontmost, which is never true mid-recording.
        let handlerStatus = InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == HotKeys.signature else { return OSStatus(eventNotHandledErr) }
            let which = id.id
            Task { @MainActor in
                if which == 1 { HotKeys.onRecordToggle?() }
                if which == 2 { HotKeys.onRetakeMarker?() }
                if which == 3 { HotKeys.onAnnotateToggle?() }
            }
            return noErr
        }, 1, &eventType, nil, &handlerRef)

        guard handlerStatus == noErr else {
            handlerRef = nil
            onProblem?("Global shortcuts unavailable (error \(handlerStatus))")
            return
        }

        register(keyCode: UInt32(kVK_ANSI_R), id: 1)
        register(keyCode: UInt32(kVK_ANSI_X), id: 2)
        register(keyCode: UInt32(kVK_ANSI_A), id: 3)
    }

    private static func register(keyCode: UInt32, id: UInt32) {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode, UInt32(cmdKey | shiftKey),
            EventHotKeyID(signature: signature, id: id),
            GetEventDispatcherTarget(), 0, &ref
        )
        if status == noErr, let ref {
            refs.append(ref)
        } else {
            let key = id == 1 ? "R" : id == 2 ? "X" : "A"
            onProblem?("⌘⇧\(key) is already used by another app")
        }
    }
}
