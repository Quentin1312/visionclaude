import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK 1.1.0: a DeviceSession owns the lifecycle; a Camera (with its
    // Stream) is added to it as a capability once the session has started.
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var deviceSelector: AutoDeviceSelector?
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        switch wearables.registrationState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        if case .registered = Wearables.shared.registrationState {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Creating device session...")

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability (now yields a DeviceIdentifier?)
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                if device != nil {
                    self.glassesName = "Ray-Ban Meta"
                    print("[RayBan] Device active")
                } else {
                    self.glassesName = "No Device"
                    print("[RayBan] No active device")
                }
            }
        }

        // Create the device session
        let session: DeviceSession
        do {
            session = try wearables.createSession(deviceSelector: selector)
        } catch {
            let msg = (error as? DeviceSessionError).map(formatSessionError)
                ?? "Glasses session error: \(error.localizedDescription)"
            print("[RayBan] createSession failed: \(msg)")
            connectionStatus = .error(msg)
            return
        }
        self.deviceSession = session

        // Session lifecycle → add the camera once the session is started
        sessionStateToken = session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Session state: \(state)")
                switch state {
                case .started:
                    self.addCameraAndStream(session: session)
                case .stopped, .idle:
                    self.isRunning = false
                default:
                    break
                }
            }
        }

        // Session-level errors (update required, dwa unavailable, SDK too old, …)
        sessionErrorToken = session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.formatSessionError(error)
                print("[RayBan] Session error: \(msg)")
                self.connectionStatus = .error(msg)
            }
        }

        // Request camera permission, then start the session.
        Task {
            do {
                print("[RayBan] Checking camera permission...")
                let status = try await wearables.checkPermissionStatus(.camera)
                print("[RayBan] Camera permission status: \(status)")
                if status != .granted {
                    print("[RayBan] Requesting camera permission (will open Meta AI)...")
                    let result = try await wearables.requestPermission(.camera)
                    print("[RayBan] Permission result: \(result)")
                    if result != .granted {
                        self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                        return
                    }
                }
            } catch {
                // Developer Mode may bypass permissions — try starting anyway.
                print("[RayBan] Permission error: \(error) — attempting start anyway")
            }

            do {
                try session.start()
                print("[RayBan] session.start() ok, state: \(session.state)")
            } catch {
                let msg = (error as? DeviceSessionError).map(self.formatSessionError)
                    ?? "Glasses session error: \(error.localizedDescription)"
                print("[RayBan] session.start() failed: \(msg)")
                self.connectionStatus = .error(msg)
            }
        }
    }

    /// Add the camera capability to a started session and begin streaming.
    private func addCameraAndStream(session: DeviceSession) {
        guard camera == nil else { return }  // already streaming

        let config = StreamConfiguration(
            videoCodec: .raw,
            resolution: .high,
            frameRate: 30
        )

        let cam: Camera?
        do {
            cam = try session.addCamera(config: config)
        } catch {
            let msg = (error as? DeviceSessionError).map(formatSessionError)
                ?? "Glasses session error: \(error.localizedDescription)"
            print("[RayBan] addCamera failed: \(msg)")
            connectionStatus = .error(msg)
            return
        }
        guard let cam else {
            connectionStatus = .error("Camera unavailable on glasses.")
            return
        }
        self.camera = cam
        let stream = cam.stream

        // Stream state → connection status
        stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Stream state: \(state)")
                switch state {
                case .streaming:
                    self.isRunning = true
                    self.connectionStatus = .connected
                case .stopped:
                    self.isRunning = false
                    self.connectionStatus = .disconnected
                case .waitingForDevice, .starting, .stopping, .paused:
                    self.connectionStatus = .connecting
                @unknown default:
                    break
                }
            }
        }

        // Video frames
        frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let uiImage = videoFrame.makeUIImage() else { return }

                self.latestImage = uiImage
                self.frameCount += 1

                let now = Date()
                if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                    self.lastCaptureTime = now
                    if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                        self.latestFrame = jpegData
                        print("[RayBan] Captured JPEG frame (\(jpegData.count) bytes)")
                    }
                }
            }
        }

        // Stream errors
        errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.formatError(error)
                print("[RayBan] Stream error: \(msg)")
                self.connectionStatus = .error(msg)
            }
        }

        stream.start()
        print("[RayBan] stream.start() called")
    }

    func stop() {
        camera?.stream.stop()
        deviceSession?.stop()
        sessionStateToken = nil
        sessionErrorToken = nil
        stateToken = nil
        frameToken = nil
        errorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        camera = nil
        deviceSession = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalHot: return "Glasses overheating. Streaming paused."
        case .batteryLow: return "Glasses battery too low to stream."
        case .peakPowerLimit: return "Glasses hit a power limit. Try again."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .audioStreamingError: return "Audio stream failed."
        case .photoCaptureFailed: return "Photo capture failed."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error."
        }
    }

    private func formatSessionError(_ error: DeviceSessionError) -> String {
        switch error {
        case .noEligibleDevice:
            return "No glasses available. Make sure they're connected in the Meta AI app."
        case .notRegistered:
            return "Not registered. Tap 'Connect Glasses' to register with Meta AI."
        case .datAppOnTheGlassesUpdateRequired:
            return "Update the glasses app: open Meta AI → App connections."
        case .dwaUnavailable:
            return "Glasses app not reachable. Set the glasses up in Meta AI, then retry."
        case .insufficientSDKVersion:
            return "App too old for these glasses. Rebuild with a newer SDK."
        case .dwaOutOfStuRange:
            return "Glasses out of range. Move closer to the phone."
        case .thermalCritical, .thermalEmergency:
            return "Glasses overheating. Let them cool down."
        case .batteryCritical:
            return "Glasses battery critical. Charge them."
        case .peakPowerShutdown:
            return "Glasses shut down from power limit."
        case .sessionAlreadyExists:
            return "A session is already running."
        case .sessionAlreadyStopped, .sessionIdle:
            return "Session not active. Try reconnecting."
        case .capabilityAlreadyActive:
            return "Camera already active."
        case .capabilityNotFound:
            return "Camera capability not found on glasses."
        case .unexpectedError(let description):
            return "Glasses error: \(description)"
        @unknown default:
            return "Unknown session error."
        }
    }
}
