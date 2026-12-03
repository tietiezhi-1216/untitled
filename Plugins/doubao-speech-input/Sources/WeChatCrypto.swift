import CommonCrypto
import CryptoKit
import Foundation
import Security
import UntitledPluginSDK

/// Fixed-width unsigned 128-bit integer so elliptic-curve math stays compatible with macOS 14+.
struct WeChatUInt128: Equatable, Comparable, Sendable {
    var hi: UInt64
    var lo: UInt64

    static let zero = Self(hi: 0, lo: 0)
    static let one = Self(hi: 0, lo: 1)

    init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 32 else { return nil }
        let split = trimmed.index(trimmed.startIndex, offsetBy: 16)
        guard let hi = UInt64(trimmed[..<split], radix: 16),
              let lo = UInt64(trimmed[split...], radix: 16) else {
            return nil
        }
        self.hi = hi
        self.lo = lo
    }

    init(bigEndianBytes data: Data) {
        precondition(data.count == 16)
        var hi: UInt64 = 0
        var lo: UInt64 = 0
        for index in 0..<8 {
            hi = (hi << 8) | UInt64(data[data.startIndex + index])
            lo = (lo << 8) | UInt64(data[data.startIndex + 8 + index])
        }
        self.hi = hi
        self.lo = lo
    }

    var upperHex32: String {
        let hiHex = String(hi, radix: 16, uppercase: true)
        let loHex = String(lo, radix: 16, uppercase: true)
        return String(repeating: "0", count: 16 - hiHex.count) + hiHex
            + String(repeating: "0", count: 16 - loHex.count) + loHex
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.hi < rhs.hi || (lhs.hi == rhs.hi && lhs.lo < rhs.lo)
    }

    func bit(at index: Int) -> Bool {
        if index < 64 {
            return ((lo >> index) & 1) == 1
        }
        return ((hi >> (index - 64)) & 1) == 1
    }

    private func addingReportingCarry(_ other: Self) -> (value: Self, carry: Bool) {
        let (newLo, loOverflow) = lo.addingReportingOverflow(other.lo)
        let (partialHi, hiOverflow1) = hi.addingReportingOverflow(other.hi)
        let (newHi, hiOverflow2) = partialHi.addingReportingOverflow(loOverflow ? 1 : 0)
        return (Self(hi: newHi, lo: newLo), hiOverflow1 || hiOverflow2)
    }

    private func subtractingWrapping(_ other: Self) -> Self {
        let (newLo, loBorrow) = lo.subtractingReportingOverflow(other.lo)
        let newHi = hi &- other.hi &- (loBorrow ? 1 : 0)
        return Self(hi: newHi, lo: newLo)
    }

    static func addMod(_ lhs: Self, _ rhs: Self, mod: Self) -> Self {
        let (sum, carry) = lhs.addingReportingCarry(rhs)
        if carry || sum >= mod {
            // mod > 2^127, so (2^128 + sum) - mod fits cleanly into 128-bit wrapping subtraction.
            return sum.subtractingWrapping(mod)
        }
        return sum
    }

    static func subMod(_ lhs: Self, _ rhs: Self, mod: Self) -> Self {
        if lhs >= rhs {
            return lhs.subtractingWrapping(rhs)
        }
        return mod.subtractingWrapping(rhs.subtractingWrapping(lhs))
    }

    static func mulMod(_ lhs: Self, _ rhs: Self, mod: Self) -> Self {
        var result = Self.zero
        var addend = lhs < mod ? lhs : lhs.subtractingWrapping(mod)
        for bitIndex in 0..<128 {
            if rhs.bit(at: bitIndex) {
                result = addMod(result, addend, mod: mod)
            }
            if bitIndex < 127 {
                addend = addMod(addend, addend, mod: mod)
            }
        }
        return result
    }

    static func powMod(_ base: Self, exponent: Self, mod: Self) -> Self {
        var result = Self.one
        var power = base < mod ? base : base.subtractingWrapping(mod)
        for bitIndex in 0..<128 {
            if exponent.bit(at: bitIndex) {
                result = mulMod(result, power, mod: mod)
            }
            if bitIndex < 127 {
                power = mulMod(power, power, mod: mod)
            }
        }
        return result
    }
}

