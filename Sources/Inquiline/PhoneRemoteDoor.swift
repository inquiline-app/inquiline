import AppKit
import CDataChannel
import CryptoKit
import Network

/// The phone remote's door, in Inquiline itself, which runs as long as Android does. A phone
/// pairs once, from a window's QR code, and keeps the page on its home screen. The page asks
/// here which windows there are and which is in front, and works that one; when another window
/// comes to the front, the page follows it.
///
/// The page comes from Inquiline's remote server (Server/remote) over HTTPS, as browsers let
/// only such a page use the phone's microphone and motion. The phone and Inquiline meet there:
/// Inquiline waits in a room named by a hash of the pairing code, and a phone that opens the
/// page joins it, to set up one WebRTC connection; after that they talk directly, over the
/// local network. The connection has a channel for the door ("control") and one per window
/// the phone works ("win:<pid>"), which the door passes on to that window's own socket
/// (PhoneRemote), on the Mac's loopback.
///
/// The pairing code is random, 128 bits, kept in Inquiline's folder, which only the user can
/// read; a phone without it gets nothing.
final class PhoneRemoteDoor {
    static let shared = PhoneRemoteDoor()
    static let server = "inquiline-remote.together-signal-x7k2.workers.dev"

    fileprivate let queue = DispatchQueue(label: "inquiline.phone-remote-door")
    private var started = false
    private var room: URLSessionWebSocketTask?
    private var roomRetry = 1.0
    private var peers: [String: DoorPeer] = [:]
    private var lastState = ""
    private var lastFront: Int32?
    private var timer: DispatchSourceTimer?
    /// Inquiline's apps, as the Dock shows them: package and name, kept up to date by the app.
    private var apps: [(package: String, label: String)] = []
    /// Small icons for the phone, made once each.
    private var smallIcons: [String: Data] = [:]
    /// Opens an app on the Mac, as a click in the Dock does; called on the main queue.
    var onLaunch: ((String) -> Void)?
    fileprivate lazy var token: String = {
        let file = PhoneRemote.folder.appendingPathComponent("pairing")
        if let saved = try? String(contentsOf: file, encoding: .utf8), saved.count == 32 { return saved }
        let token = PhoneRemote.newToken()
        FileManager.default.createFile(atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        return token
    }()

    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            _ = token // made now, for the windows' QR codes
            joinRoom()
            // The windows come and go, and the one in front changes; the page hears of both.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.pushState() }
            timer.resume()
            self.timer = timer
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: nil) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let self, let pid = app?.processIdentifier else { return }
            self.queue.async {
                if self.windows().contains(where: { $0["pid"] as? Int == Int(pid) }) { self.lastFront = pid }
                self.pushState()
            }
        }
    }

    // MARK: - The meeting point

    /// Waits in the room for phones. When the server can't be reached (no internet), it tries
    /// again, a little later each time, as any app does that keeps a connection.
    private func joinRoom() {
        let hash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "wss://\(Self.server)/signal/\(hash)?role=mac") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        room = task
        task.resume()
        listen(task)
        ping(task)
    }

    /// A connection that dies without a word (Wi-Fi changing, the Mac asleep, the server
    /// restarting) never fails a receive, so the Mac would stay out of the room for good. As
    /// any app that keeps a connection, it pings now and then; the server answers pings
    /// without waking. No answer in time ends the connection and joins again.
    private func ping(_ task: URLSessionWebSocketTask) {
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.room === task else { return }
            var answered = false
            task.sendPing { error in
                self.queue.async {
                    answered = true
                    guard self.room === task else { return }
                    if error != nil { self.leaveRoom(task) } else { self.roomRetry = 1; self.ping(task) }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 10) {
                if !answered, self.room === task { self.leaveRoom(task) }
            }
        }
    }

    /// Ends this connection to the room and joins again, a little later each time it fails.
    private func leaveRoom(_ task: URLSessionWebSocketTask) {
        guard room === task else { return }
        room = nil
        task.cancel(with: .goingAway, reason: nil)
        AppLog.write("The phone remote lost its server; joining again in \(Int(roomRetry)) s")
        let wait = roomRetry
        roomRetry = min(roomRetry * 2, 60)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            if self?.room == nil { self?.joinRoom() }
        }
    }

    private func listen(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.room === task else { return }
                switch result {
                case .success(let message):
                    self.roomRetry = 1
                    if case .string(let text) = message, let data = text.data(using: .utf8),
                       let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.roomMessage(m)
                    }
                    self.listen(task)
                case .failure:
                    self.leaveRoom(task)
                }
            }
        }
    }

    fileprivate func sendToRoom(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message), let text = String(data: data, encoding: .utf8)
        else { return }
        room?.send(.string(text)) { _ in }
    }

    private func roomMessage(_ m: [String: Any]) {
        guard let from = m["from"] as? String else { return }
        switch m["t"] as? String {
        case "offer":
            guard let sdp = m["sdp"] as? String else { return }
            peers.removeValue(forKey: from)?.close()
            peers[from] = DoorPeer(offer: sdp, phone: from, door: self)
        case "candidate":
            guard let candidate = m["cand"] as? String else { return }
            peers[from]?.add(candidate: candidate, mid: m["mid"] as? String)
        case "bye":
            // Only the meeting point's socket: a connected phone keeps talking directly.
            break
        default:
            break
        }
    }

    /// On `queue`.
    fileprivate func peerLost(_ peer: DoorPeer) {
        guard peers[peer.phone] === peer else { return }
        peers[peer.phone] = nil
        peer.close()
    }

    // MARK: - The apps

    /// The apps the page lists behind its title, as the Dock shows them.
    func setApps(_ list: [(package: String, label: String)]) {
        queue.async { [self] in
            apps = list
            smallIcons = smallIcons.filter { entry in list.contains { $0.package == entry.key } }
        }
    }

    /// An app's icon at the size the phone shows it (Library keeps them at 1024 pixels).
    private func smallIcon(_ package: String) -> Data? {
        if let cached = smallIcons[package] { return cached }
        guard apps.contains(where: { $0.package == package }),
              let image = NSImage(contentsOf: AndroidRuntime.shared.home.appendingPathComponent("icons/\(package).png")),
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 180, pixelsHigh: 180, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: 180, height: 180))
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        smallIcons[package] = png
        return png
    }

    // MARK: - The windows

    /// The open windows that take a phone, from their files; files of windows gone are removed.
    fileprivate func windows() -> [[String: Any]] {
        let folder = PhoneRemote.folder
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = entry["pid"] as? Int else { return nil }
            guard kill(pid_t(pid), 0) == 0 else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return entry
        }.sorted { ($0["title"] as? String ?? "") < ($1["title"] as? String ?? "") }
    }

    /// On `queue`.
    fileprivate func pushState(force: Bool = false) {
        let trusted = peers.values.filter(\.trusted)
        guard !trusted.isEmpty else { return }
        // The phone needs a window's number and title only; its port and code stay here.
        let windows = windows()
        let pids = windows.compactMap { $0["pid"] as? Int }
        let front = Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        if pids.contains(front) { lastFront = pid_t(front) }
        let active = lastFront.map(Int.init).flatMap { pids.contains($0) ? $0 : nil } ?? pids.first
        let listed = windows.map { ["pid": $0["pid"] ?? 0, "title": $0["title"] ?? "", "token": "-"] }
        let state: [String: Any] = ["t": "state", "windows": listed, "active": active ?? 0]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys),
              let text = String(data: data, encoding: .utf8), force || text != lastState else { return }
        lastState = text
        trusted.forEach { $0.sendControl(text) }
    }

    /// A message on a phone's control channel, once the phone gave the pairing code. On `queue`.
    fileprivate func control(_ m: [String: Any], from peer: DoorPeer) {
        switch m["t"] as? String {
        case "apps":
            let list = apps.map { ["p": $0.package, "n": $0.label] }
            peer.sendControl(["t": "apps", "apps": list])
        case "icon":
            guard let package = m["p"] as? String, let png = smallIcon(package) else { return }
            peer.sendControl(["t": "icon", "p": package, "d": png.base64EncodedString()])
        case "launch":
            if let package = m["p"] as? String, apps.contains(where: { $0.package == package }) {
                DispatchQueue.main.async { self.onLaunch?(package) }
            }
        case "mic":
            PhoneMicrophone.shared.turn(on: m["on"] as? Bool == true, phone: peer.phone)
        default:
            break
        }
    }

    /// Where a window listens on the Mac, and its code, for a phone's channel to it.
    fileprivate func window(_ pid: Int) -> (port: UInt16, token: String)? {
        guard let entry = windows().first(where: { $0["pid"] as? Int == pid }),
              let port = entry["port"] as? Int, let token = entry["token"] as? String else { return nil }
        return (UInt16(clamping: port), token)
    }
}

