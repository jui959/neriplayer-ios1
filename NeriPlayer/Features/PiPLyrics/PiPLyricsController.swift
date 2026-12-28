import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// 畫中畫歌詞：以 AVSampleBufferDisplayLayer 渲染「歌名 / 當前歌詞行 / 下一行」，
/// 交給 AVPictureInPictureController 顯示。App 進背景且播放中時由
/// ExternalSurfacesCoordinator 自動啟動；也可呼叫 toggle() 手動開關。
@MainActor
final class PiPLyricsController: NSObject {
    static let shared = PiPLyricsController()

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var hostView: UIView?
    private var pipController: AVPictureInPictureController?
    private var frameTimer: Timer?

    private(set) var title: String = ""
    private(set) var artist: String = ""
    private(set) var currentLine: String = ""
    private(set) var nextLine: String = ""
    private(set) var isPlaying: Bool = false

    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    private override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                        sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    // MARK: - 狀態輸入（由 ExternalSurfacesCoordinator 餵入）

    func update(title: String, artist: String, currentLine: String,
                nextLine: String, isPlaying: Bool) {
        let changed = self.title != title || self.currentLine != currentLine
            || self.nextLine != nextLine || self.isPlaying != isPlaying
        self.title = title
        self.artist = artist
        self.currentLine = currentLine
        self.nextLine = nextLine
        self.isPlaying = isPlaying
        if changed, isActive {
            enqueueFrame()
            pipController?.invalidatePlaybackState()
        }
    }

    // MARK: - 啟停

    func toggle() {
        if isActive { stop() } else { start() }
    }

    func start() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        attachHostViewIfNeeded()
        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self)
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.requiresLinearPlayback = false
            pipController = controller
        }
        enqueueFrame()
        guard pipController?.isPictureInPicturePossible == true else { return }
        pipController?.startPictureInPicture()
    }

    func stop() {
        pipController?.stopPictureInPicture()
    }

    /// sample buffer layer 必須在 view hierarchy 內 PiP 才可能啟動；
    /// 掛一個近乎不可見的小 view 到 key window，不改任何既有畫面。
    private func attachHostViewIfNeeded() {
        if hostView?.window != nil { return }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else { return }
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 90))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        displayLayer.frame = view.bounds
        view.layer.addSublayer(displayLayer)
        window.addSubview(view)
        hostView = view
    }

    // MARK: - 影格渲染

    private func startFrameTimer() {
        frameTimer?.invalidate()
        // PiP 需要持續影格才不會被系統判定停滯；1 fps 足夠歌詞顯示。
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueFrame() }
        }
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func enqueueFrame() {
        let size = CGSize(width: 640, height: 360)
        let image = renderImage(size: size)
        guard let pixelBuffer = makePixelBuffer(from: image, size: size) else { return }

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: pixelBuffer,
                                                     formatDescriptionOut: &formatDescription)
        guard let formatDescription else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: 1, preferredTimescale: 600),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        guard let sampleBuffer else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func renderImage(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor(red: 0.07, green: 0.07, blue: 0.10, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let margin: CGFloat = 36
            let width = size.width - margin * 2

            draw(text: title.isEmpty ? "音理" : title,
                 font: .systemFont(ofSize: 24, weight: .semibold),
                 color: .white,
                 rect: CGRect(x: margin, y: 28, width: width, height: 32))
            draw(text: artist,
                 font: .systemFont(ofSize: 18),
                 color: UIColor.white.withAlphaComponent(0.6),
                 rect: CGRect(x: margin, y: 62, width: width, height: 26))

            draw(text: currentLine.isEmpty ? "♪" : currentLine,
                 font: .systemFont(ofSize: 34, weight: .bold),
                 color: .white,
                 rect: CGRect(x: margin, y: 130, width: width, height: 110),
                 alignment: .center)
            draw(text: nextLine,
                 font: .systemFont(ofSize: 22),
                 color: UIColor.white.withAlphaComponent(0.55),
                 rect: CGRect(x: margin, y: 262, width: width, height: 64),
                 alignment: .center)

            draw(text: isPlaying ? "▶" : "❚❚",
                 font: .systemFont(ofSize: 20),
                 color: UIColor.white.withAlphaComponent(0.8),
                 rect: CGRect(x: margin, y: size.height - 44, width: 40, height: 28))
        }
    }

    private func draw(text: String, font: UIFont, color: UIColor,
                      rect: CGRect, alignment: NSTextAlignment = .left) {
        guard !text.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect, withAttributes: attributes)
    }

    private func makePixelBuffer(from image: UIImage, size: CGSize) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        CVPixelBufferCreate(kCFAllocatorDefault,
                            Int(size.width), Int(size.height),
                            kCVPixelFormatType_32ARGB,
                            attributes as CFDictionary,
                            &pixelBuffer)
        guard let pixelBuffer, let cgImage = image.cgImage else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { return nil }
        context.draw(cgImage, in: CGRect(origin: .zero, size: size))
        return pixelBuffer
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPLyricsController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.startFrameTimer() }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.stopFrameTimer() }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in self.stopFrameTimer() }
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension PiPLyricsController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController) -> Bool {
        // delegate 在主執行緒被呼叫；狀態僅供顯示，讀取快照即可。
        MainActor.assumeIsolated { !isPlaying }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool) {
        Task { @MainActor in
            guard let coordinator = AppCoordinatorRegistry.shared.coordinator,
                  coordinator.isPlaying != playing else { return }
            coordinator.togglePlay()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            if let coordinator = AppCoordinatorRegistry.shared.coordinator {
                let deltaMs = Int64(skipInterval.seconds * 1000)
                coordinator.seek(to: max(0, coordinator.positionMs + deltaMs))
            }
            completionHandler()
        }
    }
}
