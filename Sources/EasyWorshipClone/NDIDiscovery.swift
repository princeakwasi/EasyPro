import Foundation
import CNDI

// Live-updating list of NDI sources visible on the local network (phones running an NDI
// camera app, OBS/vMix NDI outputs, other NDI-enabled software). Mirrors CameraManager's
// role for AVFoundation devices, but for network-discovered NDI sources instead — these are
// never persisted as ResourceItems since, like local cameras, they're only meaningful while
// actually online.
@MainActor
final class NDIDiscovery: ObservableObject {
    @Published var sourceNames: [String] = []
    @Published var isAvailable = false

    private var findInstance: NDIlib_find_instance_t?
    private var pollTask: Task<Void, Never>?

    init() {
        isAvailable = NDIlib_initialize()
        guard isAvailable else { return }

        var settings = NDIlib_find_create_t()
        settings.show_local_sources = true
        findInstance = NDIlib_find_create_v2(&settings)
        startPolling()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                self.pollOnce()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func pollOnce() {
        guard let findInstance else { return }
        var count: UInt32 = 0
        guard let sources = NDIlib_find_get_current_sources(findInstance, &count), count > 0 else {
            sourceNames = []
            return
        }
        var names: [String] = []
        for i in 0..<Int(count) {
            if let namePtr = sources[i].p_ndi_name {
                names.append(String(cString: namePtr))
            }
        }
        sourceNames = names
    }

    func refresh() {
        pollOnce()
    }

    deinit {
        pollTask?.cancel()
        if let findInstance {
            NDIlib_find_destroy(findInstance)
        }
    }
}
