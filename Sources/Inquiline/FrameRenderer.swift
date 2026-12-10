import Darwin
import Foundation
import Metal
import MetalFX
import QuartzCore

/// Draws an app's Android frames in its window as Android drew them: no video encoding.
/// For each frame Android reports, gfxstream in the VM process copies the frame's GPU
/// resource into memory this process shares with it (one GPU copy, see
/// inquiline_frame_server.cpp), and Metal draws it from there.
final class FrameRenderer {
    let layer = CAMetalLayer()

    private static let slots = 3
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// One permit per free slot, and which slots are free: a slot is reused once the GPU has
    /// drawn it or a newer frame took its place unshown, which isn't always the oldest.
    private let freeSlots = DispatchSemaphore(value: FrameRenderer.slots)
    private let slotLock = NSLock()
    private var freeList = Array(0..<FrameRenderer.slots)

    private var server: Int32 = -1
    private var memory: UnsafeMutableRawPointer?
    private var memorySize = 0
    private var buffer: MTLBuffer?
    private var width = 0
    private var height = 0
    private var slotSize = 0
    private var textures: [MTLTexture] = []

    /// When the window's size last changed. Frames are drawn at the window's size, scaled up
    /// with MetalFX, Apple's upscaler for Mac games, which keeps edges and text sharp.
    /// Main thread only, as the drawing is.
    private var windowChanged = Date.distantPast

    /// Frames show at the display's rhythm, as Moonlight shows a stream (its vt_metal.mm): the
    /// newest frame waits for the display's next refresh, a newer one takes its place unshown,
    /// and the display link draws it into its own drawable. Shown as they came, frames reached
    /// the screen at uneven times, and a game seemed to skip.
    private struct Frame {
        let slot: Int
        let texture: MTLTexture
        let composed: Double
    }
    private let pendingLock = NSLock()
    private var pending: Frame?
    private var link: CAMetalDisplayLink?
    private var linkDelegate: LinkDelegate?
    private var scaler: MTLFXSpatialScaler?
    private var scaled: MTLTexture?