/// secp128r1 ECDH used by WeType's anonymous session handshake.
enum WeChatSecp128r1 {
    struct Point: Equatable, Sendable {
        let x: WeChatUInt128
        let y: WeChatUInt128
    }

    struct KeyPair: Sendable {
        let privateKey: WeChatUInt128
        let publicKeyHex: String
    }

    static let p = WeChatUInt128(hi: 0xFFFFFFFD_FFFFFFFF, lo: 0xFFFFFFFF_FFFFFFFF)
    static let a = WeChatUInt128(hi: 0xFFFFFFFD_FFFFFFFF, lo: 0xFFFFFFFF_FFFFFFFC)
    static let b = WeChatUInt128(hi: 0xE87579C1_1079F43D, lo: 0xD824993C_2CEE5ED3)
    static let n = WeChatUInt128(hi: 0xFFFFFFFE_00000000, lo: 0x75A30D1B_9038A115)
    static let g = Point(
        x: WeChatUInt128(hi: 0x161FF752_8B899B2D, lo: 0x0C28607C_A52C5B86),
        y: WeChatUInt128(hi: 0xCF5AC839_5BAFEB13, lo: 0xC02DA292_DDED7A83)
    )
    private static let pMinus2 = WeChatUInt128(hi: 0xFFFFFFFD_FFFFFFFF, lo: 0xFFFFFFFF_FFFFFFFD)

    static func isOnCurve(_ point: Point) -> Bool {
        guard point.x < p, point.y < p else { return false }
        let yy = WeChatUInt128.mulMod(point.y, point.y, mod: p)
        let xx = WeChatUInt128.mulMod(point.x, point.x, mod: p)
        let xxx = WeChatUInt128.mulMod(xx, point.x, mod: p)
        let ax = WeChatUInt128.mulMod(a, point.x, mod: p)
        let rhs = WeChatUInt128.addMod(WeChatUInt128.addMod(xxx, ax, mod: p), b, mod: p)
        return yy == rhs
    }

    static func parsePublicKey(_ hex: String) throws -> Point {
        guard hex.count == 66, hex.hasPrefix("04") else {
            throw PluginError.invalid("微信握手公钥格式无效。")
        }
        let body = hex.dropFirst(2)
        let split = body.index(body.startIndex, offsetBy: 32)
        guard let x = WeChatUInt128(hex: String(body[..<split])),
              let y = WeChatUInt128(hex: String(body[split...])) else {
            throw PluginError.invalid("微信握手公钥编码无效。")
        }
        let point = Point(x: x, y: y)
        guard isOnCurve(point) else {
            throw PluginError.invalid("微信握手公钥校验失败。")
        }
        return point
    }

    static func encodePublicKey(_ point: Point) -> String {
        "04" + point.x.upperHex32 + point.y.upperHex32
    }

    static func generateKeyPair() throws -> KeyPair {
        var bytes = [UInt8](repeating: 0, count: 16)
        for _ in 0..<32 {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            guard status == errSecSuccess else {
                throw PluginError.invalid("无法生成安全随机数。")
            }
            let scalar = WeChatUInt128(bigEndianBytes: Data(bytes))
            if scalar >= .one, scalar < n, let point = scalarMultiply(scalar, g) {
                return KeyPair(privateKey: scalar, publicKeyHex: encodePublicKey(point))
            }
        }
        throw PluginError.invalid("无法生成微信握手密钥对。")
    }

    static func sharedAESKey(privateKey: WeChatUInt128, serverPublicKeyHex: String) throws -> String {
        let serverPoint = try parsePublicKey(serverPublicKeyHex)
        guard let shared = scalarMultiply(privateKey, serverPoint) else {
            throw PluginError.invalid("微信握手共享密钥无效。")
        }
        return shared.x.upperHex32
    }

    private struct JacobianPoint {
        let x: WeChatUInt128
        let y: WeChatUInt128
        let z: WeChatUInt128
    }