/// One phone's WebRTC connection to the door (libdatachannel): it answers the phone's offer.
/// The phone and the Mac are on one network, so the Mac's own addresses are all it offers.
private final class DoorPeer {
    let phone: String
    private(set) var trusted = false
    private let pc: Int32
    private weak var door: PhoneRemoteDoor?
    private let queue: DispatchQueue
    private var controlChannel: Int32 = -1
    /// The phone's microphone, when its page sends it (PhoneMicrophone).
    private var micTrack: Int32 = -1
    /// Each window channel: its socket to the window on the Mac, and the window's code.
    private var windowLinks: [Int32: (connection: NWConnection, token: String)] = [:]
    private var pointer: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    init(offer: String, phone: String, door: PhoneRemoteDoor) {
        self.phone = phone
        self.door = door
        queue = DispatchQueue(label: "inquiline.phone-remote-door.peer")
        var config = rtcConfiguration()
        config.iceServersCount = 0
        config.disableAutoNegotiation = false
        pc = rtcCreatePeerConnection(&config)
        guard pc >= 0 else { return }
        rtcSetUserPointer(pc, pointer)
        rtcSetLocalDescriptionCallback(pc) { _, sdp, type, user in
            guard let user, let sdp, let type else { return }
            let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
            let message: [String: Any] = ["t": "answer", "sdp": String(cString: sdp), "type": String(cString: type), "to": peer.phone]
            peer.onDoor { $0.sendToRoom(message) }
        }
        rtcSetLocalCandidateCallback(pc) { _, candidate, mid, user in
            guard let user, let candidate else { return }
            let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
            let message: [String: Any] = ["t": "candidate", "cand": String(cString: candidate),
                                          "mid": mid.map { String(cString: $0) } ?? "0", "to": peer.phone]
            peer.onDoor { $0.sendToRoom(message) }
        }
        rtcSetStateChangeCallback(pc) { _, state, user in
            guard let user, state == RTC_FAILED || state == RTC_CLOSED || state == RTC_DISCONNECTED else { return }
            let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
            peer.onDoor { $0.peerLost(peer) }
        }
        rtcSetDataChannelCallback(pc) { _, channel, user in
            guard let user else { return }
            let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
            var label = [CChar](repeating: 0, count: 64)
            rtcGetDataChannelLabel(channel, &label, Int32(label.count))
            let name = String(cString: label)
            rtcSetUserPointer(channel, user)
            rtcSetMessageCallback(channel) { channel, message, size, user in
                guard let user, let message else { return }
                let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
                // A negative size is a string, ended by a zero.
                let data = size < 0 ? Data(String(cString: message).utf8) : Data(bytes: message, count: Int(size))
                peer.onDoor { _ in peer.received(data, on: channel) }
            }
            rtcSetClosedCallback(channel) { channel, user in
                guard let user else { return }
                let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
                peer.onDoor { _ in peer.channelClosed(channel) }
            }
            peer.onDoor { _ in peer.opened(channel, label: name) }
        }
        // The page offers its microphone from the start, silent until its key turns it on.
        rtcSetTrackCallback(pc) { _, track, user in
            guard let user else { return }
            let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
            rtcSetUserPointer(track, user)
            rtcChainRtcpReceivingSession(track)
            rtcSetMessageCallback(track) { _, message, size, user in
                guard let user, let message, size > 0 else { return }
                let peer = Unmanaged<DoorPeer>.fromOpaque(user).takeUnretainedValue()
                let packet = Data(bytes: message, count: Int(size))
                peer.onDoor { _ in
                    if peer.trusted { PhoneMicrophone.shared.received(rtp: packet, phone: peer.phone) }
                }
            }
            peer.onDoor { _ in peer.micTrack = track }
        }
        rtcSetRemoteDescription(pc, offer, "offer")
    }

