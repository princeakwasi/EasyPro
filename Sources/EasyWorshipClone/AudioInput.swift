import SwiftUI
import AVFoundation
import CoreAudio

// The Mac's audio inputs (built-in mic, USB mixing console, interface...), so the operator can
// pick which one the Scripture listener hears, and which channel of it.
struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: Int
    // True only for the Mac's own room microphone, not something plugged into its jack.
    let isRoomMic: Bool
    // Software devices made by apps (Teams and the like) rather than real hardware.
    let isVirtual: Bool
}

enum AudioInputs {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func all() -> [AudioInputDevice] {
        var devices = address(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &devices, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { describe($0) }.filter { !$0.name.hasPrefix("CADefaultDevice") && !$0.name.hasPrefix("VPAUAggregate") }
    }

    static func defaultDevice() -> AudioInputDevice? {
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &id) == noErr else { return nil }
        return describe(id)
    }

    private static func describe(_ id: AudioDeviceID) -> AudioInputDevice? {
        let channels = inputChannels(id)
        guard channels > 0,
              let uid = string(id, kAudioDevicePropertyDeviceUID),
              let name = string(id, kAudioObjectPropertyName) else { return nil }
        var property = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &property, 0, nil, &size, &transport)
        // Some Macs show the jack as its own device; older ones switch the built-in device's source.
        var sourceProperty = address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeInput)
        var source: UInt32 = 0
        var sourceSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &sourceProperty, 0, nil, &sourceSize, &source)
        let externalSource: UInt32 = 0x656D6963   // 'emic'
        let isRoomMic = transport == kAudioDeviceTransportTypeBuiltIn
            && uid != "BuiltInHeadphoneInputDevice" && source != externalSource
        return AudioInputDevice(id: id, uid: uid, name: name, channels: channels, isRoomMic: isRoomMic,
                                isVirtual: transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate)
    }

    // The console's own label for a channel, when its driver provides one.
    static func channelName(_ id: AudioDeviceID, channel: Int) -> String {
        var property = address(kAudioObjectPropertyElementName, kAudioObjectPropertyScopeInput)
        property.mElement = AudioObjectPropertyElement(channel + 1)
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let number = "Channel \(channel + 1)"
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr,
              let label = value?.takeRetainedValue() as String?, !label.isEmpty else { return number }
        return "\(number) · \(label)"
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

// Just one channel of a multi-channel buffer, so only the preacher's channel is recognised.
func singleChannelCopy(of buffer: AVAudioPCMBuffer, channel: Int) -> AVAudioPCMBuffer? {
    let count = Int(buffer.format.channelCount)
    guard count > 1, let source = buffer.floatChannelData,
          let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
          let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
          let target = mono.floatChannelData else { return nil }
    let index = min(max(channel, 0), count - 1)
    mono.frameLength = buffer.frameLength
    for frame in 0..<Int(buffer.frameLength) {
        target[0][frame] = buffer.format.isInterleaved ? source[0][frame * count + index] : source[index][frame]
    }
    return mono
}

// Reads the loudness of every channel of one device while the panel is open, so the operator
// can see which fader the preacher is on.
final class ChannelMeter: ObservableObject {
    @Published var levels: [Float] = []

    private let queue = DispatchQueue(label: "EasyPro.ChannelMeter")
    private var device: AudioDeviceID = 0
    private var procID: AudioDeviceIOProcID?
    private var peaks: [Float] = []          // only touched on queue
    private var lastPublish = Date.distantPast

    func start(_ id: AudioDeviceID) {
        guard id != device else { return }
        stop()
        var newProc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&newProc, id, queue) { [weak self] _, input, _, _, _ in
            self?.measure(input)
        }
        guard status == noErr, let newProc else { return }
        guard AudioDeviceStart(id, newProc) == noErr else {
            AudioDeviceDestroyIOProcID(id, newProc)
            return
        }
        device = id
        procID = newProc
    }

    func stop() {
        if let procID {
            AudioDeviceStop(device, procID)
            AudioDeviceDestroyIOProcID(device, procID)
        }
        procID = nil
        device = 0
        levels = []
        queue.async { self.peaks = [] }
    }

    deinit {
        if let procID {
            AudioDeviceStop(device, procID)
            AudioDeviceDestroyIOProcID(device, procID)
        }
    }

    private func measure(_ input: UnsafePointer<AudioBufferList>) {
        var current: [Float] = []
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let data = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
            let samples = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size
            for channel in 0..<channels {
                var peak: Float = 0
                for index in stride(from: channel, to: samples, by: channels) { peak = max(peak, abs(data[index])) }
                current.append(peak)
            }
        }
        if peaks.count == current.count {
            peaks = zip(peaks, current).map { max($0, $1) }
        } else {
            peaks = current
        }
        guard Date().timeIntervalSince(lastPublish) > 0.08 else { return }
        lastPublish = Date()
        // 0 is silence (-60 dB or less), 1 is full scale.
        let shown = peaks.map { max(0, min(1, (20 * log10(max($0, 0.000001)) + 60) / 60)) }
        peaks = []
        DispatchQueue.main.async { [weak self] in
            guard let self, self.procID != nil else { return }
            self.levels = shown
        }
    }
}

