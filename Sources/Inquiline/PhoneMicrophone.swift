import AudioToolbox
import Foundation

/// A phone's microphone as Android's, as a headset's becomes the phone's when it connects: while
/// the remote's microphone key is on, every app that records hears the phone, and the Mac's
/// microphone stays closed. The phone sends it as WebRTC sends a call's voice (Opus, with the
/// browser's echo cancellation); it's decoded here and handed to the engine (QEMU patch 0109).
final class PhoneMicrophone {
    static let shared = PhoneMicrophone()

    private let queue = DispatchQueue(label: "inquiline.phone-microphone")
    /// The phone whose microphone Android hears: the last one turned on.
    private var owner: String?
    private var decoder: AudioConverterRef?
    private var socket: Int32 = -1

    /// On, or off, for this phone. Another phone's microphone, if one was on, gives way.
    func turn(on: Bool, phone: String) {
        queue.async { [self] in
            if on {
                guard owner != phone else { return }
                owner = phone
                resetDecoder()
                send([UInt8(ascii: "O")])
                AppLog.write("Android hears the phone's microphone")
            } else {
                guard owner == phone else { return }
                owner = nil
                send([UInt8(ascii: "F")])
                AppLog.write("Android hears the Mac's microphone again")
            }
        }
    }

    /// One RTP packet of the phone's microphone track.
    func received(rtp packet: Data, phone: String) {
        queue.async { [self] in
            guard owner == phone, let opus = Self.payload(of: packet) else { return }
            decode(opus)
        }
    }

    /// The Opus packet an RTP packet carries (RFC 3550), past its header, contributors and
    /// extension, without padding.
    private static func payload(of packet: Data) -> Data? {
        let bytes = [UInt8](packet)
        guard bytes.count > 12, bytes[0] >> 6 == 2 else { return nil }
        // RTCP shares the port (payload types 72 to 76 here), and isn't sound.
        if (72...76).contains(bytes[1] & 0x7f) { return nil }
        var start = 12 + Int(bytes[0] & 0x0f) * 4
        if bytes[0] & 0x10 != 0 {
            guard bytes.count >= start + 4 else { return nil }
            start += 4 + (Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])) * 4
        }
        var end = bytes.count
        if bytes[0] & 0x20 != 0, let padding = bytes.last { end -= Int(padding) }
        guard start < end else { return nil }
        return Data(bytes[start..<end])
    }

    private func resetDecoder() {
        if let decoder { AudioConverterDispose(decoder) }
        decoder = nil
        var input = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                                mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
                                                mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                 mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        guard AudioConverterNew(&input, &output, &decoder) == noErr else {
            decoder = nil
            AppLog.write("The phone's microphone: the Mac's Opus decoder didn't start")
            return
        }
    }

    /// One Opus packet, as the decoder asks for it: once.
    private final class Packet {
        let bytes: UnsafeMutableRawBufferPointer
        var given = false
        let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        init(_ data: Data) {
            bytes = .allocate(byteCount: data.count, alignment: 1)
            bytes.copyBytes(from: data)
            description.initialize(to: AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                     mDataByteSize: UInt32(data.count)))
        }
        deinit {
            bytes.deallocate()
            description.deallocate()
        }
    }

    private func decode(_ opus: Data) {
        guard let decoder else { return }
        let packet = Packet(opus)
        // An Opus packet holds at most 120 ms.
        var frames: UInt32 = 5760
        var samples = [UInt8](repeating: 0, count: 1 + Int(frames) * 4)
        samples[0] = UInt8(ascii: "P")
        let status = samples.withUnsafeMutableBytes { out -> OSStatus in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: frames * 4, mData: out.baseAddress! + 1))
            return withExtendedLifetime(packet) {
                AudioConverterFillComplexBuffer(decoder, { _, count, data, descriptions, user in
                    let packet = Unmanaged<Packet>.fromOpaque(user!).takeUnretainedValue()
                    guard !packet.given else { count.pointee = 0; return 1 }
                    packet.given = true
                    data.pointee.mBuffers.mData = packet.bytes.baseAddress
                    data.pointee.mBuffers.mDataByteSize = UInt32(packet.bytes.count)
                    data.pointee.mBuffers.mNumberChannels = 1
                    descriptions?.pointee = packet.description
                    count.pointee = 1
                    return noErr
                }, Unmanaged.passUnretained(packet).toOpaque(), &frames, &list, nil)
            }
        }
        // 1: the packet is all decoded, as the supplier says when asked for another.
        guard status == noErr || status == 1, frames > 0 else { return }
        send(Array(samples[0..<(1 + Int(frames) * 4)]))
    }

    /// One datagram to the engine, which may not be running: then it's dropped, as a
    /// microphone's sound is when nothing records.
    private func send(_ bytes: [UInt8]) {
        if socket < 0 {
            socket = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
            guard socket >= 0 else { return }
            var size: Int32 = 1 << 16
            setsockopt(socket, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = AndroidRuntime.shared.phoneMicSocket.path
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(raw.count - 1))) }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        _ = bytes.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socket, buffer.baseAddress, buffer.count, 0, $0, length)
                }
            }
        }
    }
}