    /// The door's work, on the door's queue.
    private func onDoor(_ work: @escaping (PhoneRemoteDoor) -> Void) {
        guard let door else { return }
        door.queue.async { work(door) }
    }

    func add(candidate: String, mid: String?) {
        guard pc >= 0 else { return }
        rtcAddRemoteCandidate(pc, candidate, mid ?? "0")
    }

    /// On the door's queue.
    private func opened(_ channel: Int32, label: String) {
        if label == "control" {
            controlChannel = channel
        } else if label.hasPrefix("win:"), trusted, let pid = Int(label.dropFirst(4)), let window = door?.window(pid) {
            link(channel, to: window.port, token: window.token)
        } else {
            rtcClose(channel)
        }
    }

    /// The window's channel, passed on to the window's socket on the Mac's loopback, both ways.
    private func link(_ channel: Int32, to port: UInt16, token: String) {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        guard let url = URL(string: "ws://127.0.0.1:\(port)/") else { return }
        let connection = NWConnection(to: .url(url), using: parameters)
        windowLinks[channel] = (connection, token)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self, let door = self.door else { return }
                door.queue.async {
                    if self.windowLinks.removeValue(forKey: channel) != nil { rtcClose(channel) }
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(from: connection, to: channel)
    }

    private func receive(from connection: NWConnection, to channel: Int32) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if error != nil { return connection.cancel() }
            if let data, !data.isEmpty {
                var bytes = [UInt8](data)
                bytes.append(0)
                bytes.withUnsafeBufferPointer { buffer in
                    buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                        _ = rtcSendMessage(channel, $0, -1)
                    }
                }
            }
            self.receive(from: connection, to: channel)
        }
    }

    /// On the door's queue.
    private func received(_ data: Data, on channel: Int32) {
        if channel == controlChannel {
            guard let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if !trusted {
                guard m["t"] as? String == "hello", m["token"] as? String == door?.token else {
                    door?.peerLost(self)
                    return
                }
                trusted = true
                door?.pushState(force: true)
            } else {
                door?.control(m, from: self)
            }
        } else if let (connection, token) = windowLinks[channel] {
            var message = data
            // The page names windows only by number; the window's own code is added here.
            if var m = try? JSONSerialization.jsonObject(with: data) as? [String: Any], m["t"] as? String == "hello" {
                m["token"] = token
                message = (try? JSONSerialization.data(withJSONObject: m)) ?? data
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "phone", metadata: [metadata])
            connection.send(content: message, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    /// On the door's queue.
    private func channelClosed(_ channel: Int32) {
        windowLinks.removeValue(forKey: channel)?.connection.cancel()
        if channel == controlChannel { door?.peerLost(self) }
    }

    /// On the door's queue.
    func sendControl(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message), let text = String(data: data, encoding: .utf8)
        else { return }
        sendControl(text)
    }

    func sendControl(_ text: String) {
        guard controlChannel >= 0 else { return }
        _ = rtcSendMessage(controlChannel, text, -1)
    }

    func close() {
        // No callback may reach this peer once it's gone.
        for channel in Array(windowLinks.keys) + [controlChannel, micTrack] where channel >= 0 { rtcSetUserPointer(channel, nil) }
        PhoneMicrophone.shared.turn(on: false, phone: phone)
        windowLinks.values.forEach { $0.connection.cancel() }
        windowLinks = [:]
        guard pc >= 0 else { return }
        rtcSetUserPointer(pc, nil)
        rtcDeletePeerConnection(pc)
    }
}
