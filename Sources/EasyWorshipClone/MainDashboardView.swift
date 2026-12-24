import SwiftUI
import UniformTypeIdentifiers
import QuickLookUI
import QuickLookThumbnailing
import AVKit

struct ResourceThumbnail: View {
    let url: URL?
    let fallbackIcon: String
    @State private var thumbnail: NSImage? = nil

    var body: some View {
        Group {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackIcon)
                    .font(.system(size: 22))
                    .foregroundColor(.secondary)
            }
        }
        .task(id: url) {
            thumbnail = nil
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        guard let url else { return }
        let size = CGSize(width: 160, height: 120)
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)

        await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                let image = representation.map { NSImage(cgImage: $0.cgImage, size: size) }
                DispatchQueue.main.async {
                    thumbnail = image
                    continuation.resume()
                }
            }
        }
    }
}

// QLPreviewView has no public API for programmatically paging through a multi-slide document
// (PPTX, Keynote, PDF, etc.) — confirmed by testing keyDown forwarding directly, which does
// not trigger its internal page navigation. What does work, natively, with zero extra code:
// scrolling inside the view, and its own hover-revealed arrow controls for compact style.
struct QuickLookPreview: NSViewRepresentable {
    let url: URL
    var showsControls: Bool = true

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: showsControls ? .normal : .compact)!
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        nsView.previewItem = url as NSURL
    }
}

// Shared by Preview, Live, and the external output window so all three scale a static image
// identically. "Stretch" fills the frame ignoring aspect ratio (distorts); "Original" shows
// the image at its native size, cropped to whatever space is available.
struct ScaledMediaImage: View {
    let nsImage: NSImage
    let scaleMode: MediaScaleMode
    var opacity: Double = 1.0
    var rotationDegrees: Double = 0
    var padding: CGFloat = 8

    var body: some View {
        Group {
            switch scaleMode {
            case .stretch:
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .padding(padding)
            case .fit:
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(padding)
            case .fill:
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .clipped()
            case .original:
                Image(nsImage: nsImage)
                    .clipped()
            }
        }
        .opacity(opacity)
        .rotationEffect(.degrees(rotationDegrees))
    }
}

struct VideoPreview: NSViewRepresentable {
    let url: URL
    var showsControls: Bool = true
    var volume: Double = 1.0
    var isMuted: Bool = false
    var playbackMode: VideoPlaybackMode = .loop
    var markInSeconds: Double = 0
    var markOutSeconds: Double? = nil
    // Was previously accepted by every call site's ResourceItem/SlideMedia but never actually
    // passed through here, so a video set to "Fill" or "Stretch" in Edit Properties silently
    // still played back as plain aspect-fit (unscaled videoGravity default) — no visible
    // difference from "Fit" no matter what the operator picked.
    var scaleMode: MediaScaleMode = .fit

    private var videoGravity: AVLayerVideoGravity {
        switch scaleMode {
        case .stretch: return .resize
        case .fill: return .resizeAspectFill
        // AVPlayerLayer has no gravity mode for true unscaled "Original" — that would need
        // manually sizing the layer to the video's native pixel dimensions instead of letting
        // gravity handle it. Falling back to aspect-fit is the closest safe behavior.
        case .fit, .original: return .resizeAspect
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = showsControls ? .default : .none
        view.videoGravity = videoGravity
        let player = AVPlayer(url: url)
        player.volume = Float(volume)
        player.isMuted = isMuted
        view.player = player
        context.coordinator.configure(player: player, playbackMode: playbackMode, markIn: markInSeconds, markOut: markOutSeconds)
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.videoGravity = videoGravity
        let currentURL = (nsView.player?.currentItem?.asset as? AVURLAsset)?.url
        if currentURL != url {
            let player = AVPlayer(url: url)
            player.volume = Float(volume)
            player.isMuted = isMuted
            nsView.player = player
            context.coordinator.configure(player: player, playbackMode: playbackMode, markIn: markInSeconds, markOut: markOutSeconds)
        } else {
            nsView.player?.volume = Float(volume)
            nsView.player?.isMuted = isMuted
            context.coordinator.configure(player: nsView.player, playbackMode: playbackMode, markIn: markInSeconds, markOut: markOutSeconds)
        }
    }

    final class Coordinator {
        private var endObserver: NSObjectProtocol?
        private var boundaryObserver: Any?
        private weak var observedPlayer: AVPlayer?

        // Re-registers observers on every call (cheap) so a changed playback mode or mark
        // point takes effect immediately, but only seeks-and-plays when the player instance
        // itself is new — otherwise every minor SwiftUI update would restart playback.
        func configure(player: AVPlayer?, playbackMode: VideoPlaybackMode, markIn: Double, markOut: Double?) {
            guard let player else { return }
            let startTime = CMTime(seconds: markIn, preferredTimescale: 600)
            let isNewPlayer = player !== observedPlayer
            removeObservers()
            observedPlayer = player

            if isNewPlayer {
                player.seek(to: startTime) { _ in player.play() }
            }

            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak player] _ in
                guard playbackMode == .loop else { return }
                player?.seek(to: startTime)
                player?.play()
            }

            if let markOut {
                let boundaryTime = CMTime(seconds: markOut, preferredTimescale: 600)
                boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: boundaryTime)], queue: .main) { [weak player] in
                    guard let player else { return }
                    if playbackMode == .loop {
                        player.seek(to: startTime)
                        player.play()
                    } else {
                        player.pause()
                    }
                }
            }
        }

        private func removeObservers() {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            if let boundaryObserver, let player = observedPlayer {
                player.removeTimeObserver(boundaryObserver)
            }
            boundaryObserver = nil
        }

        deinit { removeObservers() }
    }
}

enum SlideMediaKind: String, Hashable, Codable {
    case image
    case video
    case mjpegStream
    case presentation
}

// Replaces the old Fit/Fill-only toggle. "Stretch" and "Original" are the two EasyWorship
// modes that genuinely can't be expressed by a single aspectFill bool.
enum MediaScaleMode: String, Codable, CaseIterable, Identifiable, Hashable {
    case stretch = "Stretch"
    case fit = "Fit"
    case fill = "Fill"
    case original = "Original"
    var id: String { rawValue }
}

// "Play Once" and "Hold Last Frame" render identically in this player (there's no separate
// "hide after playing" step), but both are kept as distinct, honestly-labeled options since
// that reflects a real (if currently cosmetic) difference other future rendering paths could
// use — only "Loop" actually changes behavior today.
enum VideoPlaybackMode: String, Codable, CaseIterable, Identifiable, Hashable {
    case playOnce = "Play Once"
    case loop = "Loop"
    case holdLastFrame = "Hold Last Frame"
    var id: String { rawValue }
}

struct SlideMedia: Hashable, Codable {
    var url: URL
    var kind: SlideMediaKind
    var aspectFill: Bool = false
    var scaleMode: MediaScaleMode = .fit
    var opacity: Double = 1.0
    var rotationDegrees: Double = 0
    var volume: Double = 1.0
    var isMuted: Bool = false
    var isRepeating: Bool = false
    var playbackMode: VideoPlaybackMode = .loop
    var markInSeconds: Double = 0
    var markOutSeconds: Double? = nil
}

enum ItemCategory: String, CaseIterable, Identifiable, Hashable, Codable {
    case song = "Song"
    case scripture = "Scripture"
    case presentation = "Presentation"
    case other = "Other"

    var id: String { rawValue }

    static var backgroundTargets: [ItemCategory] { [.song, .scripture, .presentation] }
}

struct ScheduleSlide: Identifiable, Hashable, Codable {
    var id = UUID()
    var title: String
    var content: String
    var mediaURL: URL? = nil
    var mediaKind: SlideMediaKind? = nil
}

struct ScheduleItem: Identifiable, Hashable, Codable {
    var id = UUID()
    var title: String
    var slides: [ScheduleSlide]
    var category: ItemCategory = .other
    var note: String = ""
    // Links this occurrence back to the ResourceItem it was dragged in from (songs/themes
    // only). `slides` above is this schedule's own copy — editing it here never touches the
    // library item, and `resourceID` is only what lets "Check Schedule for Changes" notice
    // the library item has since been edited and offer to pull the new lyrics in.
    var resourceID: UUID? = nil
    // A section header is just another row in the same flat `scheduleItems` array — it has
    // no slides of its own and never appears in `allSlides`. Everything between it and the
    // next header (or the end of the list) is "in" that section; collapsing only hides those
    // rows in the Schedule column and never affects Preview/Live, which always walk the full
    // underlying list.
    var isSectionHeader: Bool = false
    var isCollapsed: Bool = false

    init(id: UUID = UUID(), title: String, slides: [ScheduleSlide], category: ItemCategory = .other, note: String = "", resourceID: UUID? = nil, isSectionHeader: Bool = false, isCollapsed: Bool = false) {
        self.id = id
        self.title = title
        self.slides = slides
        self.category = category
        self.note = note
        self.resourceID = resourceID
        self.isSectionHeader = isSectionHeader
        self.isCollapsed = isCollapsed
    }

    // A plain `Bool = false` stored property still requires its key to be present when
    // decoding — Swift only relaxes that requirement for Optionals. Decoding leniently here
    // (decodeIfPresent ?? false) is what lets a schedule saved before sections existed keep
    // opening instead of silently reverting to the 8-item seed schedule.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        slides = try container.decode([ScheduleSlide].self, forKey: .slides)
        category = try container.decodeIfPresent(ItemCategory.self, forKey: .category) ?? .other
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        resourceID = try container.decodeIfPresent(UUID.self, forKey: .resourceID)
        isSectionHeader = try container.decodeIfPresent(Bool.self, forKey: .isSectionHeader) ?? false
        isCollapsed = try container.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? false
    }
}

// One row in the "Review Schedule Changes" sheet: a schedule item whose linked library
// resource has been edited since it was added, with the master's current lyrics staged
// for that item to adopt if the user checks it.
struct ScheduleChangeCandidate: Identifiable {
    var id: UUID
    var title: String
    var updatedSlides: [ScheduleSlide]
    var isSelected: Bool = true
}

// One thing the AI Scripture Assistant noticed — either an explicit reference ("John 3:16")
// or, when nothing explicit was said, the best guess(es) from a phrase search against the
// installed Bible's verse text ("the verse that says God so loved the world"). Never shown
// live on its own say-so: it always lands in Preview first and either waits for the operator
// to confirm or, in Automatic mode, only auto-confirms for a bare, exact, explicit reference.
struct ScriptureDetection: Identifiable {
    let id = UUID()
    var verse: BibleVerseRecord
    var alternates: [BibleVerseRecord] = []
    var matchScore: Double
    var sourceText: String
    var isExplicitReference: Bool
}

enum ScriptureAssistMode: String, CaseIterable, Identifiable {
    case assisted = "Assisted"
    case automatic = "Automatic"
    var id: String { rawValue }
}

struct AppStateSnapshot: Codable {
    var scheduleItems: [ScheduleItem]
    var logoImageURL: URL?
    var categoryBackgrounds: [ItemCategory: URL]
    var logoResourceID: UUID? = nil
}

struct PackagedSlide: Codable {
    var title: String
    var content: String
    var mediaFileName: String?
    var mediaKind: SlideMediaKind?
    var originalPath: String?
}

struct PackagedItem: Codable {
    var title: String
    var slides: [PackagedSlide]
    var category: ItemCategory
    var note: String
    var resourceID: UUID? = nil
    var isSectionHeader: Bool = false
    var isCollapsed: Bool = false

    init(title: String, slides: [PackagedSlide], category: ItemCategory, note: String, resourceID: UUID? = nil, isSectionHeader: Bool = false, isCollapsed: Bool = false) {
        self.title = title
        self.slides = slides
        self.category = category
        self.note = note
        self.resourceID = resourceID
        self.isSectionHeader = isSectionHeader
        self.isCollapsed = isCollapsed
    }

    // Lets a .ewschedule file exported before sections existed keep opening — see the matching
    // note on ScheduleItem.init(from:).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        slides = try container.decode([PackagedSlide].self, forKey: .slides)
        category = try container.decode(ItemCategory.self, forKey: .category)
        note = try container.decode(String.self, forKey: .note)
        resourceID = try container.decodeIfPresent(UUID.self, forKey: .resourceID)
        isSectionHeader = try container.decodeIfPresent(Bool.self, forKey: .isSectionHeader) ?? false
        isCollapsed = try container.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? false
    }
}

struct SchedulePackageManifest: Codable {
    var formatVersion: Int
    var packed: Bool
    var items: [PackagedItem]
}

private let importableImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff", "bmp"]
private let importableVideoExtensions: Set<String> = ["mp4", "mov", "m4v"]
private let importablePresentationExtensions: Set<String> = ["pptx", "ppt", "key"]

private func isVideoFile(_ url: URL) -> Bool {
    importableVideoExtensions.contains(url.pathExtension.lowercased())
}

struct DisplayOption: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
}

private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
    screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
}

// The presentation canvas's shape — kept independent of both the operator window's size and
// the physical output display's actual pixel resolution (which is whatever the projector/TV
// is set to in System Settings, same as EasyWorship following the Windows display resolution).
// Preview and Live are always constrained to this ratio so what the operator sees is a true
// scaled-down match of what the congregation sees, regardless of how big those panels are.
enum PresentationAspectRatio: String, CaseIterable, Identifiable, Codable {
    case widescreen16x9 = "16:9"
    case standard4x3 = "4:3"
    case wide16x10 = "16:10"

    var id: String { rawValue }

    var ratio: CGFloat {
        switch self {
        case .widescreen16x9: return 16.0 / 9.0
        case .standard4x3: return 4.0 / 3.0
        case .wide16x10: return 16.0 / 10.0
        }
    }

    var label: String {
        switch self {
        case .widescreen16x9: return "16:9 — 1920×1080, 1280×720 (most projectors/TVs)"
        case .standard4x3: return "4:3 — 1024×768, 800×600 (older projectors)"
        case .wide16x10: return "16:10 — 1280×800, 1440×900"
        }
    }
}

enum ResourceCategory: String, CaseIterable, Identifiable, Codable {
    case songs = "Songs"
    case scriptures = "Scriptures"
    case pictures = "Pictures"
    case videos = "Videos"
    case cameras = "Cameras"
    case presentations = "Presentations"
    case themes = "Themes"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .songs: return "music.note"
        case .scriptures: return "book.closed"
        case .pictures: return "photo.on.rectangle"
        case .videos: return "film"
        case .cameras: return "video.fill"
        case .presentations: return "rectangle.on.rectangle"
        case .themes: return "paintpalette"
        }
    }
}

struct ResourceItem: Identifiable, Hashable, Codable {
    var id = UUID()
    var title: String
    var category: ResourceCategory
    var url: URL? = nil
    var aspectFill: Bool = false
    var opacity: Double = 1.0
    var rotationDegrees: Double = 0
    var volume: Double = 1.0
    var isMuted: Bool = false
    var isRepeating: Bool = false
    var isMJPEGStream: Bool = false
    var networkSourceLabel: String? = nil
    // Lyrics for a Songs-category item (verse/chorus/bridge sections as separate slides),
    // edited via "Edit Song..." — nil/empty means it's still an unfilled placeholder.
    var songSlides: [ScheduleSlide]? = nil
    // Metadata shown as columns in the Songs list view — both optional/free-text since
    // imported songs won't have them until the user fills them in via "Edit Song...".
    var songAuthor: String? = nil
    var songCategoryTag: String? = nil
    var scaleMode: MediaScaleMode = .fit
    var playbackMode: VideoPlaybackMode = .loop
    var markInSeconds: Double = 0
    var markOutSeconds: Double? = nil

    init(id: UUID = UUID(), title: String, category: ResourceCategory, url: URL? = nil, aspectFill: Bool = false, opacity: Double = 1.0, rotationDegrees: Double = 0, volume: Double = 1.0, isMuted: Bool = false, isRepeating: Bool = false, isMJPEGStream: Bool = false, networkSourceLabel: String? = nil, songSlides: [ScheduleSlide]? = nil, songAuthor: String? = nil, songCategoryTag: String? = nil, scaleMode: MediaScaleMode = .fit, playbackMode: VideoPlaybackMode = .loop, markInSeconds: Double = 0, markOutSeconds: Double? = nil) {
        self.id = id; self.title = title; self.category = category; self.url = url
        self.aspectFill = aspectFill; self.opacity = opacity; self.rotationDegrees = rotationDegrees
        self.volume = volume; self.isMuted = isMuted; self.isRepeating = isRepeating
        self.isMJPEGStream = isMJPEGStream; self.networkSourceLabel = networkSourceLabel
        self.songSlides = songSlides; self.songAuthor = songAuthor; self.songCategoryTag = songCategoryTag
        self.scaleMode = scaleMode; self.playbackMode = playbackMode
        self.markInSeconds = markInSeconds; self.markOutSeconds = markOutSeconds
    }

    // Lenient decoding: a non-optional property added in a later version would otherwise make
    // the whole saved library fail to decode, and loadResourceItems() would silently discard it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title)
        category = try c.decode(ResourceCategory.self, forKey: .category)
        url = try c.decodeIfPresent(URL.self, forKey: .url)
        aspectFill = try c.decodeIfPresent(Bool.self, forKey: .aspectFill) ?? false
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1.0
        rotationDegrees = try c.decodeIfPresent(Double.self, forKey: .rotationDegrees) ?? 0
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        isRepeating = try c.decodeIfPresent(Bool.self, forKey: .isRepeating) ?? false
        isMJPEGStream = try c.decodeIfPresent(Bool.self, forKey: .isMJPEGStream) ?? false
        networkSourceLabel = try c.decodeIfPresent(String.self, forKey: .networkSourceLabel)
        songSlides = try c.decodeIfPresent([ScheduleSlide].self, forKey: .songSlides)
        songAuthor = try c.decodeIfPresent(String.self, forKey: .songAuthor)
        songCategoryTag = try c.decodeIfPresent(String.self, forKey: .songCategoryTag)
        scaleMode = try c.decodeIfPresent(MediaScaleMode.self, forKey: .scaleMode) ?? .fit
        playbackMode = try c.decodeIfPresent(VideoPlaybackMode.self, forKey: .playbackMode) ?? .loop
        markInSeconds = try c.decodeIfPresent(Double.self, forKey: .markInSeconds) ?? 0
        markOutSeconds = try c.decodeIfPresent(Double.self, forKey: .markOutSeconds)
    }
}

private enum SongSortField: String, CaseIterable {
    case title = "Title"
    case author = "Author"
    case category = "Category"
}

// Carries a non-file drag (a scripture verse, or a Song/Theme placeholder with no backing
// file yet) from the resource library into the Schedule list, alongside plain file drags
// which already work via UTType.fileURL.
private struct ScheduleDragPayload: Codable {
    var kind: String // "verse", "song", "theme"
    var bookId: String?
    var chapter: Int?
    var verse: Int?
    var title: String?
    var resourceItemID: String?
}

struct MainDashboardView: View {
    @State private var selectedCategory: ResourceCategory = .songs
    @State private var selectedResourceIDs: Set<UUID> = []
    @State private var selectedVerseIDs: Set<String> = []
    @State private var searchText = ""

    @StateObject private var bibleLibrary = BibleLibrary()
    @State private var showingBibleManager = false
    @State private var selectedTranslationID: String? = nil
    @State private var selectedBookID: String? = nil
    @State private var selectedChapter: Int = 1
    @State private var scriptureSearchText = ""

    @StateObject private var cameraManager = CameraManager()
    @State private var previewCameraActive = false
    @State private var liveCameraActive = false
    @StateObject private var ndiDiscovery = NDIDiscovery()
    @State private var previewNDISourceName: String? = nil
    @State private var liveNDISourceName: String? = nil
    @State private var showingAddNetworkStream = false
    @State private var showingCameraSetup = false
    @State private var showingPronunciationTraining = false
    @State private var trainingStartedListening = false
    @State private var newStreamName = ""
    @State private var newStreamURLText = ""
    @State private var newStreamIsMJPEG = false
    @State private var newStreamSource = "Other"
    @State private var editingNetworkStreamItemID: UUID? = nil

