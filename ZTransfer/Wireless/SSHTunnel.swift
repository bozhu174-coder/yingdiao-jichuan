import Foundation
import Network
import CryptoKit
import CommonCrypto
import Security

// MARK: - 最小 SSH-2 客户端(索尼访问认证隧道)
//
// 背景:索尼 A7M5 等机型「访问认证」固定开启时,PTP/IP(15740)
// 不对局域网直连开放,只在 SSH 隧道内(localhost:15740)可达,
// 第三方已验证 `ssh -L 15740:localhost:15740 user@相机IP` 可转发。
// 本文件是无第三方依赖的最小 SSH-2 客户端,只实现隧道需要的子集:
//
//   传输层(RFC 4253):banner 交换、KEXINIT、密钥交换
//     (curve25519 / ECDH nistp256/384/521 / DH group14/16/18,
//     兼容索尼等嵌入式 SSH 服务器的传统算法集)、主机密钥指纹
//     核对 + 签名验证、aes-ctr / aes-gcm 加密、
//     hmac-sha2-256/512、压缩 none。
//     若服务器宣告 kex-strict-s-v00@openssh.com,则启用
//     strict-kex(Terrapin 防护):NEWKEYS 后序号清零。
//   认证层(RFC 4252/4256):password,失败退 keyboard-interactive。
//   连接层(RFC 4254):direct-tcpip 通道(PTP/IP 命令/事件双通道
//     各开一条),含窗口流控、EOF/CLOSE、全局请求拒绝。
//
// 不实现:公钥认证、shell/exec、端口转发监听、rekey(服务器发起
// rekey 时明确断开并报错,不假装忽略导致协议流错位挂死)。
//
// 安全约定:
//   - 主机指纹(SHA256,base64 无填充)与用户在相机
//     「访问身份验证信息」里看到的指纹比对,不符立即中止,
//     且在核对通过之前绝不发送密码;
//   - 密码、完整指纹永不写日志(日志只记阶段与算法名);
//   - 主机密钥签名必须验证通过(只比指纹不验签名,中间人可拿
//     同一份公钥 blob 自行做 ECDH 骗走密码)。

enum SSHTunnelError: LocalizedError {
    case invalidConfiguration(String)
    case connectionFailed(String)
    case timeout(String)
    case protocolError(String)
    case unsupportedAlgorithm(String)
    case hostKeyMismatch(actual: String, entered: String)
    case hostKeySignatureInvalid
    case authenticationFailed(String)
    case channelOpenFailed(reason: UInt32, description: String)
    case rekeyUnsupported
    case closed

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let m): return "SSH 配置不完整:\(m)"
        case .connectionFailed(let m): return "SSH 连接失败:\(m)"
        case .timeout(let m): return "SSH 超时:\(m)"
        case .protocolError(let m): return "SSH 协议异常:\(m)"
        case .unsupportedAlgorithm(let m): return "SSH 算法不兼容:\(m)"
        case .hostKeyMismatch:
            return "相机主机指纹与填写的指纹不一致,已中止连接(未发送密码)。连接页已列出两串指纹并标出不同位置,请对照相机屏幕核对"
        case .hostKeySignatureInvalid:
            return "相机主机密钥签名验证失败,已中止连接(未发送密码)"
        case .authenticationFailed(let m): return "SSH 认证失败:\(m)"
        case .channelOpenFailed(let reason, let description):
            return "SSH 通道打开被拒(原因码 \(reason)\(description.isEmpty ? "" : ":\(description)"))"
        case .rekeyUnsupported:
            return "相机要求 SSH rekey,本版不支持,连接已断开,请重连"
        case .closed: return "SSH 连接已关闭"
        }
    }
}

// MARK: - SSH 二进制读写(大端,RFC 4251)

private struct SSHWriter {
    private(set) var data = Data()

    mutating func byte(_ v: UInt8) { data.append(v) }
    mutating func boolean(_ v: Bool) { data.append(v ? 1 : 0) }
    mutating func uint32(_ v: UInt32) {
        data.append(UInt8((v >> 24) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8(v & 0xFF))
    }
    mutating func raw(_ d: Data) { data.append(d) }
    /// string:uint32 长度 + 内容
    mutating func string(_ d: Data) {
        uint32(UInt32(clamping: d.count))
        data.append(d)
    }
    mutating func string(_ s: String) { string(Data(s.utf8)) }
    mutating func nameList(_ names: [String]) { string(names.joined(separator: ",")) }
    /// mpint:入参为大端无符号量值字节;去前导零,最高位为 1 时补 0x00。
    /// 量值为 0 时编码为零长度 string(RFC 4251)。
    mutating func mpint(magnitude: Data) {
        var bytes = [UInt8](magnitude)
        while bytes.first == 0 { bytes.removeFirst() }
        if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
        string(Data(bytes))
    }
}

private struct SSHReader {
    let data: Data
    private(set) var offset = 0
    var remaining: Int { data.count - offset }

    private func byteAt(_ index: Int) -> UInt8 { data[data.startIndex + index] }

    mutating func byte() throws -> UInt8 {
        guard remaining >= 1 else { throw SSHTunnelError.protocolError("读取 byte 越界") }
        defer { offset += 1 }
        return byteAt(offset)
    }
    mutating func boolean() throws -> Bool { try byte() != 0 }
    mutating func uint32() throws -> UInt32 {
        guard remaining >= 4 else { throw SSHTunnelError.protocolError("读取 uint32 越界") }
        let v = (UInt32(byteAt(offset)) << 24) | (UInt32(byteAt(offset + 1)) << 16)
            | (UInt32(byteAt(offset + 2)) << 8) | UInt32(byteAt(offset + 3))
        offset += 4
        return v
    }
    mutating func raw(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else {
            throw SSHTunnelError.protocolError("读取 \(count) 字节越界")
        }
        let start = data.startIndex + offset
        offset += count
        return Data(data[start..<(start + count)])
    }
    mutating func stringData() throws -> Data {
        let length = try uint32()
        guard length <= 1_048_576 else {
            throw SSHTunnelError.protocolError("string 长度异常:\(length)")
        }
        return try raw(Int(length))
    }
    mutating func string() throws -> String {
        String(decoding: try stringData(), as: UTF8.self)
    }
    mutating func nameList() throws -> [String] {
        let text = try string()
        if text.isEmpty { return [] }
        return text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }
}

// MARK: - AES-CTR(CommonCrypto,大端计数器 = SSH 的 CTR 模式)

private final class SSHCTRCipher {
    private var cryptor: CCCryptorRef?

    init(key: Data, iv: Data, encrypt: Bool) throws {
        var ref: CCCryptorRef?
        let status: CCCryptorStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(UInt32(encrypt ? kCCEncrypt : kCCDecrypt)),
                    CCMode(UInt32(kCCModeCTR)),
                    CCAlgorithm(UInt32(kCCAlgorithmAES)),
                    CCPadding(UInt32(ccNoPadding)),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil, 0, 0,
                    CCModeOptions(UInt32(kCCModeOptionCTR_BE)),
                    &ref)
            }
        }
        guard status == kCCSuccess, let ref else {
            throw SSHTunnelError.protocolError("AES-CTR 初始化失败(状态 \(status))")
        }
        cryptor = ref
    }

    deinit {
        if let cryptor { _ = CCCryptorRelease(cryptor) }
    }

    func process(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        var output = Data(count: data.count)
        var moved = 0
        let status: CCCryptorStatus = data.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(cryptor, inPtr.baseAddress, data.count,
                                outPtr.baseAddress, data.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == data.count else {
            throw SSHTunnelError.protocolError("AES-CTR 处理失败(状态 \(status))")
        }
        return output
    }
}


// MARK: - AES-GCM(RFC 5647,aes128/256-gcm@openssh.com)
//
// 包格式:packet_length 明文(作 AAD),其余加密,末尾 16 字节 tag。
// IV 12 字节:固定部分 + 64 位 invocation counter,每包递增。

private final class SSHGCMCipher {
    private let key: SymmetricKey
    private var iv: [UInt8]

    init(key: Data, iv: Data) throws {
        guard iv.count == 12 else {
            throw SSHTunnelError.protocolError("AES-GCM IV 长度异常")
        }
        self.key = SymmetricKey(data: key)
        self.iv = [UInt8](iv)
    }

    private func nextNonce() throws -> AES.GCM.Nonce {
        let nonce = try AES.GCM.Nonce(data: Data(iv))
        var index = iv.count - 1
        while index >= 4 {
            iv[index] = iv[index] &+ 1
            if iv[index] != 0 { break }
            index -= 1
        }
        return nonce
    }

    /// 加密一包:入参为完整明文包(含 4 字节长度),出参为线上字节。
    func sealPacket(_ plain: Data) throws -> Data {
        let lengthField = Data(plain.prefix(4))
        let body = Data(plain.dropFirst(4))
        do {
            let sealed = try AES.GCM.seal(
                body, using: key, nonce: try nextNonce(),
                authenticating: lengthField)
            var wire = lengthField
            wire.append(sealed.ciphertext)
            wire.append(sealed.tag)
            return wire
        } catch let error as SSHTunnelError {
            throw error
        } catch {
            throw SSHTunnelError.protocolError("AES-GCM 加密失败")
        }
    }

    /// 解密包体:入参为长度字段 + 密文 + tag,出参为完整明文包。
    func openPacket(lengthField: Data, ciphertext: Data, tag: Data) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try nextNonce(), ciphertext: ciphertext, tag: tag)
            let body = try AES.GCM.open(box, using: key, authenticating: lengthField)
            return lengthField + body
        } catch let error as SSHTunnelError {
            throw error
        } catch {
            throw SSHTunnelError.protocolError("AES-GCM 解密/认证失败,连接不可信,已断开")
        }
    }
}

// MARK: - 大整数与 Montgomery 模幂(DH group14/16/18)
//
// 无第三方依赖的最小实现:64 位 limb 小端,REDC 约化。
// 私钥指数取 256/384/512 位(安全强度足够且模幂可控)。

private struct SSHBigUInt: Comparable {
    private(set) var limbs: [UInt64] // 小端,已去高位零 limb

    init(limbs: [UInt64]) {
        var value = limbs
        while value.last == 0 { value.removeLast() }
        self.limbs = value
    }

    init(magnitude: Data) {
        var bytes = [UInt8](magnitude)
        while bytes.first == 0 { bytes.removeFirst() }
        var value: [UInt64] = []
        var index = bytes.count
        while index > 0 {
            let start = max(0, index - 8)
            var limb: UInt64 = 0
            for byte in bytes[start..<index] {
                limb = (limb << 8) | UInt64(byte)
            }
            value.append(limb)
            index = start
        }
        self.init(limbs: value)
    }

    init?(hex: String) {
        var digits = [UInt8](hex.utf8)
        if digits.count % 2 == 1 { digits.insert(0x30, at: 0) } // '0'
        var bytes: [UInt8] = []
        var index = 0
        while index < digits.count {
            func nibble(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 0x30...0x39: return byte - 0x30
                case 0x41...0x46: return byte - 0x41 + 10
                case 0x61...0x66: return byte - 0x61 + 10
                default: return nil
                }
            }
            guard let high = nibble(digits[index]),
                  let low = nibble(digits[index + 1]) else { return nil }
            bytes.append((high << 4) | low)
            index += 2
        }
        self.init(magnitude: Data(bytes))
    }

    var magnitude: Data {
        var bytes: [UInt8] = []
        for limb in limbs.reversed() {
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8((limb >> UInt64(shift)) & 0xFF))
            }
        }
        while bytes.first == 0 { bytes.removeFirst() }
        return Data(bytes)
    }

    var isZero: Bool { limbs.isEmpty }

    static func < (lhs: SSHBigUInt, rhs: SSHBigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        var index = lhs.limbs.count - 1
        while index >= 0 {
            if lhs.limbs[index] != rhs.limbs[index] {
                return lhs.limbs[index] < rhs.limbs[index]
            }
            index -= 1
        }
        return false
    }

    /// 要求 self >= other
    func subtracting(_ other: SSHBigUInt) -> SSHBigUInt {
        var result: [UInt64] = []
        var borrow: UInt64 = 0
        for index in limbs.indices {
            let subtrahend = index < other.limbs.count ? other.limbs[index] : 0
            let (partial, overflow1) = limbs[index].subtractingReportingOverflow(subtrahend)
            let (value, overflow2) = partial.subtractingReportingOverflow(borrow)
            result.append(value)
            borrow = (overflow1 || overflow2) ? 1 : 0
        }
        return SSHBigUInt(limbs: result)
    }

    func paddedLimbs(_ count: Int) -> [UInt64] {
        limbs + [UInt64](repeating: 0, count: max(0, count - limbs.count))
    }
}

private struct SSHMontgomery {
    let modulus: SSHBigUInt
    private let limbCount: Int
    private let modulusLimbs: [UInt64]
    private let nPrime: UInt64 // -n^-1 mod 2^64
    private let rSquared: [UInt64] // R^2 mod n,R = 2^(64*limbCount)

    init(modulus: SSHBigUInt) {
        self.modulus = modulus
        limbCount = modulus.limbs.count
        modulusLimbs = modulus.paddedLimbs(limbCount)
        var inverse: UInt64 = 1
        for _ in 0..<6 {
            inverse = inverse &* (2 &- modulusLimbs[0] &* inverse)
        }
        nPrime = 0 &- inverse
        // R^2 mod n:从 1 起倍增 128*limbCount 次,每步条件减模
        var value = SSHBigUInt(limbs: [1])
        for _ in 0..<(128 * limbCount) {
            var shifted: [UInt64] = []
            var carry: UInt64 = 0
            for limb in value.paddedLimbs(limbCount) {
                shifted.append((limb << 1) | carry)
                carry = limb >> 63
            }
            value = SSHBigUInt(limbs: shifted)
            if value >= modulus { value = value.subtracting(modulus) }
        }
        rSquared = value.paddedLimbs(limbCount)
    }

