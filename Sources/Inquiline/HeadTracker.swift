import AVFoundation
import CoreMotion
import simd
import Vision

/// Where the player's head points, for a window's Head motion (GamepadBridge): AirPods' own
/// head tracking, which spatial audio uses, while they're in the ears; otherwise the Mac's
/// camera, with Vision finding the face's turn, tilt and nod in each picture, as opentrack's
/// face trackers do for flight simulators. Read here in Inquiline alone, as the controllers are
/// (SDLGamepads), so the Mac asks once, for Inquiline, and keeps the answer across updates;
/// the windows get each pose through the controllers' socket. Pictures never leave this
/// process and are never kept: each is looked at once and let go.
final class HeadTracker: NSObject, CMHeadphoneMotionManagerDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = HeadTracker()

    /// In radians. Roll: tilted toward the right shoulder. Pitch: looking up. Yaw: turned to the
    /// right, from wherever it was when tracking started.
    struct Pose {
        var roll: Float, pitch: Float, yaw: Float
        var fromAirPods: Bool
    }

    /// Called on the main thread with each pose, about 25 times a second from AirPods, 30 from the camera.
    var onPose: ((Pose) -> Void)?

    /// Whether a window wants the head, on the main thread: the camera and AirPods are read only then.
    var wanted = false {
        didSet {
            guard wanted != oldValue else { return }
            wanted ? start() : stop()
        }
    }

    private let headphones = CMHeadphoneMotionManager()
    /// Whether AirPods' poses are coming in; the camera is used only while they aren't.
    private var airPodsOn = false
    private let cameraQueue = DispatchQueue(label: "Inquiline.head.camera")
    private var camera: AVCaptureSession?
    private var cameraFor = 0
    private let faces: VNDetectFaceRectanglesRequest = {
        let request = VNDetectFaceRectanglesRequest()
        // Revision 3 gives the face's pitch too, and its yaw and roll in fine steps.
        request.revision = VNDetectFaceRectanglesRequestRevision3
        return request
    }()

    private override init() {
        super.init()
        headphones.delegate = self
    }

    private func start() {
        if headphones.isDeviceMotionAvailable {
            headphones.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion, self.wanted else { return }
                self.fromAirPods(motion)
            }
        }
        startCamera()
    }

    private func stop() {
        headphones.stopDeviceMotionUpdates()
        airPodsOn = false
        stopCamera()
    }

    // MARK: AirPods

    private func fromAirPods(_ motion: CMDeviceMotion) {
        if !airPodsOn {
            airPodsOn = true
            AppLog.write("Head tracking follows AirPods")
            stopCamera()
        }
        // AirPods' attitude: yaw grows turning left, as seen from above.
        let attitude = motion.attitude
        onPose?(Pose(roll: Float(attitude.roll), pitch: Float(attitude.pitch), yaw: -Float(attitude.yaw), fromAirPods: true))
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        DispatchQueue.main.async { [self] in
            guard airPodsOn else { return }
            airPodsOn = false
            guard wanted else { return }
            AppLog.write("AirPods are out; head tracking follows the camera")
            startCamera()
        }
    }

    // MARK: The camera

    private func startCamera() {
        guard camera == nil, !airPodsOn else { return }
        cameraFor += 1
        let turn = cameraFor
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [self] in
                    if granted, wanted, turn == cameraFor { startCamera() }
                }
            }
            return
        default:
            AppLog.write("Head tracking can't use the camera: it isn't allowed")
            return
        }
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device) else {
            AppLog.write("Head tracking has no camera to use")
            return
        }
        let session = AVCaptureSession()
        session.sessionPreset = .vga640x480
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: cameraQueue)
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        camera = session
        AppLog.write("Head tracking follows the camera")
        cameraQueue.async { session.startRunning() }
    }

    private func stopCamera() {
        cameraFor += 1
        guard let session = camera else { return }
        camera = nil
        cameraQueue.async { session.stopRunning() }
    }

    /// On the camera's queue: the largest face in the picture, the player's.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let picture = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let handler = VNImageRequestHandler(cvPixelBuffer: picture, orientation: .up)
        guard (try? handler.perform([faces])) != nil,
              let face = faces.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let roll = face.roll?.floatValue, let yaw = face.yaw?.floatValue, let pitch = face.pitch?.floatValue
        else { return }
        // The camera faces the player: a head tilted to its right shoulder turns the face the
        // picture's way round, and one turned to its right turns to the picture's left.
        let pose = Pose(roll: roll, pitch: pitch, yaw: -yaw, fromAirPods: false)
        DispatchQueue.main.async { [self] in
            guard camera != nil, wanted else { return }
            onPose?(pose)
        }
    }
}