    @StateObject private var speechListener = SpeechScriptureListener()
    @StateObject private var speechCorrections = SpeechCorrectionsStore()
    @State private var teachSelectedBookCode: String = ""
    @AppStorage("scriptureAssistMode") private var scriptureAssistModeRaw: String = ScriptureAssistMode.assisted.rawValue
    private var scriptureAssistMode: ScriptureAssistMode {
        ScriptureAssistMode(rawValue: scriptureAssistModeRaw) ?? .assisted
    }
    @State private var pendingScriptureDetection: ScriptureDetection? = nil
    @State private var scriptureHistory: [ScriptureDetection] = []
    @State private var lastFiredPhraseKey: String? = nil
    // The words of every verse, worked out once per Bible so each quoted-verse search is quick.
    @State private var verseWordsCache = VerseWordsCache()
    // Set after New/Open Schedule: what is on screen stays until the operator goes live.
    @State private var liveIsDetached = false
    @State private var lastReferenceAt = Date.distantPast
    @State private var lastQuotationAt = Date.distantPast
    // Manually opened via the (i) button — separate from whether listening is on, so the
    // status/settings panel is never forced open just because the mic is running.
    @State private var showListeningInfo = false

    @State private var scheduleItems: [ScheduleItem] = [
        ScheduleItem(title: "Welcome", slides: [
            ScheduleSlide(title: "Welcome", content: "Welcome to Sunday Morning Service")
        ], category: .other),
        ScheduleItem(title: "Opening Song", slides: [
            ScheduleSlide(title: "Verse 1", content: "Amazing grace how sweet the sound"),
            ScheduleSlide(title: "Chorus", content: "My chains are gone, I've been set free"),
            ScheduleSlide(title: "Verse 2", content: "'Twas grace that taught my heart to fear")
        ], category: .song),
        ScheduleItem(title: "Prayer", slides: [
            ScheduleSlide(title: "Prayer", content: "Let us pray")
        ], category: .other),
        ScheduleItem(title: "Scripture Reading", slides: [
            ScheduleSlide(title: "John 3:16", content: "For God so loved the world, that he gave his only Son")
        ], category: .scripture),
        ScheduleItem(title: "Worship", slides: [
            ScheduleSlide(title: "Verse 1", content: "Way maker, miracle worker, promise keeper"),
            ScheduleSlide(title: "Chorus", content: "That is who You are")
        ], category: .song),
        ScheduleItem(title: "Sermon", slides: [
            ScheduleSlide(title: "Title", content: "Faith Over Fear"),
            ScheduleSlide(title: "Main Point 1", content: "Trust in the Lord with all your heart"),
            ScheduleSlide(title: "Conclusion", content: "Let us walk by faith, not by sight")
        ], category: .presentation),
        ScheduleItem(title: "Closing Song", slides: [
            ScheduleSlide(title: "Verse 1", content: "How great Thou art, how great Thou art")
        ], category: .song),
        ScheduleItem(title: "Benediction", slides: [
            ScheduleSlide(title: "Benediction", content: "Go in peace")
        ], category: .other)
    ]
    @State private var expandedItems: Set<UUID> = []
    @State private var selectedSlideID: UUID? = nil
    @State private var previewIndex = 0
    @State private var liveIndex = 0
    @State private var previewMedia: SlideMedia? = nil
    @State private var liveMedia: SlideMedia? = nil
    @State private var previewBackgroundURL: URL? = nil
    @State private var liveBackgroundURL: URL? = nil
    @State private var categoryBackgrounds: [ItemCategory: URL] = [:]
    @State private var logoImageURL: URL? = nil
    @State private var logoResourceID: UUID? = nil
    @State private var isScheduleDropTargeted = false
    @State private var isResourceLibraryDropTargeted = false
    @State private var editingItem: ScheduleItem? = nil
    @State private var noteEditingItem: ScheduleItem? = nil
    @State private var renamingScheduleItem: ScheduleItem? = nil
    @State private var scheduleChangeCandidates: [ScheduleChangeCandidate] = []
    @State private var propertiesItem: ResourceItem? = nil
    @State private var editingSongItem: ResourceItem? = nil
    @State private var renamingItem: ResourceItem? = nil
    @State private var songSortField: SongSortField = .title
    @State private var songSortAscending: Bool = true

    @State private var resourceItems: [ResourceItem] = [
        .init(title: "10,000 Reasons", category: .songs, songAuthor: "Matt Redman", songCategoryTag: "Praise"),
        .init(title: "Amazing Grace", category: .songs, songAuthor: "John Newton", songCategoryTag: "Hymn"),
        .init(title: "How Great Thou Art", category: .songs, songAuthor: "Carl Boberg", songCategoryTag: "Hymn"),
        .init(title: "Way Maker", category: .songs, songAuthor: "Sinach", songCategoryTag: "Worship"),
        .init(title: "Goodness of God", category: .songs, songAuthor: "Bethel Music", songCategoryTag: "Worship"),
        .init(title: "Great Is Thy Faithfulness", category: .songs, songAuthor: "Thomas Chisholm", songCategoryTag: "Hymn"),
        .init(title: "Church Logo", category: .pictures),
        .init(title: "Background01.jpg", category: .pictures),
        .init(title: "Welcome Video", category: .videos),
        .init(title: "Announcements.mp4", category: .videos),
        .init(title: "Easter.mp4", category: .videos),
        .init(title: "Sermon Presentation", category: .presentations),
        .init(title: "Easter Presentation", category: .presentations),
        .init(title: "Classic Light", category: .themes),
        .init(title: "Modern Dark", category: .themes),
        .init(title: "Worship Stage", category: .themes)
    ]

    @State private var previewContent = "Amazing Grace\nVerse 1\n\nAmazing grace how sweet the sound"
    @State private var liveContent = "Amazing Grace\nVerse 1\n\nAmazing grace how sweet the sound"
    @State private var isBlackout = false
    @State private var isLogoActive = false

    @State private var liveWindow: NSWindow? = nil
    @State private var foldbackWindow: NSWindow? = nil
    @State private var hasSetUpAutoDisplayOutput = false
    @State private var hasWarnedMissingConfiguredDisplay = false

    @AppStorage("presentationAspectRatio") private var presentationAspectRatioRaw: String = PresentationAspectRatio.widescreen16x9.rawValue
    private var presentationAspectRatio: PresentationAspectRatio {
        PresentationAspectRatio(rawValue: presentationAspectRatioRaw) ?? .widescreen16x9
    }

    @State private var showingOptions = false
    @State private var showingBibleSettings = false
    // Which installed language's default translation the AI Scripture Assistant uses right
    // now — an explicit, operator-set "Service Bible" choice (e.g. switch to Twi for a Twi
    // service), not something detected from audio. See the note on activeScriptureTranslationID.
    @AppStorage("serviceLanguageCode") private var serviceLanguageCode: String = "en"
    @State private var currentScheduleURL: URL? = nil
    @State private var lastPackFilesChoice: Bool = true
    @AppStorage("recentScheduleURLs") private var recentScheduleURLsRaw: String = ""
    @AppStorage("operatorScreenID") private var operatorScreenIDRaw: Int = 0
    @AppStorage("mainOutputScreenID") private var mainOutputScreenIDRaw: Int = 0
    @AppStorage("foldbackScreenID") private var foldbackScreenIDRaw: Int = 0
    // Opening the Display Output window used to be a manual "Live > Open Display Output..."
    // step every single launch — this is what lets it appear on the extended screen on its
    // own instead. Gated on actually having a second screen so a single-monitor setup never
    // gets an unwanted fullscreen black window covering the operator's only display.
    @AppStorage("autoOpenDisplayOutput") private var autoOpenDisplayOutput: Bool = true

    private var availableDisplays: [DisplayOption] {
        NSScreen.screens.compactMap { screen in
            guard let id = displayID(for: screen) else { return nil }
            return DisplayOption(id: id, name: screen.localizedName)
        }
    }

    private func screen(forRawID raw: Int) -> NSScreen? {
        guard raw != 0 else { return nil }
        return NSScreen.screens.first { screen in
            guard let id = displayID(for: screen) else { return false }
            return Int(id) == raw
        }
    }

    private func resolvedMainOutputScreen() -> NSScreen {
        if let screen = screen(forRawID: mainOutputScreenIDRaw) {
            return screen
        }
        return NSScreen.screens.count > 1 ? NSScreen.screens[1] : (NSScreen.main ?? NSScreen.screens[0])
    }

    private func resolvedFoldbackScreen() -> NSScreen? {
        screen(forRawID: foldbackScreenIDRaw)
    }

    private func applyOperatorScreen() {
        guard let screen = screen(forRawID: operatorScreenIDRaw) else { return }
        if let window = NSApp.windows.first(where: { $0 !== liveWindow && $0 !== foldbackWindow && $0.isVisible }) {
            window.setFrame(screen.visibleFrame, display: true)
        }
    }

