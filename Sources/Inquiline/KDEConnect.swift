import CKDETLS
import Foundation
import Security

/// Android's notifications reach the Mac through KDE Connect, the open-source app that has
/// carried phones' notifications to computers for years: its unmodified Android app
/// (Vendor/kdeconnect.apk, GPL, from F-Droid) runs inside Android, and Inquiline is the computer
/// it is paired with, speaking its protocol (invent.kde.org/network/kdeconnect-meta, protocol.md).
/// The user never sees KDE Connect: Inquiline pairs them itself, as their trusted device, and
/// shows what arrives as the Mac's own notifications (NotificationBridge).
///
/// Inquiline reaches Android's KDE Connect over a Unix socket the engine forwards to its TCP
/// port 1716, as it does adb's. Whoever opens the TCP connection is the TLS server in KDE
/// Connect, so after the plain identity line the Mac answers the handshake as the server
/// (mbedTLS, which the app carries for the phone remote and which takes either side on any
/// socket), with a certificate whose common name is its device id. Android's certificate is
/// pinned: the one KDE Connect keeps in Android.
final class KDEConnect {
    static let shared = KDEConnect()

    static let package = "org.kde.kdeconnect_tp"
    private static let version = 13703
    private static let listener = "org.kde.kdeconnect.plugins.notifications.NotificationReceiver"
    private static let service = "org.kde.kdeconnect.BackgroundService"
    fileprivate static let label = "Inquiline KDE Connect"

    /// A packet from Android: its type and body.
    var received: ((String, [String: Any]) -> Void)?

    private let queue = DispatchQueue(label: "inquiline.kdeconnect")
    private var link: Link?
    private var connecting = false
    private var peers: (me: Identity, android: Android)?

    static let payloadPort = "inquiline.payloadPort"
    static let payloadSize = "inquiline.payloadSize"

    /// Fetches the payload a packet announced, as album art, on a background thread.
    func payload(of body: [String: Any], done: @escaping (Data?) -> Void) {
        guard let port = body[Self.payloadPort] as? Int, let size = body[Self.payloadSize] as? Int,
              size > 0, size < 16 << 20 else { return done(nil) }
        queue.async { [self] in
            guard let peers else { return done(nil) }
            DispatchQueue.global().async {
                done(try? Link.payload(port: port, size: size, me: peers.me, android: peers.android))
            }
        }
    }

    /// Called whenever Android is ready: connects once, and again when the connection ends
    /// while Android runs.
    func start() {
        queue.async { [self] in
            guard link == nil, !connecting else { return }
            connecting = true
            defer { connecting = false }
            do {
                let me = try Identity.load()
                let android = try prepareAndroid(trusting: me)
                let link = try Link.open(socket: AndroidRuntime.shared.kdeConnectSocket, me: me, android: android)
                self.link = link
                peers = (me, android)
                link.send("kdeconnect.notification.request", ["request": true])
                link.send(NowPlaying.request, ["requestPlayerList": true])
                Thread.detachNewThread { [self] in
                    link.read { type, body in self.received?(type, body) }
                    queue.async { [self] in
                        if self.link === link { self.link = nil }
                    }
                    DispatchQueue.main.async { NowPlaying.shared.clear() }
                    queue.asyncAfter(deadline: .now() + 3) { [self] in
                        if AndroidRuntime.shared.isRunning { start() }
                    }
                }
            } catch {
                AppLog.write("Notifications aren't available: \(error.localizedDescription)")
                queue.asyncAfter(deadline: .now() + 10) { [self] in
                    if AndroidRuntime.shared.isRunning { start() }
                }
            }
        }
    }

    /// Sends a packet to Android's KDE Connect, when connected.
    func send(_ type: String, _ body: [String: Any]) {
        queue.async { [self] in link?.send(type, body) }
    }

    // MARK: - Android's side

    fileprivate struct Android {
        let id: String
        let certificate: Data
    }

