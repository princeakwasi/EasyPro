import Foundation
import AppKit
import SwiftUI

// Native, dependency-free MJPEG-over-HTTP client. Most free phone "wireless webcam" apps
// (e.g. Android IP Webcam) serve a raw multipart JPEG stream rather than HLS, which AVPlayer
// cannot decode. This scans the incoming byte stream directly for JPEG SOI/EOI markers
// (FF D8 ... FF D9), which is robust regardless of the exact multipart boundary string a
// given server uses.
@MainActor
final class MJPEGStreamPlayer: NSObject, ObservableObject {
    @Published var currentFrame: NSImage? = nil
    @Published var isConnected = false
    @Published var errorMessage: String? = nil

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()

    private static let soi = Data([0xFF, 0xD8])
    private static let eoi = Data([0xFF, 0xD9])

    func start(url: URL) {
        stop()
        errorMessage = nil
        buffer.removeAll()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: url)
        self.task = task
        task.resume()
    }

    func stop() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isConnected = false
    }

    private func extractFrames() {
        while true {
            guard let startRange = buffer.range(of: Self.soi) else {
                if buffer.count > 4_000_000 { buffer.removeAll() }
                break
            }
            guard let endRange = buffer.range(of: Self.eoi, in: startRange.upperBound..<buffer.endIndex) else {
                if startRange.lowerBound > 0 {
                    buffer.removeSubrange(0..<startRange.lowerBound)
                }
                break
            }
            let frameData = buffer.subdata(in: startRange.lowerBound..<endRange.upperBound)
            buffer.removeSubrange(0..<endRange.upperBound)
            if let image = NSImage(data: frameData) {
                currentFrame = image
                isConnected = true
            }
        }
    }
}

extension MJPEGStreamPlayer: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        Task { @MainActor in
            self.buffer.append(data)
            self.extractFrames()
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor in
            if let error, (error as NSError).code != NSURLErrorCancelled {
                self.errorMessage = "Stream disconnected: \(error.localizedDescription)"
            }
            self.isConnected = false
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.allow)
    }
}

struct MJPEGStreamView: View {
    let url: URL
    @StateObject private var player = MJPEGStreamPlayer()

    var body: some View {
        ZStack {
            if let frame = player.currentFrame {
                Image(nsImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let error = player.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark").font(.system(size: 30))
                    Text(error).font(.caption).multilineTextAlignment(.center)
                }
                .foregroundColor(.white)
                .padding()
            } else {
                ProgressView("Connecting to stream...")
                    .tint(.white)
                    .foregroundColor(.white)
            }
        }
        .onAppear { player.start(url: url) }
        .onDisappear { player.stop() }
    }
}
