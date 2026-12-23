import Foundation
import AppKit
import SwiftUI
import CNDI

// Receives frames from a named NDI source over the network and exposes them as NSImages,
// the same shape as MJPEGStreamPlayer. The capture loop runs on a detached background task
// and owns the receiver's create/destroy lifecycle end-to-end (rather than stop() destroying
// it from the main actor mid-capture), since NDIlib_recv_capture_v2 blocks for up to its
// timeout and destroying the receiver out from under that call on another thread is unsafe.
@MainActor
final class NDIStreamPlayer: NSObject, ObservableObject {
    @Published var currentFrame: NSImage? = nil
    @Published var isConnected = false
    @Published var errorMessage: String? = nil

    private var captureTask: Task<Void, Never>?

    func start(sourceName: String) {
        stop()
        errorMessage = nil

        guard NDIlib_initialize() else {
            errorMessage = "NDI isn't supported on this Mac."
            return
        }

        let recv: NDIlib_recv_instance_t? = sourceName.withCString { namePtr -> NDIlib_recv_instance_t? in
            "EasyPro".withCString { recvNamePtr -> NDIlib_recv_instance_t? in
                var source = NDIlib_source_t()
                source.p_ndi_name = namePtr

                var settings = NDIlib_recv_create_v3_t()
                settings.source_to_connect_to = source
                settings.color_format = NDIlib_recv_color_format_BGRX_BGRA
                settings.bandwidth = NDIlib_recv_bandwidth_highest
                settings.allow_video_fields = false
                settings.p_ndi_recv_name = recvNamePtr

                return NDIlib_recv_create_v3(&settings)
            }
        }

        guard let recv else {
            errorMessage = "Couldn't connect to NDI source \"\(sourceName)\"."
            return
        }

        captureTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer { NDIlib_recv_destroy(recv) }
            while !Task.isCancelled {
                var videoFrame = NDIlib_video_frame_v2_t()
                let frameType = NDIlib_recv_capture_v2(recv, &videoFrame, nil, nil, 200)
                switch frameType {
                case NDIlib_frame_type_video:
                    let image = Self.makeImage(from: videoFrame)
                    NDIlib_recv_free_video_v2(recv, &videoFrame)
                    if let image {
                        await MainActor.run { [weak self] in
                            self?.currentFrame = image
                            self?.isConnected = true
                        }
                    }
                case NDIlib_frame_type_error:
                    await MainActor.run { [weak self] in
                        self?.isConnected = false
                        self?.errorMessage = "NDI source disconnected."
                    }
                default:
                    break
                }
            }
        }
    }

    func stop() {
        captureTask?.cancel()
        captureTask = nil
        isConnected = false
    }

    nonisolated private static func makeImage(from frame: NDIlib_video_frame_v2_t) -> NSImage? {
        guard let data = frame.p_data, frame.xres > 0, frame.yres > 0 else { return nil }
        let width = Int(frame.xres)
        let height = Int(frame.yres)
        let stride = frame.line_stride_in_bytes > 0 ? Int(frame.line_stride_in_bytes) : width * 4
        let byteCount = stride * height
        let bufferData = Data(bytes: data, count: byteCount)

        guard let provider = CGDataProvider(data: bufferData as CFData) else { return nil }
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }

        return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
    }

    deinit {
        captureTask?.cancel()
    }
}

struct NDIStreamView: View {
    let sourceName: String
    @StateObject private var player = NDIStreamPlayer()

    var body: some View {
        ZStack {
            if let frame = player.currentFrame {
                Image(nsImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let error = player.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash").font(.system(size: 30))
                    Text(error).font(.caption).multilineTextAlignment(.center)
                }
                .foregroundColor(.white)
                .padding()
            } else {
                ProgressView("Connecting to \(sourceName)...")
                    .tint(.white)
                    .foregroundColor(.white)
            }
        }
        .onAppear { player.start(sourceName: sourceName) }
        .onDisappear { player.stop() }
    }
}