    static func scalarMultiply(_ scalar: WeChatUInt128, _ point: Point) -> Point? {
        guard scalar != .zero else { return nil }
        var result: JacobianPoint?
        for bitIndex in (0..<128).reversed() {
            if let current = result {
                result = doubleJacobian(current)
            }
            if scalar.bit(at: bitIndex) {
                result = mixedAdd(result, affine: point)
            }
        }
        guard let final = result, final.z != .zero else { return nil }
        let zInv = WeChatUInt128.powMod(final.z, exponent: pMinus2, mod: p)
        let zInv2 = WeChatUInt128.mulMod(zInv, zInv, mod: p)
        let zInv3 = WeChatUInt128.mulMod(zInv2, zInv, mod: p)
        let affineX = WeChatUInt128.mulMod(final.x, zInv2, mod: p)
        let affineY = WeChatUInt128.mulMod(final.y, zInv3, mod: p)
        return Point(x: affineX, y: affineY)
    }

    private static func doubleJacobian(_ point: JacobianPoint) -> JacobianPoint? {
        guard point.y != .zero, point.z != .zero else { return nil }
        let delta = WeChatUInt128.mulMod(point.z, point.z, mod: p)
        let gamma = WeChatUInt128.mulMod(point.y, point.y, mod: p)
        let beta = WeChatUInt128.mulMod(point.x, gamma, mod: p)
        let xMinusDelta = WeChatUInt128.subMod(point.x, delta, mod: p)
        let xPlusDelta = WeChatUInt128.addMod(point.x, delta, mod: p)
        let prod = WeChatUInt128.mulMod(xMinusDelta, xPlusDelta, mod: p)
        let alpha = WeChatUInt128.addMod(WeChatUInt128.addMod(prod, prod, mod: p), prod, mod: p)

        let twoBeta = WeChatUInt128.addMod(beta, beta, mod: p)
        let fourBeta = WeChatUInt128.addMod(twoBeta, twoBeta, mod: p)
        let eightBeta = WeChatUInt128.addMod(fourBeta, fourBeta, mod: p)
        let alpha2 = WeChatUInt128.mulMod(alpha, alpha, mod: p)
        let rx = WeChatUInt128.subMod(alpha2, eightBeta, mod: p)

        let yPlusZ = WeChatUInt128.addMod(point.y, point.z, mod: p)
        let yPlusZ2 = WeChatUInt128.mulMod(yPlusZ, yPlusZ, mod: p)
        let rz = WeChatUInt128.subMod(WeChatUInt128.subMod(yPlusZ2, gamma, mod: p), delta, mod: p)

        let gamma2 = WeChatUInt128.mulMod(gamma, gamma, mod: p)
        let twoGamma2 = WeChatUInt128.addMod(gamma2, gamma2, mod: p)
        let fourGamma2 = WeChatUInt128.addMod(twoGamma2, twoGamma2, mod: p)
        let eightGamma2 = WeChatUInt128.addMod(fourGamma2, fourGamma2, mod: p)
        let ry = WeChatUInt128.subMod(
            WeChatUInt128.mulMod(alpha, WeChatUInt128.subMod(fourBeta, rx, mod: p), mod: p),
            eightGamma2,
            mod: p
        )
        return JacobianPoint(x: rx, y: ry, z: rz)
    }

