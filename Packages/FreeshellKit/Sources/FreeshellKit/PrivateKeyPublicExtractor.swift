import Foundation

/// 私钥公钥提取：从 OpenSSH / PEM 私钥文本提取 OpenSSH 公钥行。
///
/// - OpenSSH 格式（openssh-key-v1）：公钥段未加密，带 passphrase 也能提取，
///   覆盖 ssh-ed25519 / ssh-rsa / ecdsa-sha2-nistp256/384/521。
/// - PEM PKCS#1（RSA PRIVATE KEY）/ PKCS#8（PRIVATE KEY）/ SEC1（EC PRIVATE KEY）：
///   最小 DER 解析提取 RSA 模数/指数与 EC 公钥点。
/// 仅提取公钥，不解密、不校验私钥完整性；认证可用性由 SSH 库决定。
public enum PrivateKeyPublicExtractor {
    /// 返回 OpenSSH 公钥行（"ssh-rsa AAAA..."），无法提取返回 nil。
    public static func publicKeyLine(fromPrivateKeyText text: String) -> String? {
        if let blob = openSSHPublicBlob(from: text) {
            return line(fromBlob: blob)
        }
        if let blob = pemPublicBlob(from: text) {
            return line(fromBlob: blob)
        }
        return nil
    }

    static func line(fromBlob blob: Data) -> String? {
        guard let algorithm = sshString(in: blob, at: 0) else { return nil }
        return "\(algorithm) \(blob.base64EncodedString())"
    }

    // MARK: - OpenSSH 格式

    static func openSSHPublicBlob(from text: String) -> Data? {
        guard text.contains("OPENSSH PRIVATE KEY"),
              let der = pemDER(from: text) else { return nil }
        let magic = Data("openssh-key-v1\0".utf8)
        guard der.starts(with: magic) else { return nil }
        var offset = magic.count
        // ciphername, kdfname, kdfoptions 三个 string
        for _ in 0..<3 {
            guard let length = readUInt32(der, at: offset) else { return nil }
            offset += 4 + Int(length)
            guard offset <= der.count else { return nil }
        }
        // uint32 nkeys
        guard let nkeys = readUInt32(der, at: offset), nkeys >= 1 else { return nil }
        offset += 4
        // string publickey blob
        guard let blobLength = readUInt32(der, at: offset) else { return nil }
        offset += 4
        guard offset + Int(blobLength) <= der.count else { return nil }
        return der.subdata(in: offset..<(offset + Int(blobLength)))
    }

    // MARK: - PEM DER