    /// For screenshots and recordings (ScreenRecorder): the slot of the picture shown last,
    /// which stays in memory until Android's third picture after it, and the recording that
    /// takes each picture. Held while a slot's memory is written or read.
    private let captureLock = NSLock()
    private var lastSlot = -1
    private var recorder: ScreenRecorder?
    /// A phone showing the window (PhoneRemote's screen).
    private var screen: PhoneScreen?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaders, options: nil)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "frameVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "frameFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        // Readable, as macOS 26's glass (a popover's, a toolbar's) samples what is behind it: a
        // layer it can't read shows black or torn there, as App Settings opened over it.
        layer.framebufferOnly = false
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        // Frames show at the display's refresh, as a phone's screen shows them, without tearing.
        layer.displaySyncEnabled = true
        let delegate = LinkDelegate()
        delegate.renderer = self
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameLatency = 1
        link.delegate = delegate
        // The main run loop, as Moonlight's: the drawable's size changes only there too.
        link.add(to: .main, forMode: .common)
        self.link = link
        linkDelegate = delegate
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    private final class LinkDelegate: NSObject, CAMetalDisplayLinkDelegate {
        weak var renderer: FrameRenderer?
        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            renderer?.show(on: update.drawable)
        }
    }

    private func takeSlot() -> Int {
        freeSlots.wait()
        slotLock.lock()
        defer { slotLock.unlock() }
        return freeList.removeFirst()
    }

    private func giveBack(_ slot: Int) {
        slotLock.lock()
        freeList.append(slot)
        slotLock.unlock()
        freeSlots.signal()
    }

    deinit {
        if server >= 0 { close(server) }
        unmapMemory()
    }

    /// The Android display's size changed: a new display, or one turned. Called on the
    /// session's receive thread, as draw(resource:) is.
    func setSize(width: Int, height: Int) {
        guard width > 0, height > 0, width != self.width || height != self.height else { return }
        // A frame of the old size not shown yet won't be.
        pendingLock.lock()
        let old = pending
        pending = nil
        pendingLock.unlock()
        if let old { giveBack(old.slot) }
        // Memory the GPU may still be reading can't be replaced.
        for _ in 0..<Self.slots { freeSlots.wait() }
        defer { for _ in 0..<Self.slots { freeSlots.signal() } }
        captureLock.lock()
        defer { captureLock.unlock() }
        lastSlot = -1
        self.width = width
        self.height = height
        textures = []
        let page = Int(getpagesize())
        slotSize = (width * height * 4 + page - 1) / page * page
        if slotSize * Self.slots > memorySize { _ = shareMemory(size: slotSize * Self.slots) }
        guard let buffer else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        for slot in 0..<Self.slots {
            if let texture = buffer.makeTexture(descriptor: descriptor, offset: slot * slotSize, bytesPerRow: width * 4) {
                textures.append(texture)
            }
        }
    }

    let stats = FrameStats()

    /// Called on the session's receive thread for each frame. Returns once the frame is in
    /// this process's memory, so Android can have its buffer back.
    func draw(resource: UInt32, composed: Double) {
        stats.received()
        // The receive thread has no run loop to empty an autorelease pool, so each frame gets its
        // own, as Apple asks for nextDrawable() off the main thread: without it every drawable
        // stayed, with its Metal event, and after half an hour the Mac had none left for any app.
        autoreleasepool { drawFrame(resource: resource, composed: composed) }
    }

    private func drawFrame(resource: UInt32, composed: Double) {
        guard textures.count == Self.slots else { return }
        let slot = takeSlot()
        captureLock.lock()
        let copied = copy(resource: resource, offset: UInt64(slot * slotSize))
        let texture = textures.count == Self.slots ? textures[slot] : nil
        captureLock.unlock()
        guard copied, let texture else {
            giveBack(slot)
            return
        }
        pendingLock.lock()
        let old = pending
        pending = Frame(slot: slot, texture: texture, composed: composed)
        pendingLock.unlock()
        if let old { giveBack(old.slot) }
    }

    /// Called on the main thread at each refresh of the display: draws the newest frame, if a
    /// new one came, into the display link's drawable.
    private func show(on drawable: CAMetalDrawable) {
        pendingLock.lock()
        let next = pending
        pending = nil
        pendingLock.unlock()
        guard let frame = next else { return }
        guard let commands = queue.makeCommandBuffer() else {
            giveBack(frame.slot)
            return
        }
        captureLock.lock()
        lastSlot = frame.slot
        recorder?.record(frame.texture, in: commands)
        screen?.take(frame.texture, in: commands)
        captureLock.unlock()
        // Where the frame goes in the drawable, worked out from both sizes at each frame, as
        // Moonlight does: the frame's shape, as large as fits, in the middle.
        let target = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let fit = min(target.width / CGFloat(frame.texture.width), target.height / CGFloat(frame.texture.height))
        let size = CGSize(width: (CGFloat(frame.texture.width) * fit).rounded(), height: (CGFloat(frame.texture.height) * fit).rounded())
        var picture = frame.texture
        if let scaler = upscaler(for: frame.texture, to: size, fit: fit), let scaled {
            scaler.colorTexture = frame.texture
            scaler.outputTexture = scaled
            scaler.encode(commandBuffer: commands)
            picture = scaled
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setViewport(MTLViewport(originX: ((target.width - size.width) / 2).rounded(),
                                            originY: ((target.height - size.height) / 2).rounded(),
                                            width: size.width, height: size.height, znear: 0, zfar: 1))
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(picture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        // When the frame is actually on the screen, for keeping the sound with it (PictureSoundSync).
        let composed = frame.composed
        drawable.addPresentedHandler { [stats] shown in
            guard shown.presentedTime > 0 else { return }
            stats.presented(at: shown.presentedTime, composed: composed)
            PictureSoundSync.shared.framePresented(after: shown.presentedTime - composed)
        }
        commands.present(drawable)
        let slot = frame.slot
        commands.addCompletedHandler { [weak self] _ in self?.giveBack(slot) }
        commands.commit()
    }

    /// Called on the main thread when the window's size or screen changes: the drawable is
    /// the window's pixels, set only here, as Moonlight's is.
    func setWindowPixels(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1, size != layer.drawableSize else { return }
        layer.drawableSize = size
        windowChanged = Date()
    }

    /// The upscaler from the frame's size to `size`, made again when either changes. None when
    /// the frame is shown at its own size or smaller, where sampling it is enough.
    private func upscaler(for frame: MTLTexture, to size: CGSize, fit: CGFloat) -> MTLFXSpatialScaler? {
        let matches = scaler.map { $0.inputWidth == frame.width && $0.inputHeight == frame.height } ?? false
        // While the window is resized or goes in or out of full screen, its size changes each
        // frame; making a scaler for each flickered. The current one stays, and its picture is
        // sampled to the new size, until the size has held for a moment.
        if matches, Date().timeIntervalSince(windowChanged) < 0.3 { return scaler }
        guard fit > 1.05, size.width <= 8192, size.height <= 8192 else {
            scaler = nil
            scaled = nil
            return nil
        }
        if matches, let scaler, scaler.outputWidth == Int(size.width), scaler.outputHeight == Int(size.height) { return scaler }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = frame.width
        descriptor.inputHeight = frame.height
        descriptor.outputWidth = Int(size.width)
        descriptor.outputHeight = Int(size.height)
        descriptor.colorTextureFormat = .rgba8Unorm
        descriptor.outputTextureFormat = .rgba8Unorm
        // Android's pixels are sRGB-encoded, as a game's final image is.
        descriptor.colorProcessingMode = .perceptual
        guard let made = descriptor.makeSpatialScaler(device: device) else { return nil }
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: made.outputWidth,
                                                               height: made.outputHeight, mipmapped: false)
        texture.usage = made.outputTextureUsage.union(.shaderRead)
        texture.storageMode = .private
        scaled = device.makeTexture(descriptor: texture)
        guard scaled != nil else { scaler = nil; return nil }
        made.inputContentWidth = frame.width
        made.inputContentHeight = frame.height
        scaler = made
        return made
    }

    // MARK: - Screenshots and recordings

    /// The picture shown now, as Android drew it: its own pixels, not the window's.
    func picture() -> CGImage? {
        captureLock.lock()
        defer { captureLock.unlock() }
        guard lastSlot >= 0, let memory, width > 0, height > 0,
              let provider = CGDataProvider(data: Data(bytes: memory.advanced(by: lastSlot * slotSize),
                                                       count: width * height * 4) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The size of Android's picture now.
    var pictureSize: CGSize {
        captureLock.lock()
        defer { captureLock.unlock() }
        return CGSize(width: width, height: height)
    }

    /// Each picture from now goes to `recorder` too, starting with the one shown, as the screen
    /// may stay still a while; nil stops.
    func record(to recorder: ScreenRecorder?) {
        captureLock.lock()
        defer { captureLock.unlock() }
        self.recorder = recorder
        if let recorder, lastSlot >= 0, lastSlot < textures.count, let commands = queue.makeCommandBuffer() {
            recorder.record(textures[lastSlot], in: commands)
            commands.commit()
        }
    }

    /// Each picture from now goes to a phone too, starting with the one shown; nil stops.
    func mirror(to screen: PhoneScreen?) {
        captureLock.lock()
        defer { captureLock.unlock() }
        self.screen = screen
        if let screen, lastSlot >= 0, lastSlot < textures.count, let commands = queue.makeCommandBuffer() {
            screen.take(textures[lastSlot], in: commands)
            commands.commit()
        }
    }

    // MARK: - The VM's frame server

    /// Shared memory both processes map; the VM copies frames into it. The VM makes it, as
    /// Swift can't call shm_open with the arguments that create one.
    private func shareMemory(size: Int) -> Bool {
        unmapMemory()
        var request = Data([UInt8(ascii: "M")])
        withUnsafeBytes(of: UInt64(size).littleEndian) { request.append(contentsOf: $0) }
        guard ask(request) else { return false }
        var length: UInt16 = 0
        guard recv(server, &length, 2, MSG_WAITALL) == 2 else { return false }
        var nameBytes = [UInt8](repeating: 0, count: Int(UInt16(littleEndian: length)) + 1)
        guard recv(server, &nameBytes, nameBytes.count - 1, MSG_WAITALL) == nameBytes.count - 1 else { return false }
        // Opening an existing one takes no mode, so the variadic call is safe with two arguments.
        typealias Open = @convention(c) (UnsafePointer<CChar>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open") else { return false }
        let open = unsafeBitCast(symbol, to: Open.self)
        let fd = nameBytes.withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { open($0.baseAddress!, O_RDWR) } }
        nameBytes.withUnsafeBufferPointer { _ = $0.withMemoryRebound(to: CChar.self) { shm_unlink($0.baseAddress!) } }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let mapped = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), mapped != MAP_FAILED else { return false }
        memory = mapped
        memorySize = size
        buffer = device.makeBuffer(bytesNoCopy: mapped, length: size, options: .storageModeShared, deallocator: nil)
        return buffer != nil
    }

    private func unmapMemory() {
        buffer = nil
        textures = []
        if let memory { munmap(memory, memorySize) }
        memory = nil
        memorySize = 0
    }

    private func copy(resource: UInt32, offset: UInt64) -> Bool {
        var request = Data([UInt8(ascii: "C")])
        withUnsafeBytes(of: resource.littleEndian) { request.append(contentsOf: $0) }
        withUnsafeBytes(of: offset.littleEndian) { request.append(contentsOf: $0) }
        return ask(request)
    }

    /// Sends one request and waits for its status byte, connecting first if needed.
    private func ask(_ request: Data) -> Bool {
        if server < 0 { server = Self.connect(to: AndroidRuntime.shared.framesSocket.path) }
        guard server >= 0 else { return false }
        let sent = request.withUnsafeBytes { Darwin.send(server, $0.baseAddress!, $0.count, 0) }
        var status: UInt8 = 1
        guard sent == request.count, recv(server, &status, 1, MSG_WAITALL) == 1 else {
            close(server)
            server = -1
            return false
        }
        return status == 0
    }

    private static func connect(to path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// A triangle covering the drawable, sampling the frame; Android's top row comes first.
    static let shaders = """
    #include <metal_stdlib>
    using namespace metal;
    struct Varyings { float4 position [[position]]; float2 uv; };
    vertex Varyings frameVertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
    }
    fragment float4 frameFragment(Varyings in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
        constexpr sampler pixels(filter::linear);
        return frame.sample(pixels, in.uv);
    }
    """
}

/// How evenly frames reached the screen, for the minute log: how many came from Android and
/// how many were shown, how long each took from Android's compositor to the screen, and the
/// time between one shown and the next. A gap half again as long as the usual one is a hitch.
final class FrameStats {
    struct Minute {
        let received: Int
        let shown: Int
        let delay: (middle: Int, p95: Int, longest: Int)
        let gap: (middle: Double, p95: Double, longest: Double)
        let hitches: Int
    }

    private let lock = NSLock()
    private var receivedCount = 0
    private var delays: [Double] = []
    private var times: [Double] = []

    func received() {
        lock.lock(); receivedCount += 1; lock.unlock()
    }

    func presented(at time: Double, composed: Double) {
        lock.lock()
        delays.append(time - composed)
        times.append(time)
        lock.unlock()
    }

    func take() -> Minute? {
        lock.lock()
        let received = receivedCount, delays = delays.sorted(), times = times.sorted()
        receivedCount = 0; self.delays.removeAll(); self.times.removeAll()
        lock.unlock()
        guard delays.count > 10 else { return nil }
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 < 0.5 }.sorted()
        guard !gaps.isEmpty else { return nil }
        func at(_ list: [Double], _ share: Double) -> Double { list[min(list.count - 1, Int(Double(list.count) * share))] }
        let usual = at(gaps, 0.5)
        return Minute(received: received, shown: delays.count,
                      delay: (Int(at(delays, 0.5) * 1000), Int(at(delays, 0.95) * 1000), Int(delays.last! * 1000)),
                      gap: (at(gaps, 0.5) * 1000, at(gaps, 0.95) * 1000, gaps.last! * 1000),
                      hitches: gaps.filter { $0 > usual * 1.5 }.count)
    }
}