    private static func mixedAdd(_ lhs: JacobianPoint?, affine rhs: Point) -> JacobianPoint? {
        guard let lhs, lhs.z != .zero else {
            return JacobianPoint(x: rhs.x, y: rhs.y, z: .one)
        }
        let z1z1 = WeChatUInt128.mulMod(lhs.z, lhs.z, mod: p)
        let u2 = WeChatUInt128.mulMod(rhs.x, z1z1, mod: p)
        let s2 = WeChatUInt128.mulMod(rhs.y, WeChatUInt128.mulMod(lhs.z, z1z1, mod: p), mod: p)
        let h = WeChatUInt128.subMod(u2, lhs.x, mod: p)
        let sDiff = WeChatUInt128.subMod(s2, lhs.y, mod: p)
        let r = WeChatUInt128.addMod(sDiff, sDiff, mod: p)

        if h == .zero {
            if r == .zero {
                return doubleJacobian(lhs)
            }
            return nil
        }

        let hh = WeChatUInt128.mulMod(h, h, mod: p)
        let twoHH = WeChatUInt128.addMod(hh, hh, mod: p)
        let i = WeChatUInt128.addMod(twoHH, twoHH, mod: p)
        let j = WeChatUInt128.mulMod(h, i, mod: p)
        let v = WeChatUInt128.mulMod(lhs.x, i, mod: p)

        let twoV = WeChatUInt128.addMod(v, v, mod: p)
        let r2 = WeChatUInt128.mulMod(r, r, mod: p)
        let rx = WeChatUInt128.subMod(WeChatUInt128.subMod(r2, j, mod: p), twoV, mod: p)

        let y1j = WeChatUInt128.mulMod(lhs.y, j, mod: p)
        let twoY1j = WeChatUInt128.addMod(y1j, y1j, mod: p)
        let ry = WeChatUInt128.subMod(
            WeChatUInt128.mulMod(r, WeChatUInt128.subMod(v, rx, mod: p), mod: p),
            twoY1j,
            mod: p
        )

        let z1PlusH = WeChatUInt128.addMod(lhs.z, h, mod: p)
        let z1PlusH2 = WeChatUInt128.mulMod(z1PlusH, z1PlusH, mod: p)
        let rz = WeChatUInt128.subMod(WeChatUInt128.subMod(z1PlusH2, z1z1, mod: p), hh, mod: p)
        return JacobianPoint(x: rx, y: ry, z: rz)
    }
}

/// AES-256-ECB encryption with PKCS7 padding and PKCS7 / ISO 7816-4 unpadding.
enum WeChatAES {
    static func encrypt(_ plaintext: Data, key: String) throws -> Data {
        let keyData = Data(key.utf8)
        guard keyData.count == kCCKeySizeAES256 else {
            throw PluginError.invalid("微信通信密钥长度无效。")
        }
        let padCount = kCCBlockSizeAES128 - (plaintext.count % kCCBlockSizeAES128)
        var padded = plaintext
        padded.append(contentsOf: repeatElement(UInt8(padCount), count: padCount))
        return try crypt(operation: CCOperation(kCCEncrypt), data: padded, key: keyData)
    }

    static func decrypt(_ ciphertext: Data, key: String) throws -> Data {
        let keyData = Data(key.utf8)
        guard keyData.count == kCCKeySizeAES256,
              !ciphertext.isEmpty,
              ciphertext.count % kCCBlockSizeAES128 == 0 else {
            throw PluginError.invalid("微信响应密文无效。")
        }
        let raw = try crypt(operation: CCOperation(kCCDecrypt), data: ciphertext, key: keyData)
        return try unpad(raw)
    }

    static func unpad(_ raw: Data) throws -> Data {
        guard !raw.isEmpty, raw.count % kCCBlockSizeAES128 == 0, let last = raw.last else {
            throw PluginError.invalid("微信响应填充格式无效。")
        }
        if last >= 1, Int(last) <= kCCBlockSizeAES128 {
            let padLen = Int(last)
            let tail = raw.suffix(padLen)
            if tail.allSatisfy({ $0 == last }) {
                return Data(raw.dropLast(padLen))
            }
        }
        // Fallback for ISO 7816-4 (0x80 followed by trailing zero bytes within the last block).
        let searchLimit = min(kCCBlockSizeAES128, raw.count)
        for offset in 1...searchLimit {
            let byte = raw[raw.count - offset]
            if byte == 0x80 {
                return Data(raw.dropLast(offset))
            }
            if byte != 0x00 {
                break
            }
        }
        throw PluginError.invalid("微信响应解密填充校验失败。")
    }

    private static func crypt(operation: CCOperation, data: Data, key: Data) throws -> Data {
        var output = Data(count: data.count)
        var outLength = 0
        let status = output.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        key.count,
                        nil,
                        inBuf.baseAddress,
                        data.count,
                        outBuf.baseAddress,
                        outBuf.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw PluginError.invalid("微信加解密失败。")
        }
        output.count = outLength
        return output
    }
}

