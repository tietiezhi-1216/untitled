import Foundation
import IOKit
import IOKit.hid

enum XiaomiRemoteInputState: Equatable {
    case off, waiting, active, unavailable(String)
}

@MainActor protocol XiaomiRemoteInput: AnyObject {
    var onButtons: ((Set<XiaomiRemoteButton>) -> Void)? { get set }
    var onState: ((XiaomiRemoteInputState) -> Void)? { get set }
    func start()
    func startVoiceOnly()
    func stop()
}

extension XiaomiRemoteInput { func startVoiceOnly() { start() } }

@MainActor final class XiaomiRemoteHID: XiaomiRemoteInput {
    var onButtons: ((Set<XiaomiRemoteButton>) -> Void)?
    var onState: ((XiaomiRemoteInputState) -> Void)?

    private var manager: IOHIDManager?
    private var captured: IOHIDDevice?
    private var reportStorage: ReportStorage?
    private var latestTimestamp: UInt64 = 0

    private final class ReportStorage {
        let capacity: Int
        let bytes: UnsafeMutablePointer<UInt8>
        init(capacity: Int) {
            self.capacity = capacity
            bytes = .allocate(capacity: capacity)
        }
        deinit { bytes.deallocate() }
    }

    private var exclusive = true
    func start() { open(exclusive: true) }
    func startVoiceOnly() { open(exclusive: false) }
    private func open(exclusive: Bool) {
        guard manager == nil else { return }
        self.exclusive = exclusive
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: 0x2717,
            kIOHIDProductIDKey: 0x32B8,
            kIOHIDPrimaryUsagePageKey: 0x01,
            kIOHIDPrimaryUsageKey: 0x06,
        ] as CFDictionary)
        let owner = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, Self.devicesChanged, owner)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, Self.devicesChanged, owner)
        IOHIDManagerRegisterInputReportWithTimeStampCallback(manager, Self.inputReport, owner)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            onState?(.unavailable("macOS 尚未允许读取遥控器按键。请检查输入监控权限，再重试。"))
            return
        }
        self.manager = manager
        refreshDevice()
    }

    func stop() {
        closeDevice()
        if let manager {
            self.manager = nil
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        onState?(.off)
    }

    private func refreshDevice() {
        guard let manager else { return }
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        let remotes = devices.filter { device in
            let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String
            return transport?.lowercased().hasPrefix("bluetooth") == true
        }
        guard remotes.count == 1, let device = remotes.first else {
            closeDevice()
            onState?(remotes.isEmpty ? .waiting : .unavailable("发现多只小米遥控器。只保留当前这只连接后重试按键映射。"))
            return
        }
        if let captured, CFEqual(device, captured) { return }
        closeDevice()
        let reportSize = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 512
        guard (1...4096).contains(reportSize) else {
            onState?(.unavailable("这只设备声明的按键报告大小不受支持。"))
            return
        }
        // The manager opened its matching handles nonexclusively for enumeration.
        // Reopen this single keyboard collection with a fresh, exclusive device session.
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard IOHIDDeviceOpen(device, IOOptionBits(exclusive ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            onState?(.unavailable("遥控器的按键接口无法接管。请关闭正在使用这只遥控器的映射工具后重试。"))
            return
        }
        captured = device
        let buffer = ReportStorage(capacity: max(7, reportSize))
        reportStorage = buffer
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer.bytes, buffer.capacity, Self.inputReport,
                                                           Unmanaged.passUnretained(self).toOpaque())
        onState?(.active)
    }

    private func closeDevice() {
        guard let device = captured else { return }
        captured = nil
        if let buffer = reportStorage {
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer.bytes, buffer.capacity, nil, nil)
        }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        reportStorage = nil
        latestTimestamp = 0
    }

    private static let devicesChanged: IOHIDDeviceCallback = { context, _, _, _ in
        guard let context else { return }
        let owner = Unmanaged<XiaomiRemoteHID>.fromOpaque(context).takeUnretainedValue()
        // Both HID hooks are scheduled on the main run loop.
        MainActor.assumeIsolated { owner.refreshDevice() }
    }

    private static let inputReport: IOHIDReportWithTimeStampCallback = { context, result, sender, _, reportID, report, length, timestamp in
        guard let context, let sender, result == kIOReturnSuccess, (2...7).contains(length),
              let buttons = XiaomiRemoteButton.buttons(reportID: reportID, data: .init(start: report, count: length))
        else { return }
        let owner = Unmanaged<XiaomiRemoteHID>.fromOpaque(context).takeUnretainedValue()
        let source = UInt(bitPattern: sender)
        MainActor.assumeIsolated {
            guard let captured = owner.captured,
                  UInt(bitPattern: Unmanaged.passUnretained(captured).toOpaque()) == source else { return }
            // Both IOKit callbacks may deliver the same edge. Ignore delayed older reports;
            // the controls reducer suppresses repeated button sets for the current timestamp.
            if timestamp != 0 {
                guard timestamp >= owner.latestTimestamp else { return }
                owner.latestTimestamp = timestamp
            }
            owner.onButtons?(buttons)
        }
    }
}
