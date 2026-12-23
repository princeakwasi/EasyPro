import Foundation
import PDFKit
import AppKit

// Turns a PPTX/PPT into one real slide per PowerPoint slide — via LibreOffice's headless
// PDF export, then PDFKit's page-by-page rendering — so the app's existing, already-reliable
// Next/Previous (the same system that already pages through song verses) genuinely works on
// presentations too. Confirmed necessary the hard way: QLPreviewView (the previous renderer)
// has no public API for page navigation, and its content is GPU-layer-drawn, not reachable
// via key events, view-hierarchy introspection, or direct scroll invocation — all three were
// tested directly against a real multi-slide file before concluding this rewrite was needed.
enum PresentationConverter {
    static let sofficePath = "/Applications/LibreOffice.app/Contents/MacOS/soffice"
    static let powerPointPath = "/Applications/Microsoft PowerPoint.app/Contents/MacOS/Microsoft PowerPoint"

    // Real PowerPoint's own rendering engine is byte-for-byte what the file's author saw —
    // LibreOffice's Impress renderer, while generally close, doesn't always reproduce every
    // font, chart type, or layout quirk identically. When PowerPoint is installed, it's used
    // in preference to LibreOffice for exactly that reason.
    static var isPowerPointAvailable: Bool {
        FileManager.default.fileExists(atPath: powerPointPath)
    }

    static var isAvailable: Bool {
        isPowerPointAvailable || FileManager.default.fileExists(atPath: sofficePath)
    }

    enum ConversionError: Error {
        case sofficeUnavailable
        case pdfNotProduced
        case noPages
        case powerPointExportFailed(String)
    }