/// Snappy block format codec (strictly bounded against decompression bombs).
enum WeChatSnappy {
    static func compress(_ input: Data) -> Data {
        var output = WeChatProtobuf.encodeVarint(UInt64(input.count))
        let bytes = [UInt8](input)
        let count = bytes.count
        guard count > 0 else { return output }
        if count < 15 {
            appendLiteral(bytes[0..<count], to: &output)
            return output
        }

        let tableSize = 4096
        let hashMask = tableSize - 1
        var table = [Int](repeating: -1, count: tableSize)
        var nextEmit = 0
        var ip = 1
        let inputLimit = count - 4

        while ip <= inputLimit {
            let h = hash4(bytes, at: ip, mask: hashMask)
            let candidate = table[h]
            table[h] = ip

            if candidate >= 0,
               ip - candidate <= 65535,
               matches4(bytes, candidate, ip) {
                if nextEmit < ip {
                    appendLiteral(bytes[nextEmit..<ip], to: &output)
                }
                let matchOffset = ip - candidate
                var matchLen = 4
                let maxMatch = count - ip
                while matchLen < maxMatch && bytes[candidate + matchLen] == bytes[ip + matchLen] {
                    matchLen += 1
                }
                appendCopy(offset: matchOffset, length: matchLen, to: &output)
                ip += matchLen
                nextEmit = ip
                if ip - 1 <= inputLimit {
                    table[hash4(bytes, at: ip - 1, mask: hashMask)] = ip - 1
                }
            } else {
                ip += 1
            }
        }
        if nextEmit < count {
            appendLiteral(bytes[nextEmit..<count], to: &output)
        }
        return output
    }

    static func decompress(_ input: Data, maxOutputBytes: Int = DoubaoASRLimits.messageBytes) throws -> Data {
        let bytes = [UInt8](input)
        var offset = 0
        let (declaredLength64, nextOffset) = try decodeVarint(bytes, from: 0)
        offset = nextOffset
        guard declaredLength64 <= UInt64(maxOutputBytes) else {
            throw PluginError.invalid("微信响应解压体积超过上限。")
        }
        let targetLength = Int(declaredLength64)
        var output: [UInt8] = []
        output.reserveCapacity(targetLength)

        while offset < bytes.count {
            let tag = bytes[offset]
            offset += 1
            switch tag & 0x03 {
            case 0:
                let lengthMinus1 = Int(tag >> 2)
                let literalLength: Int
                if lengthMinus1 < 60 {
                    literalLength = lengthMinus1 + 1
                } else {
                    let extraBytes = lengthMinus1 - 59
                    guard extraBytes >= 1, extraBytes <= 4, offset + extraBytes <= bytes.count else {
                        throw PluginError.invalid("Snappy 字面量长度无效。")
                    }
                    var len = 0
                    for i in 0..<extraBytes {
                        len |= Int(bytes[offset + i]) << (8 * i)
                    }
                    offset += extraBytes
                    literalLength = len + 1
                }
                guard literalLength > 0,
                      offset + literalLength <= bytes.count,
                      output.count + literalLength <= targetLength else {
                    throw PluginError.invalid("Snappy 字面量越界。")
                }
                output.append(contentsOf: bytes[offset..<(offset + literalLength)])
                offset += literalLength

            case 1:
                guard offset < bytes.count else {
                    throw PluginError.invalid("Snappy 短拷贝截断。")
                }
                let length = Int((tag >> 2) & 0x07) + 4
                let matchOffset = (Int(tag & 0xE0) << 3) | Int(bytes[offset])
                offset += 1
                try copyMatch(offset: matchOffset, length: length, into: &output, targetLength: targetLength)

            case 2:
                guard offset + 2 <= bytes.count else {
                    throw PluginError.invalid("Snappy 2 字节拷贝截断。")
                }
                let length = Int(tag >> 2) + 1
                let matchOffset = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                offset += 2
                try copyMatch(offset: matchOffset, length: length, into: &output, targetLength: targetLength)

            case 3:
                guard offset + 4 <= bytes.count else {
                    throw PluginError.invalid("Snappy 4 字节拷贝截断。")
                }
                let length = Int(tag >> 2) + 1
                let matchOffset64 = UInt64(bytes[offset])
                    | (UInt64(bytes[offset + 1]) << 8)
                    | (UInt64(bytes[offset + 2]) << 16)
                    | (UInt64(bytes[offset + 3]) << 24)
                offset += 4
                guard matchOffset64 <= UInt64(output.count) else {
                    throw PluginError.invalid("Snappy 4 字节拷贝偏移无效。")
                }
                try copyMatch(offset: Int(matchOffset64), length: length, into: &output, targetLength: targetLength)

            default:
                throw PluginError.invalid("Snappy 标签无效。")
            }
        }
        guard output.count == targetLength else {
            throw PluginError.invalid("Snappy 解压长度不匹配。")
        }
        return Data(output)
    }