struct ChannelList: View {
    let device: AudioInputDevice
    @Binding var selection: Int
    @StateObject private var meter = ChannelMeter()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Preacher's channel (the bar moves when someone speaks)")
                .foregroundColor(.secondary)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(0..<device.channels, id: \.self) { row($0) }
                }
            }
            .frame(height: CGFloat(min(device.channels, 10)) * 22)
        }
        .onAppear { meter.start(device.id) }
        .onChange(of: device) { meter.start(device.id) }
        .onDisappear { meter.stop() }
    }

    private func row(_ channel: Int) -> some View {
        Button {
            selection = channel
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selection == channel ? "largecircle.fill.circle" : "circle")
                Text(AudioInputs.channelName(device.id, channel: channel))
                    .lineLimit(1)
                    .frame(width: 110, alignment: .leading)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.25))
                        Capsule().fill(Color.green)
                            .frame(width: geo.size.width * CGFloat(channel < meter.levels.count ? meter.levels[channel] : 0))
                    }
                }
                .frame(height: 6)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct AudioInputPicker: View {
    @ObservedObject var listener: SpeechScriptureListener
    @State private var devices: [AudioInputDevice] = []
    @State private var chosen: AudioInputDevice?
    private let refreshTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    // Re-read while the panel is open, so a console shows up as soon as it's plugged in.
    private func refresh(selected uid: String) {
        devices = AudioInputs.all()
        chosen = uid.isEmpty ? AudioInputs.defaultDevice() : devices.first { $0.uid == uid }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Listen to", selection: $listener.inputDeviceUID) {
                Text("Mac's current input").tag("")
                ForEach(devices) { Text($0.name).tag($0.uid) }
                if !listener.inputDeviceUID.isEmpty && !devices.contains(where: { $0.uid == listener.inputDeviceUID }) {
                    Text("Chosen input (not connected)").tag(listener.inputDeviceUID)
                }
            }
            if let device = chosen, device.channels > 1, !device.isRoomMic {
                ChannelList(device: device, selection: $listener.inputChannel)
            }
            ForEach(devices.filter { $0.channels > 2 && !$0.isRoomMic && !$0.isVirtual && $0.uid != chosen?.uid }) { other in
                Text("\(other.name) has \(other.channels) channels. Choose it under Listen to.")
                    .foregroundColor(.orange)
            }
        }
        .font(.caption)
        .onAppear { refresh(selected: listener.inputDeviceUID) }
        .onReceive(refreshTimer) { _ in refresh(selected: listener.inputDeviceUID) }
        .onChange(of: listener.inputDeviceUID) { _, uid in refresh(selected: uid) }
    }
}