    private func multiplyFull(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var result = [UInt64](repeating: 0, count: a.count + b.count)
        for i in a.indices where a[i] != 0 {
            var carry: UInt64 = 0
            for j in b.indices {
                let product = a[i].multipliedFullWidth(by: b[j])
                let (sum1, overflow1) = result[i + j].addingReportingOverflow(product.low)
                let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
                result[i + j] = sum2
                carry = product.high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
            }
            result[i + b.count] = result[i + b.count] &+ carry
        }
        return result
    }

    private func redc(_ input: [UInt64]) -> [UInt64] {
        var t = input + [UInt64](repeating: 0, count: max(0, 2 * limbCount + 1 - input.count))
        for i in 0..<limbCount {
            let m = t[i] &* nPrime
            if m == 0 { continue }
            var carry: UInt64 = 0
            for j in 0..<limbCount {
                let product = m.multipliedFullWidth(by: modulusLimbs[j])
                let (sum1, overflow1) = t[i + j].addingReportingOverflow(product.low)
                let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
                t[i + j] = sum2
                carry = product.high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
            }
            var index = i + limbCount
            while carry != 0 {
                let (sum, overflow) = t[index].addingReportingOverflow(carry)
                t[index] = sum
                carry = overflow ? 1 : 0
                index += 1
            }
        }
        var result = SSHBigUInt(limbs: Array(t[limbCount..<(2 * limbCount + 1)]))
        if result >= modulus { result = result.subtracting(modulus) }
        return result.paddedLimbs(limbCount)
    }

    private func toMontgomery(_ value: SSHBigUInt) -> [UInt64] {
        redc(multiplyFull(value.paddedLimbs(limbCount), rSquared))
    }

    private func multiplyMontgomery(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        redc(multiplyFull(a, b))
    }

    /// base^exponent mod modulus;exponent 为大端量值字节
    func power(base: SSHBigUInt, exponent: Data) -> SSHBigUInt {
        var result = toMontgomery(SSHBigUInt(limbs: [1]))
        let baseMontgomery = toMontgomery(base)
        for byte in exponent {
            for shift in stride(from: 7, through: 0, by: -1) {
                result = multiplyMontgomery(result, result)
                if (byte >> UInt8(shift)) & 1 == 1 {
                    result = multiplyMontgomery(result, baseMontgomery)
                }
            }
        }
        let plain = redc(result + [UInt64](repeating: 0, count: limbCount))
        return SSHBigUInt(limbs: plain)
    }
}

private enum SSHDHGroup {
    static func primeHex(for algorithm: String) -> String? {
        switch algorithm {
        case "diffie-hellman-group14-sha256", "diffie-hellman-group14-sha1":
            return group14Hex
        case "diffie-hellman-group16-sha512":
            return group16Hex
        case "diffie-hellman-group18-sha512":
            return group18Hex
        default:
            return nil
        }
    }

    // RFC 3526 MODP 素数(生成元 g = 2)
    private static let group14Hex = ""
        + "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74"
        + "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437"
        + "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
        + "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05"
        + "98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB"
        + "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
        + "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718"
        + "3995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF"
    private static let group16Hex = ""
        + "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74"
        + "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437"
        + "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
        + "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05"
        + "98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB"
        + "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
        + "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718"
        + "3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33"
        + "A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
        + "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864"
        + "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2"
        + "08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7"
        + "88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8"
        + "DBBBC2DB04DE8EF92E8EFC141FBECAA6287C59474E6BC05D99B2964FA090C3A2"
        + "233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9"
        + "93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF"
    private static let group18Hex = ""
        + "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74"
        + "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437"
        + "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
        + "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05"
        + "98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB"
        + "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
        + "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718"
        + "3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33"
        + "A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
        + "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864"
        + "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2"
        + "08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7"
        + "88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8"
        + "DBBBC2DB04DE8EF92E8EFC141FBECAA6287C59474E6BC05D99B2964FA090C3A2"
        + "233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9"
        + "93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C93402849236C3FAB4D27C7026"
        + "C1D4DCB2602646DEC9751E763DBA37BDF8FF9406AD9E530EE5DB382F413001AE"
        + "B06A53ED9027D831179727B0865A8918DA3EDBEBCF9B14ED44CE6CBACED4BB1B"
        + "DB7F1447E6CC254B332051512BD7AF426FB8F401378CD2BF5983CA01C64B92EC"
        + "F032EA15D1721D03F482D7CE6E74FEF6D55E702F46980C82B5A84031900B1C9E"
        + "59E7C97FBEC7E8F323A97A7E36CC88BE0F1D45B7FF585AC54BD407B22B4154AA"
        + "CC8F6D7EBF48E1D814CC5ED20F8037E0A79715EEF29BE32806A1D58BB7C5DA76"
        + "F550AA3D8A1FBFF0EB19CCB1A313D55CDA56C9EC2EF29632387FE8D76E3C0468"
        + "043E8F663F4860EE12BF2D5B0B7474D6E694F91E6DBE115974A3926F12FEE5E4"
        + "38777CB6A932DF8CD8BEC4D073B931BA3BC832B68D9DD300741FA7BF8AFC47ED"
        + "2576F6936BA424663AAB639C5AE4F5683423B4742BF1C978238F16CBE39D652D"
        + "E3FDB8BEFC848AD922222E04A4037C0713EB57A81A23F0C73473FC646CEA306B"
        + "4BCBC8862F8385DDFA9D4B7FA2C087E879683303ED5BDD3A062B3CF5B3A278A6"
        + "6D2A13F83F44F82DDF310EE074AB6A364597E899A0255DC164F31CC50846851D"
        + "F9AB48195DED7EA1B1D510BD7EE74D73FAF36BC31ECFA268359046F4EB879F92"
        + "4009438B481C6CD7889A002ED5EE382BC9190DA6FC026E479558E4475677E9AA"
        + "9E3050E2765694DFC81F56E880B96E7160C980DD98EDD3DFFFFFFFFFFFFFFFFF"
}

// MARK: - FIFO 异步信号量(通道发送串行化)

private final class SSHSemaphore {
    private let lock = NSLock()
    private var available: Int
    private var waiters: [(id: UUID,
                            continuation: CheckedContinuation<Bool, Never>)] = []

    init(value: Int = 1) { available = value }

    func acquire() async {
        _ = await acquire(timeout: nil)
    }

    /// 有界等待(1.27):超时返回 false 并摘除自己,不无界排队。
    /// true 才持有许可须 release;false 绝不能 release。
    func acquire(timeout: TimeInterval?) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if available > 0 {
                available -= 1
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            waiters.append((id: id, continuation: continuation))
            lock.unlock()
            if let timeout {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if let index = self.waiters.firstIndex(where: { $0.id == id }) {
                        let waiter = self.waiters.remove(at: index)
                        self.lock.unlock()
                        waiter.continuation.resume(returning: false)
                    } else {
                        self.lock.unlock()
                    }
                }
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            available += 1
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.continuation.resume(returning: true)
        }
    }
}

// MARK: - 原始 TCP 传输(带缓冲精确读取,镜像 TCPConnection 的行为)

private final class SSHRawTransport {
    /// ready 之后意外断开时回调一次;主动 cancel(intentional: true)不回调。
    var onDisconnect: (() -> Void)?

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ztransfer.ssh.tcp")
    private var buffer = Data()
    private var bufferOffset = 0 // 偏移推进代替 removeFirst 拷贝
    private var waiters: [(count: Int, continuation: CheckedContinuation<Data, Error>)] = []
    private var failure: Error?
    private var started = false
    private let flagLock = NSLock()
    private var readyReached = false
    private var intentionalCancel = false
    private var disconnectNotified = false

    init(host: String, port: UInt16) {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
        }
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: 22),
            using: params)
    }

    func connect(timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            let lock = NSLock()
            func resumeOnce(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self {
                        self.flagLock.lock()
                        self.readyReached = true
                        self.flagLock.unlock()
                    }
                    self?.beginReceiving()
                    resumeOnce(.success(()))
                case .failed(let error):
                    resumeOnce(.failure(SSHTunnelError.connectionFailed(error.localizedDescription)))
                    self?.failAll(SSHTunnelError.connectionFailed(error.localizedDescription))
                    self?.notifyDisconnectIfNeeded()
                case .waiting:
                    break // 路由不可达等;不立即失败,等超时
                case .cancelled:
                    resumeOnce(.failure(SSHTunnelError.closed))
                    self?.notifyDisconnectIfNeeded()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                lock.lock()
                let alreadyResumed = resumed
                lock.unlock()
                guard !alreadyResumed else { return }
                resumeOnce(.failure(SSHTunnelError.timeout(
                    "TCP 连接 \(Int(timeout)) 秒无响应——请确认已加入相机 Wi-Fi")))
                self?.connection.cancel()
            }
        }
    }

    /// 同步发起发送(调用顺序即上线顺序,供上层在锁内保序);
    /// completion 在连接队列回调。
    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { error in
            if let error {
                completion(SSHTunnelError.connectionFailed(error.localizedDescription))
            } else {
                completion(nil)
            }
        })
    }

    /// 有界发送(1.27):15 秒未完成掐断并抛超时,不无界挂。
    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }
            send(data) { error in
                if let error {
                    resumeOnce(.failure(error))
                } else {
                    resumeOnce(.success(()))
                }
            }
            queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                lock.lock()
                let alreadyResumed = resumed
                lock.unlock()
                guard !alreadyResumed else { return }
                resumeOnce(.failure(SSHTunnelError.timeout("SSH 发送 15 秒未完成,连接已掐断")))
                self?.cancel(intentional: false)
            }
        }
    }

    /// 读满 count 字节。timeout 非 nil 且超时:按意外断开掐断并抛超时
    /// (握手阶段协议流已不可信;与 TCPConnection.receiveExact 一致)。
    func receiveExact(_ count: Int, timeout: TimeInterval?) async throws -> Data {
        if count == 0 { return Data() }
        guard let timeout else { return try await receiveExactInternal(count) }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw SSHTunnelError.closed }
                return try await self.receiveExactInternal(count)
            }
            group.addTask { [weak self] in
                try await Task.sleep(for: .seconds(timeout))
                self?.cancel(intentional: false)
                throw SSHTunnelError.timeout("等待相机 SSH 数据超过 \(Int(timeout)) 秒")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw SSHTunnelError.closed }
            return result
        }
    }

    private func receiveExactInternal(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: SSHTunnelError.closed)
                    return
                }
                if let failure = self.failure {
                    cont.resume(throwing: failure)
                    return
                }
                self.waiters.append((count, cont))
                self.fulfillWaiters()
            }
        }
    }

    private func beginReceiving() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.pump()
        }
    }

    private func pump() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 524_288) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.fulfillWaiters()
                }
                if let error {
                    self.failAll(SSHTunnelError.connectionFailed(error.localizedDescription))
                    self.notifyDisconnectIfNeeded()
                    return
                }
                if isComplete {
                    self.failAll(SSHTunnelError.closed)
                    self.notifyDisconnectIfNeeded()
                    return
                }
                self.pump()
            }
        }
    }

    /// 必须在 queue 上调用。偏移推进 + 摊还压缩。
    private func fulfillWaiters() {
        while let first = waiters.first,
              buffer.count - bufferOffset >= first.count {
            waiters.removeFirst()
            let start = buffer.startIndex + bufferOffset
            let chunk = Data(buffer[start..<(start + first.count)])
            bufferOffset += first.count
            first.continuation.resume(returning: chunk)
        }
        if bufferOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = 0
        } else if bufferOffset > 262_144, bufferOffset * 2 > buffer.count {
            buffer.removeFirst(bufferOffset)
            bufferOffset = 0
        }
    }

    private func failAll(_ error: Error) {
        // 可能从 stateUpdateHandler 线程进来,统一切到 queue 串行处理
        queue.async { [weak self] in
            guard let self else { return }
            if self.failure == nil { self.failure = error }
            let pending = self.waiters
            self.waiters.removeAll()
            pending.forEach { $0.continuation.resume(throwing: error) }
        }
    }

    func cancel(intentional: Bool) {
        if intentional {
            flagLock.lock()
            intentionalCancel = true
            flagLock.unlock()
        }
        connection.cancel()
        failAll(SSHTunnelError.closed)
        if !intentional { notifyDisconnectIfNeeded() }
    }

    private func notifyDisconnectIfNeeded() {
        flagLock.lock()
        let shouldNotify = readyReached && !intentionalCancel && !disconnectNotified
        if shouldNotify { disconnectNotified = true }
        let callback = onDisconnect
        flagLock.unlock()
        if shouldNotify { callback?() }
    }
}

// MARK: - direct-tcpip 通道流(镜像 TCPConnection 接口)
//
// PTPIPClient 的命令/事件双通道走隧道时,每条通道就是一个
// SSHChannelStream,接口与 TCPConnection 完全一致:
//   var onDisconnect: (() -> Void)?
//   func send(_ data: Data) async throws
//   func receiveExact(_ count: Int, timeout: TimeInterval) async throws -> Data
//   func cancel(intentional: Bool)
// 语义也一致:主动 cancel(intentional: true) 不回调 onDisconnect;
// 对端 EOF/CLOSE、传输断开、receiveExact 超时按意外断开回调一次。