    private static func copyMatch(offset: Int, length: Int, into output: inout [UInt8], targetLength: Int) throws {
        guard offset > 0, offset <= output.count, length > 0, output.count + length <= targetLength else {
            throw PluginError.invalid("Snappy 拷贝范围无效。")
        }
        for _ in 0..<length {
            output.append(output[output.count - offset])
        }
    }

    private static func appendLiteral(_ slice: ArraySlice<UInt8>, to output: inout Data) {
        let len = slice.count
        guard len > 0 else { return }
        let lenMinus1 = len - 1
        if lenMinus1 < 60 {
            output.append(UInt8(lenMinus1 << 2))
        } else {
            var remaining = lenMinus1
            var lengthBytes: [UInt8] = []
            while remaining > 0 {
                lengthBytes.append(UInt8(remaining & 0xFF))
                remaining >>= 8
            }
            output.append(UInt8((59 + lengthBytes.count) << 2))
            output.append(contentsOf: lengthBytes)
        }
        output.append(contentsOf: slice)
    }

    private static func appendCopy(offset: Int, length: Int, to output: inout Data) {
        var remaining = length
        while remaining > 0 {
            if offset < 2048 && remaining >= 4 && remaining <= 11 {
                let len = remaining
                let tag = UInt8(((offset & 0x0700) >> 3) | ((len - 4) << 2) | 0x01)
                output.append(tag)
                output.append(UInt8(offset & 0xFF))
                remaining -= len
            } else {
                let chunk = min(remaining, 64)
                let tag = UInt8(((chunk - 1) << 2) | 0x02)
                output.append(tag)
                output.append(UInt8(offset & 0xFF))
                output.append(UInt8((offset >> 8) & 0xFF))
                remaining -= chunk
            }
        }
    }

    private static func hash4(_ bytes: [UInt8], at index: Int, mask: Int) -> Int {
        let value = UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
        return Int((value &* 0x1E35A7BD) >> 20) & mask
    }

    private static func matches4(_ bytes: [UInt8], _ a: Int, _ b: Int) -> Bool {
        bytes[a] == bytes[b]
            && bytes[a + 1] == bytes[b + 1]
            && bytes[a + 2] == bytes[b + 2]
            && bytes[a + 3] == bytes[b + 3]
    }

    private static func decodeVarint(_ bytes: [UInt8], from start: Int) throws -> (UInt64, Int) {
        var offset = start
        var value: UInt64 = 0
        for index in 0..<10 {
            guard offset < bytes.count else {
                throw PluginError.invalid("Snappy 长度变长整数截断。")
            }
            let byte = bytes[offset]
            offset += 1
            guard index != 9 || byte <= 1 else {
                throw PluginError.invalid("Snappy 长度变长整数溢出。")
            }
            value |= UInt64(byte & 0x7F) << (index * 7)
            if byte & 0x80 == 0 {
                return (value, offset)
            }
        }
        throw PluginError.invalid("Snappy 长度变长整数无效。")
    }
}

