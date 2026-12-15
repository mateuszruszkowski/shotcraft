import Carbon
import IOKit.hid
import os.log

/// Only a physical Caps Lock down/up pair arms Command-2. The latched
/// alphaShift flag does not describe the physical key.
final class HeldCapsLock {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private var devices = Set<ObjectIdentifier>()
    private var registration: EventHotKeyRef?
    var onCapture: (() -> Void)?
    static let signature: OSType = 0x5343_4150

    init() {
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard
        ] as CFDictionary)
        IOHIDManagerSetInputValueMatching(manager, [
            kIOHIDElementUsagePageKey: kHIDPage_KeyboardOrKeypad,
            kIOHIDElementUsageKey: kHIDUsage_KeyboardCapsLock
        ] as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard let context, result == kIOReturnSuccess else { return }
            let device = IOHIDElementGetDevice(IOHIDValueGetElement(value))
            Unmanaged<HeldCapsLock>.fromOpaque(context).takeUnretainedValue()
                .update(device: ObjectIdentifier(device), down: IOHIDValueGetIntegerValue(value) != 0)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HeldCapsLock>.fromOpaque(context).takeUnretainedValue()
                .update(device: ObjectIdentifier(device), down: false)
        }, context)
    }

    func start() {
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let status = IOHIDManagerOpen(manager, 0)
        if status == kIOReturnNotPermitted && !CGPreflightListenEventAccess() {
            _ = CGRequestListenEventAccess()
        }
        os_log("ShotCraft Caps HID open=%{public}d", type: .default, status)
    }

    func stop() {
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
        devices.removeAll()
        disarm()
    }

    func update(device: ObjectIdentifier, down: Bool) {
        if down {
            guard devices.insert(device).inserted, devices.count == 1 else { return }
            let id = EventHotKeyID(signature: Self.signature, id: 1)
            let status = RegisterEventHotKey(UInt32(kVK_ANSI_2), UInt32(cmdKey), id,
                                              GetApplicationEventTarget(), 0, &registration)
            if status != noErr { os_log("ShotCraft Caps chord unavailable=%{public}d", type: .error, status) }
        } else {
            devices.remove(device)
            if devices.isEmpty { disarm() }
        }
    }

    func fire() {
        if registration != nil && !devices.isEmpty { onCapture?() }
    }

    private func disarm() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
    }
}