final class SSHChannelStream {
    var onDisconnect: (() -> Void)? {
        didSet {
            // 打开后、调用方挂回调前就断开的极小竞态:补发一次,不丢通知
            lock.lock()
            let pending = disconnectNotificationPending && onDisconnect != nil
            if pending { disconnectNotificationPending = false }
            let callback = onDisconnect
            lock.unlock()
            if pending { callback?() }
        }
    }

    let localID: UInt32
    private let tunnel: SSHTunnel
    private let initialWindow: Int
    private let maxPacketSize: UInt32

    private let lock = NSLock()
    private var remoteID: UInt32?
    private var confirmed = false
    private var remoteWindow: UInt64 = 0
    private var remoteMaxPacket: UInt32 = 0
    private var localWindowRemaining: Int
    private var consumedSinceAdjust = 0
    private var buffer = Data()
    private var bufferOffset = 0 // 偏移推进代替 removeFirst 拷贝
    private var receiveWaiters: [(count: Int, continuation: CheckedContinuation<Data, Error>)] = []
    private var windowWaiter: (id: UUID,
                                continuation: CheckedContinuation<Void, Error>)?
    private var remoteEOF = false
    private var closed = false
    private var closeSent = false
    private var intentionalCancel = false
    private var disconnectNotified = false
    private var disconnectNotificationPending = false
    private let sendGate = SSHSemaphore(value: 1)

    init(localID: UInt32, tunnel: SSHTunnel, initialWindow: Int, maxPacketSize: UInt32) {
        self.localID = localID
        self.tunnel = tunnel
        self.initialWindow = initialWindow
        self.maxPacketSize = maxPacketSize
        self.localWindowRemaining = initialWindow
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    // MARK: 发送(窗口流控 + 分片,同通道串行保序)

    func send(_ data: Data) async throws {
        if data.isEmpty { return }
        guard await sendGate.acquire(timeout: 30) else {
            throw SSHTunnelError.timeout("通道发送排队超过 30 秒")
        }
        defer { sendGate.release() }
        var offset = 0
        while offset < data.count {
            let chunkCount = try await reserveWindow(maxWanted: data.count - offset)
            let start = data.startIndex + offset
            let chunk = Data(data[start..<(start + chunkCount)])
            lock.lock()
            let recipient = remoteID
            lock.unlock()
            guard let recipient else { throw SSHTunnelError.closed }
            var writer = SSHWriter()
            writer.byte(94) // SSH_MSG_CHANNEL_DATA
            writer.uint32(recipient)
            writer.string(chunk)
            try await tunnel.sendPacket(writer.data)
            offset += chunkCount
        }
    }

    /// 等远端窗口 >0 并预留一分片的窗口,返回本分片字节数
    private func reserveWindow(maxWanted: Int) async throws -> Int {
        while true {
            lock.lock()
            if closed || !confirmed || remoteID == nil {
                lock.unlock()
                throw SSHTunnelError.closed
            }
            if remoteWindow > 0 {
                if remoteMaxPacket == 0 {
                    lock.unlock()
                    throw SSHTunnelError.protocolError("相机通道 max packet 为 0")
                }
                let limit = min(UInt64(maxWanted), remoteWindow,
                                UInt64(remoteMaxPacket), UInt64(maxPacketSize))
                let count = Int(limit)
                remoteWindow -= UInt64(count)
                lock.unlock()
                return count
            }
            lock.unlock()
            // 窗口耗尽:等 WINDOW_ADJUST(或关闭时抛错唤醒)。
            // 1.27 有界等待 30 秒:相机不补窗也不能把发送无限
            // 挂住;超时关通道抛错,上层走断线重连。
            let waiterID = UUID()
            do {
                try await withCheckedThrowingContinuation {
                    (cont: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    if closed {
                        lock.unlock()
                        cont.resume(throwing: SSHTunnelError.closed)
                    } else if remoteWindow > 0 {
                        lock.unlock()
                        cont.resume()
                    } else if windowWaiter != nil {
                        // sendGate 保证同通道只有一个发送者,理论上不会到这
                        lock.unlock()
                        cont.resume(throwing: SSHTunnelError.protocolError("通道发送并发冲突"))
                    } else {
                        windowWaiter = (id: waiterID, continuation: cont)
                        lock.unlock()
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + 30) { [weak self] in
                            guard let self else { return }
                            self.lock.lock()
                            if self.windowWaiter?.id == waiterID {
                                let waiter = self.windowWaiter
                                self.windowWaiter = nil
                                self.lock.unlock()
                                waiter?.continuation.resume(throwing:
                                    SSHTunnelError.timeout("等待相机通道窗口超过 30 秒"))
                            } else {
                                self.lock.unlock()
                            }
                        }
                    }
                }
            } catch let error as SSHTunnelError {
                if case .timeout = error { cancel(intentional: false) }
                throw error
            }
        }
    }

    // MARK: 接收(缓冲精确读取,镜像 TCPConnection)

    func receiveExact(_ count: Int, timeout: TimeInterval = 30) async throws -> Data {
        if count == 0 { return Data() }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw SSHTunnelError.closed }
                return try await self.receiveExactInternal(count)
            }
            group.addTask { [weak self] in
                try await Task.sleep(for: .seconds(timeout))
                // 超时后本通道协议流已对不上,按意外断开关闭本通道
                // (隧道与另一条通道不受影响;与 TCPConnection 一致)
                self?.cancel(intentional: false)
                throw SSHTunnelError.timeout("等待相机数据超过 \(Int(timeout)) 秒")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw SSHTunnelError.closed }
            return result
        }
    }

    private func receiveExactInternal(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            receiveWaiters.append((count, cont))
            let resumes = drainReceiveWaitersLocked()
            lock.unlock()
            resumes.forEach { $0() }
        }
    }

    /// 锁内调用:能满足的等待者按 FIFO 满足;EOF/关闭后缓冲不够的
    /// 全部抛 closed(缓冲够的先给数据,再抛错给后面的等待者)。
    /// 返回待执行的 resume 闭包,调用方解锁后执行。
    private func drainReceiveWaitersLocked() -> [() -> Void] {
        var resumes: [() -> Void] = []
        while let first = receiveWaiters.first {
            if buffer.count - bufferOffset >= first.count {
                receiveWaiters.removeFirst()
                let start = buffer.startIndex + bufferOffset
                let chunk = Data(buffer[start..<(start + first.count)])
                bufferOffset += first.count
                let continuation = first.continuation
                resumes.append { continuation.resume(returning: chunk) }
            } else if remoteEOF || closed {
                let pending = receiveWaiters
                receiveWaiters.removeAll()
                for waiter in pending {
                    let continuation = waiter.continuation
                    resumes.append { continuation.resume(throwing: SSHTunnelError.closed) }
                }
                break
            } else {
                break
            }
        }
        if bufferOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = 0
        } else if bufferOffset > 262_144, bufferOffset * 2 > buffer.count {
            buffer.removeFirst(bufferOffset)
            bufferOffset = 0
        }
        return resumes
    }

    // MARK: 主动关闭

    func cancel(intentional: Bool = true) {
        lock.lock()
        if intentional { intentionalCancel = true }
        let wasClosed = closed
        closed = true
        buffer.removeAll() // 主动关闭后不再交付缓冲数据(与 TCPConnection 一致)
        bufferOffset = 0
        let recipient = remoteID
        let shouldSendClose = confirmed && !closeSent && recipient != nil
        if shouldSendClose { closeSent = true }
        let resumes = drainReceiveWaitersLocked()
        let waiter = windowWaiter
        windowWaiter = nil
        lock.unlock()
        resumes.forEach { $0() }
        waiter?.continuation.resume(throwing: SSHTunnelError.closed)
        if shouldSendClose, let recipient {
            // EOF + CLOSE 尽力而为:隧道随即断开时 TCP 关闭本身即通知
            Task { [tunnel] in
                var eof = SSHWriter()
                eof.byte(96) // SSH_MSG_CHANNEL_EOF
                eof.uint32(recipient)
                try? await tunnel.sendPacket(eof.data)
                var close = SSHWriter()
                close.byte(97) // SSH_MSG_CHANNEL_CLOSE
                close.uint32(recipient)
                try? await tunnel.sendPacket(close.data)
            }
        }
        tunnel.unregisterChannel(localID: localID)
        if !intentional && !wasClosed {
            notifyDisconnectIfNeeded()
        }
    }

    private func notifyDisconnectIfNeeded() {
        lock.lock()
        let shouldNotify = !intentionalCancel && !disconnectNotified
        if shouldNotify {
            disconnectNotified = true
            if onDisconnect == nil { disconnectNotificationPending = true }
        }
        let callback = onDisconnect
        lock.unlock()
        if shouldNotify { callback?() }
    }

    // MARK: 隧道分发入口(内部)

    func confirm(remoteID: UInt32, window: UInt32, maxPacket: UInt32) {
        lock.lock()
        self.remoteID = remoteID
        remoteWindow = UInt64(window)
        remoteMaxPacket = maxPacket
        confirmed = true
        lock.unlock()
    }

    /// 通道打开被拒 / 隧道终止时由隧道调用
    func failOpen() {
        lock.lock()
        closed = true
        let resumes = drainReceiveWaitersLocked()
        let waiter = windowWaiter
        windowWaiter = nil
        lock.unlock()
        resumes.forEach { $0() }
        waiter?.continuation.resume(throwing: SSHTunnelError.closed)
    }

    /// 收到 CHANNEL_DATA。返回 false 表示缓冲失控,隧道应断开。
    func deliver(_ data: Data) -> Bool {
        lock.lock()
        if closed || remoteEOF {
            lock.unlock()
            tunnel.log("[SSH] 通道 \(localID) 在 EOF/CLOSE 后收到数据,已丢弃")
            return true
        }
        buffer.append(data)
        localWindowRemaining -= data.count
        consumedSinceAdjust += data.count
        var adjust = 0
        let recipient = remoteID
        // 消费满四分之一窗口就补窗,避免大文件下载被窗口卡住
        if consumedSinceAdjust >= initialWindow / 4, recipient != nil {
            adjust = consumedSinceAdjust
            consumedSinceAdjust = 0
            localWindowRemaining += adjust
        }
        let overflow = buffer.count - bufferOffset > 64 * 1024 * 1024
        let resumes = drainReceiveWaitersLocked()
        lock.unlock()
        resumes.forEach { $0() }
        if overflow { return false }
        if adjust > 0, let recipient {
            Task { [tunnel] in
                var writer = SSHWriter()
                writer.byte(93) // SSH_MSG_CHANNEL_WINDOW_ADJUST
                writer.uint32(recipient)
                writer.uint32(UInt32(clamping: adjust))
                try? await tunnel.sendPacket(writer.data)
            }
        }
        return true
    }

    func windowAdjust(_ additional: UInt32) {
        lock.lock()
        // 窗口上限 2^32-1(RFC 4254),超出部分截断不溢出
        remoteWindow = min(remoteWindow + UInt64(additional), UInt64(UInt32.max))
        let waiter = windowWaiter
        windowWaiter = nil
        lock.unlock()
        waiter?.continuation.resume()
    }

    func remoteDidEOF() {
        lock.lock()
        remoteEOF = true
        let resumes = drainReceiveWaitersLocked()
        lock.unlock()
        resumes.forEach { $0() }
        tunnel.log("[SSH] 通道 \(localID) 收到 EOF")
        notifyDisconnectIfNeeded()
    }

    func remoteDidClose() {
        lock.lock()
        let recipient = remoteID
        let shouldReply = confirmed && !closeSent && recipient != nil
        if shouldReply { closeSent = true }
        closed = true
        remoteEOF = true
        let resumes = drainReceiveWaitersLocked()
        let waiter = windowWaiter
        windowWaiter = nil
        lock.unlock()
        resumes.forEach { $0() }
        waiter?.continuation.resume(throwing: SSHTunnelError.closed)
        if shouldReply, let recipient {
            Task { [tunnel] in
                var writer = SSHWriter()
                writer.byte(97) // SSH_MSG_CHANNEL_CLOSE 回复
                writer.uint32(recipient)
                try? await tunnel.sendPacket(writer.data)
            }
        }
        tunnel.log("[SSH] 通道 \(localID) 已被相机关闭")
        tunnel.unregisterChannel(localID: localID)
        notifyDisconnectIfNeeded()
    }

    /// 隧道传输层断开:intentional=true 为上层主动断隧道,不回调
    func transportDidFail(intentional: Bool) {
        lock.lock()
        if intentional { intentionalCancel = true }
        closed = true
        remoteEOF = true
        let resumes = drainReceiveWaitersLocked()
        let waiter = windowWaiter
        windowWaiter = nil
        lock.unlock()
        resumes.forEach { $0() }
        waiter?.continuation.resume(throwing: SSHTunnelError.closed)
        if !intentional { notifyDisconnectIfNeeded() }
    }
}

// MARK: - SSH 隧道

private final class SSHWeakChannel {
    weak var channel: SSHChannelStream?
    init(_ channel: SSHChannelStream) { self.channel = channel }
}

final class SSHTunnel {
    /// 阶段日志回调(算法名/阶段/通道号;永不含密码与完整指纹)。
    var onLog: ((String) -> Void)?
    /// 认证成功之后意外断开时回调一次;主动 disconnect() 不回调。
    var onDisconnect: (() -> Void)? {
        didSet {
            stateLock.lock()
            let pending = disconnectNotificationPending && onDisconnect != nil
            if pending { disconnectNotificationPending = false }
            let callback = onDisconnect
            stateLock.unlock()
            if pending { callback?() }
        }
    }

