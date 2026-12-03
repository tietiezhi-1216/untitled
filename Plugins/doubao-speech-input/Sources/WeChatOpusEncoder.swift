import AudioToolbox
import Foundation
import UntitledPluginSDK

/// Native macOS AudioToolbox Opus encoder wrapping 20 ms 16 kHz mono frames in WeType's
/// `#!OPUS_RAW_V1` length-prefixed framing without external libraries or subprocesses.
@MainActor final class WeChatOpusEncoder {
    nonisolated static let streamHeader = Data("#!OPUS_RAW_V1".utf8) + Data([0x02, 0x01, 0x00])
    nonisolated static let sampleRate: Float64 = 16_000
    nonisolated static let frameSamples = 320
    nonisolated static let frameBytes = frameSamples * 2
    nonisolated static let bitrate: UInt32 = 64_000
    private static let maxOpusPacketBytes = 1500

    private final class ConversionInputState {
        let baseAddress: UnsafeRawPointer
        let byteCount: Int
        var consumed = false

        init(baseAddress: UnsafeRawPointer, byteCount: Int) {
            self.baseAddress = baseAddress
            self.byteCount = byteCount
        }
    }

    private var converter: AudioConverterRef?
    private var pendingPCM = Data()
    private var closed = false

    isolated deinit {
        close()
    }

    init() throws {
        var inputASBD = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var outputASBD = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var newConverter: AudioConverterRef?
        let createStatus = AudioConverterNew(&inputASBD, &outputASBD, &newConverter)
        guard createStatus == noErr, let newConverter else {
            throw PluginError.invalid("无法初始化系统 Opus 音频编码器（\(createStatus)）。")
        }
        var rate = Self.bitrate
        let propStatus = AudioConverterSetProperty(
            newConverter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &rate
        )
        guard propStatus == noErr else {
            AudioConverterDispose(newConverter)
            throw PluginError.invalid("无法配置系统 Opus 编码比特率（\(propStatus)）。")
        }
        self.converter = newConverter
    }

    func encode(_ pcm: Data) throws -> [Data] {
        guard !closed, converter != nil else {
            throw PluginError.invalid("Opus 编码器已关闭。")
        }
        guard !pcm.isEmpty else { return [] }
        guard pendingPCM.count + pcm.count <= DoubaoASRLimits.preconnectAudioBytes * 2 else {
            throw PluginError.invalid("微信音频待编码缓冲超过上限。")
        }
        pendingPCM.append(pcm)
        var frames: [Data] = []
        var offset = pendingPCM.startIndex
        while pendingPCM.endIndex - offset >= Self.frameBytes {
            let sliceEnd = pendingPCM.index(offset, offsetBy: Self.frameBytes)
            frames.append(try encodeSingleFrame(Data(pendingPCM[offset..<sliceEnd])))
            offset = sliceEnd
        }
        if offset > pendingPCM.startIndex {
            pendingPCM.removeSubrange(pendingPCM.startIndex..<offset)
        }
        return frames
    }

    func finish() throws -> [Data] {
        guard !closed, converter != nil else { return [] }
        guard !pendingPCM.isEmpty else { return [] }
        var tail = pendingPCM
        pendingPCM.removeAll(keepingCapacity: false)
        if tail.count < Self.frameBytes {
            tail.append(Data(count: Self.frameBytes - tail.count))
        }
        return [try encodeSingleFrame(tail)]
    }

    func close() {
        guard !closed else { return }
        closed = true
        pendingPCM.removeAll(keepingCapacity: false)
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
    }

    private func encodeSingleFrame(_ framePCM: Data) throws -> Data {
        guard framePCM.count == Self.frameBytes, let converter else {
            throw PluginError.invalid("Opus 帧长或编码器状态无效。")
        }
        var packetBuffer = [UInt8](repeating: 0, count: Self.maxOpusPacketBytes)
        var outPacketDesc = AudioStreamPacketDescription()
        var outPacketCount: UInt32 = 1

        let status: OSStatus = framePCM.withUnsafeBytes { rawInput in
            guard let baseAddress = rawInput.baseAddress else { return -50 }
            let state = ConversionInputState(baseAddress: baseAddress, byteCount: rawInput.count)
            return packetBuffer.withUnsafeMutableBytes { outBuf in
                var outputBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(outBuf.count),
                        mData: outBuf.baseAddress
                    )
                )
                return withExtendedLifetime(state) {
                    let userData = Unmanaged.passUnretained(state).toOpaque()
                    return AudioConverterFillComplexBuffer(
                        converter,
                        { _, ioNumberDataPackets, ioData, _, inUserData in
                            guard let inUserData else { return -50 }
                            let inputState = Unmanaged<ConversionInputState>.fromOpaque(inUserData).takeUnretainedValue()
                            if inputState.consumed {
                                ioNumberDataPackets.pointee = 0
                                return noErr
                            }
                            inputState.consumed = true
                            ioNumberDataPackets.pointee = UInt32(WeChatOpusEncoder.frameSamples)
                            let bufferPointer = UnsafeMutableAudioBufferListPointer(ioData)
                            bufferPointer[0].mData = UnsafeMutableRawPointer(mutating: inputState.baseAddress)
                            bufferPointer[0].mDataByteSize = UInt32(inputState.byteCount)
                            bufferPointer[0].mNumberChannels = 1
                            return noErr
                        },
                        userData,
                        &outPacketCount,
                        &outputBufferList,
                        &outPacketDesc
                    )
                }
            }
        }
        guard status == noErr, outPacketCount == 1 else {
            throw PluginError.invalid("系统 Opus 帧编码失败（\(status)）。")
        }
        let encodedBytes = Int(outPacketDesc.mDataByteSize)
        guard encodedBytes > 0, encodedBytes <= Int(UInt16.max), encodedBytes <= packetBuffer.count else {
            throw PluginError.invalid("系统 Opus 编码输出长度无效。")
        }
        var framed = Data(capacity: 2 + encodedBytes)
        var leLength = UInt16(encodedBytes).littleEndian
        withUnsafeBytes(of: &leLength) { framed.append(contentsOf: $0) }
        framed.append(contentsOf: packetBuffer[..<encodedBytes])
        return framed
    }
}