    // Runs the conversion off the main thread (both PowerPoint automation and LibreOffice's
    // headless conversion can take several seconds), then hands back one PNG file URL per
    // slide, in order.
    static func convertToSlideImages(fileURL: URL, completion: @escaping (Result<[URL], Error>) -> Void) {
        guard isAvailable else {
            completion(.failure(ConversionError.sofficeUnavailable))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let imageURLs: [URL]
                if isPowerPointAvailable {
                    do {
                        imageURLs = try convertViaPowerPointSync(fileURL: fileURL)
                    } catch {
                        // Driving PowerPoint's actual GUI via Accessibility is inherently more
                        // fragile than a headless CLI conversion — if it fails for any reason
                        // (a dialog layout changed, permission not yet granted, etc.),
                        // LibreOffice — when installed — is a safety net rather than leaving
                        // the operator with nothing.
                        if FileManager.default.fileExists(atPath: sofficePath) {
                            imageURLs = try convertSync(fileURL: fileURL)
                        } else {
                            throw error
                        }
                    }
                } else {
                    imageURLs = try convertSync(fileURL: fileURL)
                }
                DispatchQueue.main.async { completion(.success(imageURLs)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private static func applescriptEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func slideNumber(from url: URL) -> Int {
        let digits = url.deletingPathExtension().lastPathComponent.filter(\.isNumber)
        return Int(digits) ?? 0
    }

    // Drives PowerPoint's own "File > Export... > PNG > Save Every Slide" flow via
    // Accessibility (System Events) — the documented AppleScript `save ... as save as PNG`
    // command doesn't reliably produce output in current PowerPoint builds, so this goes
    // through the same UI a person would use. Requires the operator to have granted
    // Accessibility access (System Settings > Privacy & Security > Accessibility) the first
    // time this runs — macOS prompts for that automatically.
    private static func convertViaPowerPointSync(fileURL: URL) throws -> [URL] {
        // The script closes what it opens, so never drive a PowerPoint the operator is using.
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.Powerpoint").isEmpty else {
            throw ConversionError.powerPointExportFailed("PowerPoint is already open")
        }
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let filePath = applescriptEscaped(fileURL.path)
        // A brand-new folder name typed into the Export panel's own "New Folder" prompt,
        // created directly on the Desktop. This turned out far more reliable than driving the
        // panel's Cmd-Shift-G "Go to Folder" field: that field's autocomplete popover would
        // intermittently steal focus back to the Tags field right as the script pressed Return
        // to confirm it, leaving the destination unset — confirmed by repeated direct testing.
        // Going to a fixed, always-present location (Desktop) first keeps the resulting path
        // fully deterministic without needing to read it back from the UI afterward.
        let folderName = "EasyProExport-\(UUID().uuidString.prefix(8))"
        let escapedFolderName = applescriptEscaped(folderName)
        let desktopDestDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)

        // Every polling loop below wraps its check in `try` — querying an element (e.g.
        // `window 1`) while a sheet is mid-animation-in can throw "can't get window 1" as a
        // transient race rather than a real absence, and an uncaught error there would abort
        // the whole script. Confirmed by direct testing: the same query that throws once
        // succeeds a moment later with nothing else changed.
        let script = """
        tell application "Microsoft PowerPoint"
            launch
        end tell
        tell application "System Events"
            repeat 80 times
                if exists process "Microsoft PowerPoint" then exit repeat
                delay 0.25
            end repeat
        end tell
        tell application "Microsoft PowerPoint"
            activate
            open POSIX file "\(filePath)"
        end tell
        tell application "System Events"
            tell process "Microsoft PowerPoint"
                set frontmost to true
                repeat 80 times
                    try
                        if (count of windows) > 0 then exit repeat
                    end try
                    delay 0.25
                end repeat
                delay 1
                click menu item "Export..." of menu "File" of menu bar 1
                repeat 60 times
                    try
                        if (count of sheets of window 1) > 0 then exit repeat
                    end try
                    delay 0.25
                end repeat
                set dlg to sheet 1 of window 1
                set grp to group 2 of dlg
                set fmtPop to pop up button 1 of grp
                click fmtPop
                delay 0.3
                click menu item "PNG" of menu 1 of fmtPop
                delay 0.3
                set widthField to text field 1 of grp
                set value of widthField to "3840"
                keystroke tab
                delay 0.3
                keystroke "d" using {command down, shift down}
                delay 0.7
                click button "New Folder" of dlg
                repeat 40 times
                    try
                        if (count of sheets of dlg) > 0 then exit repeat
                    end try
                    delay 0.25
                end repeat
                set nf to sheet 1 of dlg
                set value of text field 1 of nf to "\(escapedFolderName)"
                click button "Create" of nf
                repeat 40 times
                    try
                        if (count of sheets of dlg) = 0 then exit repeat
                    end try
                    delay 0.25
                end repeat
                delay 0.5
                click button "Export" of dlg
                repeat 160 times
                    try
                        if not (exists sheet 1 of window 1) then exit repeat
                    end try
                    delay 0.25
                end repeat
                -- PowerPoint confirms completion with its own separate "Each slide... has
                -- been saved..." alert (a real window, not a sheet on the document) — left
                -- open, it silently turns the next step's "close every document" into a
                -- no-op cancellation. Confirmed by direct testing: without dismissing this,
                -- the export itself succeeds but the script still ends in an error.
                repeat 40 times
                    try
                        if exists button "OK" of window 1 then
                            click button "OK" of window 1
                            exit repeat
                        end if
                    end try
                    delay 0.25
                end repeat
            end tell
        end tell
        tell application "Microsoft PowerPoint"
            try
                close active presentation saving no
            end try
            if (count of presentations) is 0 then quit
        end tell
        """

        let scriptFile = workDir.appendingPathComponent("export.applescript")
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [scriptFile.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        // Driving a real GUI app is inherently less bulletproof than a headless CLI conversion
        // — if any step ever gets stuck on an unexpected dialog, this guarantees the app still
        // recovers (via the LibreOffice fallback in convertToSlideImages) instead of hanging
        // indefinitely waiting on osascript.
        let hardTimeout = DispatchTime.now() + 90
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: hardTimeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()

        defer { try? FileManager.default.removeItem(at: desktopDestDir) }

        guard process.terminationStatus == 0 else {
            let errData = pipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "unknown error"
            throw ConversionError.powerPointExportFailed(errText)
        }

        // PowerPoint exports into a subfolder named after the source file (without extension),
        // inside the destination folder — fall back to the destination folder itself in case
        // that naming ever changes.
        let namedSubdir = desktopDestDir.appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent, isDirectory: true)
        let searchDir = FileManager.default.fileExists(atPath: namedSubdir.path) ? namedSubdir : desktopDestDir
        let candidates = (try? FileManager.default.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil)) ?? []
        let pngFiles = candidates
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { slideNumber(from: $0) < slideNumber(from: $1) }
        guard !pngFiles.isEmpty else { throw ConversionError.noPages }

        let storageDir = try slideStorageDirectory()
        var imageURLs: [URL] = []
        for (index, source) in pngFiles.enumerated() {
            let dest = storageDir.appendingPathComponent("slide_\(index + 1).png")
            try FileManager.default.copyItem(at: source, to: dest)
            imageURLs.append(dest)
        }
        return imageURLs
    }

    private static func convertSync(fileURL: URL) throws -> [URL] {
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: sofficePath)
        // -env:UserInstallation gives this conversion its own throwaway LibreOffice profile,
        // so it can't collide with (or get blocked waiting on) a copy of LibreOffice the
        // operator might already have open interactively.
        let profileDir = workDir.appendingPathComponent("libreoffice_profile", isDirectory: true)
        process.arguments = [
            "--headless", "--norestore",
            "-env:UserInstallation=file://\(profileDir.path)",
            "--convert-to", "pdf",
            "--outdir", workDir.path,
            fileURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()

        let pdfURL = workDir.appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent + ".pdf")
        guard FileManager.default.fileExists(atPath: pdfURL.path), let pdfDocument = PDFDocument(url: pdfURL) else {
            throw ConversionError.pdfNotProduced
        }
        guard pdfDocument.pageCount > 0 else {
            throw ConversionError.noPages
        }

        let storageDir = try slideStorageDirectory()
        var imageURLs: [URL] = []
        for pageIndex in 0..<pdfDocument.pageCount {
            guard let page = pdfDocument.page(at: pageIndex) else { continue }
            guard let pngData = renderSlideImage(page) else { continue }
            let imageURL = storageDir.appendingPathComponent("slide_\(pageIndex + 1).png")
            try pngData.write(to: imageURL)
            imageURLs.append(imageURL)
        }
        guard !imageURLs.isEmpty else { throw ConversionError.noPages }
        return imageURLs
    }