/// Request signing, digest helpers, and ephemeral anonymous device code generation.
enum WeChatSigning {
    static func md5HexUpper(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    static func sha256HexUpper(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02X", $0) }.joined()
    }

    static func randomLowercaseASCII(count: Int) throws -> String {
        var randomBytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        guard status == errSecSuccess else {
            throw PluginError.invalid("无法生成追踪标识。")
        }
        let ascii = randomBytes.map { UInt8(97 + (Int($0) % 26)) }
        return String(decoding: ascii, as: UTF8.self)
    }

    static func generateEphemeralDeviceCode(
        brand: String = WeChatASRProtocol.brand,
        model: String = WeChatASRProtocol.model,
        salt: String = WeChatASRProtocol.salt
    ) throws -> String {
        let prefix = try randomLowercaseASCII(count: 16)
        return deviceCode(prefix: prefix, brand: brand, model: model, salt: salt)
    }

    static func deviceCode(
        prefix: String,
        brand: String = WeChatASRProtocol.brand,
        model: String = WeChatASRProtocol.model,
        salt: String = WeChatASRProtocol.salt
    ) -> String {
        let digest = md5HexUpper(Data("AND\(brand);\(model);\(prefix)\(salt)".utf8))
        return prefix + digest
    }

    static func sign(
        osType: String,
        version: String,
        scene: String,
        cmdID: String,
        subCmdID: String,
        timestamp: String,
        bodyMD5: String,
        identity: String,
        traceID: String,
        taskID: String,
        salt: String
    ) -> String {
        let message = osType + version + scene + cmdID + subCmdID
            + timestamp + bodyMD5 + identity + traceID + taskID + salt
        return sha256HexUpper(message)
    }
}

/// Protobuf wire encoder/decoder supporting full multi-byte varint tags (fields >= 16).
enum WeChatProtobuf {
    struct Field: Equatable, Sendable {
        let number: Int
        let wireType: Int
        let varint: UInt64?
        let bytes: Data?
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var remaining = value
        var data = Data()
        while remaining >= 0x80 {
            data.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
        return data
    }

    static func encodeField(_ number: Int, varint value: UInt64) -> Data {
        var data = encodeVarint(UInt64(number) << 3)
        data.append(encodeVarint(value))
        return data
    }

    static func encodeField(_ number: Int, bytes: Data) -> Data {
        var data = encodeVarint((UInt64(number) << 3) | 2)
        data.append(encodeVarint(UInt64(bytes.count)))
        data.append(bytes)
        return data
    }

    static func encodeField(_ number: Int, string: String) -> Data {
        encodeField(number, bytes: Data(string.utf8))
    }

    static func decode(_ data: Data) throws -> [Field] {
        guard data.count <= DoubaoASRLimits.messageBytes else {
            throw PluginError.invalid("微信消息超过大小上限。")
        }
        let bytes = [UInt8](data)
        var offset = 0
        var fields: [Field] = []

        func readVarint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard offset < bytes.count else {
                    throw PluginError.invalid("微信 Protobuf 数据截断。")
                }
                let byte = bytes[offset]
                offset += 1
                guard index != 9 || byte <= 1 else {
                    throw PluginError.invalid("微信 Protobuf 整数溢出。")
                }
                value |= UInt64(byte & 0x7F) << (index * 7)
                if byte & 0x80 == 0 {
                    return value
                }
            }
            throw PluginError.invalid("微信 Protobuf 编码无效。")
        }

        while offset < bytes.count {
            let tag = try readVarint()
            let number = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard number > 0 else {
                throw PluginError.invalid("微信 Protobuf 字段号无效。")
            }
            switch wireType {
            case 0:
                let value = try readVarint()
                fields.append(Field(number: number, wireType: wireType, varint: value, bytes: nil))
            case 1:
                guard offset + 8 <= bytes.count else {
                    throw PluginError.invalid("微信 Protobuf 64 位字段越界。")
                }
                let slice = Data(bytes[offset..<(offset + 8)])
                offset += 8
                fields.append(Field(number: number, wireType: wireType, varint: nil, bytes: slice))
            case 2:
                let length = try readVarint()
                guard length <= UInt64(bytes.count - offset) else {
                    throw PluginError.invalid("微信 Protobuf 长度字段越界。")
                }
                let end = offset + Int(length)
                let slice = Data(bytes[offset..<end])
                offset = end
                fields.append(Field(number: number, wireType: wireType, varint: nil, bytes: slice))
            case 5:
                guard offset + 4 <= bytes.count else {
                    throw PluginError.invalid("微信 Protobuf 32 位字段越界。")
                }
                let slice = Data(bytes[offset..<(offset + 4)])
                offset += 4
                fields.append(Field(number: number, wireType: wireType, varint: nil, bytes: slice))
            default:
                throw PluginError.invalid("微信 Protobuf 类型不受支持。")
            }
        }
        return fields
    }
}
