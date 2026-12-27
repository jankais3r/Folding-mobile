import Foundation
import Security
import CryptoKit

/// The client's 4096-bit RSA key pair (like fah-client-bastet's), made on the device. It is what makes
/// the device a machine of its own for Folding@home: F@H ID = URL-safe base64 of SHA-256 over the modulus.
///
/// There are two identities, because a client reports one OS and CPU type in every request
/// and the GPU cores only exist for Windows/Linux x86-64:
///   shared (CPU): macOS arm64, for the a8/a9 CPU cores
///   gpu:          Windows x86-64 with an Intel Arc Pro B50, for the OpenMM GPU cores
/// Both send the same user, team and passkey; to Folding@home they are two machines.
final class Identity {
    static let shared = Identity(file: "client-key.der", label: "client")
    static let gpu = Identity(file: "client-key-gpu.der", label: "GPU client")

    let file: String
    let label: String
    init(file: String, label: String) { self.file = file; self.label = label }

    /// The key exists already (the GPU key is only made on the first GPU request)
    var exists: Bool { key != nil || FileManager.default.fileExists(atPath: keyURL.path) }

    private(set) var key: SecKey?
    private let lock = NSLock()
    private(set) var publicPEM = ""
    private(set) var modulus = Data()
    private(set) var error: String?

    private var keyURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(file)
    }

    /// URL-safe base64 without padding (as shown in the desktop client)
    var fahID: String {
        guard !modulus.isEmpty else { return "" }
        return Data(SHA256.hash(data: modulus)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    /// Standard base64 (sent in assignment requests)
    var requestID: String { Data(SHA256.hash(data: modulus)).base64EncodedString() }

    func load() {
        if key != nil { return }
        lock.lock(); defer { lock.unlock() }
        if key != nil { return }
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        if let der = try? Data(contentsOf: keyURL) {
            var err: Unmanaged<CFError>?
            if let k = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &err) { key = k }
            else { logE("id", "stored key unreadable: \(err?.takeRetainedValue().localizedDescription ?? "?")") }
        }
        if key == nil {
            logI("id", "generating a new 4096-bit RSA \(label) key (takes a few seconds)")
            var err: Unmanaged<CFError>?
            let gen: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 4096]
            guard let k = SecKeyCreateRandomKey(gen as CFDictionary, &err),
                  let der = SecKeyCopyExternalRepresentation(k, &err) as Data? else {
                error = "key generation failed: \(err?.takeRetainedValue().localizedDescription ?? "?")"
                logE("id", error!)
                return
            }
            try? der.write(to: keyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            key = k
        }
        guard let k = key, let pub = SecKeyCopyPublicKey(k),
              let pkcs1 = SecKeyCopyExternalRepresentation(pub, nil) as Data? else { error = "no public key"; return }
        modulus = ASN1.rsaModulus(pkcs1) ?? Data()
        let spki = ASN1.spki(rsaPublicKey: pkcs1)
        let b64 = spki.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        publicPEM = "-----BEGIN PUBLIC KEY-----\n\(b64)\n-----END PUBLIC KEY-----\n"
        logI("id", "\(label) F@H ID \(fahID)")
    }

    /// RSA PKCS#1 v1.5 signature over SHA-256(data) (cbang KeyPair::signSHA256)
    func sign(_ data: Data) throws -> Data {
        load()
        guard let k = key else { throw NSError(domain: "Identity", code: 1, userInfo: [NSLocalizedDescriptionKey: error ?? "no key"]) }
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(k, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &err) as Data? else {
            throw err!.takeRetainedValue() as Error
        }
        return sig
    }
    func sign(_ s: String) throws -> Data { try sign(Data(s.utf8)) }
}

enum ASN1 {
    static func len(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var b: [UInt8] = []; var v = n
        while v > 0 { b.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(b.count)] + b)
    }
    static func tlv(_ tag: UInt8, _ body: Data) -> Data { Data([tag]) + len(body.count) + body }

    /// SubjectPublicKeyInfo wrapping a PKCS#1 RSAPublicKey
    static func spki(rsaPublicKey: Data) -> Data {
        let algo = tlv(0x30, Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]))
        let bits = tlv(0x03, Data([0x00]) + rsaPublicKey)
        return tlv(0x30, algo + bits)
    }

    /// n from RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }, minimal bytes
    static func rsaModulus(_ d: Data) -> Data? {
        let b = [UInt8](d); var i = 0
        func readLen() -> Int? {
            guard i < b.count else { return nil }
            let f = Int(b[i]); i += 1
            if f < 0x80 { return f }
            let n = f & 0x7f; var v = 0
            for _ in 0..<n { guard i < b.count else { return nil }; v = v << 8 | Int(b[i]); i += 1 }
            return v
        }
        guard i < b.count, b[i] == 0x30 else { return nil }
        i += 1; _ = readLen()
        guard i < b.count, b[i] == 0x02 else { return nil }
        i += 1
        guard let l = readLen(), i + l <= b.count else { return nil }
        var n = Array(b[i..<i + l])
        while n.count > 1 && n[0] == 0 { n.removeFirst() }
        return Data(n)
    }
}

/// User, team and passkey (Login screen).
struct Account: Codable, Equatable {
    var user = ""
    var team = 0
    var passkey = ""
    var cause = "any"

    var isSet: Bool { !user.isEmpty }
    var passkeyValid: Bool { passkey.isEmpty || (passkey.count == 32 && passkey.allSatisfy { $0.isHexDigit }) }

    static func load() -> Account {
        if let d = UserDefaults.standard.data(forKey: "account"), let a = try? JSONDecoder().decode(Account.self, from: d) { return a }
        return Account()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "account") }
}
