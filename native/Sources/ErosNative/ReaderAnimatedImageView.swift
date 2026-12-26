import UIKit
import ImageIO
import ErosCore

/// The decoded poster remains the identity used by zoom, prefetch, sharing and image blocking.
final class ReaderAnimationData: Sendable {
    let data: Data
    let format: ReaderAnimation
    let count: Int
    let cost: Int
    private static var key: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(ReaderAnimationData.self as AnyObject).toOpaque()) }
    init(_ data: Data, format: ReaderAnimation, count: Int, pixels: Int) {
        self.data = data; self.format = format; self.count = count
        cost = data.count + 8 * pixels
    }
    func attach(to image: UIImage) {
        objc_setAssociatedObject(image, Self.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    static func value(_ image: UIImage) -> ReaderAnimationData? {
        objc_getAssociatedObject(image, key) as? ReaderAnimationData
    }
}

private actor ReaderFrameSource {
    private let info: ReaderAnimationData
    private var source: CGImageSource?
    init(_ info: ReaderAnimationData) { self.info = info }
    struct Frame: Sendable {
        let bitmap: CGImage
        let duration: Duration
        let repetitions: Int?
    }

    func frame(_ index: Int) -> Frame? {
        if Task.isCancelled { return nil }
        if source == nil {
            source = CGImageSourceCreateWithData(info.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        guard let source, CGImageSourceGetCount(source) == info.count,
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { return nil }
        let gif = info.format == .gif
        let key = gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyWebPDictionary
        let global = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let loop = (global?[key] as? [CFString: Any])?[gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyWebPLoopCount] as? NSNumber
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let timing = properties?[key] as? [CFString: Any]
        let raw = timing?[gif ? kCGImagePropertyGIFUnclampedDelayTime : kCGImagePropertyWebPUnclampedDelayTime] as? NSNumber
        let delay = timing?[gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyWebPDelayTime] as? NSNumber
        guard let w = properties?[kCGImagePropertyPixelWidth] as? Int, let h = properties?[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 3_000_000,
              let bitmap = CGImageSourceCreateImageAtIndex(source, index,
                [kCGImageSourceShouldCache: false, kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              !Task.isCancelled else { return nil }
        return Frame(bitmap: bitmap, duration: ReaderAnimation.delay((raw ?? delay)?.doubleValue),
                     repetitions: info.format.repetitions(loop?.intValue))
    }
}

/// Only live reader tiles use this view. The poster and its layout never change during playback.
@MainActor final class ReaderAnimatedImageView: UIImageView {
    private var work: Task<Void, Never>?
    private var revision = UUID()
    private var pressure = false
    var playbackEnabled = true {
        didSet { if oldValue != playbackEnabled { restart() } }
    }
    override var image: UIImage? {
        didSet {
            guard oldValue !== image else { return }
            pressure = false
            restart()
        }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        restart()
    }
    private var eligible: Bool {
        window != nil && playbackEnabled && !pressure && UIApplication.shared.applicationState == .active &&
            !PrivacyController.shared.locked && !PrivacyController.shared.busy && !PrivacyController.shared.profileTransitioning
    }
    @objc private func foregrounded() { restart() }
    @objc private func backgrounding() {
        revision = UUID()
        work?.cancel()
        work = nil
        layer.contents = image?.cgImage
    }
    @objc private func lowMemory() { pressure = true; restart() }
    private func restart() {
        work?.cancel(); work = nil
        let center = NotificationCenter.default
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didBecomeActiveNotification,
                     UIApplication.willResignActiveNotification] {
            center.removeObserver(self, name: name, object: nil)
        }
        let ticket = UUID()
        revision = ticket
        guard let image, let info = ReaderAnimationData.value(image) else { return }
        layer.contents = image.cgImage
        guard window != nil, playbackEnabled, !pressure else { return }
        center.addObserver(self, selector: #selector(foregrounded), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(backgrounding), name: UIApplication.willResignActiveNotification, object: nil)
        guard eligible else { return }
        center.addObserver(self, selector: #selector(lowMemory), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        work = Task { [weak self, weak image] in
            let source = ReaderFrameSource(info)
            var deadline = ContinuousClock.now
            var index = 0, pass = 0
            while !Task.isCancelled {
                guard let frame = await source.frame(index) else {
                    if self?.revision == ticket { self?.layer.contents = image?.cgImage }
                    return
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, self?.revision == ticket, self?.eligible == true,
                      let image, self?.image === image else { return }
                self?.layer.contents = frame.bitmap
                deadline = .now.advanced(by: frame.duration)
                index += 1
                if index == info.count {
                    pass += 1
                    if let limit = frame.repetitions, pass >= limit { return }
                    index = 0
                }
            }
        }
    }
}