    /// Installs KDE Connect in Android when it isn't there, lets it read notifications and
    /// run in the background, and makes the Mac its trusted device: what pairing would store.
    private func prepareAndroid(trusting me: Identity) throws -> Android {
        let pkg = Self.package
        let installed = (try? AdbClient.shell("pm list packages --show-versioncode \(pkg)")) ?? ""
        let current = installed.split(separator: ":").last.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        if current < Self.version {
            guard let apk = Bundle.main.url(forResource: "kdeconnect", withExtension: "apk"),
                  let size = try apk.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { throw RuntimeError("KDE Connect is missing from the app bundle.") }
            let result = try AdbClient.exec("cmd package install -S \(size) -r", input: apk)
            guard result.contains("Success") else { throw RuntimeError("Could not add KDE Connect.") }
        }
        _ = try AdbClient.shell("cmd notification allow_listener \(pkg)/\(Self.listener); "
                                + "pm grant \(pkg) android.permission.POST_NOTIFICATIONS 2>/dev/null; "
                                + "su 0 dumpsys deviceidle whitelist +\(pkg) >/dev/null")
        let prefs = "/data/data/\(pkg)/shared_prefs"
        // Its own id and certificate, which it makes the first time it runs.
        var own = ""
        for _ in 0..<20 {
            own = (try? AdbClient.shell("su 0 cat \(prefs)/\(pkg)_preferences.xml 2>/dev/null")) ?? ""
            if own.contains("name=\"certificate\"") && own.contains("device_id_preference") { break }
            _ = try? AdbClient.shell("su 0 am start-foreground-service -n \(pkg)/\(Self.service) >/dev/null 2>&1")
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard let id = Self.xmlValue(own, "device_id_preference"),
              let certificate = Self.xmlValue(own, "certificate").flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) })
        else { throw RuntimeError("KDE Connect didn't start in Android.") }

        // The Mac as its trusted device, unless it already is, with this certificate.
        let mine = me.certificate.base64EncodedString()
        let stored = (try? AdbClient.shell("su 0 cat \(prefs)/\(me.id).xml \(prefs)/trusted_devices.xml 2>/dev/null")) ?? ""
        if !(stored.contains(mine) && stored.contains("name=\"\(me.id)\" value=\"true\"")) {
            let trusted = """
            <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
            <map>
                <boolean name="\(me.id)" value="true" />
            </map>
            """
            let device = """
            <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
            <map>
                <string name="certificate">\(mine)</string>
                <string name="deviceName">Mac</string>
                <string name="deviceType">desktop</string>
                <int name="protocolVersion" value="8" />
            </map>
            """
            let write = { (name: String, text: String) in
                "echo \(Data(text.utf8).base64EncodedString()) | base64 -d > \(prefs)/\(name); "
            }
            let script = "am force-stop \(pkg); mkdir -p \(prefs); "
                + write("trusted_devices.xml", trusted) + write("\(me.id).xml", device)
                + "u=$(stat -c %u /data/data/\(pkg)); chown $u:$u \(prefs) \(prefs)/*; chmod 660 \(prefs)/*; "
                + "restorecon -R \(prefs) 2>/dev/null; am start-foreground-service -n \(pkg)/\(Self.service) >/dev/null"
            _ = try AdbClient.shell("su 0 sh -c '\(script)'")
            AppLog.write("KDE Connect in Android now trusts this Mac")
        } else {
            _ = try? AdbClient.shell("su 0 am start-foreground-service -n \(pkg)/\(Self.service) >/dev/null 2>&1")
        }
        return Android(id: id, certificate: certificate)
    }

    /// A value in an Android SharedPreferences file, its XML escapes undone.
    private static func xmlValue(_ xml: String, _ name: String) -> String? {
        guard let start = xml.range(of: "name=\"\(name)\">"),
              let end = xml.range(of: "</string>", range: start.upperBound..<xml.endIndex) else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "&#10;", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - The Mac's identity

    /// The Mac as a KDE Connect device: an id, and an EC P-256 key with a self-signed certificate
    /// whose common name is the id, as KDE Connect makes its own. The key is kept in the login
    /// Keychain, the certificate beside Android's disk.
    struct Identity {
        let id: String
        let certificate: Data
        /// The key as SEC1 DER, which mbedTLS reads.
        let key: Data

        private static var file: URL { AndroidRuntime.shared.kdeConnectCertificate }
        private static let keyService = "Inquiline KDE Connect key"

        static func load() throws -> Identity {
            let der = try? Data(contentsOf: file)
            let id = der.flatMap(commonName)
            if let der, let id, let raw = storedKey(id), let key = sec1(raw) {
                return Identity(id: id, certificate: der, key: key)
            }
            // None yet, or its key is gone: a new key, under the same id if there is one, with
            // no older key left behind (also the Keychain key older versions kept).
            let stale: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: KDEConnect.label]
            while SecItemDelete(stale as CFDictionary) == errSecSuccess {}
            let old: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: keyService]
            while SecItemDelete(old as CFDictionary) == errSecSuccess {}
            let newID = id ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            var error: Unmanaged<CFError>?
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
            guard let signer = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
                  let raw = SecKeyCopyExternalRepresentation(signer, &error) as Data?,
                  let publicKey = SecKeyCopyPublicKey(signer),
                  let point = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
                  let made = Certificate.make(id: newID, publicKey: point, signer: signer),
                  let key = sec1(raw)
            else { throw RuntimeError("Could not make this Mac's notification certificate.") }
            let item: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: keyService, kSecAttrAccount: newID,
                kSecAttrLabel: KDEConnect.label, kSecValueData: raw,
            ]
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw RuntimeError("Could not keep this Mac's notification key.")
            }
            try made.write(to: file, options: .atomic)
            return Identity(id: newID, certificate: made, key: key)
        }

        /// The certificate's common name, if it's a KDE Connect device id.
        private static func commonName(_ der: Data) -> String? {
            guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
            var name: CFString?
            SecCertificateCopyCommonName(certificate, &name)
            guard let id = name as String?, id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil
            else { return nil }
            return id
        }

        /// The key for `id`: 04 || X || Y || D, as Security writes a P-256 private key.
        private static func storedKey(_ id: String) -> Data? {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: keyService, kSecAttrAccount: id,
                kSecReturnData: true,
            ]
            var found: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else { return nil }
            return found as? Data
        }

        /// Security's raw P-256 private key as SEC1 DER: version 1, D, the curve, the point.
        private static func sec1(_ raw: Data) -> Data? {
            guard raw.count == 97, raw.first == 4 else { return nil }
            let point = raw.prefix(65), secret = raw.suffix(32)
            var der = Data([0x30, 0x77, 0x02, 0x01, 0x01, 0x04, 0x20])
            der += secret
            der += Data([0xA0, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
            der += Data([0xA1, 0x44, 0x03, 0x42, 0x00])
            der += point
            return der
        }
    }

    // MARK: - The connection

    /// One TLS connection with Android's KDE Connect, newline-separated JSON packets.
    final class Link {
        private let tls: OpaquePointer

        private init(tls: OpaquePointer) {
            self.tls = tls
        }

        deinit {
            kde_tls_close(tls)
        }

        fileprivate static func open(socket path: URL, me: Identity, android: Android) throws -> Link {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw RuntimeError("No socket for notifications.") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
                close(fd)
                throw RuntimeError("The notifications socket's path is too long.")
            }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard connected == 0 else {
                close(fd)
                throw RuntimeError("Android's KDE Connect can't be reached.")
            }
            // Who we are and whom we want, in plain text, before TLS.
            let hello = packet("kdeconnect.identity", identity(me).merging([
                "targetDeviceId": android.id, "targetProtocolVersion": 8]) { $1 })
            guard writeAll(fd, hello) else {
                close(fd)
                throw RuntimeError("Android's KDE Connect closed the connection.")
            }
            let link = try secure(fd: fd, me: me, android: android, server: true)
            link.send("kdeconnect.identity", identity(me))
            return link
        }

        /// TLS on a connected socket, pinned to Android's certificate: as the server on the
        /// main connection, which Inquiline opens, and as the client on a payload's, which
        /// Android listens for (KDE Connect's LanLink). The socket is the link's from here.
        fileprivate static func secure(fd: Int32, me: Identity, android: Android, server: Bool) throws -> Link {
            var error = [CChar](repeating: 0, count: 256)
            let tls = me.certificate.withUnsafeBytes { mine in
                me.key.withUnsafeBytes { key in
                    android.certificate.withUnsafeBytes { peer in
                        kde_tls_open(fd, server ? 1 : 0,
                                     mine.bindMemory(to: UInt8.self).baseAddress, mine.count,
                                     key.bindMemory(to: UInt8.self).baseAddress, key.count,
                                     peer.bindMemory(to: UInt8.self).baseAddress, peer.count,
                                     &error, error.count)
                    }
                }
            }
            guard let tls else {
                throw RuntimeError("The notifications connection's TLS failed (\(String(cString: error))).")
            }
            return Link(tls: tls)
        }

        /// A packet's payload, as album art: Android listens on `port` until it's fetched,
        /// over adb's stream to Android's own address, as KDE Connect's own port stays inside.
        fileprivate static func payload(port: Int, size: Int, me: Identity, android: Android) throws -> Data {
            let fd = try AdbClient.open("tcp:\(port)")
            let link = try secure(fd: fd, me: me, android: android, server: false)
            return link.readAll(limit: size)
        }

        private func readAll(limit: Int) -> Data {
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while data.count < limit {
                let count = kde_tls_read(tls, &chunk, min(chunk.count, limit - data.count))
                guard count > 0 else { break }
                data.append(contentsOf: chunk[..<count])
            }
            return data
        }

        private static func identity(_ me: Identity) -> [String: Any] {
            [
                "deviceId": me.id, "deviceName": "Mac", "deviceType": "desktop", "protocolVersion": 8,
                "incomingCapabilities": ["kdeconnect.notification", NowPlaying.packet],
                "outgoingCapabilities": ["kdeconnect.notification.request", "kdeconnect.notification.reply",
                                         "kdeconnect.notification.action", NowPlaying.request],
            ]
        }

        private static func packet(_ type: String, _ body: [String: Any]) -> Data {
            let object: [String: Any] = ["id": 0, "type": type, "body": body]
            var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            data.append(10)
            return data
        }

        private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var done = 0
                while done < raw.count {
                    let sent = Darwin.write(fd, raw.baseAddress!.advanced(by: done), raw.count - done)
                    if sent <= 0 { return false }
                    done += sent
                }
                return true
            }
        }

        func send(_ type: String, _ body: [String: Any]) {
            let data = Self.packet(type, body)
            data.withUnsafeBytes { raw in
                _ = kde_tls_write(tls, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
            }
        }

        /// Reads packets until the connection ends; Android's identity, the first, is passed over.
        func read(_ handle: (String, [String: Any]) -> Void) {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = kde_tls_read(tls, &chunk, chunk.count)
                guard count > 0 else { return }
                buffer.append(contentsOf: chunk[..<count])
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer[buffer.startIndex..<end]
                    buffer.removeSubrange(buffer.startIndex...end)
                    guard let packet = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let type = packet["type"] as? String else { continue }
                    if type == "kdeconnect.identity" { continue }
                    var body = packet["body"] as? [String: Any] ?? [:]
                    // Where a payload waits, as album art, kept with the body.
                    if let port = (packet["payloadTransferInfo"] as? [String: Any])?["port"] as? Int {
                        body[KDEConnect.payloadPort] = port
                        body[KDEConnect.payloadSize] = packet["payloadSize"] as? Int ?? 0
                    }
                    handle(type, body)
                }
            }
        }
    }
}

