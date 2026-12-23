import Foundation
import AVFoundation
import SwiftUI

enum CameraKind: String {
    case builtIn = "Built-in"
    case continuityCamera = "Continuity Camera"
    case virtualOrExternal = "Virtual / External"
}

struct CameraDeviceInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let kind: CameraKind
    let detectedApp: String?

    var isContinuityCamera: Bool { kind == .continuityCamera }

    // Prefer the specific app name when we recognize it (e.g. "Iriun Webcam") over the
    // generic "Virtual / External" bucket, so these sources are easy to tell apart in a list.
    var displayKind: String { detectedApp ?? kind.rawValue }
}

@MainActor
final class CameraManager: ObservableObject {
    @Published var availableDevices: [CameraDeviceInfo] = []
    @Published var activeDeviceID: String? = nil
    @Published var isRunning = false
    @Published var errorMessage: String? = nil

    let session = AVCaptureSession()
    private var currentInput: AVCaptureDeviceInput?
    private var connectObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?

    // Every device type macOS exposes for video capture, including the `.external` type that
    // third-party virtual cameras (OBS Virtual Camera, Camo, EpocCam, etc.) register under via
    // the CoreMediaIO Camera Extension framework. This is the correct, native discovery
    // mechanism for macOS 13+ — OpenCV's own macOS camera backend just wraps AVFoundation
    // internally, so adding it wouldn't discover anything AVFoundation doesn't already surface.
    private static let discoveryDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .external,
        .continuityCamera,
        .deskViewCamera
    ]

    // These all register as plain `.external` AVCaptureDevice entries once their virtual
    // camera driver is installed and running — no special discovery logic is needed to *find*
    // them, only to label them clearly once found.
    private static let knownVirtualCameraApps: [(needle: String, label: String)] = [
        ("iriun", "Iriun Webcam"),
        ("obs", "OBS Virtual Camera"),
        ("camo", "Camo"),
        ("epoccam", "EpocCam"),
        ("droidcam", "DroidCam")
    ]

    private static func detectedAppName(for deviceName: String) -> String? {
        let lower = deviceName.lowercased()
        return knownVirtualCameraApps.first { lower.contains($0.needle) }?.label
    }

    init() {
        // Virtual cameras (OBS/Camo/EpocCam) only exist as AVCaptureDevice entries while their
        // host app is actively running and streaming. Listening for connect/disconnect means a
        // virtual camera started after this app launches shows up automatically, without the
        // operator needing to hit the manual refresh button.
        connectObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasConnected, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshDevices() }
        }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshDevices() }
        }
    }

    deinit {
        if let connectObserver { NotificationCenter.default.removeObserver(connectObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
    }

    func refreshDevices() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.discoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        availableDevices = discovery.devices.map { device in
            let kind: CameraKind
            switch device.deviceType {
            case .continuityCamera: kind = .continuityCamera
            case .builtInWideAngleCamera: kind = .builtIn
            default: kind = .virtualOrExternal
            }
            let detectedApp = kind == .virtualOrExternal ? Self.detectedAppName(for: device.localizedName) : nil
            return CameraDeviceInfo(id: device.uniqueID, name: device.localizedName, kind: kind, detectedApp: detectedApp)
        }
    }

    func requestAccess(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    func start(deviceID: String) {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            errorMessage = "That camera is no longer available."
            return
        }

        session.beginConfiguration()
        if let currentInput {
            session.removeInput(currentInput)
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                errorMessage = "Couldn't connect to that camera."
                return
            }
            session.addInput(input)
            currentInput = input
            session.commitConfiguration()

            if !session.isRunning {
                Task.detached(priority: .userInitiated) { [session] in
                    session.startRunning()
                }
            }
            isRunning = true
            activeDeviceID = deviceID
            errorMessage = nil
        } catch {
            session.commitConfiguration()
            errorMessage = "Couldn't open that camera: \(error.localizedDescription)"
        }
    }

    func stop() {
        guard session.isRunning else { return }
        Task.detached(priority: .userInitiated) { [session] in
            session.stopRunning()
        }
        isRunning = false
        activeDeviceID = nil
    }
}

struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspect
        view.layer = previewLayer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let layer = nsView.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
        }
    }
}
