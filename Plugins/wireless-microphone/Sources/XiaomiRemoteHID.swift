import Foundation
import IOKit
import IOKit.hid

enum XiaomiRemoteInputState: Equatable {
    case off, waiting, active, shared, unavailable(String)
    var acceptsReports: Bool { self == .active || self == .shared }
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
    private var sharedKeys: XiaomiSharedKeySession?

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
        // A BLE keyboard can permit reports while macOS denies exclusive access.
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        let seized = exclusive && IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess
        guard seized || IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            onState?(.unavailable("macOS 未开放这只遥控器的按键读取接口。请检查输入监控权限，或关闭独占这只遥控器的工具后重试。"))
            return
        }
        captured = device
        let buffer = ReportStorage(capacity: max(7, reportSize))
        reportStorage = buffer
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer.bytes, buffer.capacity, Self.inputReport,
                                                           Unmanaged.passUnretained(self).toOpaque())
        if exclusive && !seized {
            beginSharedKeys(device)
        } else {
            onState?(.active)
        }
    }

    private func beginSharedKeys(_ device: IOHIDDevice) {
        let failure = XiaomiRemoteInputState.unavailable("无法为这只遥控器隔离系统按键。请重试，或关闭同时接管它的映射工具。")
        var deviceID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &deviceID) == KERN_SUCCESS else {
            onState?(failure)
            return
        }
        let session = XiaomiSharedKeySession()
        sharedKeys = session
        onState?(.waiting)
        do {
            try session.start(deviceID: deviceID) { [weak self, weak session] ready in
                guard let self, let session, session === self.sharedKeys else { return }
                self.onState?(ready ? .shared : failure)
            }
        } catch { onState?(failure) }
    }

    private func closeDevice() {
        sharedKeys?.stop()
        sharedKeys = nil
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