/// The phone Android sees, moved by the head (GamepadBridge's Head): held up in front of the
/// face as a game is played, it turns, tilts and nods with the head, a few times as far, as
/// TrackIR and opentrack carry a head's small turns into a game while the eyes stay on the
/// screen. Turning the head turns the phone, so games that aim by the gyro look around with it,
/// and tilting it rolls the phone as a steering wheel. Where the head was when it started is
/// level; each pose is smoothed by the 1€ filter (Casiez, Roussel and Vogel, 2012), which
/// steadies a head held still and follows one that moves at once.
struct HeadPhone {
    private var center: (roll: Float, pitch: Float)?
    private var lastYaw: Float = 0
    private var yaw: Float = 0
    private var filters = [OneEuroFilter](repeating: OneEuroFilter(), count: 3)
    private var last: (pose: simd_float3x3, time: Double)?

    /// The head as it is now becomes level.
    mutating func recenter() { center = nil }

    /// Android's acceleration with gravity in m/s² and rotation in rad/s, in its axes, for a
    /// head pose seen at `time`; `gain` is how many times the head's turn the phone turns.
    mutating func motion(for head: HeadTracker.Pose, at time: Double, gain: Float) -> (acceleration: [Float], rotation: [Float]) {
        func wrapped(_ angle: Float) -> Float { atan2(sin(angle), cos(angle)) }
        if center == nil {
            center = (head.roll, head.pitch)
            lastYaw = head.yaw
            yaw = 0
            // AirPods are steady already; a camera's face moves a little in every picture.
            let still: Float = head.fromAirPods ? 2 : 0.8
            filters = [OneEuroFilter](repeating: OneEuroFilter(minCutoff: still, beta: 0.6), count: 3)
            last = nil
        }
        guard let center else { return ([0, 9.80665, 0], [0, 0, 0]) }
        // Yaw only turns the phone, so it counts from where it started, however far it goes.
        yaw += wrapped(head.yaw - lastYaw)
        lastYaw = head.yaw
        let roll = filters[0](wrapped(head.roll - center.roll), at: time)
        let pitch = filters[1](wrapped(head.pitch - center.pitch), at: time)
        let turn = filters[2](yaw, at: time)
        // A head never holds perfectly still: a degree and a half either way stays level.
        func beyondStill(_ angle: Float) -> Float {
            let still: Float = 1.5 * .pi / 180
            return angle > 0 ? max(angle - still, 0) : min(angle + still, 0)
        }
        let limit: Float = 80 * .pi / 180
        let r = min(max(beyondStill(roll) * gain, -limit), limit)
        let p = min(max(beyondStill(pitch) * gain, -limit), limit)
        let y = turn * gain
        // Android's axes: x to the screen's right, y up it, z out of it toward the player. Upright,
        // the phone turns about y with the head, nods about x, and rolls about z.
        let pose = Self.rotation(y: -y) * Self.rotation(x: p) * Self.rotation(z: -r)
        let up = pose.transpose * SIMD3<Float>(0, 1, 0) * 9.80665
        var spin = SIMD3<Float>(0, 0, 0)
        if let last, time > last.time {
            let seconds = Float(min(max(time - last.time, 0.005), 0.1))
            let step = last.pose.transpose * pose
            spin = SIMD3(step[1][2] - step[2][1], step[2][0] - step[0][2], step[0][1] - step[1][0]) / (2 * seconds)
        }
        last = (pose, time)
        return ([up.x, up.y, up.z], [spin.x, spin.y, spin.z])
    }

    private static func rotation(x a: Float) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, cos(a), sin(a)), SIMD3(0, -sin(a), cos(a))))
    }
    private static func rotation(y a: Float) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3(cos(a), 0, -sin(a)), SIMD3(0, 1, 0), SIMD3(sin(a), 0, cos(a))))
    }
    private static func rotation(z a: Float) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3(cos(a), sin(a), 0), SIMD3(-sin(a), cos(a), 0), SIMD3(0, 0, 1)))
    }
}

/// The 1€ filter (gery.casiez.net/1euro): a low-pass whose cutoff rises with the speed of what
/// it filters, so slow jitter is smoothed away and fast moves pass with little lag.
struct OneEuroFilter {
    var minCutoff: Float = 1
    var beta: Float = 0.6
    var derivativeCutoff: Float = 1
    private var value: Float?
    private var speed: Float = 0
    private var time: Double = 0

    init(minCutoff: Float = 1, beta: Float = 0.6) {
        self.minCutoff = minCutoff
        self.beta = beta
    }

    private static func alpha(_ seconds: Float, _ cutoff: Float) -> Float {
        let tau = 1 / (2 * .pi * cutoff)
        return 1 / (1 + tau / seconds)
    }

    mutating func callAsFunction(_ x: Float, at now: Double) -> Float {
        guard let before = value, now > time else {
            value = x
            time = now
            return x
        }
        let seconds = Float(min(now - time, 0.5))
        time = now
        speed += Self.alpha(seconds, derivativeCutoff) * ((x - before) / seconds - speed)
        let filtered = before + Self.alpha(seconds, minCutoff + beta * abs(speed)) * (x - before)
        value = filtered
        return filtered
    }
}