/// A self-signed X.509 certificate for an EC P-256 key, signed with ECDSA and SHA-256: subject
/// and issuer "CN=<id>, OU=KDE Connect, O=KDE", valid from a year ago for ten years, as KDE
/// Connect makes its own. DER, built by hand, as Security makes no certificates.
private enum Certificate {
    static func make(id: String, publicKey point: Data, signer: SecKey) -> Data? {
        let name = sequence([
            set([sequence([oid([2, 5, 4, 3]), utf8(id)])]),
            set([sequence([oid([2, 5, 4, 11]), utf8("KDE Connect")])]),
            set([sequence([oid([2, 5, 4, 10]), utf8("KDE")])]),
        ])
        let ecdsaSHA256 = sequence([oid([1, 2, 840, 10045, 4, 3, 2])])
        let now = Date()
        let tbs = sequence([
            tagged(0, integer([2])),
            integer([1]),
            ecdsaSHA256,
            name,
            sequence([time(now.addingTimeInterval(-365 * 86400)), time(now.addingTimeInterval(10 * 365 * 86400))]),
            name,
            sequence([sequence([oid([1, 2, 840, 10045, 2, 1]), oid([1, 2, 840, 10045, 3, 1, 7])]), bitString(point)]),
        ])
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(signer, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) as Data?
        else { return nil }
        return sequence([tbs, ecdsaSHA256, bitString(signature)])
    }