    private(set) var serverBanner = ""
    /// 服务器实际主机指纹(SHA256 base64 无填充)。仅供界面与相机
    /// 显示核对,本类从不把它写进日志。
    private(set) var actualFingerprint = ""
    private(set) var hostKeyAlgorithm = ""
    private(set) var encryptionClientToServer = ""
    private(set) var encryptionServerToClient = ""

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state == .ready && !terminated
    }

    private enum State { case idle, connecting, authenticating, ready, closed }

    private let host: String
    private let port: UInt16
    private let username: String
    private var password: String
    private let expectedFingerprint: String
    private let clientBanner = "SSH-2.0-ZTransfer_1.30"

    private let stateLock = NSLock()
    private var state: State = .idle
    private var terminated = false
    private var disconnectNotified = false
    private var disconnectNotificationPending = false
    private var transport: SSHRawTransport?
    private var dispatchTask: Task<Void, Never>?
    private var channels: [UInt32: SSHWeakChannel] = [:]
    private var pendingOpens: [UInt32: CheckedContinuation<SSHChannelStream, Error>] = [:]
    private var abandonedOpens: Set<UInt32> = []
    private var nextLocalChannelID: UInt32 = 0
    private var authInbox: [Data] = []
    private var authWaiter: CheckedContinuation<Data, Error>?

    // 发送侧状态只在 sendLock 内访问(保序 + 序号/加密状态原子)
    private let sendLock = NSLock()
    private var sendSequence: UInt32 = 0
    private var sendCipher: SSHCTRCipher?
    private var sendGCM: SSHGCMCipher?
    private var sendMACKey: Data?
    private var sendMACAlgorithm = "hmac-sha2-256"
    // 接收侧状态只由单一读包路径访问(握手顺序读 → 分发循环)
    private var receiveSequence: UInt32 = 0
    private var receiveCipher: SSHCTRCipher?
    private var receiveGCM: SSHGCMCipher?
    private var receiveMACKey: Data?
    private var receiveMACAlgorithm = "hmac-sha2-256"
    private var strictKexActive = false

    // 顺序即偏好:现代算法在前,传统算法兜底(索尼 A7M5 等嵌入式
    // SSH 服务器可能只提供 ECDH / DH group14 等传统组合)。
    // ext-info-c 放最后,避免协商时误选为密钥交换算法。
    private static let keyExchangeAlgorithms = [
        "curve25519-sha256", "curve25519-sha256@libssh.org",
        "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521",
        "diffie-hellman-group14-sha256", "diffie-hellman-group16-sha512",
        "diffie-hellman-group18-sha512", "diffie-hellman-group14-sha1",
        "ext-info-c"
    ]
    private static let hostKeyAlgorithms = [
        "ssh-ed25519", "rsa-sha2-256", "rsa-sha2-512",
        "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "ssh-rsa"
    ]
    private static let encryptionAlgorithms = [
        "aes256-ctr", "aes192-ctr", "aes128-ctr",
        "aes256-gcm@openssh.com", "aes128-gcm@openssh.com"
    ]
    private static let macAlgorithms = [
        "hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com",
        "hmac-sha2-256", "hmac-sha2-512", "hmac-sha1"
    ]
    private static let channelInitialWindow = 2 * 1024 * 1024
    private static let channelMaxPacket: UInt32 = 32_768

    /// expectedFingerprint:相机「访问身份验证信息」里显示的主机指纹,
    /// 可带 SHA256: 前缀、空白与 = 填充(内部规范化后比对);
    /// 也接受 64 位十六进制(可带冒号分隔)形式的同一 SHA256 摘要。
    /// 为空则 connect 直接报错——不做无核对的盲连。
    init(host: String, port: UInt16 = 22, username: String, password: String,
         expectedFingerprint: String, onLog: ((String) -> Void)? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.expectedFingerprint = expectedFingerprint
        self.onLog = onLog
    }

    func log(_ message: String) { onLog?(message) }

    /// 规范化用户填写的指纹:去全部空白、去 SHA256: 前缀、去尾部 = 填充
    static func normalizeFingerprint(_ raw: String) -> String {
        var text = String(raw.filter { !$0.isWhitespace })
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`<>[](){}"))
        if text.lowercased().hasPrefix("sha256:") {
            text = String(text.dropFirst("sha256:".count))
        }
        // Base64url 写法(- _)与标准 Base64(+ /)等价,统一成标准形
        text = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }

    /// 日志用脱敏形态:只留首尾各 4 位,完整指纹永不进日志
    static func fingerprintForLog(_ value: String) -> String {
        let text = normalizeFingerprint(value)
        guard text.count > 10 else { return "(过短,\(text.count) 位)" }
        return "\(text.prefix(4))…\(text.suffix(4))(\(text.count) 位)"
    }

    private static func sanitized(_ text: String, limit: Int = 200) -> String {
        let cleaned = String(text.unicodeScalars.map { scalar -> Character in
            (scalar.value >= 0x20 && scalar.value != 0x7F) ? Character(scalar) : " "
        })
        return String(cleaned.prefix(limit))
    }

    // MARK: 连接:TCP → banner → kex → 指纹/签名 → NEWKEYS → 认证

    func connect(timeout: TimeInterval = 20) async throws {
        stateLock.lock()
        guard state == .idle, !terminated else {
            stateLock.unlock()
            throw SSHTunnelError.invalidConfiguration("同一 SSHTunnel 实例只能 connect 一次,重连请新建实例")
        }
        state = .connecting
        stateLock.unlock()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            terminate(error: SSHTunnelError.closed, intentional: true)
            throw SSHTunnelError.invalidConfiguration("相机地址为空")
        }
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            terminate(error: SSHTunnelError.closed, intentional: true)
            throw SSHTunnelError.invalidConfiguration("访问认证用户名/密码为空")
        }
        guard !SSHTunnel.normalizeFingerprint(expectedFingerprint).isEmpty else {
            terminate(error: SSHTunnelError.closed, intentional: true)
            throw SSHTunnelError.invalidConfiguration(
                "未填写相机主机指纹——请在相机 网络 > 网络选项 > 访问身份验证信息 查看指纹并填入")
        }

        let deadline = Date().addingTimeInterval(timeout)
        do {
            log("[SSH] 连接 \(trimmedHost):\(port)…")
            let raw = SSHRawTransport(host: trimmedHost, port: port)
            raw.onDisconnect = { [weak self] in self?.handleTransportDisconnect() }
            stateLock.lock()
            transport = raw
            stateLock.unlock()
            try await raw.connect(timeout: try remaining(deadline, stage: "TCP 连接"))
            log("[SSH] TCP 已连接,交换 banner…")

            try await raw.send(Data((clientBanner + "\r\n").utf8))
            serverBanner = try await readServerBanner(raw, deadline: deadline)
            log("[SSH] 服务器 banner:\(SSHTunnel.sanitized(serverBanner, limit: 120))")

            // KEXINIT 交换
            let clientKexInit = buildKexInit()
            try await sendPacket(clientKexInit)
            let serverKexInit = try await expectPacket(
                type: 20, stage: "KEXINIT", deadline: deadline)
            let negotiated = try negotiate(serverKexInit: serverKexInit)
            hostKeyAlgorithm = negotiated.hostKey
            encryptionClientToServer = negotiated.encryptionClientToServer
            encryptionServerToClient = negotiated.encryptionServerToClient
            log("[SSH] 算法协商:kex=\(negotiated.keyExchange) 主机密钥=\(negotiated.hostKey) "
                + "加密=\(negotiated.encryptionClientToServer)/\(negotiated.encryptionServerToClient) "
                + "MAC=\(negotiated.macClientToServer)/\(negotiated.macServerToClient)"
                + "\(negotiated.strictKex ? " strict-kex" : "")")
            strictKexActive = negotiated.strictKex

            // 密钥交换:curve25519 / ECDH nistp256/384/521 / DH group14/16/18
            // 统一产出:INIT 包、交换哈希中的客户端公钥字段编码、
            // 由服务器公钥计算共享密钥的闭包、交换哈希函数。
            var initWriter = SSHWriter()
            initWriter.byte(30) // SSH_MSG_KEX*_INIT
            var clientPublicField = Data()
            var isDH = false
            var computeShared: (Data) throws -> Data = { _ in
                throw SSHTunnelError.unsupportedAlgorithm("密钥交换 \(negotiated.keyExchange)")
            }
            var hashFunction: (Data) -> Data = { Data(Array(SHA256.hash(data: $0))) }
            switch negotiated.keyExchange {
            case "curve25519-sha256", "curve25519-sha256@libssh.org":
                let privateKey = Curve25519.KeyAgreement.PrivateKey()
                let clientPublic = privateKey.publicKey.rawRepresentation
                initWriter.string(clientPublic)
                var field = SSHWriter()
                field.string(clientPublic)
                clientPublicField = field.data
                computeShared = { serverPublic in
                    guard serverPublic.count == 32 else {
                        throw SSHTunnelError.protocolError(
                            "服务器 curve25519 公钥长度异常:\(serverPublic.count)")
                    }
                    do {
                        let serverKey = try Curve25519.KeyAgreement.PublicKey(
                            rawRepresentation: serverPublic)
                        let secret = try privateKey.sharedSecretFromKeyAgreement(with: serverKey)
                        return secret.withUnsafeBytes { Data(Array($0)) }
                    } catch let error as SSHTunnelError {
                        throw error
                    } catch {
                        throw SSHTunnelError.protocolError("curve25519 密钥协商失败")
                    }
                }
            case "ecdh-sha2-nistp256":
                let privateKey = P256.KeyAgreement.PrivateKey()
                let clientPublic = privateKey.publicKey.x963Representation
                initWriter.string(clientPublic)
                var field = SSHWriter()
                field.string(clientPublic)
                clientPublicField = field.data
                computeShared = { serverPublic in
                    do {
                        let serverKey = try P256.KeyAgreement.PublicKey(
                            x963Representation: serverPublic)
                        let secret = try privateKey.sharedSecretFromKeyAgreement(with: serverKey)
                        return secret.withUnsafeBytes { Data(Array($0)) }
                    } catch {
                        throw SSHTunnelError.protocolError("ECDH nistp256 密钥协商失败")
                    }
                }
            case "ecdh-sha2-nistp384":
                let privateKey = P384.KeyAgreement.PrivateKey()
                let clientPublic = privateKey.publicKey.x963Representation
                initWriter.string(clientPublic)
                var field = SSHWriter()
                field.string(clientPublic)
                clientPublicField = field.data
                hashFunction = { Data(Array(SHA384.hash(data: $0))) }
                computeShared = { serverPublic in
                    do {
                        let serverKey = try P384.KeyAgreement.PublicKey(
                            x963Representation: serverPublic)
                        let secret = try privateKey.sharedSecretFromKeyAgreement(with: serverKey)
                        return secret.withUnsafeBytes { Data(Array($0)) }
                    } catch {
                        throw SSHTunnelError.protocolError("ECDH nistp384 密钥协商失败")
                    }
                }
            case "ecdh-sha2-nistp521":
                let privateKey = P521.KeyAgreement.PrivateKey()
                let clientPublic = privateKey.publicKey.x963Representation
                initWriter.string(clientPublic)
                var field = SSHWriter()
                field.string(clientPublic)
                clientPublicField = field.data
                hashFunction = { Data(Array(SHA512.hash(data: $0))) }
                computeShared = { serverPublic in
                    do {
                        let serverKey = try P521.KeyAgreement.PublicKey(
                            x963Representation: serverPublic)
                        let secret = try privateKey.sharedSecretFromKeyAgreement(with: serverKey)
                        return secret.withUnsafeBytes { Data(Array($0)) }
                    } catch {
                        throw SSHTunnelError.protocolError("ECDH nistp521 密钥协商失败")
                    }
                }
            default:
                guard let primeHex = SSHDHGroup.primeHex(for: negotiated.keyExchange),
                      let prime = SSHBigUInt(hex: primeHex) else {
                    throw SSHTunnelError.unsupportedAlgorithm(
                        "密钥交换 \(negotiated.keyExchange)")
                }
                isDH = true
                if negotiated.keyExchange.hasSuffix("sha512") {
                    hashFunction = { Data(Array(SHA512.hash(data: $0))) }
                } else if negotiated.keyExchange.hasSuffix("sha1") {
                    hashFunction = { Data(Array(Insecure.SHA1.hash(data: $0))) }
                }
                let exponentBytes = negotiated.keyExchange.contains("group18") ? 64
                    : (negotiated.keyExchange.contains("group16") ? 48 : 32)
                var exponent = Data((0..<exponentBytes).map { _ in UInt8.random(in: 0...255) })
                exponent[0] = exponent[0] | 0x80
                let montgomery = SSHMontgomery(modulus: prime)
                let clientPublic = montgomery.power(
                    base: SSHBigUInt(limbs: [2]), exponent: exponent)
                initWriter.mpint(magnitude: clientPublic.magnitude)
                var field = SSHWriter()
                field.mpint(magnitude: clientPublic.magnitude)
                clientPublicField = field.data
                let primeMinusOne = prime.subtracting(SSHBigUInt(limbs: [1]))
                computeShared = { serverPublic in
                    let serverValue = SSHBigUInt(magnitude: serverPublic)
                    guard serverValue > SSHBigUInt(limbs: [1]),
                          serverValue < primeMinusOne else {
                        throw SSHTunnelError.protocolError("DH 服务器公钥越界,已中止")
                    }
                    return montgomery.power(base: serverValue, exponent: exponent).magnitude
                }
            }
            try await sendPacket(initWriter.data)
            let reply = try await expectPacket(
                type: 31, stage: "KEX_REPLY", deadline: deadline)
            var reader = SSHReader(data: reply)
            _ = try reader.byte()
            let hostKeyBlob = try reader.stringData()
            let serverPublic = try reader.stringData()
            let signatureBlob = try reader.stringData()

            // 指纹核对必须在发送任何凭据之前;不符硬失败
            let digest = Data(Array(SHA256.hash(data: hostKeyBlob)))
            actualFingerprint = digest.base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
            guard fingerprintMatches(digest: digest) else {
                let entered = SSHTunnel.normalizeFingerprint(expectedFingerprint)
                let actualChars = Array(actualFingerprint)
                let enteredChars = Array(entered)
                var diffPositions: [Int] = []
                for index in 0..<max(actualChars.count, enteredChars.count) {
                    let a: Character? = index < actualChars.count ? actualChars[index] : nil
                    let b: Character? = index < enteredChars.count ? enteredChars[index] : nil
                    if a != b { diffPositions.append(index + 1) }
                }
                log("[SSH] 主机指纹核对不通过,已中止(未发送密码)。"
                    + "相机指纹 \(SSHTunnel.fingerprintForLog(actualFingerprint)),"
                    + "填写指纹 \(SSHTunnel.fingerprintForLog(entered)),"
                    + "不同位置(第几位):\(diffPositions.map(String.init).joined(separator: ","))。"
                    + "多为识别/抄录错字,连接页可对照相机屏幕一键采用相机指纹")
                throw SSHTunnelError.hostKeyMismatch(actual: actualFingerprint,
                                                      entered: entered)
            }
            log("[SSH] 主机指纹核对通过")

            let sharedSecret = try computeShared(serverPublic)
            guard sharedSecret.contains(where: { $0 != 0 }) else {
                throw SSHTunnelError.protocolError("共享密钥为全零,已中止")
            }

            // 交换哈希 H:V_C/V_S 不含 CRLF,I_C/I_S 为 KEXINIT 负载
            // (不含包框架),K 为 mpint 编码;DH 的 e/f 为 mpint,
            // ECDH/curve25519 的 Q_C/Q_S 为 string(RFC 4253/5656/8731)
            var hashWriter = SSHWriter()
            hashWriter.string(clientBanner)
            hashWriter.string(serverBanner)
            hashWriter.string(clientKexInit)
            hashWriter.string(serverKexInit)
            hashWriter.string(hostKeyBlob)
            hashWriter.raw(clientPublicField)
            if isDH {
                hashWriter.mpint(magnitude: serverPublic)
            } else {
                hashWriter.string(serverPublic)
            }
            hashWriter.mpint(magnitude: sharedSecret)
            let exchangeHash = hashFunction(hashWriter.data)

            try verifyHostKeySignature(
                algorithm: negotiated.hostKey, hostKeyBlob: hostKeyBlob,
                signatureBlob: signatureBlob, exchangeHash: exchangeHash)
            log("[SSH] 主机密钥签名验证通过")

            // 派生密钥并切换加密(RFC 4253 §7.2,session_id = 首个 H;
            // 派生哈希与密钥交换算法一致)
            var mpintWriter = SSHWriter()
            mpintWriter.mpint(magnitude: sharedSecret)
            let mpintK = mpintWriter.data
            func derive(_ letter: UInt8, length: Int) -> Data {
                var input = Data()
                input.append(mpintK)
                input.append(exchangeHash)
                input.append(letter)
                input.append(exchangeHash) // session_id
                var key = hashFunction(input)
                while key.count < length {
                    var extend = Data()
                    extend.append(mpintK)
                    extend.append(exchangeHash)
                    extend.append(key)
                    key.append(hashFunction(extend))
                }
                return Data(key.prefix(length))
            }
            func keyLength(_ algorithm: String) -> Int {
                if algorithm.contains("aes256") { return 32 }
                if algorithm.contains("aes192") { return 24 }
                return 16
            }
            func macKeyLength(_ algorithm: String) -> Int {
                if algorithm.contains("sha2-512") { return 64 }
                if algorithm == "hmac-sha1" { return 20 }
                return 32
            }
            func makeCiphers(algorithm: String, keyLetter: UInt8, ivLetter: UInt8,
                             encrypt: Bool) throws -> (SSHCTRCipher?, SSHGCMCipher?) {
                let key = derive(keyLetter, length: keyLength(algorithm))
                if algorithm.contains("gcm") {
                    return (nil, try SSHGCMCipher(key: key, iv: derive(ivLetter, length: 12)))
                }
                return (try SSHCTRCipher(
                    key: key, iv: derive(ivLetter, length: 16), encrypt: encrypt), nil)
            }
            let (newSendCipher, newSendGCM) = try makeCiphers(
                algorithm: negotiated.encryptionClientToServer,
                keyLetter: 0x43, ivLetter: 0x41, encrypt: true) // "C" / "A"
            let (newReceiveCipher, newReceiveGCM) = try makeCiphers(
                algorithm: negotiated.encryptionServerToClient,
                keyLetter: 0x44, ivLetter: 0x42, encrypt: false) // "D" / "B"
            let newSendMACKey = newSendGCM == nil
                ? derive(0x45, length: macKeyLength(negotiated.macClientToServer)) : nil // "E"
            let newReceiveMACKey = newReceiveGCM == nil
                ? derive(0x46, length: macKeyLength(negotiated.macServerToClient)) : nil // "F"

            // NEWKEYS:先发明文 NEWKEYS 再启用发送加密;
            // 收明文 NEWKEYS 后启用接收加密。strict-kex 下序号清零。
            var newKeys = SSHWriter()
            newKeys.byte(21) // SSH_MSG_NEWKEYS
            try await sendPacket(newKeys.data)
            sendLock.lock()
            sendCipher = newSendCipher
            sendGCM = newSendGCM
            sendMACKey = newSendMACKey
            sendMACAlgorithm = negotiated.macClientToServer
            if negotiated.strictKex { sendSequence = 0 }
            sendLock.unlock()
            _ = try await expectPacket(type: 21, stage: "NEWKEYS", deadline: deadline)
            receiveCipher = newReceiveCipher
            receiveGCM = newReceiveGCM
            receiveMACKey = newReceiveMACKey
            receiveMACAlgorithm = negotiated.macServerToClient
            if negotiated.strictKex { receiveSequence = 0 }
            log("[SSH] NEWKEYS 完成,加密通道已建立")

            stateLock.lock()
            if terminated {
                stateLock.unlock()
                throw SSHTunnelError.closed
            }
            state = .authenticating
            stateLock.unlock()
            startDispatchLoop()
            try await authenticate(username: trimmedUser, deadline: deadline)

            stateLock.lock()
            if terminated {
                stateLock.unlock()
                throw SSHTunnelError.closed
            }
            state = .ready
            stateLock.unlock()
            password = "" // 认证完成即清除内存中的密码副本
            log("[SSH] 认证成功,隧道就绪")
        } catch {
            password = ""
            log("[SSH] 连接失败:\(error.localizedDescription)")
            terminate(error: error, intentional: true)
            throw error
        }
    }

    private func remaining(_ deadline: Date, stage: String) throws -> TimeInterval {
        let value = deadline.timeIntervalSinceNow
        guard value > 0 else {
            throw SSHTunnelError.timeout("\(stage) 阶段超过总时限")
        }
        return value
    }

    private func readServerBanner(_ raw: SSHRawTransport, deadline: Date) async throws -> String {
        // 服务器可在 SSH banner 前发若干非 SSH 行(RFC 4253 §4.2)
        for _ in 0..<50 {
            var line = Data()
            while true {
                let byte = try await raw.receiveExact(
                    1, timeout: try remaining(deadline, stage: "banner"))
                if byte.first == 0x0A { break } // LF
                line.append(byte)
                guard line.count <= 1024 else {
                    throw SSHTunnelError.protocolError("服务器 banner 行过长")
                }
            }
            if line.last == 0x0D { line.removeLast() } // CR
            let text = String(decoding: line, as: UTF8.self)
            if text.hasPrefix("SSH-") {
                guard text.hasPrefix("SSH-2.0-") || text.hasPrefix("SSH-1.99-") else {
                    throw SSHTunnelError.protocolError(
                        "服务器 SSH 版本不支持:\(SSHTunnel.sanitized(text, limit: 60))")
                }
                return text
            }
            // 前置行内容不记日志,只计数跳过
        }
        throw SSHTunnelError.protocolError("服务器未发送 SSH banner")
    }

    private func fingerprintMatches(digest: Data) -> Bool {
        let expected = SSHTunnel.normalizeFingerprint(expectedFingerprint)
        let actualBase64 = digest.base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        if SSHTunnel.constantTimeEqual(expected, actualBase64) { return true }
        // 兼容十六进制形式(可带冒号)填写的同一摘要
        let hexCandidate = expected.replacingOccurrences(of: ":", with: "").lowercased()
        if hexCandidate.count == 64, hexCandidate.allSatisfy({ $0.isHexDigit }) {
            let actualHex = digest.map { String(format: "%02x", $0) }.joined()
            return SSHTunnel.constantTimeEqual(hexCandidate, actualHex)
        }
        return false
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = [UInt8](a.utf8)
        let bBytes = [UInt8](b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var difference: UInt8 = 0
        for index in aBytes.indices { difference |= aBytes[index] ^ bBytes[index] }
        return difference == 0
    }

    // MARK: KEXINIT 构建与协商

    private struct Negotiated {
        var keyExchange = ""
        var hostKey = ""
        var encryptionClientToServer = ""
        var encryptionServerToClient = ""
        var macClientToServer = ""
        var macServerToClient = ""
        var strictKex = false
    }

    private func buildKexInit() -> Data {
        var writer = SSHWriter()
        writer.byte(20) // SSH_MSG_KEXINIT
        writer.raw(Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        // strict-kex 伪算法宣告:服务器也宣告 strict-s 时才生效
        writer.nameList(SSHTunnel.keyExchangeAlgorithms + ["kex-strict-c-v00@openssh.com"])
        writer.nameList(SSHTunnel.hostKeyAlgorithms)
        writer.nameList(SSHTunnel.encryptionAlgorithms)
        writer.nameList(SSHTunnel.encryptionAlgorithms)
        writer.nameList(SSHTunnel.macAlgorithms)
        writer.nameList(SSHTunnel.macAlgorithms)
        writer.nameList(["none"])
        writer.nameList(["none"])
        writer.nameList([])
        writer.nameList([])
        writer.boolean(false) // first_kex_packet_follows
        writer.uint32(0) // reserved
        return writer.data
    }

    private func negotiate(serverKexInit: Data) throws -> Negotiated {
        var reader = SSHReader(data: serverKexInit)
        _ = try reader.byte()
        _ = try reader.raw(16) // cookie
        let serverKex = try reader.nameList()
        let serverHostKey = try reader.nameList()
        let serverEncryptionC2S = try reader.nameList()
        let serverEncryptionS2C = try reader.nameList()
        let serverMacC2S = try reader.nameList()
        let serverMacS2C = try reader.nameList()
        let serverCompressionC2S = try reader.nameList()
        let serverCompressionS2C = try reader.nameList()
        _ = try reader.nameList() // languages c2s
        _ = try reader.nameList() // languages s2c
        _ = try reader.boolean()
        _ = try reader.uint32()

        func choose(_ ours: [String], _ theirs: [String], stage: String) throws -> String {
            // RFC 4253:客户端列表中第一个也出现在服务器列表的算法
            for candidate in ours where theirs.contains(candidate) {
                return candidate
            }
            throw SSHTunnelError.unsupportedAlgorithm(
                "\(stage) 无共同算法(相机提供:\(SSHTunnel.sanitized(theirs.joined(separator: ","), limit: 4000)))")
        }

        // 相机宣告的完整算法列表全记日志,便于定位受限算法集
        log("[SSH] 相机算法 kex:\(SSHTunnel.sanitized(serverKex.joined(separator: ","), limit: 4000))")
        log("[SSH] 相机算法 主机密钥:\(SSHTunnel.sanitized(serverHostKey.joined(separator: ","), limit: 4000))")
        log("[SSH] 相机算法 加密上行:\(SSHTunnel.sanitized(serverEncryptionC2S.joined(separator: ","), limit: 4000))")
        log("[SSH] 相机算法 加密下行:\(SSHTunnel.sanitized(serverEncryptionS2C.joined(separator: ","), limit: 4000))")
        log("[SSH] 相机算法 MAC上行:\(SSHTunnel.sanitized(serverMacC2S.joined(separator: ","), limit: 4000))")
        log("[SSH] 相机算法 MAC下行:\(SSHTunnel.sanitized(serverMacS2C.joined(separator: ","), limit: 4000))")

        var result = Negotiated()
        result.keyExchange = try choose(
            SSHTunnel.keyExchangeAlgorithms, serverKex, stage: "密钥交换")
        result.hostKey = try choose(
            SSHTunnel.hostKeyAlgorithms, serverHostKey, stage: "主机密钥")
        result.encryptionClientToServer = try choose(
            SSHTunnel.encryptionAlgorithms, serverEncryptionC2S, stage: "加密(上行)")
        result.encryptionServerToClient = try choose(
            SSHTunnel.encryptionAlgorithms, serverEncryptionS2C, stage: "加密(下行)")
        // AEAD(GCM)方向不需要 MAC 协商
        result.macClientToServer = result.encryptionClientToServer.contains("gcm")
            ? "aes-gcm-aead"
            : try choose(SSHTunnel.macAlgorithms, serverMacC2S, stage: "MAC(上行)")
        result.macServerToClient = result.encryptionServerToClient.contains("gcm")
            ? "aes-gcm-aead"
            : try choose(SSHTunnel.macAlgorithms, serverMacS2C, stage: "MAC(下行)")
        _ = try choose(["none"], serverCompressionC2S, stage: "压缩(上行)")
        _ = try choose(["none"], serverCompressionS2C, stage: "压缩(下行)")
        result.strictKex = serverKex.contains("kex-strict-s-v00@openssh.com")
        return result
    }

    // MARK: 主机密钥签名验证

    private func verifyHostKeySignature(algorithm: String, hostKeyBlob: Data,
                                        signatureBlob: Data, exchangeHash: Data) throws {
        var keyReader = SSHReader(data: hostKeyBlob)
        let blobAlgorithm = try keyReader.string()
        var sigReader = SSHReader(data: signatureBlob)
        let sigAlgorithm = try sigReader.string()
        let signature = try sigReader.stringData()
        guard sigAlgorithm == algorithm else {
            throw SSHTunnelError.protocolError(
                "主机签名算法与协商不一致:\(SSHTunnel.sanitized(sigAlgorithm, limit: 60))")
        }

        switch algorithm {
        case "ssh-ed25519":
            guard blobAlgorithm == "ssh-ed25519" else {
                throw SSHTunnelError.protocolError("主机密钥 blob 算法不一致")
            }
            let publicKeyData = try keyReader.stringData()
            guard publicKeyData.count == 32, signature.count == 64 else {
                throw SSHTunnelError.protocolError("ed25519 主机密钥/签名长度异常")
            }
            let publicKey: Curve25519.Signing.PublicKey
            do {
                publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
            } catch {
                throw SSHTunnelError.protocolError("ed25519 主机公钥解析失败")
            }
            guard publicKey.isValidSignature(signature, for: exchangeHash) else {
                throw SSHTunnelError.hostKeySignatureInvalid
            }

        case "rsa-sha2-256", "rsa-sha2-512", "ssh-rsa":
            guard blobAlgorithm == "ssh-rsa" else {
                throw SSHTunnelError.protocolError("主机密钥 blob 算法不一致")
            }
            let exponent = try keyReader.stringData() // mpint e
            let modulus = try keyReader.stringData() // mpint n
            let der = SSHTunnel.rsaPublicKeyDER(modulus: modulus, exponent: exponent)
            var strippedModulus = [UInt8](modulus)
            while strippedModulus.first == 0 { strippedModulus.removeFirst() }
            guard let firstByte = strippedModulus.first else {
                throw SSHTunnelError.protocolError("RSA 主机模数为空")
            }
            let keyBits = (strippedModulus.count - 1) * 8 + (8 - firstByte.leadingZeroBitCount)
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
                kSecAttrKeySizeInBits as String: keyBits
            ]
            var createError: Unmanaged<CFError>?
            guard let secKey = SecKeyCreateWithData(
                der as CFData, attributes as CFDictionary, &createError) else {
                throw SSHTunnelError.protocolError("RSA 主机公钥解析失败")
            }
            let secAlgorithm: SecKeyAlgorithm
            switch algorithm {
            case "rsa-sha2-256":
                secAlgorithm = .rsaSignatureMessagePKCS1v15SHA256
            case "rsa-sha2-512":
                secAlgorithm = .rsaSignatureMessagePKCS1v15SHA512
            default: // ssh-rsa(SHA1,传统兜底)
                secAlgorithm = .rsaSignatureMessagePKCS1v15SHA1
            }
            var verifyError: Unmanaged<CFError>?
            let valid = SecKeyVerifySignature(
                secKey, secAlgorithm, exchangeHash as CFData,
                signature as CFData, &verifyError)
            guard valid else { throw SSHTunnelError.hostKeySignatureInvalid }

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard blobAlgorithm == algorithm else {
                throw SSHTunnelError.protocolError("主机密钥 blob 算法不一致")
            }
            let curve = try keyReader.string()
            let point = try keyReader.stringData()
            let expectedCurve = String(algorithm.dropFirst("ecdsa-sha2-".count))
            let componentSize = algorithm.hasSuffix("521") ? 66
                : (algorithm.hasSuffix("384") ? 48 : 32)
            guard curve == expectedCurve, point.count == 1 + 2 * componentSize,
                  point.first == 0x04 else {
                throw SSHTunnelError.protocolError("ECDSA 主机公钥格式异常")
            }
            // 签名 blob 内层:string r(mpint) + string s(mpint)
            var inner = SSHReader(data: signature)
            let r = try inner.stringData()
            let sValue = try inner.stringData()
            func fixedComponent(_ value: Data) throws -> Data {
                var bytes = [UInt8](value)
                while bytes.first == 0 { bytes.removeFirst() }
                guard bytes.count <= componentSize else {
                    throw SSHTunnelError.protocolError("ECDSA 签名分量过长")
                }
                return Data(repeating: 0, count: componentSize - bytes.count) + Data(bytes)
            }
            let rawSignature = try fixedComponent(r) + fixedComponent(sValue)
            let valid: Bool
            do {
                switch algorithm {
                case "ecdsa-sha2-nistp384":
                    let publicKey = try P384.Signing.PublicKey(x963Representation: point)
                    let ecdsaSignature = try P384.Signing.ECDSASignature(
                        rawRepresentation: rawSignature)
                    valid = publicKey.isValidSignature(ecdsaSignature, for: exchangeHash)
                case "ecdsa-sha2-nistp521":
                    let publicKey = try P521.Signing.PublicKey(x963Representation: point)
                    let ecdsaSignature = try P521.Signing.ECDSASignature(
                        rawRepresentation: rawSignature)
                    valid = publicKey.isValidSignature(ecdsaSignature, for: exchangeHash)
                default:
                    let publicKey = try P256.Signing.PublicKey(x963Representation: point)
                    let ecdsaSignature = try P256.Signing.ECDSASignature(
                        rawRepresentation: rawSignature)
                    valid = publicKey.isValidSignature(ecdsaSignature, for: exchangeHash)
                }
            } catch {
                throw SSHTunnelError.protocolError("ECDSA 主机公钥/签名解析失败")
            }
            guard valid else { throw SSHTunnelError.hostKeySignatureInvalid }

        default:
            throw SSHTunnelError.unsupportedAlgorithm("主机密钥算法 \(algorithm)")
        }
    }

    /// mpint 量值 → PKCS#1 RSAPublicKey DER(SEQUENCE { n, e }),
    /// 供 SecKeyCreateWithData 导入。
    private static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        func derLength(_ length: Int) -> [UInt8] {
            if length < 128 { return [UInt8(length)] }
            var bytes: [UInt8] = []
            var value = length
            while value > 0 {
                bytes.insert(UInt8(value & 0xFF), at: 0)
                value >>= 8
            }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func derInteger(_ magnitude: Data) -> Data {
            var bytes = [UInt8](magnitude)
            while bytes.first == 0 { bytes.removeFirst() }
            if bytes.isEmpty { bytes = [0] }
            if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
            var result = Data([0x02])
            result.append(contentsOf: derLength(bytes.count))
            result.append(contentsOf: bytes)
            return result
        }
        let body = derInteger(modulus) + derInteger(exponent)
        var result = Data([0x30])
        result.append(contentsOf: derLength(body.count))
        result.append(body)
        return result
    }

    // MARK: 包层(RFC 4253 §6:长度/填充/负载/MAC,序号参与 MAC)

    /// 发送一个 SSH 包。序号分配、加密与上线顺序在 sendLock 内原子完成,
    /// 多通道并发发送不会交错出乱序的密文流。
    func sendPacket(_ payload: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // 1.27 有界发送:15 秒未上线即终止隧道并抛超时。
            // 旧版 contentProcessed 不回调时握手/认证/通道发送
            // 全部无界挂起,是点连接后冻住的候选根因之一。
            let resumeLock = NSLock()
            var resumed = false
            func resumeOnce(_ result: Result<Void, Error>) {
                resumeLock.lock()
                defer { resumeLock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }
            sendLock.lock()
            stateLock.lock()
            let isTerminated = terminated
            let raw = transport
            stateLock.unlock()
            guard !isTerminated, let raw else {
                sendLock.unlock()
                resumeOnce(.failure(SSHTunnelError.closed))
                return
            }
            do {
                let wire = try buildPacketLocked(payload)
                raw.send(wire) { error in
                    if let error {
                        resumeOnce(.failure(error))
                    } else {
                        resumeOnce(.success(()))
                    }
                }
                sendLock.unlock()
            } catch {
                sendLock.unlock()
                resumeOnce(.failure(error))
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + 15) { [weak self] in
                resumeLock.lock()
                let alreadyResumed = resumed
                resumeLock.unlock()
                guard !alreadyResumed else { return }
                let error = SSHTunnelError.timeout("SSH 发送 15 秒未完成,隧道已终止")
                resumeOnce(.failure(error))
                self?.terminate(error: error, intentional: false)
            }
        }
    }

    /// 必须在 sendLock 内调用
    private func buildPacketLocked(_ payload: Data) throws -> Data {
        let encrypted = sendCipher != nil || sendGCM != nil
        let blockSize = encrypted ? 16 : 8
        var paddingLength = blockSize - ((4 + 1 + payload.count) % blockSize)
        if paddingLength < 4 { paddingLength += blockSize }
        let packetLength = 1 + payload.count + paddingLength

        var plain = SSHWriter()
        plain.uint32(UInt32(clamping: packetLength))
        plain.byte(UInt8(paddingLength))
        plain.raw(payload)
        plain.raw(Data((0..<paddingLength).map { _ in UInt8.random(in: 0...255) }))

        var wire: Data
        if let sendGCM {
            wire = try sendGCM.sealPacket(plain.data)
        } else if let sendCipher, let sendMACKey {
            if sendMACAlgorithm.contains("-etm@") {
                // Encrypt-then-MAC:长度明文,其余加密,MAC 覆盖
                // 序号 + 长度字段 + 密文
                let lengthField = Data(plain.data.prefix(4))
                let ciphertext = try sendCipher.process(Data(plain.data.dropFirst(4)))
                var macInput = SSHWriter()
                macInput.uint32(sendSequence)
                macInput.raw(lengthField)
                macInput.raw(ciphertext)
                wire = lengthField + ciphertext
                wire.append(SSHTunnel.hmac(
                    algorithm: sendMACAlgorithm, key: sendMACKey, data: macInput.data))
            } else {
                var macInput = SSHWriter()
                macInput.uint32(sendSequence)
                macInput.raw(plain.data)
                let mac = SSHTunnel.hmac(
                    algorithm: sendMACAlgorithm, key: sendMACKey, data: macInput.data)
                wire = try sendCipher.process(plain.data)
                wire.append(mac)
            }
        } else {
            wire = plain.data
        }
        sendSequence &+= 1
        return wire
    }

    private static func hmac(algorithm: String, key: Data, data: Data) -> Data {
        if algorithm.contains("sha2-512") {
            let code = HMAC<SHA512>.authenticationCode(
                for: data, using: SymmetricKey(data: key))
            return code.withUnsafeBytes { Data(Array($0)) }
        }
        if algorithm == "hmac-sha1" {
            let code = HMAC<Insecure.SHA1>.authenticationCode(
                for: data, using: SymmetricKey(data: key))
            return code.withUnsafeBytes { Data(Array($0)) }
        }
        let code = HMAC<SHA256>.authenticationCode(
            for: data, using: SymmetricKey(data: key))
        return code.withUnsafeBytes { Data(Array($0)) }
    }

    private static func macLength(_ algorithm: String) -> Int {
        if algorithm.contains("sha2-512") { return 64 }
        if algorithm == "hmac-sha1" { return 20 }
        return 32
    }

    /// 读取一个 SSH 包并返回负载。只允许单一读包路径调用
    /// (握手顺序读,之后由分发循环独占)。
    private func readPacket(timeout: TimeInterval?) async throws -> Data {
        stateLock.lock()
        let raw = transport
        stateLock.unlock()
        guard let raw else { throw SSHTunnelError.closed }

        let plain: Data
        if let receiveGCM {
            // GCM:长度明文,其余密文 + 16 字节 tag
            let header = try await raw.receiveExact(4, timeout: timeout)
            let length = try SSHTunnel.packetLength(from: header)
            let rest = try await raw.receiveExact(length + 16, timeout: timeout)
            plain = try receiveGCM.openPacket(
                lengthField: header,
                ciphertext: Data(rest.prefix(length)),
                tag: Data(rest.suffix(16)))
            receiveSequence &+= 1
        } else if let receiveCipher, let receiveMACKey {
            let macLen = SSHTunnel.macLength(receiveMACAlgorithm)
            if receiveMACAlgorithm.contains("-etm@") {
                // Encrypt-then-MAC:长度明文,先验 MAC 再解密
                let header = try await raw.receiveExact(4, timeout: timeout)
                let length = try SSHTunnel.packetLength(from: header)
                let rest = try await raw.receiveExact(length + macLen, timeout: timeout)
                let ciphertext = Data(rest.prefix(length))
                let receivedMAC = Data(rest.suffix(macLen))
                var macInput = SSHWriter()
                macInput.uint32(receiveSequence)
                macInput.raw(header)
                macInput.raw(ciphertext)
                let expectedMAC = SSHTunnel.hmac(
                    algorithm: receiveMACAlgorithm, key: receiveMACKey, data: macInput.data)
                receiveSequence &+= 1
                guard SSHTunnel.constantTimeEqualData(receivedMAC, expectedMAC) else {
                    throw SSHTunnelError.protocolError("SSH MAC 验证失败,连接不可信,已断开")
                }
                plain = header + (try receiveCipher.process(ciphertext))
            } else {
                // 加密后长度字段也在密文内:先解密首块拿到长度
                let firstBlock = try await raw.receiveExact(16, timeout: timeout)
                let firstPlain = try receiveCipher.process(firstBlock)
                let length = try SSHTunnel.packetLength(from: firstPlain)
                let totalPlain = 4 + length
                guard totalPlain >= 16 else {
                    throw SSHTunnelError.protocolError("SSH 包长度异常:\(length)")
                }
                let rest = try await raw.receiveExact(
                    totalPlain - 16 + macLen, timeout: timeout)
                let restPlain = try receiveCipher.process(Data(rest.prefix(totalPlain - 16)))
                plain = firstPlain + restPlain
                let receivedMAC = Data(rest.suffix(macLen))
                var macInput = SSHWriter()
                macInput.uint32(receiveSequence)
                macInput.raw(plain)
                let expectedMAC = SSHTunnel.hmac(
                    algorithm: receiveMACAlgorithm, key: receiveMACKey, data: macInput.data)
                receiveSequence &+= 1
                guard SSHTunnel.constantTimeEqualData(receivedMAC, expectedMAC) else {
                    throw SSHTunnelError.protocolError("SSH MAC 验证失败,连接不可信,已断开")
                }
            }
        } else {
            let header = try await raw.receiveExact(4, timeout: timeout)
            let length = try SSHTunnel.packetLength(from: header)
            let rest = try await raw.receiveExact(length, timeout: timeout)
            plain = header + rest
            receiveSequence &+= 1
        }

        let bytes = [UInt8](plain)
        guard bytes.count >= 6 else {
            throw SSHTunnelError.protocolError("SSH 包过短")
        }
        let paddingLength = Int(bytes[4])
        let payloadLength = bytes.count - 4 - 1 - paddingLength
        guard paddingLength >= 4, payloadLength >= 1 else {
            throw SSHTunnelError.protocolError("SSH 包填充长度异常:\(paddingLength)")
        }
        return Data(bytes[5..<(5 + payloadLength)])
    }

    private static func packetLength(from header: Data) throws -> Int {
        let bytes = [UInt8](header.prefix(4))
        guard bytes.count == 4 else {
            throw SSHTunnelError.protocolError("SSH 包头不完整")
        }
        let length = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16)
            | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard length >= 6, length <= 1_048_576 else {
            throw SSHTunnelError.protocolError("SSH 包长度异常:\(length)")
        }
        return length
    }

    private static func constantTimeEqualData(_ a: Data, _ b: Data) -> Bool {
        let aBytes = [UInt8](a)
        let bBytes = [UInt8](b)
        guard aBytes.count == bBytes.count else { return false }
        var difference: UInt8 = 0
        for index in aBytes.indices { difference |= aBytes[index] ^ bBytes[index] }
        return difference == 0
    }

    /// 握手阶段顺序等指定包;IGNORE/DEBUG/UNIMPLEMENTED 跳过,
    /// DISCONNECT 与其它类型直接报错。
    private func expectPacket(type expected: UInt8, stage: String,
                              deadline: Date) async throws -> Data {
        while true {
            let payload = try await readPacket(
                timeout: try remaining(deadline, stage: stage))
            guard let type = payload.first else {
                throw SSHTunnelError.protocolError("\(stage) 收到空包")
            }
            if type == expected { return payload }
            if strictKexActive {
                // strict-kex:握手期间任何多余消息都必须断开
                throw SSHTunnelError.protocolError(
                    "strict-kex 下 \(stage) 阶段收到多余消息类型 \(type),已断开")
            }
            switch type {
            case 1: // SSH_MSG_DISCONNECT
                throw SSHTunnelError.connectionFailed(
                    "相机在 \(stage) 阶段断开 SSH:\(disconnectDescription(payload))")
            case 2, 3: // IGNORE / UNIMPLEMENTED
                continue
            case 4: // DEBUG
                logDebugPacket(payload)
                continue
            default:
                throw SSHTunnelError.protocolError(
                    "\(stage) 阶段收到意外消息类型 \(type)")
            }
        }
    }

    private func disconnectDescription(_ payload: Data) -> String {
        var reader = SSHReader(data: payload)
        _ = try? reader.byte()
        let reason = (try? reader.uint32()) ?? 0
        let description = (try? reader.string()) ?? ""
        let cleaned = SSHTunnel.sanitized(description, limit: 120)
        return cleaned.isEmpty ? "原因码 \(reason)" : "\(cleaned)(原因码 \(reason))"
    }

    private func logDebugPacket(_ payload: Data) {
        var reader = SSHReader(data: payload)
        _ = try? reader.byte()
        _ = try? reader.boolean()
        if let message = try? reader.string(), !message.isEmpty {
            log("[SSH] 服务器 DEBUG:\(SSHTunnel.sanitized(message, limit: 160))")
        }
    }

    // MARK: 认证(password → keyboard-interactive 兜底)

    private func authenticate(username: String, deadline: Date) async throws {
        var service = SSHWriter()
        service.byte(5) // SSH_MSG_SERVICE_REQUEST
        service.string("ssh-userauth")
        try await sendPacket(service.data)
        let accept = try await waitAuthPacket(deadline: deadline, stage: "SERVICE_ACCEPT")
        guard accept.first == 6 else { // SSH_MSG_SERVICE_ACCEPT
            throw SSHTunnelError.protocolError(
                "等待 SERVICE_ACCEPT 收到消息类型 \(accept.first ?? 0)")
        }
        log("[SSH] 开始认证…")

        // 先用 none 方法探可用认证方式(RFC 4252 §5.2);若相机
        // 直接放行(无认证)也接受。探不到列表不阻断后续尝试。
        var availableMethods: [String] = []
        try await sendUserauthRequest(username: username, method: "none") { _ in }
        let noneReply = try await waitAuthFinal(deadline: deadline)
        if noneReply.first == 52 { // SSH_MSG_USERAUTH_SUCCESS
            log("[SSH] 相机未要求认证(none 方法直接通过)")
            return
        }
        if noneReply.first == 51 {
            availableMethods = parseAuthFailure(noneReply).methods
            if !availableMethods.isEmpty {
                log("[SSH] 相机可用认证方式:\(availableMethods.joined(separator: ","))")
            }
        }

        // password
        let currentPassword = password
        try await sendUserauthRequest(username: username, method: "password") { writer in
            writer.boolean(false) // 非改密请求
            writer.string(currentPassword)
        }
        let passwordReply = try await waitAuthFinal(deadline: deadline)
        if passwordReply.first == 52 {
            log("[SSH] password 认证通过")
            return
        }
        if passwordReply.first == 60 {
            // password 方法下的 60 = 改密要求,不代用户改密
            throw SSHTunnelError.authenticationFailed(
                "相机要求修改访问认证密码,请在相机菜单里处理后重试")
        }
        let passwordFailure = parseAuthFailure(passwordReply)
        if !passwordFailure.methods.isEmpty {
            availableMethods = passwordFailure.methods
        }
        log("[SSH] password 认证被拒\(passwordFailure.partial ? "(部分成功,仍需其它因子)" : ""),尝试 keyboard-interactive…")

        // keyboard-interactive 兜底(RFC 4256)
        try await sendUserauthRequest(username: username, method: "keyboard-interactive") { writer in
            writer.string("") // language tag
            writer.string("") // submethods
        }
        for _ in 0..<8 {
            let reply = try await waitAuthFinal(deadline: deadline)
            if reply.first == 52 {
                log("[SSH] keyboard-interactive 认证通过")
                return
            }
            if reply.first == 51 {
                let failure = parseAuthFailure(reply)
                if !failure.methods.isEmpty { availableMethods = failure.methods }
                throw SSHTunnelError.authenticationFailed(
                    "用户名/密码不正确,或相机不接受密码认证"
                    + (availableMethods.isEmpty
                        ? ""
                        : "(相机提供:\(availableMethods.joined(separator: ",")))"))
            }
            // 60 = INFO_REQUEST:逐个 prompt 作答,不回显的或
            // 含 password 字样的填密码,其余填空
            var reader = SSHReader(data: reply)
            _ = try reader.byte()
            _ = try reader.string() // name
            let instruction = try reader.string()
            _ = try reader.string() // language
            let promptCount = try reader.uint32()
            guard promptCount <= 16 else {
                throw SSHTunnelError.protocolError("keyboard-interactive prompt 数异常:\(promptCount)")
            }
            var prompts: [(text: String, echo: Bool)] = []
            for _ in 0..<promptCount {
                let text = try reader.string()
                let echo = try reader.boolean()
                prompts.append((text, echo))
            }
            if !instruction.isEmpty {
                log("[SSH] 相机认证提示:\(SSHTunnel.sanitized(instruction, limit: 160))")
            }
            log("[SSH] keyboard-interactive:\(promptCount) 个 prompt,作答中…")
            var response = SSHWriter()
            response.byte(61) // SSH_MSG_USERAUTH_INFO_RESPONSE
            response.uint32(UInt32(clamping: prompts.count))
            for prompt in prompts {
                let looksLikePassword = !prompt.echo
                    || prompt.text.lowercased().contains("password")
                    || prompt.text.lowercased().contains("passcode")
                response.string(looksLikePassword ? currentPassword : "")
            }
            try await sendPacket(response.data)
        }
        throw SSHTunnelError.authenticationFailed("keyboard-interactive 轮次过多")
    }

    private func sendUserauthRequest(username: String, method: String,
                                     extra: (inout SSHWriter) -> Void) async throws {
        var writer = SSHWriter()
        writer.byte(50) // SSH_MSG_USERAUTH_REQUEST
        writer.string(username)
        writer.string("ssh-connection")
        writer.string(method)
        extra(&writer)
        try await sendPacket(writer.data)
    }

    private func parseAuthFailure(_ payload: Data) -> (methods: [String], partial: Bool) {
        var reader = SSHReader(data: payload)
        _ = try? reader.byte()
        let methods = (try? reader.nameList()) ?? []
        let partial = (try? reader.boolean()) ?? false
        let cleaned = methods.map { SSHTunnel.sanitized($0, limit: 40) }
        return (cleaned, partial)
    }

    /// 等认证终局包(51 FAILURE / 52 SUCCESS / 60 挑战),
    /// BANNER(53)记日志后继续等。
    private func waitAuthFinal(deadline: Date) async throws -> Data {
        while true {
            let payload = try await waitAuthPacket(deadline: deadline, stage: "认证")
            switch payload.first {
            case 51, 52, 60:
                return payload
            case 53: // SSH_MSG_USERAUTH_BANNER
                var reader = SSHReader(data: payload)
                _ = try? reader.byte()
                if let message = try? reader.string(), !message.isEmpty {
                    log("[SSH] 相机认证 banner:\(SSHTunnel.sanitized(message, limit: 160))")
                }
                continue
            default:
                throw SSHTunnelError.protocolError(
                    "认证阶段收到意外消息类型 \(payload.first ?? 0)")
            }
        }
    }

    private func waitAuthPacket(deadline: Date, stage: String) async throws -> Data {
        let timeout = try remaining(deadline, stage: stage)
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw SSHTunnelError.closed }
                return try await self.waitAuthPacketInternal()
            }
            group.addTask { [weak self] in
                try await Task.sleep(for: .seconds(timeout))
                let error = SSHTunnelError.timeout("\(stage) 阶段超过总时限")
                self?.terminate(error: error, intentional: false)
                throw error
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw SSHTunnelError.closed }
            return result
        }
    }

    private func waitAuthPacketInternal() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            stateLock.lock()
            if !authInbox.isEmpty {
                let payload = authInbox.removeFirst()
                stateLock.unlock()
                cont.resume(returning: payload)
            } else if terminated {
                stateLock.unlock()
                cont.resume(throwing: SSHTunnelError.closed)
            } else if authWaiter != nil {
                stateLock.unlock()
                cont.resume(throwing: SSHTunnelError.protocolError("认证等待并发冲突"))
            } else {
                authWaiter = cont
                stateLock.unlock()
            }
        }
    }

    private func routeAuthPacket(_ payload: Data) {
        stateLock.lock()
        if state == .ready {
            stateLock.unlock()
            log("[SSH] 认证完成后收到多余认证消息类型 \(payload.first ?? 0),已忽略")
            return
        }
        if let waiter = authWaiter {
            authWaiter = nil
            stateLock.unlock()
            waiter.resume(returning: payload)
        } else if authInbox.count < 32 {
            authInbox.append(payload)
            stateLock.unlock()
        } else {
            stateLock.unlock()
            terminate(error: SSHTunnelError.protocolError("认证消息积压过多"),
                      intentional: false)
        }
    }

    // MARK: 分发循环(认证后独占读包)

    private func startDispatchLoop() {
        dispatchTask = Task { [weak self] in
            while true {
                guard let self else { return }
                do {
                    let payload = try await self.readPacket(timeout: nil)
                    self.dispatch(payload)
                    self.stateLock.lock()
                    let done = self.terminated
                    self.stateLock.unlock()
                    if done { return }
                } catch {
                    self.stateLock.lock()
                    let done = self.terminated
                    self.stateLock.unlock()
                    if !done {
                        self.terminate(error: error, intentional: false)
                    }
                    return
                }
            }
        }
    }

    private func dispatch(_ payload: Data) {
        guard let type = payload.first else { return }
        do {
            switch type {
            case 1: // DISCONNECT
                log("[SSH] 相机断开 SSH:\(disconnectDescription(payload))")
                terminate(error: SSHTunnelError.connectionFailed("相机主动断开 SSH"),
                          intentional: false)
            case 2: // IGNORE
                break
            case 3: // UNIMPLEMENTED
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let sequence = try reader.uint32()
                log("[SSH] 相机回 UNIMPLEMENTED(序号 \(sequence)),已忽略")
            case 4: // DEBUG
                logDebugPacket(payload)
            case 7: // EXT_INFO(未宣告 ext-info-c,收到也只忽略)
                log("[SSH] 收到 EXT_INFO,已忽略")
            case 20: // KEXINIT = 服务器发起 rekey:明确断开,不假装忽略
                log("[SSH] 相机发起 rekey,本版不支持,断开隧道")
                terminate(error: SSHTunnelError.rekeyUnsupported, intentional: false)
            case 21, 30, 31:
                terminate(error: SSHTunnelError.protocolError(
                    "加密通道建立后收到意外密钥交换消息类型 \(type)"),
                          intentional: false)
            case 6, 51, 52, 53, 60:
                routeAuthPacket(payload)
            case 80: // GLOBAL_REQUEST:一律拒绝(要回复才回 FAILURE)
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let name = try reader.string()
                let wantReply = try reader.boolean()
                log("[SSH] 忽略全局请求 \(SSHTunnel.sanitized(name, limit: 80))")
                if wantReply {
                    sendFireAndForget(byte: 82) // REQUEST_FAILURE
                }
            case 81, 82: // REQUEST_SUCCESS / FAILURE(我们不发全局请求)
                log("[SSH] 收到全局请求回复类型 \(type),已忽略")
            case 90: // CHANNEL_OPEN(服务器主动开通道:拒绝)
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let channelType = try reader.string()
                let sender = try reader.uint32()
                log("[SSH] 拒绝相机主动打开的通道(\(SSHTunnel.sanitized(channelType, limit: 60)))")
                var writer = SSHWriter()
                writer.byte(92) // CHANNEL_OPEN_FAILURE
                writer.uint32(sender)
                writer.uint32(1) // administratively prohibited
                writer.string("client only opens direct-tcpip")
                writer.string("")
                sendFireAndForget(writer.data)
            case 91: // CHANNEL_OPEN_CONFIRMATION
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let sender = try reader.uint32()
                let window = try reader.uint32()
                let maxPacket = try reader.uint32()
                handleChannelConfirmation(localID: recipient, remoteID: sender,
                                          window: window, maxPacket: maxPacket)
            case 92: // CHANNEL_OPEN_FAILURE
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let reason = try reader.uint32()
                let description = (try? reader.string()) ?? ""
                handleChannelOpenFailure(localID: recipient, reason: reason,
                                         description: description)
            case 93: // CHANNEL_WINDOW_ADJUST
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let additional = try reader.uint32()
                channel(localID: recipient)?.windowAdjust(additional)
            case 94: // CHANNEL_DATA
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let data = try reader.stringData()
                if let stream = channel(localID: recipient) {
                    if !stream.deliver(data) {
                        log("[SSH] 通道 \(recipient) 接收缓冲失控,断开隧道")
                        terminate(error: SSHTunnelError.protocolError(
                            "通道接收缓冲超过上限"), intentional: false)
                    }
                } else {
                    log("[SSH] 收到未知通道 \(recipient) 的数据 \(data.count) 字节,已丢弃")
                }
            case 95: // CHANNEL_EXTENDED_DATA:不混入 PTP 字节流
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let dataType = try reader.uint32()
                let data = try reader.stringData()
                log("[SSH] 通道 \(recipient) 扩展数据(type=\(dataType),\(data.count) 字节)已丢弃")
            case 96: // CHANNEL_EOF
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                channel(localID: recipient)?.remoteDidEOF()
            case 97: // CHANNEL_CLOSE
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                channel(localID: recipient)?.remoteDidClose()
            case 98: // CHANNEL_REQUEST:要回复则回 FAILURE
                var reader = SSHReader(data: payload)
                _ = try reader.byte()
                let recipient = try reader.uint32()
                let name = try reader.string()
                let wantReply = try reader.boolean()
                log("[SSH] 忽略通道 \(recipient) 请求 \(SSHTunnel.sanitized(name, limit: 80))")
                if wantReply, let remote = remoteChannelID(localID: recipient) {
                    var writer = SSHWriter()
                    writer.byte(100) // CHANNEL_FAILURE
                    writer.uint32(remote)
                    sendFireAndForget(writer.data)
                }
            case 99, 100: // CHANNEL_SUCCESS / FAILURE
                log("[SSH] 收到通道请求回复类型 \(type),已忽略")
            default:
                log("[SSH] 忽略未知消息类型 \(type)")
            }
        } catch {
            log("[SSH] 分发包解析失败:\(error.localizedDescription),断开隧道")
            terminate(error: SSHTunnelError.protocolError(
                "分发包解析失败:\(error.localizedDescription)"), intentional: false)
        }
    }

    private func sendFireAndForget(byte: UInt8) {
        var writer = SSHWriter()
        writer.byte(byte)
        sendFireAndForget(writer.data)
    }

    private func sendFireAndForget(_ payload: Data) {
        Task { [weak self] in
            try? await self?.sendPacket(payload)
        }
    }

    private func channel(localID: UInt32) -> SSHChannelStream? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return channels[localID]?.channel
    }

    // 通道号映射:本地 id → 相机 id(确认后写入,注销时删除)
    private var channelRemoteIDs: [UInt32: UInt32] = [:]

    private func remoteChannelID(localID: UInt32) -> UInt32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return channelRemoteIDs[localID]
    }

    func unregisterChannel(localID: UInt32) {
        stateLock.lock()
        channels.removeValue(forKey: localID)
        channelRemoteIDs.removeValue(forKey: localID)
        stateLock.unlock()
    }

    // MARK: direct-tcpip 通道打开

    /// 打开一条 direct-tcpip 通道到相机侧 host:port
    /// (PTP/IP 用默认 localhost:15740,命令/事件各一条)。
    /// 返回的流接口与 TCPConnection 一致。
    func openChannel(host: String = "localhost", port: UInt16 = 15740,
                     timeout: TimeInterval = 15) async throws -> SSHChannelStream {
        stateLock.lock()
        guard state == .ready, !terminated else {
            stateLock.unlock()
            throw SSHTunnelError.closed
        }
        let localID = nextLocalChannelID
        nextLocalChannelID &+= 1
        let channel = SSHChannelStream(
            localID: localID, tunnel: self,
            initialWindow: SSHTunnel.channelInitialWindow,
            maxPacketSize: SSHTunnel.channelMaxPacket)
        channels[localID] = SSHWeakChannel(channel)
        stateLock.unlock()

        log("[SSH] 打开通道 \(localID) → \(host):\(port)…")
        var writer = SSHWriter()
        writer.byte(90) // SSH_MSG_CHANNEL_OPEN
        writer.string("direct-tcpip")
        writer.uint32(localID)
        writer.uint32(UInt32(SSHTunnel.channelInitialWindow))
        writer.uint32(SSHTunnel.channelMaxPacket)
        writer.string(host)
        writer.uint32(UInt32(clamping: port))
        writer.string("127.0.0.1") // originator address
        writer.uint32(0) // originator port
        let openPayload = writer.data

        return try await withThrowingTaskGroup(of: SSHChannelStream.self) { group in
            // 显式强捕获 channel:隧道注册表是弱引用,确认包到达前
            // 必须保活,否则 ARC 可能提前释放导致确认时找不到通道
            group.addTask { [weak self, channel] in
                _ = channel
                guard let self else { throw SSHTunnelError.closed }
                return try await withCheckedThrowingContinuation {
                    (cont: CheckedContinuation<SSHChannelStream, Error>) in
                    self.stateLock.lock()
                    if self.terminated {
                        self.stateLock.unlock()
                        cont.resume(throwing: SSHTunnelError.closed)
                        return
                    }
                    // 先登记等待者再发请求,确认包不可能抢先丢失
                    self.pendingOpens[localID] = cont
                    self.stateLock.unlock()
                    Task { [weak self] in
                        guard let self else { return }
                        do {
                            try await self.sendPacket(openPayload)
                        } catch {
                            self.failPendingOpen(localID: localID, error: error)
                        }
                    }
                }
            }
            group.addTask { [weak self] in
                try await Task.sleep(for: .seconds(timeout))
                self?.timeoutPendingOpen(localID: localID)
                throw SSHTunnelError.timeout(
                    "打开通道 → \(host):\(port) 超过 \(Int(timeout)) 秒无回复")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw SSHTunnelError.closed
            }
            return result
        }
    }

    private func handleChannelConfirmation(localID: UInt32, remoteID: UInt32,
                                           window: UInt32, maxPacket: UInt32) {
        stateLock.lock()
        if abandonedOpens.remove(localID) != nil {
            // 已超时的打开请求迟到确认:立即关掉这条通道
            stateLock.unlock()
            log("[SSH] 通道 \(localID) 确认迟到(已超时放弃),发送 CLOSE")
            var writer = SSHWriter()
            writer.byte(97)
            writer.uint32(remoteID)
            sendFireAndForget(writer.data)
            return
        }
        let pending = pendingOpens.removeValue(forKey: localID)
        let channel = channels[localID]?.channel
        if channel != nil {
            channelRemoteIDs[localID] = remoteID
        }
        stateLock.unlock()

        guard let channel else {
            log("[SSH] 收到未知通道 \(localID) 的打开确认,发送 CLOSE")
            var writer = SSHWriter()
            writer.byte(97)
            writer.uint32(remoteID)
            sendFireAndForget(writer.data)
            pending?.resume(throwing: SSHTunnelError.closed)
            return
        }
        channel.confirm(remoteID: remoteID, window: window, maxPacket: maxPacket)
        log("[SSH] 通道 \(localID) 已打开(相机通道 \(remoteID),窗口 \(window),max packet \(maxPacket))")
        pending?.resume(returning: channel)
    }

    private func handleChannelOpenFailure(localID: UInt32, reason: UInt32,
                                          description: String) {
        stateLock.lock()
        if abandonedOpens.remove(localID) != nil {
            stateLock.unlock()
            return
        }
        let pending = pendingOpens.removeValue(forKey: localID)
        let channel = channels[localID]?.channel
        channels.removeValue(forKey: localID)
        channelRemoteIDs.removeValue(forKey: localID)
        stateLock.unlock()
        channel?.failOpen()
        let cleaned = SSHTunnel.sanitized(description, limit: 160)
        log("[SSH] 通道 \(localID) 打开被拒(原因码 \(reason)\(cleaned.isEmpty ? "" : ":\(cleaned)"))")
        pending?.resume(throwing: SSHTunnelError.channelOpenFailed(
            reason: reason, description: cleaned))
    }

    private func failPendingOpen(localID: UInt32, error: Error) {
        stateLock.lock()
        let pending = pendingOpens.removeValue(forKey: localID)
        let channel = channels[localID]?.channel
        channels.removeValue(forKey: localID)
        channelRemoteIDs.removeValue(forKey: localID)
        stateLock.unlock()
        channel?.failOpen()
        pending?.resume(throwing: error)
    }

    private func timeoutPendingOpen(localID: UInt32) {
        stateLock.lock()
        guard let pending = pendingOpens.removeValue(forKey: localID) else {
            stateLock.unlock()
            return // 确认/失败已先到,超时作废
        }
        let channel = channels[localID]?.channel
        channels.removeValue(forKey: localID)
        channelRemoteIDs.removeValue(forKey: localID)
        abandonedOpens.insert(localID)
        stateLock.unlock()
        channel?.failOpen()
        log("[SSH] 通道 \(localID) 打开超时,已放弃(迟到确认将自动关闭)")
        pending.resume(throwing: SSHTunnelError.timeout("打开通道超时"))
    }

    // MARK: 断开与终止

    /// 主动断开:不触发 onDisconnect,各通道也不回调。
    func disconnect() {
        stateLock.lock()
        let wasActive = state == .ready || state == .authenticating || state == .connecting
        stateLock.unlock()
        if wasActive { log("[SSH] 主动断开隧道") }
        terminate(error: SSHTunnelError.closed, intentional: true)
    }

    /// 先礼貌发送 DISCONNECT 再断开(尽力而为)。
    func close() async {
        stateLock.lock()
        let ready = state == .ready && !terminated
        stateLock.unlock()
        if ready {
            var writer = SSHWriter()
            writer.byte(1) // SSH_MSG_DISCONNECT
            writer.uint32(11) // by application
            writer.string("")
            writer.string("")
            try? await sendPacket(writer.data)
        }
        disconnect()
    }

    /// 镜像 TCPConnection.cancel(intentional:)。
    func cancel(intentional: Bool = true) {
        if intentional {
            disconnect()
        } else {
            terminate(error: SSHTunnelError.closed, intentional: false)
        }
    }

    private func handleTransportDisconnect() {
        terminate(error: SSHTunnelError.closed, intentional: false)
    }

    /// 终止隧道(幂等):失败所有等待者、通知通道;
    /// 仅「已就绪 + 非主动」时回调 onDisconnect 一次。
    private func terminate(error: Error, intentional: Bool) {
        stateLock.lock()
        if terminated {
            stateLock.unlock()
            return
        }
        terminated = true
        let wasReady = state == .ready
        state = .closed
        let raw = transport
        let task = dispatchTask
        dispatchTask = nil
        let openChannels = channels.values.compactMap { $0.channel }
        channels.removeAll()
        channelRemoteIDs.removeAll()
        let pending = pendingOpens
        pendingOpens.removeAll()
        abandonedOpens.removeAll()
        let waiter = authWaiter
        authWaiter = nil
        authInbox.removeAll()
        let shouldNotify = wasReady && !intentional && !disconnectNotified
        if shouldNotify {
            disconnectNotified = true
            if onDisconnect == nil { disconnectNotificationPending = true }
        }
        let callback = onDisconnect
        stateLock.unlock()

        if !intentional && wasReady {
            log("[SSH] 隧道意外断开:\(error.localizedDescription)")
        }
        task?.cancel()
        raw?.cancel(intentional: intentional)
        for channel in openChannels {
            channel.transportDidFail(intentional: intentional)
        }
        for continuation in pending.values {
            continuation.resume(throwing: error)
        }
        waiter?.resume(throwing: error)
        if shouldNotify { callback?() }
    }
}