    // PDFPage.thumbnail(of:for:) is a convenience meant for small preview icons — asking it for
    // a large target size doesn't reliably rasterize at full fidelity, and the result can look
    // soft/blurry once it's the thing actually being projected full-screen. Rendering straight
    // into a CGContext at the exact target pixel size draws the page's real vector content
    // (text, shapes, images) directly at that resolution instead, which is what actually needs
    // to be sharp on anything up to a 4K display.
    private static func renderSlideImage(_ page: PDFPage) -> Data? {
        let pageBounds = page.bounds(for: .mediaBox)
        guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }
        // Target width high enough to stay crisp on a 4K output; capped so a degenerate tiny
        // page size (some older PPT files) doesn't get blown up into a blurry, oversized bitmap.
        let scale = min(3840 / pageBounds.width, 4)
        let pixelWidth = Int((pageBounds.width * scale).rounded())
        let pixelHeight = Int((pageBounds.height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        context.interpolationQuality = .high
        // Most slide decks assume an opaque light background; PDF pages can otherwise come
        // through with a transparent backdrop, which would render as black once composited
        // onto this app's black preview/live boxes.
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let scaleX = CGFloat(pixelWidth) / pageBounds.width
        let scaleY = CGFloat(pixelHeight) / pageBounds.height
        context.scaleBy(x: scaleX, y: scaleY)
        context.translateBy(x: -pageBounds.origin.x, y: -pageBounds.origin.y)
        page.draw(with: .mediaBox, to: context)

        guard let cgImage = context.makeImage() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        return bitmap.representation(using: .png, properties: [:])
    }

    private static func slideStorageDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base
            .appendingPathComponent("EasyWorshipClone", isDirectory: true)
            .appendingPathComponent("PresentationSlides", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