    static func pemDER(from text: String) -> Data? {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("-----") && !$0.contains(":") && !$0.isEmpty }
        return Data(base64Encoded: lines.joined())
    }

    static func pemPublicBlob(from text: String) -> Data? {
        guard let der = pemDER(from: text) else { return nil }
        if text.contains("RSA PRIVATE KEY") {
            return rsaBlob(fromPKCS1: der)
        }
        if text.contains("EC PRIVATE KEY") {
            return ecBlob(fromSEC1: der)
        }
        if text.contains("PRIVATE KEY") {
            // PKCS#8: SEQUENCE { version, algorithm SEQUENCE, OCTET STRING }
            guard let top = DERNode.parse(der), top.tag == 0x30,
                  top.children.count >= 3 else { return nil }
            let algorithmOID = top.children[1].children.first?.content
            let inner = top.children[2].content
            if algorithmOID == Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) {
                return rsaBlob(fromPKCS1: inner) // rsaEncryption
            }
            if algorithmOID == Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) {
                return ecBlob(fromSEC1: inner) // id-ecPublicKey
            }
        }
        return nil
    }

    /// PKCS#1 RSAPrivateKey: SEQUENCE { version, n, e, d, ... }
    static func rsaBlob(fromPKCS1 der: Data) -> Data? {
        guard let top = DERNode.parse(der), top.tag == 0x30,
              top.children.count >= 3 else { return nil }
        let modulus = top.children[1].content
        let exponent = top.children[2].content
        var blob = Data()
        appendSSHString(Data("ssh-rsa".utf8), to: &blob)
        appendSSHString(mpint(exponent), to: &blob)
        appendSSHString(mpint(modulus), to: &blob)
        return blob
    }

    /// SEC1 ECPrivateKey: SEQUENCE { version, privateKey OCTET,
    /// [0] parameters OID（可选）, [1] publicKey BIT STRING（可选） }
    static func ecBlob(fromSEC1 der: Data) -> Data? {
        guard let top = DERNode.parse(der), top.tag == 0x30 else { return nil }
        var curveOID: Data?
        var publicPoint: Data?
        for child in top.children {
            if child.tag == 0xA0, let oidNode = child.children.first {
                curveOID = oidNode.content
            }
            if child.tag == 0xA1, let bitString = child.children.first,
               bitString.content.count > 1 {
                // BIT STRING 首字节为未用位数
                publicPoint = bitString.content.dropFirst()
            }
        }
        guard let point = publicPoint else { return nil }
        let curve: String
        switch curveOID {
        case Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]):
            curve = "nistp256"
        case Data([0x2B, 0x81, 0x04, 0x00, 0x22]):
            curve = "nistp384"
        case Data([0x2B, 0x81, 0x04, 0x00, 0x23]):
            curve = "nistp521"
        default:
            // 按点长度推断（未压缩点 0x04 || X || Y）
            switch point.count {
            case 65: curve = "nistp256"
            case 97: curve = "nistp384"
            case 133: curve = "nistp521"
            default: return nil
            }
        }
        var blob = Data()
        appendSSHString(Data("ecdsa-sha2-\(curve)".utf8), to: &blob)
        appendSSHString(Data(curve.utf8), to: &blob)
        appendSSHString(point, to: &blob)
        return blob
    }

    // MARK: - 工具

    static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        return data[offset..<(offset + 4)].reduce(UInt32(0)) {
            ($0 << 8) | UInt32($1)
        }
    }

    static func sshString(in blob: Data, at offset: Int) -> String? {
        guard let length = readUInt32(blob, at: offset),
              offset + 4 + Int(length) <= blob.count else { return nil }
        return String(decoding: blob[(offset + 4)..<(offset + 4 + Int(length))],
                      as: UTF8.self)
    }

    static func appendSSHString(_ data: Data, to blob: inout Data) {
        var length = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &length) { blob.append(contentsOf: $0) }
        blob.append(data)
    }

    /// SSH mpint：去前导零（保留符号位需要的 0x00）。
    static func mpint(_ derInteger: Data) -> Data {
        var bytes = [UInt8](derInteger)
        while bytes.count > 1, bytes[0] == 0, bytes[1] & 0x80 == 0 {
            bytes.removeFirst()
        }
        return Data(bytes)
    }
}

/// 最小 DER 节点解析（仅供公钥提取）。
struct DERNode {
    var tag: UInt8
    var content: Data
    var children: [DERNode]

    static func parse(_ data: Data) -> DERNode? {
        var offset = 0
        return parseNode(data, offset: &offset)
    }

    private static func parseNode(_ data: Data, offset: inout Int) -> DERNode? {
        guard offset < data.count else { return nil }
        let tag = data[offset]
        offset += 1
        // 多字节 tag 不处理（私钥结构用不到）
        guard tag & 0x1F != 0x1F, offset < data.count else { return nil }
        var length = Int(data[offset])
        offset += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, offset + count <= data.count else { return nil }
            length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(data[offset])
                offset += 1
            }
        }
        guard offset + length <= data.count else { return nil }
        let content = data.subdata(in: offset..<(offset + length))
        offset += length
        var children: [DERNode] = []
        // constructed 类型（SEQUENCE/SET/上下文构造）递归解析子节点
        if tag & 0x20 != 0 {
            var childOffset = 0
            while childOffset < content.count {
                guard let child = parseNode(content, offset: &childOffset) else {
                    break
                }
                children.append(child)
            }
        }
        return DERNode(tag: tag, content: content, children: children)
    }
}