    private static func element(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let count = content.count
        if count < 0x80 {
            out.append(UInt8(count))
        } else {
            var length = [UInt8]()
            var n = count
            while n > 0 {
                length.insert(UInt8(n & 0xff), at: 0)
                n >>= 8
            }
            out.append(0x80 | UInt8(length.count))
            out.append(contentsOf: length)
        }
        out.append(content)
        return out
    }

    private static func sequence(_ items: [Data]) -> Data { element(0x30, items.reduce(Data(), +)) }
    private static func set(_ items: [Data]) -> Data { element(0x31, items.reduce(Data(), +)) }
    private static func tagged(_ number: UInt8, _ content: Data) -> Data { element(0xa0 | number, content) }
    private static func integer(_ bytes: [UInt8]) -> Data { element(0x02, Data(bytes)) }
    private static func utf8(_ text: String) -> Data { element(0x0c, Data(text.utf8)) }
    private static func bitString(_ bytes: Data) -> Data { element(0x03, Data([0]) + bytes) }

    private static func oid(_ parts: [UInt]) -> Data {
        var bytes = [UInt8(parts[0] * 40 + parts[1])]
        for part in parts.dropFirst(2) {
            var chunk = [UInt8(part & 0x7f)]
            var n = part >> 7
            while n > 0 {
                chunk.insert(UInt8(0x80 | (n & 0x7f)), at: 0)
                n >>= 7
            }
            bytes += chunk
        }
        return element(0x06, Data(bytes))
    }

    private static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return element(0x17, Data(formatter.string(from: date).utf8))
    }
}