    // A projector plugged in via HDMI/adapter isn't always enumerated by NSScreen the instant
    // the app launches — checking screens.count once in onAppear and giving up if it's still 1
    // is exactly what silently broke this for a real extended-display setup. This instead:
    // retries shortly after launch (covers the common "display shows up a beat late" case) and
    // keeps listening for screen-configuration changes for as long as the app runs (covers a
    // projector connected mid-session, or one that's hot-plugged after a wake from sleep).
    private func setUpAutoDisplayOutput() {
        guard autoOpenDisplayOutput, !hasSetUpAutoDisplayOutput else { return }
        hasSetUpAutoDisplayOutput = true

        func attempt() {
            guard autoOpenDisplayOutput else { return }

            // Only warn when a SPECIFIC display was previously chosen in Screen Setup and it's
            // now genuinely missing (unplugged, swapped, renamed) — never for the ordinary
            // "still on Auto, no second display connected yet" case, which isn't an error.
            if mainOutputScreenIDRaw != 0, screen(forRawID: mainOutputScreenIDRaw) == nil, !hasWarnedMissingConfiguredDisplay {
                hasWarnedMissingConfiguredDisplay = true
                let fallbackName = resolvedMainOutputScreen().localizedName
                let alert = NSAlert()
                alert.messageText = "Configured Display Not Found"
                alert.informativeText = "The display you previously chose for Main Output isn't connected right now. Showing output on \"\(fallbackName)\" instead until it's reconnected, or you can choose a different display now."
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Open Screen Setup...")
                if alert.runModal() == .alertSecondButtonReturn {
                    showingOptions = true
                }
            }

            if let window = liveWindow {
                let isSmall = window.styleMask.contains(.titled)
                if isSmall == (NSScreen.screens.count > 1) {
                    // A display was plugged in or unplugged: swap between the small
                    // window and the full-screen output.
                    window.close()
                    liveWindow = nil
                    openLiveOutputWindow()
                } else if !isSmall {
                    window.setFrame(resolvedMainOutputScreen().frame, display: true)
                }
            } else {
                openLiveOutputWindow()
            }
            applyOperatorScreen()
        }

        attempt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { attempt() }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            attempt()
        }
    }

    // MARK: - Schedule save/load (portable .ewschedule packages)

    private var recentScheduleURLs: [URL] {
        recentScheduleURLsRaw.split(separator: "\n")
            .map { URL(fileURLWithPath: String($0)) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func addRecentSchedule(_ url: URL) {
        var paths = recentScheduleURLsRaw.split(separator: "\n").map(String.init)
        paths.removeAll { $0 == url.path }
        paths.insert(url.path, at: 0)
        recentScheduleURLsRaw = paths.prefix(8).joined(separator: "\n")
    }

    private func scheduleMediaStorageDirectory(for scheduleFileURL: URL) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // String.hashValue is randomly seeded per launch, which would orphan unpacked media on
        // every restart — use a stable FNV-1a hash of the path instead.
        var key: UInt64 = 0xcbf29ce484222325
        for byte in scheduleFileURL.path.utf8 {
            key = (key ^ UInt64(byte)) &* 0x100000001b3
        }
        return base.appendingPathComponent("EasyWorshipClone/SchedulePackages/\(key)", isDirectory: true)
    }

    private func runZip(sourceDir: URL, destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = sourceDir
        process.arguments = ["-r", "-q", destination.path, "."]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ScheduleSave", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "zip command failed"])
        }
    }

    private func runUnzip(source: URL, destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-o", "-q", source.path, "-d", destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ScheduleOpen", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "unzip command failed"])
        }
    }

    private func showScheduleAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func newSchedule() {
        let alert = NSAlert()
        alert.messageText = "Start a New Schedule?"
        alert.informativeText = "This clears the current service order. Any unsaved changes will be lost."
        alert.addButton(withTitle: "New Schedule")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        liveIsDetached = true
        scheduleItems = []
        currentScheduleURL = nil
        previewIndex = 0
        liveIndex = 0
        updatePreviewContent()
    }

    private func saveSchedule() {
        if let url = currentScheduleURL {
            performScheduleSave(to: url, packFiles: lastPackFilesChoice)
        } else {
            saveScheduleAs()
        }
    }

    private func saveScheduleAs() {
        let panel = NSSavePanel()
        panel.title = "Save Schedule"
        panel.nameFieldStringValue = currentScheduleURL?.deletingPathExtension().lastPathComponent ?? "Sunday Service"
        panel.allowedContentTypes = [UTType(filenameExtension: "ewschedule") ?? .data]
        panel.canCreateDirectories = true

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 30))
        let packCheckbox = NSButton(checkboxWithTitle: "Pack Files in Schedule (include media for another computer)", target: nil, action: nil)
        packCheckbox.frame = NSRect(x: 0, y: 4, width: 420, height: 22)
        packCheckbox.state = lastPackFilesChoice ? .on : .off
        accessory.addSubview(packCheckbox)
        panel.accessoryView = accessory

        guard panel.runModal() == .OK, let url = panel.url else { return }
        performScheduleSave(to: url, packFiles: packCheckbox.state == .on)
    }

    private func performScheduleSave(to destinationURL: URL, packFiles: Bool) {
        let tempStagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mediaDir = tempStagingDir.appendingPathComponent("media", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: packFiles ? mediaDir : tempStagingDir, withIntermediateDirectories: true)

            var packagedItems: [PackagedItem] = []
            for item in scheduleItems {
                var packagedSlides: [PackagedSlide] = []
                for slide in item.slides {
                    var mediaFileName: String? = nil
                    var originalPath: String? = nil
                    if let mediaURL = slide.mediaURL {
                        if packFiles {
                            let ext = mediaURL.pathExtension
                            let fileName = "\(slide.id.uuidString).\(ext)"
                            try? FileManager.default.copyItem(at: mediaURL, to: mediaDir.appendingPathComponent(fileName))
                            mediaFileName = fileName
                        } else {
                            originalPath = mediaURL.path
                        }
                    }
                    packagedSlides.append(PackagedSlide(title: slide.title, content: slide.content, mediaFileName: mediaFileName, mediaKind: slide.mediaKind, originalPath: originalPath))
                }
                packagedItems.append(PackagedItem(title: item.title, slides: packagedSlides, category: item.category, note: item.note, resourceID: item.resourceID, isSectionHeader: item.isSectionHeader, isCollapsed: item.isCollapsed))
            }

            let manifest = SchedulePackageManifest(formatVersion: 1, packed: packFiles, items: packagedItems)
            let manifestData = try JSONEncoder().encode(manifest)
            try manifestData.write(to: tempStagingDir.appendingPathComponent("manifest.json"), options: .atomic)

            let zipTempFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ewschedule")
            try runZip(sourceDir: tempStagingDir, destination: zipTempFile)

            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: zipTempFile)
            } else {
                try FileManager.default.moveItem(at: zipTempFile, to: destinationURL)
            }

            try? FileManager.default.removeItem(at: tempStagingDir)

            currentScheduleURL = destinationURL
            lastPackFilesChoice = packFiles
            addRecentSchedule(destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: tempStagingDir)
            showScheduleAlert("Couldn't Save Schedule", error.localizedDescription)
        }
    }

    private func openSchedule() {
        let panel = NSOpenPanel()
        panel.title = "Open Schedule"
        panel.allowedContentTypes = [UTType(filenameExtension: "ewschedule") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadSchedulePackage(from: url, merge: false)
    }

    private func importSchedule() {
        let panel = NSOpenPanel()
        panel.title = "Import Schedule"
        panel.allowedContentTypes = [UTType(filenameExtension: "ewschedule") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadSchedulePackage(from: url, merge: true)
    }

    private func loadSchedulePackage(from fileURL: URL, merge: Bool) {
        let tempExtractDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempExtractDir, withIntermediateDirectories: true)
            try runUnzip(source: fileURL, destination: tempExtractDir)

            let manifestData = try Data(contentsOf: tempExtractDir.appendingPathComponent("manifest.json"))
            let manifest = try JSONDecoder().decode(SchedulePackageManifest.self, from: manifestData)

            let permanentMediaDir = scheduleMediaStorageDirectory(for: fileURL)
            try FileManager.default.createDirectory(at: permanentMediaDir, withIntermediateDirectories: true)

            var newItems: [ScheduleItem] = []
            for packagedItem in manifest.items {
                var slides: [ScheduleSlide] = []
                for packagedSlide in packagedItem.slides {
                    var mediaURL: URL? = nil
                    if let fileName = packagedSlide.mediaFileName {
                        let extracted = tempExtractDir.appendingPathComponent("media").appendingPathComponent(fileName)
                        let permanent = permanentMediaDir.appendingPathComponent(fileName)
                        if FileManager.default.fileExists(atPath: extracted.path) {
                            try? FileManager.default.removeItem(at: permanent)
                            try? FileManager.default.copyItem(at: extracted, to: permanent)
                            mediaURL = permanent
                        }
                    } else if let originalPath = packagedSlide.originalPath {
                        let candidate = URL(fileURLWithPath: originalPath)
                        if FileManager.default.fileExists(atPath: candidate.path) {
                            mediaURL = candidate
                        }
                    }
                    slides.append(ScheduleSlide(title: packagedSlide.title, content: packagedSlide.content, mediaURL: mediaURL, mediaKind: packagedSlide.mediaKind))
                }
                newItems.append(ScheduleItem(title: packagedItem.title, slides: slides, category: packagedItem.category, note: packagedItem.note, resourceID: packagedItem.resourceID, isSectionHeader: packagedItem.isSectionHeader, isCollapsed: packagedItem.isCollapsed))
            }

            if merge {
                scheduleItems.append(contentsOf: newItems)
            } else {
                liveIsDetached = true
                previewIndex = 0
                liveIndex = 0
                scheduleItems = newItems
                currentScheduleURL = fileURL
                lastPackFilesChoice = manifest.packed
            }
            addRecentSchedule(fileURL)
            updatePreviewContent()
            updateLiveContent()
            try? FileManager.default.removeItem(at: tempExtractDir)
        } catch {
            try? FileManager.default.removeItem(at: tempExtractDir)
            showScheduleAlert("Couldn't Open Schedule", "This schedule file may be corrupted or was created by an incompatible version.\n\n\(error.localizedDescription)")
        }
    }

    private var filteredResourceItems: [ResourceItem] {
        let items = resourceItems.filter { $0.category == selectedCategory }
        guard !searchText.isEmpty else { return items }
        return items.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    private var searchResultsByCategory: [ResourceCategory: [ResourceItem]] {
        guard !searchText.isEmpty else { return [:] }
        return Dictionary(grouping: resourceItems.filter { $0.title.localizedCaseInsensitiveContains(searchText) },
                           by: { $0.category })
    }

    private var allSlides: [(itemID: UUID, itemTitle: String, category: ItemCategory, slide: ScheduleSlide)] {
        scheduleItems.filter { !$0.isSectionHeader }.flatMap { item in item.slides.map { (itemID: item.id, itemTitle: item.title, category: item.category, slide: $0) } }
    }

    // What the Schedule column actually renders: section headers always show, but a row that
    // falls after a collapsed header (and before the next header) is skipped. Preview/Live
    // navigation is untouched by this — it always walks the full `scheduleItems`/`allSlides`.
    private var displayedScheduleItems: [ScheduleItem] {
        var result: [ScheduleItem] = []
        var hiding = false
        for item in scheduleItems {
            if item.isSectionHeader {
                result.append(item)
                hiding = item.isCollapsed
            } else if !hiding {
                result.append(item)
            }
        }
        return result
    }

    private func addSection() {
        scheduleItems.append(ScheduleItem(title: "New Section", slides: [], isSectionHeader: true))
    }

    private func toggleSectionCollapse(_ item: ScheduleItem) {
        guard let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) else { return }
        scheduleItems[idx].isCollapsed.toggle()
    }

    // Every allSlides index belonging to the same schedule item as `index` — the bounds
    // Preview/Live step navigation clamps to, so "Next" can't wander from one song into
    // the next schedule item.
    private func slideIndices(inSameItemAs index: Int) -> [Int] {
        guard allSlides.indices.contains(index) else { return [] }
        let itemID = allSlides[index].itemID
        return allSlides.indices.filter { allSlides[$0].itemID == itemID }
    }

    private func stepPosition(currentIndex: Int, by offset: Int) -> Int? {
        let indices = slideIndices(inSameItemAs: currentIndex)
        guard let pos = indices.firstIndex(of: currentIndex) else { return nil }
        let newPos = pos + offset
        guard indices.indices.contains(newPos) else { return nil }
        return indices[newPos]
    }

    private func positionLabel(for currentIndex: Int) -> String {
        let indices = slideIndices(inSameItemAs: currentIndex)
        guard let pos = indices.firstIndex(of: currentIndex) else { return "" }
        return "\(pos + 1) / \(indices.count)"
    }

    private func previewStep(by offset: Int) {
        guard let newIndex = stepPosition(currentIndex: previewIndex, by: offset) else { return }
        previewCameraActive = false
        previewNDISourceName = nil
        previewIndex = newIndex
        updatePreviewContent()
    }

    private func liveStep(by offset: Int) {
        guard let newIndex = stepPosition(currentIndex: liveIndex, by: offset) else { return }
        liveCameraActive = false
        liveNDISourceName = nil
        liveIndex = newIndex
        liveIsDetached = false
        updateLiveContent()
    }

    private func iconName(for kind: SlideMediaKind) -> String {
        switch kind {
        case .image: return "photo"
        case .video: return "film"
        case .mjpegStream: return "video"
        case .presentation: return "rectangle.on.rectangle"
        }
    }

    @ViewBuilder
    private func slideStepControls(currentIndex: Int, onStep: @escaping (Int) -> Void) -> some View {
        HStack {
            Button(action: { onStep(-1) }) {
                Image(systemName: "chevron.left")
            }
            .disabled(stepPosition(currentIndex: currentIndex, by: -1) == nil)

            Spacer()
            Text(positionLabel(for: currentIndex))
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()

            Button(action: { onStep(1) }) {
                Image(systemName: "chevron.right")
            }
            .disabled(stepPosition(currentIndex: currentIndex, by: 1) == nil)
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func slideThumbnailStrip(currentIndex: Int, accentColor: Color, onSelect: @escaping (Int) -> Void) -> some View {
        let indices = slideIndices(inSameItemAs: currentIndex)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(indices, id: \.self) { idx in
                    let pair = allSlides[idx]
                    Button(action: { onSelect(idx) }) {
                        VStack(spacing: 2) {
                            if let mediaKind = pair.slide.mediaKind {
                                Image(systemName: iconName(for: mediaKind))
                                    .font(.system(size: 14))
                            }
                            Text(pair.slide.title.isEmpty ? "Slide" : pair.slide.title)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                        .frame(width: 72, height: 44)
                        .foregroundColor(.white)
                        .background(Color.black.opacity(0.3))
                        .cornerRadius(4)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(idx == currentIndex ? accentColor : Color.clear, lineWidth: 2)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .frame(height: 56)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                HSplitView {
                    scheduleColumn
                    previewColumn
                    liveColumn
                }
                .frame(minHeight: 320)

                resourceLibrary
                    .frame(minHeight: 160, idealHeight: 220)
            }
        }
        .onAppear {
            loadResourceItems()
            seedDefaultCameraSlots()
            loadAppState()
            updatePreviewContent()
            updateLiveContent()
            bibleLibrary.loadInstalledFromDisk()
            bibleLibrary.loadLanguageDefaults()
            Task { await bibleLibrary.installTwiBibles() }
            if selectedTranslationID == nil {
                selectedTranslationID = bibleLibrary.defaultTranslationID(forLanguageCode: serviceLanguageCode)
                    ?? bibleLibrary.installed.keys.sorted().first
            }
            cameraManager.refreshDevices()
            speechListener.onReferenceRecognized = { reference in
                handleSpokenReference(reference)
            }
            speechListener.onTranscriptChanged = { text in
                handleLiveQuotation(text)
            }
            speechListener.onUtteranceSettled = { text in
                handleUtteranceSettled(text)
            }
            speechListener.learnedPhrases = speechCorrections.phraseToBookCode
            setUpAutoDisplayOutput()
        }
        .onChange(of: speechCorrections.phraseToBookCode) { _, newValue in
            speechListener.learnedPhrases = newValue
        }
        .onChange(of: resourceItems) { _, _ in
            saveResourceItems()
        }
        .onChange(of: scheduleItems) { _, _ in
            saveAppState()
        }
        .onChange(of: logoImageURL) { _, _ in
            saveAppState()
        }
        .onChange(of: logoResourceID) { _, _ in
            saveAppState()
        }
        .onChange(of: categoryBackgrounds) { _, _ in
            saveAppState()
        }
        .sheet(isPresented: $showingBibleManager) {
            BibleManagerView(library: bibleLibrary)
        }
        .sheet(item: $editingItem) { item in
            EditScheduleItemView(item: item) { updated in
                if let idx = scheduleItems.firstIndex(where: { $0.id == updated.id }) {
                    scheduleItems[idx] = updated
                    updatePreviewContent()
                    updateLiveContent()
                }
                editingItem = nil
            } onCancel: {
                editingItem = nil
            }
        }
        .sheet(isPresented: Binding(
            get: { !scheduleChangeCandidates.isEmpty },
            set: { if !$0 { scheduleChangeCandidates = [] } }
        )) {
            ScheduleChangesReviewView(candidates: $scheduleChangeCandidates) { selected in
                for candidate in selected {
                    applyScheduleChange(candidate)
                }
                scheduleChangeCandidates = []
            } onCancel: {
                scheduleChangeCandidates = []
            }
        }
        .sheet(item: $renamingScheduleItem) { item in
            RenameResourceView(name: item.title) { newName in
                if let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) {
                    scheduleItems[idx].title = newName
                }
                renamingScheduleItem = nil
            } onCancel: {
                renamingScheduleItem = nil
            }
        }
        .sheet(item: $noteEditingItem) { item in
            EditNoteView(note: item.note) { newNote in
                if let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) {
                    scheduleItems[idx].note = newNote
                }
                noteEditingItem = nil
            } onCancel: {
                noteEditingItem = nil
            }
        }
        .sheet(item: $propertiesItem) { item in
            ResourcePropertiesView(item: item) { updated in
                if let idx = resourceItems.firstIndex(where: { $0.id == updated.id }) {
                    resourceItems[idx] = updated
                }
                propertiesItem = nil
            } onCancel: {
                propertiesItem = nil
            }
        }
        .sheet(isPresented: $showingCameraSetup) {
            CameraSourcesSetupView()
        }
        .sheet(isPresented: $showingPronunciationTraining, onDismiss: {
            if trainingStartedListening { speechListener.stop() }
            trainingStartedListening = false
        }) {
            PronunciationTrainingView(speechListener: speechListener) { phrase, bookCode in
                speechCorrections.learn(phrase: phrase, bookCode: bookCode)
                speechListener.learnedPhrases = speechCorrections.phraseToBookCode
            }
        }
        .sheet(item: $editingSongItem) { item in
            EditSongResourceView(item: item) { updated in
                if let idx = resourceItems.firstIndex(where: { $0.id == updated.id }) {
                    resourceItems[idx] = updated
                }
                editingSongItem = nil
            } onCancel: {
                // Cancelling the editor on a brand-new, untouched song shouldn't leave an
                // empty "New Song" behind in the library.
                if item.title == "New Song", item.songAuthor == nil, item.songCategoryTag == nil,
                   (item.songSlides ?? []).allSatisfy({ $0.content.isEmpty }) {
                    resourceItems.removeAll { $0.id == item.id }
                }
                editingSongItem = nil
            }
        }
        .sheet(item: $renamingItem) { item in
            RenameResourceView(name: item.title) { newName in
                if let idx = resourceItems.firstIndex(where: { $0.id == item.id }) {
                    resourceItems[idx].title = newName
                }
                renamingItem = nil
            } onCancel: {
                renamingItem = nil
            }
        }
        .sheet(isPresented: $showingBibleSettings) {
            BibleSettingsView(
                bibleLibrary: bibleLibrary,
                serviceLanguageCode: $serviceLanguageCode,
                onDone: { showingBibleSettings = false }
            )
        }
        .sheet(isPresented: $showingOptions) {
            ScreenSetupView(
                availableDisplays: availableDisplays,
                operatorScreenIDRaw: $operatorScreenIDRaw,
                mainOutputScreenIDRaw: $mainOutputScreenIDRaw,
                foldbackScreenIDRaw: $foldbackScreenIDRaw,
                presentationAspectRatioRaw: $presentationAspectRatioRaw,
                autoOpenDisplayOutput: $autoOpenDisplayOutput,
                onDone: {
                    applyOperatorScreen()
                    showingOptions = false
                }
            )
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    ZStack {
                        Circle().fill(Color.purple).frame(width: 22, height: 22)
                        Text("EP").font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                    }
                    Text("EasyPro").font(.subheadline).bold()
                }
                .padding(.trailing, 8)

                HStack(spacing: 4) {
                    Menu("File") {
                        Button("New Schedule") { newSchedule() }
                        Button("Open Schedule...") { openSchedule() }
                        Divider()
                        Button("Save Schedule") { saveSchedule() }
                        Button("Save Schedule As...") { saveScheduleAs() }
                        if !recentScheduleURLs.isEmpty {
                            Menu("Recent Schedules") {
                                ForEach(recentScheduleURLs, id: \.self) { url in
                                    Button(url.deletingPathExtension().lastPathComponent) {
                                        loadSchedulePackage(from: url, merge: false)
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("Import Schedule...") { importSchedule() }
                        Divider()
                        Button("Close Schedule") { newSchedule() }
                    }
                    Menu("Edit") {
                        Button("Options...") { showingOptions = true }
                        Button("Bible Settings...") { showingBibleSettings = true }
                    }
                    Menu("Live") {
                        Button("Go Live") { goLive() }
                        Button(isBlackout ? "Clear Black" : "Black") { toggleBlack() }
                        Button(isLogoActive ? "Hide Logo" : "Show Logo") { toggleLogo() }
                        Divider()
                        Button("Open Display Output...") { openLiveOutputWindow() }
                        Button("Open Foldback Display...") { openFoldbackWindow() }
                            .disabled(resolvedFoldbackScreen() == nil)
                    }
                    Menu("Help") {
                        Button("Camera Sources Setup...") { showingCameraSetup = true }
                        Button("Train Pronunciations...") { openPronunciationTraining() }
                    }
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .font(.system(size: 12))
                .fixedSize()

                Spacer()

                Button("Go Live") { goLive() }
                    .tint(.green)
                    .buttonStyle(.borderedProminent)

                Button(action: toggleLogo) {
                    Label("Logo", systemImage: "photo")
                }
                .tint(isLogoActive ? .blue : .gray)
                .buttonStyle(.borderedProminent)

                Button(isBlackout ? "Clear" : "Black") { toggleBlack() }
                    .tint(isBlackout ? .red : .gray)
                    .buttonStyle(.borderedProminent)

                // No .popover on this button, deliberately — it used to share one with the
                // info panel below, and AppKit's outside-click dismissal for that popover would
                // often eat the very click meant to toggle listening, so the button could take
                // two or three tries to actually respond. This one now does nothing but toggle.
                Button(action: toggleListening) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(speechListener.wantsListening ? Color.red : Color.gray)
                            .frame(width: 8, height: 8)
                        Image(systemName: speechListener.wantsListening ? "mic.fill" : "mic")
                        Text(speechListener.wantsListening ? "LISTENING" : "LISTENING OFF")
                            .font(.caption).bold()
                    }
                }
                .tint(speechListener.wantsListening ? .red : .gray)
                .buttonStyle(.borderedProminent)
                .help("Click to turn AI Scripture listening on or off")

                // Separate button for the status/settings panel, shown only on request (or
                // automatically for something that actually needs attention — an error, or a
                // detection awaiting confirmation) rather than glued open for the entire time
                // listening happens to be on.
                Button(action: { showListeningInfo.toggle() }) {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderedProminent)
                .tint(.gray)
                .help("AI Scripture Assistant status and settings")
                .popover(isPresented: Binding(
                    get: { showListeningInfo || speechListener.errorMessage != nil || pendingScriptureDetection != nil },
                    set: { newValue in
                        if !newValue {
                            showListeningInfo = false
                            speechListener.errorMessage = nil
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 6) {
                        AudioInputPicker(listener: speechListener)
                        Divider()
                        if let error = speechListener.errorMessage {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                        } else {
                            HStack {
                                Text("AI Scripture Assistant").font(.callout).bold()
                                Spacer()
                                Picker("", selection: $scriptureAssistModeRaw) {
                                    ForEach(ScriptureAssistMode.allCases) { mode in
                                        Text(mode.rawValue).tag(mode.rawValue)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                .frame(width: 160)
                            }
                            Text(scriptureAssistMode == .assisted
                                 ? "Every detection waits for you to confirm before it goes live."
                                 : "A bare, exact reference (\"John 3:16\") goes live on its own; anything ambiguous still waits for you.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let translationID = activeScriptureTranslationID, let bible = bibleLibrary.installed[translationID] {
                                Text("Using: \(bible.translation.language) — \(bible.translation.name)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            Divider()

                            Text("Listening for a Bible reference (e.g. \"John 3:16\")...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("Heard: \"\(speechListener.lastHeardText)\"")
                                .font(.callout)

                            if let detection = pendingScriptureDetection {
                                Divider()
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(detection.isExplicitReference ? "AI Found" : "AI Guess — please confirm", systemImage: "sparkles")
                                        .font(.caption).bold()
                                        .foregroundColor(detection.isExplicitReference ? .green : .orange)
                                    Text("\(detection.verse.book) \(detection.verse.chapter):\(detection.verse.verse)")
                                        .font(.callout).bold()
                                    Text(detection.verse.text)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(3)
                                    if !detection.isExplicitReference {
                                        Text("Match: \(Int(detection.matchScore * 100))% word overlap with \"\(detection.sourceText)\"")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    if !detection.alternates.isEmpty {
                                        Text("Other possibilities:").font(.caption2).foregroundColor(.secondary)
                                        ForEach(detection.alternates, id: \.id) { alt in
                                            Button("\(alt.book) \(alt.chapter):\(alt.verse)") { selectAlternateDetection(alt) }
                                                .font(.caption)
                                        }
                                    }
                                    HStack {
                                        Button("Ignore") { ignoreScriptureDetection() }
                                        Spacer()
                                        Button("Show Live") { confirmScriptureDetection() }
                                            .buttonStyle(.borderedProminent)
                                            .tint(.green)
                                    }
                                }
                                .padding(8)
                                .background(Color.accentColor.opacity(0.1))
                                .cornerRadius(6)
                            } else if let ref = speechListener.lastRecognizedReference {
                                Text("Matched: \(ref.bookName) \(ref.chapter):\(ref.verse)")
                                    .font(.callout).bold()
                                    .foregroundColor(.green)
                            }

                            if !speechListener.lastHeardText.isEmpty {
                                Divider()
                                Text("Wrong or no match? Teach it the right book — it'll remember this pronunciation next time:")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                HStack {
                                    Picker("Book", selection: $teachSelectedBookCode) {
                                        Text("Pick a book...").tag("")
                                        ForEach(SpeechScriptureListener.allBooks) { book in
                                            Text(book.name).tag(book.code)
                                        }
                                    }
                                    .labelsHidden()
                                    Button("Teach") { teachCorrection() }
                                        .disabled(teachSelectedBookCode.isEmpty)
                                }
                            }

                            if !speechCorrections.phraseToBookCode.isEmpty {
                                Text("\(speechCorrections.phraseToBookCode.count) pronunciation(s) learned so far")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            if !scriptureHistory.isEmpty {
                                Divider()
                                Text("History — click to show again").font(.caption2).foregroundColor(.secondary)
                                ForEach(scriptureHistory.prefix(5)) { entry in
                                    Button {
                                        recallScriptureHistory(entry)
                                    } label: {
                                        HStack {
                                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.caption2)
                                            Text("\(entry.verse.book) \(entry.verse.chapter):\(entry.verse.verse)").font(.caption)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(width: 340, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private func goLive() {
        liveIsDetached = false
        liveIndex = previewIndex
        liveContent = previewContent
        liveMedia = previewMedia
        liveBackgroundURL = previewBackgroundURL
        liveCameraActive = previewCameraActive
        liveNDISourceName = previewNDISourceName
        isBlackout = false
        // Deliberately NOT clearing isLogoActive here — while the logo is showing, going live
        // updates what's queued up underneath but must stay hidden behind the logo until the
        // operator explicitly clicks "Hide Logo". Otherwise content punches through unannounced
        // the moment anything is double-clicked, with no chance to hide the logo first.
    }

    private func toggleBlack() {
        isBlackout.toggle()
        isLogoActive = false
    }

    private func toggleLogo() {
        isLogoActive.toggle()
        isBlackout = false
    }

    private func toggleListening() {
        if speechListener.isListening || speechListener.wantsListening {
            speechListener.stop()
            return
        }
        // Checks activeScriptureTranslationID (the Service Bible Language default), not the
        // Scriptures tab's manual selection — those diverged once Bible Settings shipped, and
        // this guard was still checking the old one, blocking listening from starting even
        // when a perfectly good default translation was already configured.
        guard activeScriptureTranslationID != nil, !bibleLibrary.installed.isEmpty else {
            showScheduleAlert("No Bible Downloaded", "Download and select a Bible translation in Manage Bibles before using voice-activated references.")
            return
        }
        speechListener.requestAuthorization { granted in
            if granted {
                // Dedup keys from a previous listening session must not carry over — otherwise
                // a phrase-search match that already fired once before Stop was clicked would
                // silently never fire again after Start, even in a brand new session.
                lastFiredPhraseKey = nil
                speechListener.start()
            } else {
                showScheduleAlert("Permission Needed", "Microphone and Speech Recognition access are required. Enable them for EasyPro in System Settings > Privacy & Security.")
            }
        }
    }

    private func openPronunciationTraining() {
        guard !speechListener.isListening else {
            trainingStartedListening = false
            showingPronunciationTraining = true
            return
        }
        speechListener.requestAuthorization { granted in
            if granted {
                trainingStartedListening = true
                showingPronunciationTraining = true
            } else {
                showScheduleAlert("Permission Needed", "Microphone and Speech Recognition access are required. Enable them for EasyPro in System Settings > Privacy & Security.")
            }
        }
    }

    private func teachCorrection() {
        guard !teachSelectedBookCode.isEmpty else { return }
        let phrase = SpeechScriptureListener.leadingPhrase(from: speechListener.lastHeardText)
        guard !phrase.isEmpty else { return }
        speechCorrections.learn(phrase: phrase, bookCode: teachSelectedBookCode)
        speechListener.learnedPhrases = speechCorrections.phraseToBookCode
        if let reference = SpeechScriptureListener.parseSpokenReference(speechListener.lastHeardText, learnedPhrases: speechListener.learnedPhrases) {
            speechListener.lastRecognizedReference = reference
            handleSpokenReference(reference, forcePresent: true)
        }
        teachSelectedBookCode = ""
    }

    private func content(for pair: (itemID: UUID, itemTitle: String, category: ItemCategory, slide: ScheduleSlide)) -> String {
        "\(pair.itemTitle)\n\(pair.slide.title)\n\n\(pair.slide.content)"
    }

    private func updatePreviewContent() {
        guard allSlides.indices.contains(previewIndex) else { return }
        let pair = allSlides[previewIndex]
        previewContent = content(for: pair)
        selectedSlideID = pair.slide.id
        if let url = pair.slide.mediaURL, let kind = pair.slide.mediaKind {
            previewMedia = SlideMedia(url: url, kind: kind)
            previewBackgroundURL = nil
        } else {
            previewMedia = nil
            previewBackgroundURL = categoryBackgrounds[pair.category]
        }
    }

    private func updateLiveContent() {
        guard !liveIsDetached else { return }
        guard allSlides.indices.contains(liveIndex) else { return }
        let pair = allSlides[liveIndex]
        liveContent = content(for: pair)
        if let url = pair.slide.mediaURL, let kind = pair.slide.mediaKind {
            liveMedia = SlideMedia(url: url, kind: kind)
            liveBackgroundURL = nil
        } else {
            liveMedia = nil
            liveBackgroundURL = categoryBackgrounds[pair.category]
        }
    }

    private func addBlankScheduleItem() {
        let item = ScheduleItem(title: "New Item \(scheduleItems.count + 1)", slides: [
            ScheduleSlide(title: "Slide 1", content: "")
        ])
        scheduleItems.append(item)
        expandedItems.insert(item.id)
        if let first = item.slides.first {
            previewSlide(first, itemTitle: item.title)
        }
    }

    private func deleteScheduleItem(_ item: ScheduleItem) {
        let previewID = allSlides.indices.contains(previewIndex) ? allSlides[previewIndex].slide.id : nil
        let liveID = allSlides.indices.contains(liveIndex) ? allSlides[liveIndex].slide.id : nil
        scheduleItems.removeAll { $0.id == item.id }
        expandedItems.remove(item.id)
        // Indices are positions in the flattened slide list, so re-find the same slides (or
        // clamp if they were deleted) instead of drifting onto whatever shifted into place.
        let lastIndex = max(allSlides.count - 1, 0)
        previewIndex = previewID.flatMap { id in allSlides.firstIndex { $0.slide.id == id } } ?? min(previewIndex, lastIndex)
        liveIndex = liveID.flatMap { id in allSlides.firstIndex { $0.slide.id == id } } ?? min(liveIndex, lastIndex)
        updatePreviewContent()
        if liveID == nil || allSlides.contains(where: { $0.slide.id == liveID }) { updateLiveContent() }
    }

    private func duplicateScheduleItem(_ item: ScheduleItem) {
        guard let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) else { return }
        let copy = ScheduleItem(
            title: item.title + " Copy",
            slides: item.slides.map { ScheduleSlide(title: $0.title, content: $0.content, mediaURL: $0.mediaURL, mediaKind: $0.mediaKind) },
            category: item.category,
            note: item.note,
            resourceID: item.resourceID,
            isSectionHeader: item.isSectionHeader,
            isCollapsed: item.isCollapsed
        )
        scheduleItems.insert(copy, at: idx + 1)
    }

    private func moveScheduleItem(_ item: ScheduleItem, by offset: Int) {
        guard let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) else { return }
        let newIdx = idx + offset
        guard scheduleItems.indices.contains(newIdx) else { return }
        scheduleItems.swapAt(idx, newIdx)
    }

    private func canMoveScheduleItem(_ item: ScheduleItem, by offset: Int) -> Bool {
        guard let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) else { return false }
        return scheduleItems.indices.contains(idx + offset)
    }

    // The library's current lyrics for a linked resource, falling back the same way
    // addResourceItemToSchedule does when a song has no slides typed in yet.
    private func masterSlides(for resource: ResourceItem) -> [ScheduleSlide] {
        resource.songSlides?.isEmpty == false ? resource.songSlides! : [ScheduleSlide(title: resource.title, content: "")]
    }

    private func slideContentMatches(_ a: [ScheduleSlide], _ b: [ScheduleSlide]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { $0.title == $1.title && $0.content == $1.content }
    }

    private func checkScheduleForChanges() {
        var candidates: [ScheduleChangeCandidate] = []
        for item in scheduleItems {
            guard let resourceID = item.resourceID,
                  let resource = resourceItems.first(where: { $0.id == resourceID }) else { continue }
            let master = masterSlides(for: resource)
            if !slideContentMatches(item.slides, master) {
                candidates.append(ScheduleChangeCandidate(id: item.id, title: item.title, updatedSlides: master))
            }
        }

        if candidates.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Schedule Check Complete"
            alert.informativeText = "No changes detected. All \(scheduleItems.count) items are up to date."
            alert.runModal()
        } else {
            scheduleChangeCandidates = candidates
        }
    }

    // Called once per selected candidate the "Review Changes" sheet asked to update — leaves
    // any candidate the user unchecked exactly as they left it in the schedule.
    private func applyScheduleChange(_ candidate: ScheduleChangeCandidate) {
        guard let idx = scheduleItems.firstIndex(where: { $0.id == candidate.id }) else { return }
        scheduleItems[idx].slides = candidate.updatedSlides
        updatePreviewContent()
        updateLiveContent()
    }

    private func updateScheduleItemFromLibrary(_ item: ScheduleItem) {
        guard let resourceID = item.resourceID,
              let resource = resourceItems.first(where: { $0.id == resourceID }),
              let idx = scheduleItems.firstIndex(where: { $0.id == item.id }) else { return }
        scheduleItems[idx].slides = masterSlides(for: resource)
        updatePreviewContent()
        updateLiveContent()
    }

    private func isMediaItem(_ item: ScheduleItem) -> Bool {
        item.slides.contains { $0.mediaKind != nil }
    }

    private func setCategoryBackground(_ category: ItemCategory, url: URL) {
        categoryBackgrounds[category] = url
        updatePreviewContent()
        updateLiveContent()
    }

    // Storing the resource's id — not just a snapshotted URL — means editing that picture's
    // properties (rotation, opacity, scale, even renaming it) later keeps showing up on the
    // Logo automatically, since the render path looks the item up fresh each time instead of
    // caching a one-time copy of its file path.
    private func setAsLogo(_ item: ResourceItem) {
        logoResourceID = item.id
        logoImageURL = item.url
    }

    private var logoResourceItem: ResourceItem? {
        guard let logoResourceID else { return nil }
        return resourceItems.first { $0.id == logoResourceID }
    }

    private func deleteResourceItem(_ item: ResourceItem) {
        resourceItems.removeAll { $0.id == item.id }
    }

    private func duplicateResourceItem(_ item: ResourceItem) {
        var copy = item
        copy.id = UUID()
        copy.title = item.title + " copy"
        resourceItems.append(copy)
    }

    private func browseForPresentationFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let types = ["pptx", "ppt", "key"].compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK, let url = panel.url {
            addScheduleItem(from: url)
        }
    }

    private func browseForMediaFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie]
        if panel.runModal() == .OK, let url = panel.url {
            addScheduleItem(from: url)
        }
    }

    private func handleScheduleDrop(providers: [NSItemProvider]) -> Bool {
        var didHandle = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                didHandle = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    DispatchQueue.main.async {
                        addScheduleItem(from: url)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                didHandle = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { data, _ in
                    guard let data, let payload = try? JSONDecoder().decode(ScheduleDragPayload.self, from: data) else { return }
                    DispatchQueue.main.async {
                        handleScheduleDragPayload(payload)
                    }
                }
            }
        }
        return didHandle
    }

    private func handleScheduleDragPayload(_ payload: ScheduleDragPayload) {
        switch payload.kind {
        case "verse":
            guard let bookId = payload.bookId, let chapter = payload.chapter, let verseNumber = payload.verse,
                  let translationID = selectedTranslationID, let bible = bibleLibrary.installed[translationID],
                  let verse = bible.verses.first(where: { $0.bookId == bookId && $0.chapter == chapter && $0.verse == verseNumber })
            else { return }
            addVerseToSchedule(verse)
        case "song", "theme":
            if let idString = payload.resourceItemID, let id = UUID(uuidString: idString),
               let item = resourceItems.first(where: { $0.id == id }) {
                addResourceItemToSchedule(item)
            } else if let title = payload.title {
                let slide = ScheduleSlide(title: title, content: "")
                let item = ScheduleItem(title: title, slides: [slide], category: payload.kind == "song" ? .song : .other)
                scheduleItems.append(item)
                expandedItems.insert(item.id)
            }
        default:
            break
        }
    }

    private func dragProvider(for item: ResourceItem) -> NSItemProvider {
        if let url = item.url {
            return NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        guard item.category == .songs || item.category == .themes else {
            return NSItemProvider()
        }
        return dragProvider(for: ScheduleDragPayload(
            kind: item.category == .songs ? "song" : "theme",
            bookId: nil, chapter: nil, verse: nil,
            title: item.title,
            resourceItemID: item.id.uuidString
        ))
    }

    // Shared by drag-and-drop, multi-select "Add to Schedule", and the per-item context menu,
    // so every path for turning a resource into a schedule item behaves identically.
    private func addResourceItemToSchedule(_ item: ResourceItem) {
        if let url = item.url {
            addScheduleItem(from: url)
        } else if item.category == .songs || item.category == .themes {
            let slides = item.songSlides?.isEmpty == false ? item.songSlides! : [ScheduleSlide(title: item.title, content: "")]
            let newItem = ScheduleItem(title: item.title, slides: slides, category: item.category == .songs ? .song : .other, resourceID: item.id)
            scheduleItems.append(newItem)
            expandedItems.insert(newItem.id)
        }
    }

    private func createNewSong() {
        let item = ResourceItem(
            title: "New Song",
            category: .songs,
            songSlides: [ScheduleSlide(title: "Verse 1", content: "")]
        )
        resourceItems.append(item)
        editingSongItem = item
    }

    private func toggleResourceSelection(_ item: ResourceItem) {
        if selectedResourceIDs.contains(item.id) {
            selectedResourceIDs.remove(item.id)
        } else {
            selectedResourceIDs.insert(item.id)
        }
    }

    private func addSelectedResourcesToSchedule() {
        for item in resourceItems where selectedResourceIDs.contains(item.id) {
            addResourceItemToSchedule(item)
        }
        selectedResourceIDs.removeAll()
    }

    private func dragProvider(for payload: ScheduleDragPayload) -> NSItemProvider {
        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    private func addScheduleItem(from url: URL) {
        let ext = url.pathExtension.lowercased()
        let kind: SlideMediaKind
        let label: String
        if importableImageExtensions.contains(ext) {
            kind = .image
            label = "Image"
        } else if importableVideoExtensions.contains(ext) {
            kind = .video
            label = "Video"
        } else if importablePresentationExtensions.contains(ext) {
            kind = .presentation
            label = "Presentation"
        } else {
            return
        }

        let name = url.deletingPathExtension().lastPathComponent
        let slide = ScheduleSlide(
            title: name,
            content: "\(label): \(url.lastPathComponent)",
            mediaURL: url,
            mediaKind: kind
        )
        let item = ScheduleItem(title: name, slides: [slide])
        scheduleItems.append(item)
        expandedItems.insert(item.id)
        previewSlide(slide, itemTitle: item.title)

        // Split a PPTX/PPT/Keynote file into one real slide per slide, so the same Next/Previous
        // that already pages through song verses genuinely works on it. This has to happen for
        // every presentation type: QuickLook's embedded preview (used as the placeholder below,
        // and as the permanent fallback if conversion is unavailable/fails) draws its own
        // floating hover arrows for paging that this app cannot hook, hide, or drive — confirmed
        // by direct testing (keyDown forwarding, view-hierarchy introspection, and direct
        // scrollWheel invocation all had zero effect, and .compact style still shows them).
        guard kind == .presentation, ["pptx", "ppt", "key"].contains(ext) else { return }
        guard PresentationConverter.isAvailable else {
            offerLibreOfficeInstallOnce()
            return
        }
        convertPresentationToIndividualSlides(itemID: item.id, fileURL: url, placeholderSlideID: slide.id)
    }

    // Shared by the automatic attempt at import time and the manual "Convert to Individual
    // Slides" retry — the latter exists because conversion only ever runs once, at import: a
    // presentation added before LibreOffice was installed (or that failed to convert for any
    // other transient reason) would otherwise be stuck as a single, unpageable placeholder
    // forever, with no way to pick it back up short of deleting and re-adding the file.
    private func convertPresentationToIndividualSlides(itemID: UUID, fileURL: URL, placeholderSlideID: UUID) {
        // previewIndex/liveIndex are raw positions into allSlides, which is every schedule
        // item's slides flattened into one array — so replacing this item's 1-slide
        // placeholder with N real slides shifts the index of every slide that comes after
        // it. Capture what Preview/Live were ACTUALLY showing by slide ID now, so it can be
        // correctly re-resolved after the mutation instead of silently drifting to whatever
        // slide now happens to sit at the same stale numeric index.
        let previewSlideIDBefore = allSlides.indices.contains(previewIndex) ? allSlides[previewIndex].slide.id : nil
        let liveSlideIDBefore = allSlides.indices.contains(liveIndex) ? allSlides[liveIndex].slide.id : nil

        PresentationConverter.convertToSlideImages(fileURL: fileURL) { result in
            guard let idx = scheduleItems.firstIndex(where: { $0.id == itemID }) else { return }
            guard case .success(let imageURLs) = result, !imageURLs.isEmpty else {
                showScheduleAlert("Couldn't Split the Presentation", "It was added as a single item. If PowerPoint is open, save your work, quit it, then choose Convert to Individual Slides.")
                return
            }
            let slides = imageURLs.enumerated().map { index, imageURL in
                ScheduleSlide(title: "Slide \(index + 1)", content: "", mediaURL: imageURL, mediaKind: .image)
            }
            scheduleItems[idx].slides = slides

            // If a captured slide ID was this item's now-gone placeholder, land on the first
            // real slide instead; otherwise re-find the same slide it actually was.
            func resolvedID(from priorID: UUID?) -> UUID? {
                guard let priorID else { return nil }
                return priorID == placeholderSlideID ? slides.first?.id : priorID
            }

            if let targetID = resolvedID(from: previewSlideIDBefore),
               let newIndex = allSlides.firstIndex(where: { $0.slide.id == targetID }) {
                previewIndex = newIndex
                updatePreviewContent()
            }
            if let targetID = resolvedID(from: liveSlideIDBefore),
               let newIndex = allSlides.firstIndex(where: { $0.slide.id == targetID }) {
                liveIndex = newIndex
                updateLiveContent()
            }
        }
    }

    // A schedule item still sitting as its original single-slide presentation placeholder —
    // the state that only ever pages through the file's own baked-in navigation (or not at
    // all), rather than through this app's own per-slide Next/Previous and preview grid.
    private func isUnconvertedPresentation(_ item: ScheduleItem) -> Bool {
        guard item.slides.count == 1, let slide = item.slides.first,
              slide.mediaKind == .presentation, let url = slide.mediaURL else { return false }
        return ["pptx", "ppt", "key"].contains(url.pathExtension.lowercased())
    }

    private func retryPresentationConversion(for item: ScheduleItem) {
        guard let slide = item.slides.first, let url = slide.mediaURL else { return }
        guard PresentationConverter.isAvailable else {
            offerLibreOfficeInstallOnce()
            return
        }
        convertPresentationToIndividualSlides(itemID: item.id, fileURL: url, placeholderSlideID: slide.id)
    }

    // Only nag once per launch — repeatedly popping this alert for every PPTX imported in a
    // batch (or every relaunch) would be far more annoying than the missing feature itself.
    @State private var hasOfferedLibreOfficeInstall = false

    private func offerLibreOfficeInstallOnce() {
        guard !hasOfferedLibreOfficeInstall else { return }
        hasOfferedLibreOfficeInstall = true
        let alert = NSAlert()
        alert.messageText = "Enable Per-Slide Navigation for Presentation Files"
        alert.informativeText = "This presentation was added, but only as a single item — Next/Previous won't page through its individual slides. Installing LibreOffice (free) lets EasyPro split PowerPoint and Keynote files into real, individually-navigable slides automatically on import from now on."
        alert.addButton(withTitle: "Download LibreOffice")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://www.libreoffice.org/download/download-libreoffice/")!)
        }
    }

    // MARK: - Schedule column

    private var scheduleColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Schedule").font(.headline)
                Spacer()
                Menu {
                    Button("New Item") { addBlankScheduleItem() }
                    Button("New Section") { addSection() }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 20)
                .help("Add an item or section")
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)

            Text("Sunday Morning Service")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

            Divider()

            ZStack {
                List {
                    ForEach(displayedScheduleItems) { item in
                        if item.isSectionHeader {
                            sectionHeaderRow(item)
                        } else {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expandedItems.contains(item.id) },
                            set: { expanding in
                                if expanding { expandedItems.insert(item.id) } else { expandedItems.remove(item.id) }
                            }
                        )) {
                            ForEach(item.slides) { slide in
                                HStack(spacing: 6) {
                                    if slide.mediaKind == .image {
                                        Image(systemName: "photo").foregroundColor(.secondary)
                                    } else if slide.mediaKind == .video {
                                        Image(systemName: "film").foregroundColor(.secondary)
                                    } else if slide.mediaKind == .presentation {
                                        Image(systemName: "doc.richtext").foregroundColor(.secondary)
                                    }
                                    Text(slide.title)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.leading, 8)
                                .contentShape(Rectangle())
                                .listRowBackground(selectedSlideID == slide.id ? Color.accentColor.opacity(0.15) : Color.clear)
                                .onTapGesture(count: 2) {
                                    previewSlide(slide, itemTitle: item.title)
                                    goLive()
                                }
                                .onTapGesture(count: 1) { previewSlide(slide, itemTitle: item.title) }
                            }
                        } label: {
                            Text(item.title)
                                .fontWeight(.medium)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    if let first = item.slides.first {
                                        previewSlide(first, itemTitle: item.title)
                                        goLive()
                                    }
                                }
                                .onTapGesture(count: 1) {
                                    if let first = item.slides.first {
                                        previewSlide(first, itemTitle: item.title)
                                    }
                                }
                                .contextMenu {
                                    scheduleItemContextMenu(for: item)
                                }
                        }
                        }
                    }
                }
                .listStyle(.sidebar)
                .onDrop(of: [UTType.fileURL, UTType.plainText], isTargeted: $isScheduleDropTargeted, perform: handleScheduleDrop)

                if isScheduleDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .background(Color.accentColor.opacity(0.08))
                        .overlay(
                            Text("Drop a picture, video, PPTX, song, scripture verse, or theme to add to schedule")
                                .font(.caption)
                                .foregroundColor(.accentColor)
                        )
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(minWidth: 220, idealWidth: 260)
    }

    private func previewSlide(_ slide: ScheduleSlide, itemTitle: String) {
        previewCameraActive = false
        previewNDISourceName = nil
        if let idx = allSlides.firstIndex(where: { $0.slide.id == slide.id }) {
            previewIndex = idx
        }
        updatePreviewContent()
    }

    @ViewBuilder
    private func sectionHeaderRow(_ item: ScheduleItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: item.isCollapsed ? "chevron.right" : "chevron.down")
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(item.title.uppercased())
                .font(.caption)
                .fontWeight(.bold)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .listRowBackground(Color.secondary.opacity(0.12))
        .onTapGesture { toggleSectionCollapse(item) }
        .contextMenu {
            sectionHeaderContextMenu(for: item)
        }
    }

    @ViewBuilder
    private func sectionHeaderContextMenu(for item: ScheduleItem) -> some View {
        Button("Rename Section...") { renamingScheduleItem = item }
        Button(item.isCollapsed ? "Expand Section" : "Collapse Section") { toggleSectionCollapse(item) }

        Divider()

        Button("Move Up") { moveScheduleItem(item, by: -1) }
            .disabled(!canMoveScheduleItem(item, by: -1))
        Button("Move Down") { moveScheduleItem(item, by: 1) }
            .disabled(!canMoveScheduleItem(item, by: 1))

        Divider()

        Button("Delete Section", role: .destructive) { deleteScheduleItem(item) }
    }

    @ViewBuilder
    private func scheduleItemContextMenu(for item: ScheduleItem) -> some View {
        Button("Edit Item...") { editingItem = item }
        Button("Edit Note...") { noteEditingItem = item }
        if item.resourceID != nil {
            Button("Update from Library") { updateScheduleItemFromLibrary(item) }
        }
        Button("Duplicate") { duplicateScheduleItem(item) }
        Button("Remove From Schedule", role: .destructive) { deleteScheduleItem(item) }

        Divider()

        if isMediaItem(item) {
            if let slide = item.slides.first, let mediaURL = slide.mediaURL, slide.mediaKind != .presentation {
                Menu("Set as Background") {
                    ForEach(ItemCategory.backgroundTargets) { category in
                        Button(category.rawValue) { setCategoryBackground(category, url: mediaURL) }
                    }
                }
            }
            if isUnconvertedPresentation(item) {
                Button("Convert to Individual Slides") { retryPresentationConversion(for: item) }
            }
        } else {
            Menu("Add Item") {
                Button("New Blank Presentation...") { addBlankScheduleItem() }
                Button("Browse for Presentation File...") { browseForPresentationFile() }
                Button("Browse for Media File...") { browseForMediaFile() }
            }
        }

        Button("Move Up") { moveScheduleItem(item, by: -1) }
            .disabled(!canMoveScheduleItem(item, by: -1))
        Button("Move Down") { moveScheduleItem(item, by: 1) }
            .disabled(!canMoveScheduleItem(item, by: 1))

        if !isMediaItem(item) {
            Divider()
            Button("Check Schedule for Changes") { checkScheduleForChanges() }
        }
    }

    // MARK: - Preview column

    // Default look for a grid thumbnail whose item has no custom category background set —
    // an actual gradient rather than flat black so the grid reads as slide art even before
    // the operator has picked a background image, similar to a themed slide deck.
    private static let previewThumbnailGradient = LinearGradient(
        colors: [Color(red: 0.20, green: 0.24, blue: 0.55), Color(red: 0.32, green: 0.18, blue: 0.5)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    @ViewBuilder
    private func previewGridThumbnail(_ idx: Int) -> some View {
        let pair = allSlides[idx]
        let isSelected = idx == previewIndex
        VStack(spacing: 4) {
            ZStack {
                if let bg = categoryBackgrounds[pair.category], !isVideoFile(bg), let nsImage = NSImage(contentsOf: bg) {
                    Image(nsImage: nsImage).resizable().scaledToFill()
                    Color.black.opacity(0.3)
                } else {
                    Self.previewThumbnailGradient
                }
                if let mediaKind = pair.slide.mediaKind {
                    // A converted presentation slide (or any imported picture) is a real image
                    // file — show the actual picture, not just a generic icon, so the grid reads
                    // as the deck's real content the same way the text-slide tiles do. Video
                    // still falls back to an icon: grabbing a representative frame would need a
                    // separate AVAssetImageGenerator pass per thumbnail, which isn't worth the
                    // cost just for a grid preview.
                    if mediaKind == .image, let url = pair.slide.mediaURL, let nsImage = NSImage(contentsOf: url) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                    } else {
                        Image(systemName: iconName(for: mediaKind))
                            .font(.system(size: 20))
                            .foregroundColor(.white)
                    }
                } else {
                    Text(pair.slide.content)
                        .font(.system(size: 12))
                        .lineLimit(5)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .padding(8)
                }
            }
            .aspectRatio(presentationAspectRatio.ratio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )

            Text(pair.slide.title.isEmpty ? "Slide" : pair.slide.title)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            previewCameraActive = false
            previewNDISourceName = nil
            previewIndex = idx
            updatePreviewContent()
        }
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Preview").font(.headline)
                Spacer()
                Button(action: goLive) {
                    Image(systemName: "play.fill")
                }
                .help("Send Preview to Live")

                Button(action: {
                    previewMedia?.isMuted.toggle()
                }) {
                    Image(systemName: previewMedia?.isMuted == true ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .disabled(previewMedia?.kind != .video)
                .help("Mute/unmute this preview's video audio")

                Menu {
                    Button("Go Live") { goLive() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.top, 10)

            // Every slide belonging to the currently previewed item, laid out as a grid so the
            // whole song/reading is scannable at a glance — tap any tile to load it into
            // Preview Output below without touching what's actually Live.
            let gridIndices = slideIndices(inSameItemAs: previewIndex)
            if !gridIndices.isEmpty {
                ScrollView {
                    // Sized noticeably larger than a typical thumbnail grid — a chart-heavy
                    // slide (two dense text columns, small axis labels) is genuinely illegible
                    // at ~100-140pt regardless of source resolution; there's simply no room to
                    // resolve that much detail. This is as small as a tile can be while a
                    // slide like that stays readable at a glance.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 240), spacing: 10)], spacing: 10) {
                        ForEach(gridIndices, id: \.self) { idx in
                            previewGridThumbnail(idx)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .frame(minHeight: 160, maxHeight: 340)
            }

            Text("Preview Output")
                .font(.caption).bold()
                .foregroundColor(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 4)

            ZStack {
                Color.black
                if previewCameraActive {
                    CameraPreviewView(session: cameraManager.session)
                } else if let name = previewNDISourceName {
                    NDIStreamView(sourceName: name).id(name)
                } else if let media = previewMedia, media.kind == .image, let nsImage = NSImage(contentsOf: media.url) {
                    ScaledMediaImage(nsImage: nsImage, scaleMode: media.scaleMode, opacity: media.opacity, rotationDegrees: media.rotationDegrees, padding: 8)
                } else if let media = previewMedia, media.kind == .video {
                    VideoPreview(url: media.url, showsControls: true, volume: media.volume, isMuted: media.isMuted, playbackMode: media.playbackMode, markInSeconds: media.markInSeconds, markOutSeconds: media.markOutSeconds, scaleMode: media.scaleMode)
                } else if let media = previewMedia, media.kind == .mjpegStream {
                    MJPEGStreamView(url: media.url).id(media.url)
                } else if let media = previewMedia, media.kind == .presentation {
                    QuickLookPreview(url: media.url, showsControls: true)
                } else {
                    ZStack {
                        if let bg = previewBackgroundURL {
                            if isVideoFile(bg) {
                                VideoPreview(url: bg, showsControls: false)
                            } else if let nsImage = NSImage(contentsOf: bg) {
                                Image(nsImage: nsImage).resizable().scaledToFill().clipped()
                            }
                            Color.black.opacity(0.35)
                        }
                        Text(previewContent)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                            .padding()
                    }
                }
            }
            .aspectRatio(presentationAspectRatio.ratio, contentMode: .fit)
            .cornerRadius(6)
            .padding(.horizontal, 10)
            .frame(minHeight: 160)

            if previewMedia?.kind == .presentation {
                Text(PresentationConverter.isAvailable
                     ? "Only the first page is shown here. Add it to the Schedule, then right-click it and choose \"Convert to Individual Slides\" to page through the rest."
                     : "Install LibreOffice to page through this file's own slides.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            }

            if !gridIndices.isEmpty {
                slideStepControls(currentIndex: previewIndex) { previewStep(by: $0) }
            }

            Spacer()
        }
        .frame(minWidth: 260, idealWidth: 340)
    }

    // MARK: - Live column

    private var liveColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Live").font(.headline)
                Spacer()
                HStack(spacing: 4) {
                    Circle()
                        .fill(isBlackout ? Color.gray : Color.red)
                        .frame(width: 8, height: 8)
                    Text(isBlackout ? "BLACK" : "ON AIR")
                        .font(.caption2).bold()
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)

            ZStack {
                Color.black
                if isBlackout {
                    EmptyView()
                } else if isLogoActive {
                    // Looked up fresh from resourceItems each render (not a one-time snapshot)
                    // so editing this picture's rotation/opacity/scale later still shows up.
                    if let logoURL = logoResourceItem?.url ?? logoImageURL, let nsImage = NSImage(contentsOf: logoURL) {
                        ScaledMediaImage(
                            nsImage: nsImage,
                            scaleMode: logoResourceItem?.scaleMode ?? .fit,
                            opacity: logoResourceItem?.opacity ?? 1.0,
                            rotationDegrees: logoResourceItem?.rotationDegrees ?? 0,
                            padding: 16
                        )
                    } else {
                        VStack {
                            Image(systemName: "photo.fill").font(.system(size: 30))
                            Text("CHURCH LOGO").font(.headline)
                        }
                        .foregroundColor(.white)
                    }
                } else if liveCameraActive {
                    CameraPreviewView(session: cameraManager.session)
                } else if let name = liveNDISourceName {
                    NDIStreamView(sourceName: name).id(name)
                } else if let media = liveMedia, media.kind == .image, let nsImage = NSImage(contentsOf: media.url) {
                    ScaledMediaImage(nsImage: nsImage, scaleMode: media.scaleMode, opacity: media.opacity, rotationDegrees: media.rotationDegrees, padding: 8)
                } else if let media = liveMedia, media.kind == .video {
                    VideoPreview(url: media.url, showsControls: false, volume: media.volume, isMuted: media.isMuted, playbackMode: media.playbackMode, markInSeconds: media.markInSeconds, markOutSeconds: media.markOutSeconds, scaleMode: media.scaleMode)
                } else if let media = liveMedia, media.kind == .mjpegStream {
                    MJPEGStreamView(url: media.url).id(media.url)
                } else if let media = liveMedia, media.kind == .presentation {
                    QuickLookPreview(url: media.url, showsControls: false)
                } else {
                    ZStack {
                        if let bg = liveBackgroundURL {
                            if isVideoFile(bg) {
                                VideoPreview(url: bg, showsControls: false)
                            } else if let nsImage = NSImage(contentsOf: bg) {
                                Image(nsImage: nsImage).resizable().scaledToFill().clipped()
                            }
                            Color.black.opacity(0.35)
                        }
                        Text(liveContent.uppercased())
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                            .fontWeight(.bold)
                            .padding()
                    }
                }
            }
            .aspectRatio(presentationAspectRatio.ratio, contentMode: .fit)
            .cornerRadius(6)
            .padding(.horizontal, 10)
            .frame(minHeight: 180)

            if liveMedia?.kind == .presentation {
                Text(PresentationConverter.isAvailable
                     ? "Only the first page is shown here. Right-click it in the Schedule and choose \"Convert to Individual Slides\" to page through the rest."
                     : "Install LibreOffice to page through this file's own slides.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            }

            if !isBlackout && !isLogoActive && !slideIndices(inSameItemAs: liveIndex).isEmpty {
                slideStepControls(currentIndex: liveIndex) { liveStep(by: $0) }
                slideThumbnailStrip(currentIndex: liveIndex, accentColor: .red) { idx in
                    liveCameraActive = false
                    liveNDISourceName = nil
                    liveIndex = idx
                    liveIsDetached = false
                    updateLiveContent()
                }
            }

            Spacer()
        }
        .frame(minWidth: 260, idealWidth: 340)
    }

    // MARK: - Resource library

    private var resourceLibrary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(ResourceCategory.allCases) { category in
                    Button(action: { selectedCategory = category }) {
                        Label(category.rawValue, systemImage: category.icon)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .background(selectedCategory == category ? Color.accentColor.opacity(0.2) : Color.clear)
                    .cornerRadius(6)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            if selectedCategory == .scriptures {
                scriptureBrowser
            } else if selectedCategory == .cameras {
                cameraBrowser
            } else {
                ZStack {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                            TextField("Search resources, songs, Bible verses, videos...", text: $searchText)
                                .textFieldStyle(.roundedBorder)

                            if selectedCategory == .pictures || selectedCategory == .videos || selectedCategory == .presentations || selectedCategory == .themes {
                                Button(action: { importMediaFile() }) {
                                    Image(systemName: "plus")
                                }
                                .help("Import a picture, video, or presentation file")
                            } else if selectedCategory == .songs {
                                Button(action: { createNewSong() }) {
                                    Image(systemName: "plus")
                                }
                                .help("Create a new song")
                            }
                        }
                        .padding(.horizontal, 10)

                        if !selectedResourceIDs.isEmpty {
                            HStack {
                                Text("\(selectedResourceIDs.count) selected")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button("Clear") { selectedResourceIDs.removeAll() }
                                Button("Add to Schedule") { addSelectedResourcesToSchedule() }
                                    .buttonStyle(.borderedProminent)
                            }
                            .padding(.horizontal, 10)
                        } else {
                            Text("Tip: drag a file from the Finder/Desktop straight in here to import it, drag an item into the Schedule list, or ⌘-click to select several and use \"Add to Schedule.\"")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 10)
                        }

                        if searchText.isEmpty {
                            if selectedCategory == .songs {
                                songListView(items: filteredResourceItems)
                            } else {
                                ScrollView {
                                    resourceGrid(items: filteredResourceItems)
                                }
                            }
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(ResourceCategory.allCases) { category in
                                        if let items = searchResultsByCategory[category], !items.isEmpty {
                                            Text(category.rawValue)
                                                .font(.subheadline).bold()
                                                .padding(.horizontal, 10)
                                            if category == .songs {
                                                songListView(items: items)
                                                    .frame(height: min(CGFloat(items.count) * 32 + 32, 260))
                                            } else {
                                                resourceGrid(items: items)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .onDrop(of: [UTType.fileURL], isTargeted: $isResourceLibraryDropTargeted, perform: handleResourceLibraryDrop)

                    if isResourceLibraryDropTargeted {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                            .background(Color.accentColor.opacity(0.08))
                            .overlay(
                                Text("Drop to import into \(selectedCategory.rawValue)")
                                    .font(.caption)
                                    .foregroundColor(.accentColor)
                            )
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .padding(.bottom, 8)
        .background(Color(NSColor.underPageBackgroundColor))
        .onChange(of: selectedCategory) { _, _ in
            selectedResourceIDs.removeAll()
        }
    }

    // MARK: - Scripture browser

    private var currentBible: DownloadedBible? {
        guard let id = selectedTranslationID else { return nil }
        return bibleLibrary.installed[id]
    }

    private var currentBooks: [BibleBook] {
        currentBible?.books ?? []
    }

    private var currentBookID: String? {
        selectedBookID ?? currentBooks.first?.id
    }

    private var chaptersInSelectedBook: Int {
        guard let bookID = currentBookID, let bible = currentBible else { return 0 }
        return bible.verses.filter { $0.bookId == bookID }.map(\.chapter).max() ?? 0
    }

    private var versesForSelection: [BibleVerseRecord] {
        guard let bible = currentBible else { return [] }
        if !scriptureSearchText.isEmpty {
            return Array(bible.verses.filter { $0.text.localizedCaseInsensitiveContains(scriptureSearchText) }.prefix(200))
        }
        guard let bookID = currentBookID else { return [] }
        return bible.verses.filter { $0.bookId == bookID && $0.chapter == selectedChapter }
    }

    private var cameraBrowser: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local & Continuity Cameras").font(.subheadline).bold()
                Spacer()
                Button("Setup...") { showingCameraSetup = true }
                    .help("Check which camera-bridge apps (Iriun, OBS, DroidCam) are installed on this Mac, and get official download links for any that are missing")
                Button(action: { cameraManager.refreshDevices() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh camera list")
            }
            .padding(.horizontal, 10)

            if cameraManager.availableDevices.isEmpty {
                Text("No cameras detected. Connect a camera or USB webcam, or bring a paired iPhone nearby for Continuity Camera.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(cameraManager.availableDevices) { device in
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                                    Image(systemName: cameraIcon(for: device.kind))
                                        .font(.system(size: 22))
                                        .foregroundColor(.secondary)
                                }
                                .frame(width: 120, height: 70)
                                Text(device.name)
                                    .font(.caption)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(width: 120)
                                Text(device.displayKind)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            .padding(6)
                            .background(cameraManager.activeDeviceID == device.id ? Color.accentColor.opacity(0.2) : Color(NSColor.controlBackgroundColor))
                            .cornerRadius(8)
                            .onTapGesture(count: 2) {
                                selectCamera(device)
                                goLive()
                            }
                            .onTapGesture(count: 1) { selectCamera(device) }
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            if let error = cameraManager.errorMessage {
                Text(error).font(.caption).foregroundColor(.red).padding(.horizontal, 10)
            }

            Divider().padding(.horizontal, 10)

            HStack {
                Text("NDI Sources").font(.subheadline).bold()
                Spacer()
                Button(action: { ndiDiscovery.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh NDI sources")
            }
            .padding(.horizontal, 10)

            if !ndiDiscovery.isAvailable {
                Text("NDI runtime not found. Install it with: brew install --cask libndi")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            } else if ndiDiscovery.sourceNames.isEmpty {
                Text("No NDI sources found yet. Open an NDI camera app on a phone on the same Wi-Fi network, or start an NDI output from OBS/vMix.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(ndiDiscovery.sourceNames, id: \.self) { name in
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                                    Image(systemName: "antenna.radiowaves.left.and.right")
                                        .font(.system(size: 22))
                                        .foregroundColor(.secondary)
                                }
                                .frame(width: 120, height: 70)
                                Text(name)
                                    .font(.caption)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(width: 120)
                                Text("NDI")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            .padding(6)
                            .background(previewNDISourceName == name ? Color.accentColor.opacity(0.2) : Color(NSColor.controlBackgroundColor))
                            .cornerRadius(8)
                            .onTapGesture(count: 2) {
                                selectNDISource(name)
                                goLive()
                            }
                            .onTapGesture(count: 1) { selectNDISource(name) }
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            Divider().padding(.horizontal, 10)

            HStack {
                Text("Network Streams (HTTP/HLS)").font(.subheadline).bold()
                Spacer()
                Button(action: openAddNetworkStreamSheet) {
                    Image(systemName: "plus")
                }
                .help("Add a network stream URL")
            }
            .padding(.horizontal, 10)

            resourceGrid(items: resourceItems.filter { $0.category == .cameras }, allowsSelection: false)
        }
        }
        .sheet(isPresented: $showingAddNetworkStream) {
            addNetworkStreamSheet
        }
    }

    private var addNetworkStreamSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editingNetworkStreamItemID == nil ? "Add Wireless / Network Stream" : "Edit \(newStreamSource) Stream")
                .font(.headline)

            Picker("Source", selection: $newStreamSource) {
                Text("OBS").tag("OBS")
                Text("vMix").tag("vMix")
                Text("DroidCam").tag("DroidCam")
                Text("Other").tag("Other")
            }
            .pickerStyle(.segmented)
            .disabled(editingNetworkStreamItemID != nil)

            TextField("Name (e.g. Stage Camera)", text: $newStreamName)
                .textFieldStyle(.roundedBorder)
            TextField("http:// or https:// stream URL", text: $newStreamURLText)
                .textFieldStyle(.roundedBorder)

            Picker("Stream format", selection: $newStreamIsMJPEG) {
                Text("Video / HLS (most streaming apps)").tag(false)
                Text("MJPEG snapshot stream (e.g. IP Webcam-style apps)").tag(true)
            }
            .pickerStyle(.radioGroup)

            Text("The Source picker above is just a label to help you organize your list — it doesn't change how the connection works. Whether it's OBS, vMix, DroidCam, or anything else, you still need the actual stream URL from that program's own output/stream settings. Since that URL can change (dynamic IP, different port, etc.), this slot stays put — just come back and update the URL here whenever it changes, no need to delete and re-add. RTSP isn't supported here (Apple's frameworks don't include it) — if your software only offers that, look for an HTTP/HLS or MJPEG output option instead, or route it through OBS's Virtual Camera, which this app already detects automatically. NDI sources don't need a URL at all — they're auto-discovered in the separate \"NDI Sources\" section above.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Spacer()
                Button("Cancel") {
                    showingAddNetworkStream = false
                    editingNetworkStreamItemID = nil
                }
                Button(editingNetworkStreamItemID == nil ? "Add" : "Save") { saveNetworkStream() }
                    .buttonStyle(.borderedProminent)
                    .disabled(newStreamURLText.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func openAddNetworkStreamSheet() {
        editingNetworkStreamItemID = nil
        newStreamName = ""
        newStreamURLText = ""
        newStreamIsMJPEG = false
        newStreamSource = "Other"
        showingAddNetworkStream = true
    }

    private func openEditNetworkStreamSheet(for item: ResourceItem) {
        editingNetworkStreamItemID = item.id
        newStreamName = item.title
        newStreamURLText = item.url?.absoluteString ?? ""
        newStreamIsMJPEG = item.isMJPEGStream
        newStreamSource = item.networkSourceLabel ?? "Other"
        showingAddNetworkStream = true
    }

    private func saveNetworkStream() {
        guard let url = URL(string: newStreamURLText), let scheme = url.scheme?.lowercased() else {
            showScheduleAlert("Invalid Stream URL", "Please enter a valid stream URL.")
            return
        }
        guard scheme == "http" || scheme == "https" else {
            let schemeNote = scheme == "rtsp" ? "RTSP" : (scheme == "ndi" ? "NDI" : scheme.uppercased())
            showScheduleAlert("Unsupported Stream Type", "\(schemeNote) isn't supported by macOS's built-in playback framework — it requires a third-party library that isn't part of this app. Please use an http:// or https:// stream URL instead.")
            return
        }
        let name = newStreamName.isEmpty ? (url.host ?? "Network Stream") : newStreamName

        if let editingID = editingNetworkStreamItemID, let idx = resourceItems.firstIndex(where: { $0.id == editingID }) {
            resourceItems[idx].title = name
            resourceItems[idx].url = url
            resourceItems[idx].isMJPEGStream = newStreamIsMJPEG
            editingNetworkStreamItemID = nil
            showingAddNetworkStream = false
            return
        }

        resourceItems.append(ResourceItem(
            title: name,
            category: .cameras,
            url: url,
            isMJPEGStream: newStreamIsMJPEG,
            networkSourceLabel: newStreamSource
        ))
        showingAddNetworkStream = false
    }

    private func cameraIcon(for kind: CameraKind) -> String {
        switch kind {
        case .continuityCamera: return "iphone"
        case .builtIn: return "camera.fill"
        case .virtualOrExternal: return "video.badge.waveform"
        }
    }

    private func selectCamera(_ device: CameraDeviceInfo) {
        cameraManager.requestAccess { granted in
            guard granted else {
                cameraManager.errorMessage = "Camera access denied. Enable it in System Settings > Privacy & Security > Camera."
                return
            }
            cameraManager.start(deviceID: device.id)
            previewCameraActive = true
            previewNDISourceName = nil
            previewMedia = nil
            previewContent = "Live Camera: \(device.name)"
        }
    }

    private func selectNDISource(_ name: String) {
        previewCameraActive = false
        previewNDISourceName = name
        previewMedia = nil
        previewContent = "NDI Source: \(name)"
    }

    private var scriptureBrowser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if bibleLibrary.installed.isEmpty {
                    Text("No Bible translations installed yet.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Picker("Translation", selection: Binding(
                        get: { selectedTranslationID ?? bibleLibrary.installed.keys.sorted().first ?? "" },
                        set: { newValue in
                            selectedTranslationID = newValue
                            selectedBookID = bibleLibrary.installed[newValue]?.books.first?.id
                            // Spoken references follow the translation picked here.
                            if let language = bibleLibrary.installed[newValue]?.translation.languageCode {
                                serviceLanguageCode = language
                                bibleLibrary.setDefault(translationID: newValue, forLanguageCode: language)
                            }
                            selectedChapter = 1
                        }
                    )) {
                        ForEach(bibleLibrary.installed.values.sorted { $0.translation.name < $1.translation.name }, id: \.translation.identifier) { bible in
                            Text("\(bible.translation.name) (\(bible.translation.language))").tag(bible.translation.identifier)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                }

                Spacer()

                Button("Manage Bibles...") { showingBibleManager = true }
            }
            .padding(.horizontal, 10)

            if currentBible != nil {
                HStack {
                    Picker("Book", selection: Binding(
                        get: { currentBookID ?? "" },
                        set: { newValue in
                            selectedBookID = newValue
                            selectedChapter = 1
                        }
                    )) {
                        ForEach(currentBooks, id: \.id) { book in
                            Text(book.name).tag(book.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)

                    Picker("Chapter", selection: $selectedChapter) {
                        ForEach(1...max(chaptersInSelectedBook, 1), id: \.self) { chapter in
                            Text("\(chapter)").tag(chapter)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 70)

                    Button("Select Chapter") { selectAllVersesInCurrentChapter() }
                        .help("Select every verse in this chapter — switch chapters and click again to build a selection across multiple chapters")

                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Search verse text in this translation...", text: $scriptureSearchText)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.horizontal, 10)

                if !selectedVerseIDs.isEmpty {
                    HStack {
                        Text("\(selectedVerseIDs.count) selected")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Clear") { selectedVerseIDs.removeAll() }
                        Button("Add to Schedule") { addSelectedVersesToSchedule() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, 10)
                } else {
                    Text("Tip: drag a verse into the Schedule list, or ⌘-click to select several and use \"Add to Schedule.\"")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 10)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(versesForSelection) { verse in
                            let isSelected = selectedVerseIDs.contains(verse.id)
                            HStack(alignment: .top, spacing: 6) {
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.accentColor)
                                        .font(.caption)
                                }
                                Text("\(verse.verse)")
                                    .font(.caption).bold()
                                    .foregroundColor(.secondary)
                                    .frame(width: 24, alignment: .trailing)
                                Text(verse.text)
                                    .font(.callout)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                            .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                if NSEvent.modifierFlags.contains(.command) {
                                    toggleVerseSelection(verse)
                                } else {
                                    previewVerse(verse)
                                    goLive()
                                }
                            })
                            .simultaneousGesture(TapGesture(count: 1).onEnded {
                                if NSEvent.modifierFlags.contains(.command) {
                                    toggleVerseSelection(verse)
                                } else {
                                    previewVerse(verse)
                                }
                            })
                            .onDrag {
                                dragProvider(for: ScheduleDragPayload(
                                    kind: "verse", bookId: verse.bookId, chapter: verse.chapter, verse: verse.verse, title: nil, resourceItemID: nil
                                ))
                            }
                            .contextMenu {
                                Button("Preview") { previewVerse(verse) }
                                Button(isSelected ? "Deselect" : "Select") { toggleVerseSelection(verse) }
                                if !selectedVerseIDs.isEmpty {
                                    Button("Add \(selectedVerseIDs.count) Selected to Schedule") { addSelectedVersesToSchedule() }
                                }
                                Divider()
                                Button("Add to Schedule") { addVerseToSchedule(verse) }
                            }
                        }
                    }
                }
                .frame(minHeight: 100)
            } else {
                VStack(spacing: 8) {
                    Text("Download a Bible translation to browse and search Scripture.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Manage Bibles...") { showingBibleManager = true }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            }
        }
    }

    private func previewVerse(_ verse: BibleVerseRecord) {
        previewCameraActive = false
        previewNDISourceName = nil
        previewMedia = nil
        previewContent = "\(verse.book) \(verse.chapter):\(verse.verse)\n\n\(verse.text)"
        previewBackgroundURL = categoryBackgrounds[.scripture]
    }

    // `forcePresent` is for the "Teach" flow — the operator just manually confirmed the
    // correct book for this phrase and clicked a button to do it, which is its own explicit
    // presentation cue regardless of what isPresentationCue's word-window heuristic thinks.
    // Not audio-based language detection — Apple's on-device Speech framework has no support
    // for Twi/Ga/Ewe/Fante, so the recognizer stays locked to en-US regardless. This is instead
    // the church's own explicit choice of which installed language's default Bible the AI
    // should show verses from (see Bible Settings / "Service Bible Language"), falling back to
    // whatever's manually selected in the Scriptures tab if nothing's configured yet.
    private var activeScriptureTranslationID: String? {
        bibleLibrary.defaultTranslationID(forLanguageCode: serviceLanguageCode) ?? selectedTranslationID
    }

    private func handleSpokenReference(_ reference: SpokenReference, forcePresent: Bool = false) {
        // Spoken book names during pronunciation training must not push scripture to Preview/Live.
        guard !showingPronunciationTraining || forcePresent else { return }
        guard let translationID = activeScriptureTranslationID, let bible = bibleLibrary.installed[translationID] else { return }
        guard let verse = bible.verses.first(where: {
            $0.bookId == reference.bookCode && $0.chapter == reference.chapter && $0.verse == reference.verse
        }) else { return }
        let cued = reference.isPresentationCue || forcePresent
        guard cued || !reference.isChapterOnly else { return }

        let detection = ScriptureDetection(
            verse: verse,
            matchScore: cued && !reference.isChapterOnly ? 1.0 : 0.9,
            sourceText: "\(reference.bookName) \(reference.chapter):\(reference.verse)",
            isExplicitReference: true
        )
        presentDetection(detection)
    }

    // Words that carry no meaning for matching a spoken phrase against verse text — filtering
    // them out keeps the overlap score from being dominated by words that appear in almost
    // every verse regardless of topic.
    private static let scriptureSearchStopwords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "of", "to", "in", "on", "at", "is", "are", "was",
        "were", "that", "this", "it", "for", "with", "as", "be", "so", "his", "her", "he", "she",
        "they", "we", "you", "i", "us", "our", "their", "not", "who", "what", "says", "said",
        "verse", "that", "from", "by", "will", "shall", "unto", "them", "thy", "thee", "thou"
    ]

    private func significantWords(in text: String) -> Set<String> {
        var words: [String] = []
        var current = ""
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return Set(words.filter { $0.count >= 3 && !Self.scriptureSearchStopwords.contains($0) })
    }

    // A simple word-overlap phrase search over the installed translation's verse text — not
    // true semantic search (no embeddings, no network calls), but it's what lets a paraphrased
    // or partially-quoted line like "the verse that says God so loved the world" still find
    // John 3:16 without ever inventing scripture text of its own.
    private func searchVerses(byPhrase text: String, in bible: DownloadedBible, limit: Int) -> [(verse: BibleVerseRecord, score: Double)] {
        let spokenWords = significantWords(in: text)
        guard spokenWords.count >= 2 else { return [] }

        var scored: [(verse: BibleVerseRecord, score: Double)] = []
        let cacheKey = "\(bible.translation.id)-\(bible.verses.count)"
        if verseWordsCache.words[cacheKey] == nil {
            verseWordsCache.words[cacheKey] = bible.verses.map { significantWords(in: $0.text) }
        }
        for (verse, verseWords) in zip(bible.verses, verseWordsCache.words[cacheKey] ?? []) {
            guard !verseWords.isEmpty else { continue }
            let overlap = spokenWords.intersection(verseWords).count
            guard overlap > 0 else { continue }
            let score = Double(overlap) / Double(spokenWords.count)
            if score >= 0.5 {
                scored.append((verse: verse, score: score))
            }
        }
        return Array(scored.sorted { $0.score > $1.score }.prefix(limit))
    }

    // Runs while the preacher is still speaking: four or five words of a verse in a row are
    // enough to preview it, without waiting for a pause.
    private func handleLiveQuotation(_ text: String) {
        guard !showingPronunciationTraining, Date().timeIntervalSince(lastReferenceAt) > 8 else { return }
        guard let translationID = activeScriptureTranslationID, let bible = bibleLibrary.installed[translationID] else { return }
        let cacheKey = "\(bible.translation.id)-\(bible.verses.count)"
        guard let index = verseWordsCache.quoteIndexes[cacheKey] else {
            buildQuoteIndex(for: bible, key: cacheKey)
            return
        }
        let found = index.matches(for: text) { significantWords(in: $0).count }
        guard let first = found.first else { return }
        lastQuotationAt = Date()

        let best = bible.verses[first]
        let key = "phrase-\(best.bookId)-\(best.chapter)-\(best.verse)"
        guard key != lastFiredPhraseKey else { return }
        lastFiredPhraseKey = key
        presentDetection(ScriptureDetection(
            verse: best,
            alternates: found.dropFirst().prefix(2).map { bible.verses[$0] },
            matchScore: 1,
            sourceText: String(text.suffix(160)),
            isExplicitReference: false
        ))
    }

    // Built off the main thread, once per translation.
    private func buildQuoteIndex(for bible: DownloadedBible, key: String) {
        guard verseWordsCache.building.insert(key).inserted else { return }
        let texts = bible.verses.map { $0.text }
        let cache = verseWordsCache
        DispatchQueue.global(qos: .userInitiated).async {
            let index = VerseQuoteIndex(texts: texts)
            DispatchQueue.main.async { cache.quoteIndexes[key] = index }
        }
    }

    // The contextual-search fallback for when no explicit reference was recognized at all —
    // fires ~0.6s after the pastor stops talking (see SpeechScriptureListener.onUtteranceSettled).
    private func handleUtteranceSettled(_ text: String) {
        guard !showingPronunciationTraining, Date().timeIntervalSince(lastReferenceAt) > 8,
              Date().timeIntervalSince(lastQuotationAt) > 4 else { return }
        guard let translationID = activeScriptureTranslationID, let bible = bibleLibrary.installed[translationID] else { return }
        let tail = String(text.suffix(160))
        guard !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let matches = searchVerses(byPhrase: tail, in: bible, limit: 3)
        guard let best = matches.first else { return }

        let key = "phrase-\(best.verse.bookId)-\(best.verse.chapter)-\(best.verse.verse)"
        guard key != lastFiredPhraseKey else { return }
        lastFiredPhraseKey = key

        let detection = ScriptureDetection(
            verse: best.verse,
            alternates: matches.dropFirst().map { $0.verse },
            matchScore: best.score,
            sourceText: tail,
            isExplicitReference: false
        )
        presentDetection(detection)
    }

    // The one gate everything funnels through: an explicit reference and a phrase-search guess
    // both land here, and this is the only place that decides whether it's allowed to reach
    // Live on its own. It always shows in Preview; it only skips the operator's confirmation
    // for Automatic mode on a bare, exact, explicit reference — never for an ambiguous
    // phrase-search guess, which always needs a human to pick.
    private func presentDetection(_ detection: ScriptureDetection) {
        // Preview-only — Live's camera/NDI state is deliberately left untouched until
        // confirmScriptureDetection() actually calls goLive(), so an ignored or not-yet-
        // confirmed detection never interrupts whatever is currently on air.
        previewCameraActive = false
        previewNDISourceName = nil
        previewVerse(detection.verse)
        pendingScriptureDetection = detection
        // A verse the preacher has just named is not replaced by a word-match guess.
        if detection.isExplicitReference { lastReferenceAt = Date() }

        if scriptureAssistMode == .automatic, detection.isExplicitReference, detection.matchScore >= 0.999 {
            let detectionID = detection.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
                guard pendingScriptureDetection?.id == detectionID else { return }
                confirmScriptureDetection()
            }
        }
    }

    private func recordScriptureHistory(_ detection: ScriptureDetection) {
        scriptureHistory.insert(detection, at: 0)
        if scriptureHistory.count > 20 {
            scriptureHistory.removeLast()
        }
    }

    private func confirmScriptureDetection() {
        guard let detection = pendingScriptureDetection else { return }
        goLive()
        recordScriptureHistory(detection)
        pendingScriptureDetection = nil
    }

    private func ignoreScriptureDetection() {
        pendingScriptureDetection = nil
    }

    // Picking an alternate from a phrase-search guess's candidate list — re-previews that verse
    // instead of the original best guess, still waiting for an explicit confirm either way.
    private func selectAlternateDetection(_ verse: BibleVerseRecord) {
        guard let current = pendingScriptureDetection else { return }
        previewVerse(verse)
        pendingScriptureDetection = ScriptureDetection(
            verse: verse,
            alternates: ([current.verse] + current.alternates).filter { $0.id != verse.id },
            matchScore: current.matchScore,
            sourceText: current.sourceText,
            isExplicitReference: current.isExplicitReference
        )
    }

    // Re-showing something already confirmed once — the pastor circling back ("let's go back
    // to that verse") — so this goes straight to Live without asking again.
    private func recallScriptureHistory(_ detection: ScriptureDetection) {
        previewVerse(detection.verse)
        goLive()
        recordScriptureHistory(detection)
    }

    private func addVerseToSchedule(_ verse: BibleVerseRecord) {
        let slide = ScheduleSlide(title: "\(verse.book) \(verse.chapter):\(verse.verse)", content: verse.text)
        let item = ScheduleItem(title: "\(verse.book) \(verse.chapter):\(verse.verse)", slides: [slide], category: .scripture)
        scheduleItems.append(item)
        expandedItems.insert(item.id)
        previewSlide(slide, itemTitle: item.title)
    }

    private func selectAllVersesInCurrentChapter() {
        // Computed directly from book/chapter (not versesForSelection) so this always means
        // "the whole current chapter," even while a scripture text search is active — search
        // results replace the verse list with matches from anywhere in the translation.
        guard let bible = currentBible, let bookID = currentBookID else { return }
        for verse in bible.verses where verse.bookId == bookID && verse.chapter == selectedChapter {
            selectedVerseIDs.insert(verse.id)
        }
    }

    private func toggleVerseSelection(_ verse: BibleVerseRecord) {
        if selectedVerseIDs.contains(verse.id) {
            selectedVerseIDs.remove(verse.id)
        } else {
            selectedVerseIDs.insert(verse.id)
        }
    }

    private func addSelectedVersesToSchedule() {
        // Selections can span multiple chapters/books (the operator can pick verses, switch
        // chapters, and pick more) — search the whole translation, not just the chapter
        // currently on screen, or selections made before switching chapters get silently lost.
        guard let bible = currentBible else { return }
        let orderedSelected = bible.verses.filter { selectedVerseIDs.contains($0.id) }
        for verse in orderedSelected {
            addVerseToSchedule(verse)
        }
        selectedVerseIDs.removeAll()
    }

    private var resourceLibraryFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EasyWorshipClone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("resourceLibrary.json")
    }

    private func saveResourceItems() {
        guard let data = try? JSONEncoder().encode(resourceItems) else { return }
        try? data.write(to: resourceLibraryFileURL, options: .atomic)
    }

    private func keepUnreadableCopy(of url: URL, named name: String) {
        let copy = url.deletingPathExtension()
            .appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
        let saved = (try? FileManager.default.copyItem(at: url, to: copy)) != nil
        DispatchQueue.main.async {
            showScheduleAlert("Couldn't Load Your Saved \(name.capitalized)",
                              saved ? "A copy was kept as \(copy.lastPathComponent) in \(copy.deletingLastPathComponent().path)."
                                    : "Quit now and back up \(url.path) before changing anything.")
        }
    }

    private func loadResourceItems() {
        guard let data = try? Data(contentsOf: resourceLibraryFileURL) else { return }
        guard let decoded = try? JSONDecoder().decode([ResourceItem].self, from: data) else {
            keepUnreadableCopy(of: resourceLibraryFileURL, named: "resource library")
            return
        }
        guard !decoded.isEmpty else { return }
        resourceItems = decoded
    }

    // Persistent, always-visible slots for OBS/vMix so their URL (which can change any time —
    // dynamic IP, different port, etc.) is just edited in place rather than deleted and re-added.
    // (OBS Virtual Camera also still shows up automatically in Local & Continuity Cameras with
    // zero setup — this slot is for connecting to a remote/networked OBS instance by URL.)
    private func seedDefaultCameraSlots() {
        for label in ["OBS", "vMix"] {
            let alreadyExists = resourceItems.contains {
                $0.category == .cameras && $0.networkSourceLabel == label
            }
            if !alreadyExists {
                resourceItems.append(ResourceItem(title: label, category: .cameras, networkSourceLabel: label))
            }
        }
    }

    private var appStateFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EasyWorshipClone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("appState.json")
    }

    private func saveAppState() {
        let snapshot = AppStateSnapshot(scheduleItems: scheduleItems, logoImageURL: logoImageURL, categoryBackgrounds: categoryBackgrounds, logoResourceID: logoResourceID)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: appStateFileURL, options: .atomic)
    }

    private func loadAppState() {
        guard let data = try? Data(contentsOf: appStateFileURL) else { return }
        guard let snapshot = try? JSONDecoder().decode(AppStateSnapshot.self, from: data) else {
            keepUnreadableCopy(of: appStateFileURL, named: "schedule")
            return
        }
        if !snapshot.scheduleItems.isEmpty {
            scheduleItems = snapshot.scheduleItems
        }
        logoImageURL = snapshot.logoImageURL
        logoResourceID = snapshot.logoResourceID
        categoryBackgrounds = snapshot.categoryBackgrounds
    }

    private func previewResourceItem(_ item: ResourceItem) {
        if let url = item.url {
            previewCameraActive = false
            previewNDISourceName = nil
            let kind: SlideMediaKind
            switch item.category {
            case .videos: kind = .video
            case .cameras: kind = item.isMJPEGStream ? .mjpegStream : .video
            case .presentations: kind = .presentation
            default: kind = .image
            }
            previewMedia = SlideMedia(
                url: url,
                kind: kind,
                aspectFill: item.aspectFill,
                scaleMode: item.scaleMode,
                opacity: item.opacity,
                rotationDegrees: item.rotationDegrees,
                volume: item.volume,
                isMuted: item.isMuted,
                isRepeating: item.isRepeating,
                playbackMode: item.playbackMode,
                markInSeconds: item.markInSeconds,
                markOutSeconds: item.markOutSeconds
            )
            previewBackgroundURL = nil
        } else {
            previewMedia = nil
        }
        previewContent = "\(item.category.rawValue): \(item.title)\n\nContent preview..."
    }

    private func resourceGrid(items: [ResourceItem], allowsSelection: Bool = true) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 10)], spacing: 10) {
            ForEach(items) { item in
                let isSelected = selectedResourceIDs.contains(item.id)
                VStack(spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                            ResourceThumbnail(url: item.url, fallbackIcon: item.category.icon)
                        }
                        .frame(height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                                .background(Circle().fill(.white))
                                .padding(3)
                        }
                    }

                    Text(item.title)
                        .font(.caption)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)

                    if let sourceLabel = item.networkSourceLabel {
                        Text(sourceLabel)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(6)
                .background(isSelected ? Color.accentColor.opacity(0.25) : Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
                // .onDrag must come after the tap gestures (and use simultaneousGesture, not
                // onTapGesture) or the tap recognizer claims the mouse-down first and the drag
                // session never gets a chance to start — a known SwiftUI/macOS conflict.
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    if allowsSelection && NSEvent.modifierFlags.contains(.command) {
                        toggleResourceSelection(item)
                    } else if item.category == .cameras && item.url == nil {
                        openEditNetworkStreamSheet(for: item)
                    } else {
                        previewResourceItem(item)
                        goLive()
                    }
                })
                .simultaneousGesture(TapGesture(count: 1).onEnded {
                    if allowsSelection && NSEvent.modifierFlags.contains(.command) {
                        toggleResourceSelection(item)
                    } else if item.category == .cameras && item.url == nil {
                        openEditNetworkStreamSheet(for: item)
                    } else {
                        previewResourceItem(item)
                    }
                })
                .onDrag { dragProvider(for: item) }
                .contextMenu {
                    if allowsSelection {
                        Button(isSelected ? "Deselect" : "Select") { toggleResourceSelection(item) }
                        if !selectedResourceIDs.isEmpty {
                            Button("Add \(selectedResourceIDs.count) Selected to Schedule") { addSelectedResourcesToSchedule() }
                        }
                        Divider()
                    }
                    if item.category == .pictures || item.category == .videos {
                        resourceMediaContextMenu(for: item)
                    } else if item.category == .cameras {
                        if item.networkSourceLabel != nil {
                            Button("Edit Stream URL...") { openEditNetworkStreamSheet(for: item) }
                        }
                        Button("Delete", role: .destructive) { deleteResourceItem(item) }
                    } else {
                        if item.category == .songs {
                            Button("Edit Song...") { editingSongItem = item }
                        }
                        Button("Rename...") { renamingItem = item }
                        Button("Add to Schedule") { addResourceItemToSchedule(item) }
                        Button("Duplicate") { duplicateResourceItem(item) }
                        Divider()
                        Button("Delete", role: .destructive) { deleteResourceItem(item) }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    // MARK: - Songs list view

    private static let songListColumns = [
        GridItem(.flexible(minimum: 160), spacing: 0, alignment: .leading),
        GridItem(.flexible(minimum: 110), spacing: 0, alignment: .leading),
        GridItem(.flexible(minimum: 90), spacing: 0, alignment: .leading),
        GridItem(.fixed(72), spacing: 0, alignment: .trailing)
    ]

    private func songSortHeaderButton(_ field: SongSortField) -> some View {
        Button(action: {
            if songSortField == field {
                songSortAscending.toggle()
            } else {
                songSortField = field
                songSortAscending = true
            }
        }) {
            HStack(spacing: 2) {
                Text(field.rawValue).font(.caption).bold()
                if songSortField == field {
                    Image(systemName: songSortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9))
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundColor(.secondary)
    }

    private func sortedSongs(_ items: [ResourceItem]) -> [ResourceItem] {
        items.sorted { a, b in
            let ascending: Bool
            switch songSortField {
            case .title:
                ascending = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .author:
                ascending = (a.songAuthor ?? "").localizedCaseInsensitiveCompare(b.songAuthor ?? "") == .orderedAscending
            case .category:
                ascending = (a.songCategoryTag ?? "").localizedCaseInsensitiveCompare(b.songCategoryTag ?? "") == .orderedAscending
            }
            return songSortAscending ? ascending : !ascending
        }
    }

    // Every cell in a song's row shares this wrapper so selection highlight, drag-out,
    // and the context menu behave identically regardless of which column was clicked —
    // mirrors the tap-gesture ordering trick from resourceGrid (simultaneousGesture, not
    // onTapGesture, or a drag session never gets a chance to start).
    private func songCell<Content: View>(_ item: ResourceItem, index: Int, alignment: Alignment, @ViewBuilder content: () -> Content) -> some View {
        let isSelected = selectedResourceIDs.contains(item.id)
        return content()
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: alignment)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(isSelected ? Color.accentColor.opacity(0.25) : (index.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if NSEvent.modifierFlags.contains(.command) {
                    toggleResourceSelection(item)
                } else {
                    previewResourceItem(item)
                    goLive()
                }
            })
            .simultaneousGesture(TapGesture(count: 1).onEnded {
                if NSEvent.modifierFlags.contains(.command) {
                    toggleResourceSelection(item)
                } else {
                    previewResourceItem(item)
                }
            })
            .onDrag { dragProvider(for: item) }
            .contextMenu {
                Button(isSelected ? "Deselect" : "Select") { toggleResourceSelection(item) }
                if !selectedResourceIDs.isEmpty {
                    Button("Add \(selectedResourceIDs.count) Selected to Schedule") { addSelectedResourcesToSchedule() }
                }
                Divider()
                Button("Edit Song...") { editingSongItem = item }
                Button("Rename...") { renamingItem = item }
                Button("Add to Schedule") { addResourceItemToSchedule(item) }
                Button("Duplicate") { duplicateResourceItem(item) }
                Divider()
                Button("Delete", role: .destructive) { deleteResourceItem(item) }
            }
    }

    private func songTitleCellContent(_ item: ResourceItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "music.note")
                .foregroundColor(.secondary)
                .font(.caption)
            Text(item.title)
        }
    }

    private func songAuthorCellContent(_ item: ResourceItem) -> some View {
        let author = item.songAuthor?.trimmingCharacters(in: .whitespaces) ?? ""
        return Text(author.isEmpty ? "—" : author)
            .foregroundColor(author.isEmpty ? .secondary : .primary)
    }

    @ViewBuilder
    private func songCategoryCellContent(_ item: ResourceItem) -> some View {
        let tag = item.songCategoryTag?.trimmingCharacters(in: .whitespaces) ?? ""
        if tag.isEmpty {
            Text("—").foregroundColor(.secondary)
        } else {
            Text(tag)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.15))
                .cornerRadius(4)
                .foregroundColor(.accentColor)
        }
    }

    private func songSectionsCellContent(_ item: ResourceItem) -> some View {
        Text("\(item.songSlides?.count ?? 0)")
            .foregroundColor(.secondary)
            .font(.caption)
    }

    // Compact, EasyWorship-style row-per-song list replacing the icon grid for the Songs
    // category — a large library scans, sorts, and searches far better as rows than tiles.
    // The header and body are two separate LazyVGrids sharing the same column spec: since
    // both receive identical available width, the flexible-column math lines up between
    // them, giving proper table alignment without needing SwiftUI's Table (which doesn't
    // expose the same double-click-to-go-live / cmd-click-to-select gestures used here).
    private func songListView(items: [ResourceItem]) -> some View {
        let sorted = sortedSongs(items)
        return VStack(spacing: 0) {
            LazyVGrid(columns: Self.songListColumns, spacing: 0) {
                songSortHeaderButton(.title).padding(.leading, 8)
                songSortHeaderButton(.author)
                songSortHeaderButton(.category)
                Text("Sections")
                    .font(.caption).bold()
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 8)
            }
            .padding(.vertical, 6)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            if sorted.isEmpty {
                Text("No songs yet — click + to create one.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: Self.songListColumns, spacing: 0) {
                        ForEach(Array(sorted.enumerated()), id: \.element.id) { index, item in
                            songCell(item, index: index, alignment: .leading) { songTitleCellContent(item) }
                            songCell(item, index: index, alignment: .leading) { songAuthorCellContent(item) }
                            songCell(item, index: index, alignment: .leading) { songCategoryCellContent(item) }
                            songCell(item, index: index, alignment: .trailing) { songSectionsCellContent(item) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func resourceMediaContextMenu(for item: ResourceItem) -> some View {
        if let url = item.url {
            Button("Edit \(item.category == .videos ? "Video" : "Image") Properties...") {
                propertiesItem = item
            }
            Button("Rename...") { renamingItem = item }

            Menu("Set as Background") {
                ForEach(ItemCategory.backgroundTargets) { category in
                    Button(category.rawValue) { setCategoryBackground(category, url: url) }
                }
            }

            if item.category == .pictures {
                Button("★ Set as Logo") { setAsLogo(item) }
            }

            Menu("Copy to Theme") {
                ForEach(ItemCategory.backgroundTargets) { category in
                    Button("\(category.rawValue) Theme") { setCategoryBackground(category, url: url) }
                }
            }

            Divider()
            Button("Duplicate") { duplicateResourceItem(item) }
            Button("Open File Location") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Delete", role: .destructive) { deleteResourceItem(item) }
        } else {
            Button("Demo item — no file available") {}
                .disabled(true)
            Divider()
            Button("Delete", role: .destructive) { deleteResourceItem(item) }
        }
    }

    private func importMediaFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let presentationTypes = ["pptx", "ppt", "key"].compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = [.image, .movie] + presentationTypes

        if panel.runModal() == .OK, let url = panel.url {
            importFile(url, into: selectedCategory)
        }
    }

    // Shared by the "+" import panel and dragging a file from Finder/Desktop straight onto a
    // resource tab — Themes gets image/video files filed as themes instead of pictures/videos,
    // since that's whichever tab the operator was actually looking at when they dropped it.
    private func importFile(_ url: URL, into targetCategory: ResourceCategory) {
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let isImage = importableImageExtensions.contains(ext)
        let isVideo = importableVideoExtensions.contains(ext)
        let isPresentation = importablePresentationExtensions.contains(ext)

        if targetCategory == .themes, isImage || isVideo {
            resourceItems.append(ResourceItem(title: fileName, category: .themes, url: url))
            previewContent = "Imported Theme: \(fileName)"
            return
        }

        if isImage {
            resourceItems.append(ResourceItem(title: fileName, category: .pictures, url: url))
            previewContent = "Imported Picture: \(fileName)"
            previewMedia = SlideMedia(url: url, kind: .image)
            previewBackgroundURL = nil
        } else if isPresentation {
            resourceItems.append(ResourceItem(title: fileName, category: .presentations, url: url))
            previewContent = "Imported Presentation: \(fileName)"
            previewMedia = SlideMedia(url: url, kind: .presentation)
            previewBackgroundURL = nil
        } else if isVideo {
            resourceItems.append(ResourceItem(title: fileName, category: .videos, url: url))
            previewContent = "Imported Video: \(fileName)"
            previewMedia = SlideMedia(url: url, kind: .video)
            previewBackgroundURL = nil
        }
    }

    private func handleResourceLibraryDrop(providers: [NSItemProvider]) -> Bool {
        var didHandle = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            didHandle = true
            let targetCategory = selectedCategory
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async {
                    importFile(url, into: targetCategory)
                }
            }
        }
        return didHandle
    }

    // A projector/stage output window needs to be a true borderless fullscreen window — no
    // title bar, no traffic-light buttons — otherwise the title bar eats into the top of the
    // display and the content never actually reaches the screen edges. Since removing the
    // title bar also removes the only way to close the window, Escape is wired up as the
    // replacement (matching how EasyWorship/ProPresenter-style output windows behave).
    private func makeOutputWindow(frame: NSRect, title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.setFrame(frame, display: true)

        var escMonitor: Any?
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, event.window === window, event.keyCode == 53 else { return event }
            window.orderOut(nil)
            return nil
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        }
        return window
    }

    private func makeSmallOutputWindow(title: String) -> NSWindow {
        let size = NSSize(width: 480, height: 270)
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let origin = NSPoint(x: visible.maxX - size.width - 20, y: visible.minY + 20)
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.backgroundColor = .black
        window.contentAspectRatio = size
        return window
    }

    private func openLiveOutputWindow() {
        if let window = liveWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }

        // With only one display, a full-screen output would cover the controls, so it
        // opens as a small movable window in the bottom-right corner instead.
        let window: NSWindow
        if NSScreen.screens.count > 1 {
            window = makeOutputWindow(frame: resolvedMainOutputScreen().frame, title: "EasyPro Live Output")
        } else {
            window = makeSmallOutputWindow(title: "EasyPro Live Output")
        }

        let contentView = LiveOutputDisplayView(
            liveContent: $liveContent,
            isBlackout: $isBlackout,
            isLogoActive: $isLogoActive,
            liveMedia: $liveMedia,
            liveBackgroundURL: $liveBackgroundURL,
            logoImageURL: $logoImageURL,
            liveCameraActive: $liveCameraActive,
            liveNDISourceName: $liveNDISourceName,
            cameraSession: cameraManager.session,
            resourceItems: $resourceItems,
            logoResourceID: $logoResourceID
        )
        if window.styleMask.contains(.titled) {
            window.contentView = NSHostingView(rootView: ScaledOutputPreview(content: contentView))
            window.orderFront(nil)
        } else {
            window.contentView = NSHostingView(rootView: contentView)
            window.makeKeyAndOrderFront(nil)
        }
        liveWindow = window
    }

    private func openFoldbackWindow() {
        guard let screen = resolvedFoldbackScreen() else { return }

        if let window = foldbackWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = makeOutputWindow(frame: screen.frame, title: "EasyPro Foldback")

        let contentView = LiveOutputDisplayView(
            liveContent: $liveContent,
            isBlackout: $isBlackout,
            isLogoActive: $isLogoActive,
            liveMedia: $liveMedia,
            liveBackgroundURL: $liveBackgroundURL,
            logoImageURL: $logoImageURL,
            liveCameraActive: $liveCameraActive,
            liveNDISourceName: $liveNDISourceName,
            cameraSession: cameraManager.session,
            resourceItems: $resourceItems,
            logoResourceID: $logoResourceID
        )
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        foldbackWindow = window
    }
}

// Lays the output out at projector size and shrinks it, so the small single-display
// window shows the whole slide instead of cropping the large text.
private struct ScaledOutputPreview<Content: View>: View {
    let content: Content

    var body: some View {
        GeometryReader { geo in
            content
                .frame(width: 1920, height: 1080)
                .scaleEffect(min(geo.size.width / 1920, geo.size.height / 1080))
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
    }
}

struct LiveOutputDisplayView: View {
    @Binding var liveContent: String
    @Binding var isBlackout: Bool
    @Binding var isLogoActive: Bool
    @Binding var liveMedia: SlideMedia?
    @Binding var liveBackgroundURL: URL?
    @Binding var logoImageURL: URL?
    @Binding var liveCameraActive: Bool
    @Binding var liveNDISourceName: String?
    let cameraSession: AVCaptureSession
    @Binding var resourceItems: [ResourceItem]
    @Binding var logoResourceID: UUID?

    // Looked up fresh from resourceItems each render (not a one-time snapshot) so editing
    // this picture's rotation/opacity/scale later still shows up on the actual projector output.
    private var logoResourceItem: ResourceItem? {
        guard let logoResourceID else { return nil }
        return resourceItems.first { $0.id == logoResourceID }
    }

    var body: some View {
        ZStack {
            Color.black.edgesIgnoringSafeArea(.all)

            if isBlackout {
                Color.black.edgesIgnoringSafeArea(.all)
            } else if isLogoActive {
                if let logoURL = logoResourceItem?.url ?? logoImageURL, let nsImage = NSImage(contentsOf: logoURL) {
                    ScaledMediaImage(
                        nsImage: nsImage,
                        scaleMode: logoResourceItem?.scaleMode ?? .fit,
                        opacity: logoResourceItem?.opacity ?? 1.0,
                        rotationDegrees: logoResourceItem?.rotationDegrees ?? 0,
                        padding: 60
                    )
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.fill")
                            .font(.system(size: 80))
                            .foregroundColor(.white)
                        Text("CHURCH LOGO")
                            .font(.largeTitle)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                    }
                }
            } else if liveCameraActive {
                CameraPreviewView(session: cameraSession)
            } else if let name = liveNDISourceName {
                NDIStreamView(sourceName: name).id(name)
            } else if let media = liveMedia, media.kind == .image, let nsImage = NSImage(contentsOf: media.url) {
                ScaledMediaImage(nsImage: nsImage, scaleMode: media.scaleMode, opacity: media.opacity, rotationDegrees: media.rotationDegrees, padding: 40)
            } else if let media = liveMedia, media.kind == .video {
                VideoPreview(url: media.url, showsControls: false, volume: media.volume, isMuted: media.isMuted, playbackMode: media.playbackMode, markInSeconds: media.markInSeconds, markOutSeconds: media.markOutSeconds, scaleMode: media.scaleMode)
            } else if let media = liveMedia, media.kind == .mjpegStream {
                MJPEGStreamView(url: media.url).id(media.url)
            } else if let media = liveMedia, media.kind == .presentation {
                QuickLookPreview(url: media.url, showsControls: false)
            } else {
                ZStack {
                    if let bg = liveBackgroundURL {
                        if isVideoFile(bg) {
                            VideoPreview(url: bg, showsControls: false)
                        } else if let nsImage = NSImage(contentsOf: bg) {
                            Image(nsImage: nsImage).resizable().scaledToFill().clipped()
                        }
                        Color.black.opacity(0.35)
                    }
                    Text(liveContent)
                        .font(.system(size: 54, weight: .bold))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .padding(40)
                }
            }
        }
    }
}

private struct CameraBridgeStatus: Identifiable {
    let id = UUID()
    let name: String
    let description: String
    let isInstalled: Bool
    let downloadURL: URL
    let note: String?
}

// Iriun/OBS/DroidCam each need an admin-authenticated .pkg/.app install — no app, including
// this one, can run another vendor's installer silently with elevated privileges. So instead
// of pretending to "auto-install everything," this detects what's already on the Mac (via
// LaunchServices bundle-ID lookups, which work regardless of where the app was actually
// installed) and links straight to each vendor's real download page for anything missing —
// turning "hunt down 3 URLs and figure out the OBS-then-DroidCam-plugin order" into one screen.
struct CameraSourcesSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var statuses: [CameraBridgeStatus] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Camera Sources Setup").font(.headline)
            Text("These are optional companion apps that let phones and other software act as camera sources in EasyPro. Nothing here is required — Local & Continuity Cameras and NDI Sources already work with zero setup. Each install needs your Mac password, so EasyPro can only check what's already installed and open the official download page — it can't install these for you automatically.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(spacing: 10) {
                ForEach(statuses) { status in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: status.isInstalled ? "checkmark.circle.fill" : "arrow.down.circle")
                            .foregroundColor(status.isInstalled ? .green : .secondary)
                            .font(.system(size: 18))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status.name).bold()
                            Text(status.description)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let note = status.note {
                                Text(note)
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }
                        Spacer()
                        if status.isInstalled {
                            Text("Installed")
                                .font(.caption).bold()
                                .foregroundColor(.green)
                        } else {
                            Button("Download") { NSWorkspace.shared.open(status.downloadURL) }
                        }
                    }
                }
            }

            Divider()
            HStack {
                Button("Refresh") { refreshStatuses() }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { refreshStatuses() }
    }

    private func refreshStatuses() {
        let iriunInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.iriun.macwebcam") != nil
        let obsInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") != nil
        let droidcamPluginPath = ("~/Library/Application Support/obs-studio/plugins/droidcamobs.plugin" as NSString).expandingTildeInPath
        let droidcamInstalled = FileManager.default.fileExists(atPath: droidcamPluginPath)

        statuses = [
            CameraBridgeStatus(
                name: "Iriun Webcam",
                description: "Turns a phone into a wireless webcam over Wi-Fi/USB. Once installed and running on the phone, it appears automatically in Local & Continuity Cameras — no URL or extra setup in EasyPro.",
                isInstalled: iriunInstalled,
                downloadURL: URL(string: "https://iriun.com")!,
                note: nil
            ),
            CameraBridgeStatus(
                name: "OBS Studio",
                description: "Needed for OBS Virtual Camera (auto-detected in Local Cameras once you click \"Start Virtual Camera\" in OBS) and as the host app the DroidCam plugin below runs inside.",
                isInstalled: obsInstalled,
                downloadURL: URL(string: "https://obsproject.com/download")!,
                note: nil
            ),
            CameraBridgeStatus(
                name: "DroidCam (OBS Plugin)",
                description: "Android phones only have a DroidCam OBS plugin on Mac, not a standalone app. Install OBS first, then this plugin, then use OBS's \"Start Virtual Camera\" — DroidCam will then show up in Local Cameras just like Iriun.",
                isInstalled: droidcamInstalled,
                downloadURL: URL(string: "https://droidcam.app/obs/")!,
                note: obsInstalled ? nil : "Install OBS Studio first."
            )
        ]
    }
}

// A guided, one-book-at-a-time session for building up the learned-pronunciation dictionary
// all at once with a native speaker, instead of only correcting misses reactively during a
// live service. Listening runs continuously for the whole session — each "Save & Next" just
// captures whatever's currently heard and moves on, rather than stopping and restarting the
// recognizer 66 times.
struct PronunciationTrainingView: View {
    @ObservedObject var speechListener: SpeechScriptureListener
    let onTeach: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex = 0
    @State private var trainedCodes: Set<String> = []

    private var books: [SpeechScriptureListener.BookOption] { SpeechScriptureListener.allBooks }
    private var currentBook: SpeechScriptureListener.BookOption { books[currentIndex] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Train Pronunciations").font(.headline)
                Spacer()
                Text("\(trainedCodes.count) of \(books.count) trained")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Text("Have a native speaker say each book's name once, the way your congregation actually pronounces it — then hit \"Save & Next.\" This keeps listening the whole session, so there's no need to stop and restart between books.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(spacing: 6) {
                Text("Book \(currentIndex + 1) of \(books.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                HStack(spacing: 6) {
                    Text(currentBook.name)
                        .font(.system(size: 28, weight: .bold))
                    if trainedCodes.contains(currentBook.code) {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)

            VStack(alignment: .leading, spacing: 4) {
                Text(speechListener.isListening ? "Listening..." : "Not listening")
                    .font(.caption).bold()
                    .foregroundColor(speechListener.isListening ? .green : .secondary)
                Text("Heard: \"\(speechListener.lastHeardText)\"")
                    .font(.callout)
                    .frame(minHeight: 20)
                if let error = speechListener.errorMessage {
                    Text(error).font(.caption).foregroundColor(.red)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            HStack {
                Button("Previous") { move(by: -1) }
                    .disabled(currentIndex == 0)
                Button("Skip") { move(by: 1) }
                Spacer()
                Button("Save & Next") {
                    let phrase = SpeechScriptureListener.leadingPhrase(from: speechListener.lastHeardText)
                    if !phrase.isEmpty {
                        onTeach(phrase, currentBook.code)
                        trainedCodes.insert(currentBook.code)
                    }
                    move(by: 1)
                }
                .buttonStyle(.borderedProminent)
                .disabled(speechListener.lastHeardText.isEmpty)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 480, height: 420)
        .onAppear {
            if !speechListener.isListening {
                speechListener.start()
            }
        }
    }

    private func move(by delta: Int) {
        let newIndex = currentIndex + delta
        guard books.indices.contains(newIndex) else {
            if newIndex >= books.count { dismiss() }
            return
        }
        currentIndex = newIndex
        speechListener.lastHeardText = ""
    }
}

struct EditSongResourceView: View {
    @State var item: ResourceItem
    let onSave: (ResourceItem) -> Void
    let onCancel: () -> Void

    init(item: ResourceItem, onSave: @escaping (ResourceItem) -> Void, onCancel: @escaping () -> Void) {
        var initial = item
        if initial.songSlides == nil || initial.songSlides!.isEmpty {
            initial.songSlides = [ScheduleSlide(title: "Verse 1", content: "")]
        }
        _item = State(initialValue: initial)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var slides: Binding<[ScheduleSlide]> {
        Binding(
            get: { item.songSlides ?? [] },
            set: { item.songSlides = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Song").font(.headline)

            TextField("Song Title", text: $item.title)
                .textFieldStyle(.roundedBorder)

            HStack {
                TextField("Author/Artist", text: Binding(
                    get: { item.songAuthor ?? "" },
                    set: { item.songAuthor = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)

                TextField("Category (e.g. Hymn, Worship, Christmas)", text: Binding(
                    get: { item.songCategoryTag ?? "" },
                    set: { item.songCategoryTag = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }

            Divider()

            HStack {
                Text("Sections").font(.subheadline).bold()
                Spacer()
                Button(action: {
                    slides.wrappedValue.append(ScheduleSlide(title: "Verse \(slides.wrappedValue.count + 1)", content: ""))
                }) {
                    Image(systemName: "plus")
                }
                .help("Add a section (verse, chorus, bridge, etc.)")
            }

            // A plain ScrollView/VStack, not a List — TextEditor embedded in a macOS List is a
            // known SwiftUI trap where the list's row/selection handling can swallow the click
            // before the editor gets keyboard focus, so typing silently goes nowhere.
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(slides) { $slide in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                TextField("Section Title (e.g. Verse 1, Chorus)", text: $slide.title)
                                    .textFieldStyle(.roundedBorder)
                                Button(role: .destructive, action: {
                                    slides.wrappedValue.removeAll { $0.id == slide.id }
                                }) {
                                    Image(systemName: "trash")
                                }
                                .disabled(slides.wrappedValue.count <= 1)
                            }
                            ZStack(alignment: .topLeading) {
                                TextEditor(text: $slide.content)
                                    .font(.body)
                                    .scrollContentBackground(.hidden)
                                    .background(Color(NSColor.textBackgroundColor))
                                    .frame(minHeight: 220)
                                if slide.content.isEmpty {
                                    Text("Type the lyrics for this section here...")
                                        .foregroundColor(.secondary)
                                        .padding(.top, 8)
                                        .padding(.leading, 5)
                                        .allowsHitTesting(false)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                        }
                    }
                }
            }
            .frame(minHeight: 260)

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Save") { onSave(item) }
                    .buttonStyle(.borderedProminent)
                    .disabled(item.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 640, height: 760)
    }
}

struct EditScheduleItemView: View {
    @State var item: ScheduleItem
    let onSave: (ScheduleItem) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Item").font(.headline)

            TextField("Item Title", text: $item.title)
                .textFieldStyle(.roundedBorder)

            Divider()

            Text("Slides").font(.subheadline).bold()

            List {
                ForEach($item.slides) { $slide in
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Slide Title", text: $slide.title)
                            .textFieldStyle(.roundedBorder)
                        if slide.mediaKind == nil {
                            TextEditor(text: $slide.content)
                                .frame(height: 60)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                        } else {
                            Text(slide.content)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(minHeight: 200)

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Save") { onSave(item) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420, height: 440)
    }
}

struct ScheduleChangesReviewView: View {
    @Binding var candidates: [ScheduleChangeCandidate]
    let onApply: ([ScheduleChangeCandidate]) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Schedule Changes Found").font(.headline)
            Text("These items were added from the library, and the library copy has changed lyrics since. Check the ones you want to update to the latest lyrics — anything left unchecked keeps what's currently in the schedule.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach($candidates) { $candidate in
                    Toggle(candidate.title, isOn: $candidate.isSelected)
                }
            }
            .frame(minHeight: 160)

            HStack {
                Button(candidates.allSatisfy(\.isSelected) ? "Deselect All" : "Select All") {
                    let selectAll = !candidates.allSatisfy(\.isSelected)
                    for idx in candidates.indices { candidates[idx].isSelected = selectAll }
                }
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Update Selected") { onApply(candidates.filter(\.isSelected)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!candidates.contains(where: \.isSelected))
            }
        }
        .padding(20)
        .frame(width: 420, height: 380)
    }
}

struct RenameResourceView: View {
    @State var name: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename").font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Rename") { onSave(name) }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
}

struct EditNoteView: View {
    @State var note: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Note").font(.headline)

            TextEditor(text: $note)
                .frame(width: 360, height: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Save") { onSave(note) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }
}

private func formattedTimecode(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", total / 60, total % 60)
}

struct ResourcePropertiesView: View {
    @State private var item: ResourceItem
    let onSave: (ResourceItem) -> Void
    let onCancel: () -> Void

    @State private var dimensions: String = "—"
    @State private var durationSeconds: Double = 0

    init(item: ResourceItem, onSave: @escaping (ResourceItem) -> Void, onCancel: @escaping () -> Void) {
        _item = State(initialValue: item)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var isVideo: Bool { item.category == .videos }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit \(isVideo ? "Video" : "Image") Properties")
                .font(.headline)

            if let url = item.url {
                TextField("Name", text: $item.title)
                    .textFieldStyle(.roundedBorder)

                Group {
                    LabeledContent("File", value: url.lastPathComponent)
                    LabeledContent("Location", value: url.deletingLastPathComponent().path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    LabeledContent(isVideo ? "Duration" : "Dimensions", value: isVideo ? formattedTimecode(durationSeconds) : dimensions)
                }
                .font(.caption)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("Scale").font(.subheadline).bold()
                    Picker("", selection: $item.scaleMode) {
                        ForEach(MediaScaleMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                if isVideo {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Volume: \(Int(item.volume * 100))%").font(.subheadline).bold()
                        Slider(value: $item.volume, in: 0...1)
                    }
                    Toggle("Mute", isOn: $item.isMuted)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Playback Mode").font(.subheadline).bold()
                        Picker("", selection: $item.playbackMode) {
                            ForEach(VideoPlaybackMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    if durationSeconds > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Mark In: \(formattedTimecode(item.markInSeconds))").font(.subheadline).bold()
                            Slider(value: $item.markInSeconds, in: 0...max((item.markOutSeconds ?? durationSeconds) - 0.1, 0.1))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            let markOutBinding = Binding<Double>(
                                get: { item.markOutSeconds ?? durationSeconds },
                                set: { item.markOutSeconds = $0 }
                            )
                            Text("Mark Out: \(formattedTimecode(markOutBinding.wrappedValue))").font(.subheadline).bold()
                            Slider(value: markOutBinding, in: min(item.markInSeconds + 0.1, durationSeconds)...durationSeconds)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Opacity: \(Int(item.opacity * 100))%").font(.subheadline).bold()
                        Slider(value: $item.opacity, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rotation: \(Int(item.rotationDegrees))°").font(.subheadline).bold()
                        Slider(value: $item.rotationDegrees, in: 0...360)
                    }
                }
            } else {
                Text("No file backing this demo item.")
                    .foregroundColor(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Apply") { onSave(item) }
                    .buttonStyle(.borderedProminent)
                    .disabled(item.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .task {
            guard let url = item.url else { return }
            if isVideo {
                let asset = AVURLAsset(url: url)
                if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite {
                    durationSeconds = seconds
                    if item.markOutSeconds == nil {
                        item.markOutSeconds = seconds
                    }
                }
            } else if let nsImage = NSImage(contentsOf: url) {
                dimensions = "\(Int(nsImage.size.width)) × \(Int(nsImage.size.height))"
            }
        }
    }
}

struct BibleSettingsView: View {
    @ObservedObject var bibleLibrary: BibleLibrary
    @Binding var serviceLanguageCode: String
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Bible Settings").font(.headline)
            Text("Choose the default translation the AI Scripture Assistant shows for each installed language. Browsing and selecting a translation manually in the Scriptures tab is unaffected — this only drives the automatic voice-detection path.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if bibleLibrary.installedLanguages.isEmpty {
                Text("No Bibles installed yet. Download one from the Scriptures tab's Manage Bibles panel first.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 20)
            } else {
                Text("Default translation per language").font(.subheadline).bold()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(bibleLibrary.installedLanguages, id: \.code) { lang in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(lang.name).font(.callout)
                                Picker("", selection: Binding(
                                    get: { bibleLibrary.defaultTranslationID(forLanguageCode: lang.code) ?? "" },
                                    set: { bibleLibrary.setDefault(translationID: $0, forLanguageCode: lang.code) }
                                )) {
                                    ForEach(bibleLibrary.installedTranslations(forLanguageCode: lang.code)) { translation in
                                        Text(translation.name).tag(translation.identifier)
                                    }
                                }
                                .labelsHidden()
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("Service Bible Language").font(.subheadline).bold()
                    Text("Which language's default the AI Scripture Assistant uses right now — switch this per service (e.g. an English service vs. a Twi service). Not automatic: Apple's speech recognizer only understands English, so this is a deliberate choice you make, not something detected from the pastor's speech.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("", selection: $serviceLanguageCode) {
                        ForEach(bibleLibrary.installedLanguages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .labelsHidden()
                }
            }

            HStack {
                Spacer()
                Button("Done") { onDone() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 440, height: 480)
        .onAppear {
            // The stored value defaults to a placeholder ("en") that won't match any real
            // languageCode (installed translations use 3-letter codes like "eng"/"twi") — self-
            // heal to a real installed language instead of leaving the picker showing nothing.
            if !bibleLibrary.installedLanguages.contains(where: { $0.code == serviceLanguageCode }),
               let first = bibleLibrary.installedLanguages.first {
                serviceLanguageCode = first.code
            }
        }
    }
}

struct ScreenSetupView: View {
    let availableDisplays: [DisplayOption]
    @Binding var operatorScreenIDRaw: Int
    @Binding var mainOutputScreenIDRaw: Int
    @Binding var foldbackScreenIDRaw: Int
    @Binding var presentationAspectRatioRaw: String
    @Binding var autoOpenDisplayOutput: Bool
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Screen Setup").font(.headline)

            Text("\(availableDisplays.count) display\(availableDisplays.count == 1 ? "" : "s") detected")
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Operator Screen").font(.subheadline).bold()
                    Picker("", selection: $operatorScreenIDRaw) {
                        Text("Don't move window").tag(0)
                        ForEach(availableDisplays) { display in
                            Text(display.name).tag(Int(display.id))
                        }
                    }
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Main Output (Live / Projector)").font(.subheadline).bold()
                    Picker("", selection: $mainOutputScreenIDRaw) {
                        Text("Auto (second display if available)").tag(0)
                        ForEach(availableDisplays) { display in
                            Text(display.name).tag(Int(display.id))
                        }
                    }
                    .labelsHidden()
                }

                Toggle("Automatically open Display Output on launch", isOn: $autoOpenDisplayOutput)
                    .help("When a second display is connected, opens the projector output window on it as soon as EasyPro launches — no need to click Live > Open Display Output every time.")

                VStack(alignment: .leading, spacing: 4) {
                    Text("Foldback (Stage Display)").font(.subheadline).bold()
                    Picker("", selection: $foldbackScreenIDRaw) {
                        Text("None").tag(0)
                        ForEach(availableDisplays) { display in
                            Text(display.name).tag(Int(display.id))
                        }
                    }
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Presentation Canvas").font(.subheadline).bold()
                    Picker("", selection: $presentationAspectRatioRaw) {
                        ForEach(PresentationAspectRatio.allCases) { ratio in
                            Text(ratio.label).tag(ratio.rawValue)
                        }
                    }
                    .labelsHidden()
                    Text("Preview and Live are always shaped to match this, regardless of panel size — the actual output pixels still follow whatever resolution the projector/display itself is set to in System Settings.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button("Configure Displays...") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.displays") {
                    NSWorkspace.shared.open(url)
                }
            }

            HStack {
                Spacer()
                Button("Done") { onDone() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

struct BibleManagerView: View {
    @ObservedObject var library: BibleLibrary
    @Environment(\.dismiss) private var dismiss

    private var groupedByLanguage: [(language: String, translations: [BibleTranslation])] {
        let groups = Dictionary(grouping: library.availableTranslations, by: { $0.language })
        return groups.keys.sorted().map { (language: $0, translations: groups[$0]!.sorted { $0.name < $1.name }) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Manage Bibles").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding()

            Divider()

            if library.isLoadingCatalog {
                ProgressView("Loading translations...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = library.catalogError {
                VStack(spacing: 10) {
                    Text(error).foregroundColor(.secondary)
                    Button("Retry") { Task { await library.loadCatalog() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groupedByLanguage, id: \.language) { group in
                        Section(group.language) {
                            ForEach(group.translations) { translation in
                                translationRow(translation)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 480, height: 520)
        .task {
            if library.availableTranslations.isEmpty {
                await library.loadCatalog()
            }
        }
    }

    @ViewBuilder
    private func translationRow(_ translation: BibleTranslation) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(translation.name).font(.body)
                Text(translation.license).font(.caption).foregroundColor(.secondary)
            }

            Spacer()

            if let progress = library.downloadProgress[translation.identifier] {
                if progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        .frame(width: 100)
                    Text("\(progress.completed)/\(progress.total)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    ProgressView().frame(width: 20, height: 20).scaleEffect(0.6)
                }
            } else if library.installed[translation.identifier] != nil {
                if library.isBundled(translation.identifier) {
                    Label("Built-in", systemImage: "shippingbox.fill")
                        .foregroundColor(.blue)
                        .font(.caption)
                } else {
                    Label("Installed", systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                    Button("Delete") { library.delete(translation) }
                        .buttonStyle(.plain)
                        .foregroundColor(.red)
                }
            } else {
                Button("Download") {
                    Task { await library.download(translation) }
                }
            }
        }
    }
}

final class VerseWordsCache {
    var words: [String: [Set<String>]] = [:]
    var quoteIndexes: [String: VerseQuoteIndex] = [:]
    var building: Set<String> = []
}
