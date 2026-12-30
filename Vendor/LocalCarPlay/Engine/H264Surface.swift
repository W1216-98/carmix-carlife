import UIKit
import AVFoundation
import CoreImage

/// Receives complete Annex-B access units; transport decryption/demux precedes this layer.
final class H264Surface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var pictureInPictureLayer: AVSampleBufferDisplayLayer { display }
    var isReadyForPictureInPicture: Bool {
        guard format != nil, !awaitingKeyframe, !rendererNeedsRecovery, window != nil, !isHidden, !bounds.isEmpty else { return false }
        if #available(iOS 17.4, *) { return display.isReadyForDisplay }
        return hasEnqueuedFrame
    }
    lazy var touchOwnershipGestureRecognizer: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(holdTouchOwnership(_:)))
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = 10_000
        gesture.cancelsTouchesInView = false
        return gesture
    }()

    private var format: CMVideoFormatDescription?
    private var parameters: VideoParameterSets?
    private var pending: [(CMSampleBuffer, Int)] = []
    private var pendingBytes = 0
    private var requesting = false
    private var hasEnqueuedFrame = false
    private var awaitingKeyframe = false
    private var suspended = false
    private var inactive = false
    /// CarMix 加的：手指拖动时若预览停住，用它判断多久没进新帧，然后自救。
    private var carMixLastEnqueueAt: Double = 0
    private var carMixStallCheck: DispatchWorkItem?
    private var flushOnNextKeyframe = false
    // One decoded frame, in memory only. It covers the renderer while iOS releases/recreates
    // its decoder; no extra video decoder or per-frame screenshot work is needed.
    private let lastFrameView = UIImageView()
    private var heldPixelBuffer: CVPixelBuffer?
    private let holdContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true,
                                                .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private var heldAt = 0.0
    private var resumeStartedAt: Double?
    private var displayCheckID = UUID()
    private var displayCheckPending = false
    private var lastRecovery = -Double.infinity
    private var checkingDisplaySince: TimeInterval?
    private var rendererNeedsRecovery: Bool { display.requiresFlushToResumeDecoding || display.status == .failed }
    var onLog: ((String) -> Void)?
    var onFrameEnqueued: (() -> Void)?
    /// Every finger currently on the surface, normalized to the video picture (0…1).
    var onTouches: (([TouchPoint]) -> Void)?
    /// Called whenever the renderer discarded frames and can only resume at a new keyframe.
    var onKeyframeNeeded: ((String) -> Void)?

    /// v2.0.5r6：设置 → 网页输出 → 显示触摸点。开着时，车机/网页点下来的位置在画面上打一个点。
    private let touchDots = CAShapeLayer()
    private var touchDotClear: DispatchWorkItem?
    func flashTouches(_ points: [TouchPoint]) {
        guard UserDefaults.standard.object(forKey: "carmix.showTouches") as? Bool ?? false,
              !points.isEmpty else { return }
        let path = UIBezierPath()
        for point in points {
            let r: CGFloat = 18
            let center = CGPoint(x: bounds.width * point.x, y: bounds.height * point.y)
            path.append(UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)))
        }
        touchDots.path = path.cgPath
        touchDots.isHidden = false
        touchDotClear?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.touchDots.isHidden = true }
        touchDotClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        touchDots.fillColor = UIColor.systemOrange.withAlphaComponent(0.45).cgColor
        touchDots.strokeColor = UIColor.systemOrange.withAlphaComponent(0.9).cgColor
        touchDots.lineWidth = 3
        touchDots.isHidden = true
        layer.addSublayer(touchDots)
        backgroundColor = .black
        display.videoGravity = .resizeAspect
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        lastFrameView.contentMode = .scaleAspectFit
        lastFrameView.backgroundColor = .black
        lastFrameView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        lastFrameView.isUserInteractionEnabled = false
        lastFrameView.accessibilityIdentifier = "carplay.preview.last-frame"
        lastFrameView.accessibilityElementsHidden = true
        lastFrameView.isHidden = true
        addSubview(lastFrameView)
        addGestureRecognizer(touchOwnershipGestureRecognizer)
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(decodeFailed(_:)),
            name: .AVSampleBufferDisplayLayerFailedToDecode, object: display)
        NotificationCenter.default.addObserver(self, selector: #selector(rendererFlushChanged),
            name: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange, object: display)
    }

    @objc private func decodeFailed(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suspended, self.format != nil, self.rendererNeedsRecovery,
                  ProcessInfo.processInfo.systemUptime - self.lastRecovery >= 0.5 else { return }
            let error = note.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? NSError
            self.recover(reason: CWL("本机解码失败{1}", [String(describing: error.map { "（\($0.code)）" } ?? "")]))
        }
    }

    @objc private func rendererFlushChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suspended, self.format != nil, self.display.requiresFlushToResumeDecoding,
                  ProcessInfo.processInfo.systemUptime - self.lastRecovery >= 0.5 else { return }
            self.recover(reason: CWL("系统要求恢复视频解码"))
        }
    }

    private func recover(reason: String) {
        guard !suspended else { return }
        holdCurrentImage()
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0
        // Do not flush an image away and THEN wait on the network for an IDR. Keep the old
        // picture until the replacement IDR is already in hand, then reset and enqueue it.
        flushOnNextKeyframe = true
        checkingDisplaySince = nil
        lastRecovery = ProcessInfo.processInfo.systemUptime
        if !awaitingKeyframe { onLog?(CWL("视频渲染器将在下一个关键帧恢复：{1}", [String(describing: reason)])) }
        awaitingKeyframe = true
        onKeyframeNeeded?(reason)
    }

    required init?(coder: NSCoder) { fatalError(CWL("不支持从 Storyboard 创建 H264Surface")) }

    @objc private func holdTouchOwnership(_ gesture: UILongPressGestureRecognizer) {
        // The recognizer intentionally does no work. It prevents the parent scroll view
        // from cancelling a CarPlay drag while raw touch callbacks keep their HID semantics.
    }

    /// Frames were skipped while the app was in the background: start again at a fresh keyframe.
    func resumeAfterBackground(skippedFrames: Bool) {
        let wasSuspended = suspended
        suspended = false
        inactive = false
        if wasSuspended || heldPixelBuffer != nil { resumeStartedAt = ProcessInfo.processInfo.systemUptime }
        guard format != nil else { return }
        if (wasSuspended && skippedFrames) || rendererNeedsRecovery {
            recover(reason: CWL("回到前台"))
        } else if awaitingKeyframe {
            onKeyframeNeeded?(CWL("回到前台等待关键帧"))
        } else if heldPixelBuffer != nil {
            // An inactive-only transition did not skip frames or invalidate the decoder.
            // Reveal it as soon as a genuinely new displayed buffer is confirmed.
            checkForFreshDisplay()
            onKeyframeNeeded?(CWL("回到前台刷新预览"))
        }
        if #available(iOS 17.4, *), !display.isReadyForDisplay {
            checkingDisplaySince = ProcessInfo.processInfo.systemUptime
            onKeyframeNeeded?(CWL("回到前台等待显示"))
        }
    }

    func reset() {
        suspended = false
        inactive = false
        flushOnNextKeyframe = false
        releaseHeldImage()
        checkingDisplaySince = nil; lastRecovery = -.infinity
        releaseAllTouches()
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0; awaitingKeyframe = false
        display.flushAndRemoveImage(); format = nil; parameters = nil; hasEnqueuedFrame = false
    }

    private func makeFormat(_ sets: VideoParameterSets) throws -> CMVideoFormatDescription {
        let units = sets.ordered.map { $0 as NSData }
        let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = units.map(\.length)
        var description: CMVideoFormatDescription?
        let status: OSStatus
        switch sets.codec {
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        case .h265:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else {
            throw ProtocolError.malformed(CWL("{1} 参数无效（{2}）", [String(describing: sets.codec.displayName), String(describing: status)]))
        }
        return description
    }

    func enqueue(accessUnit: Data, codec: VideoCodec, parsedUnits: [Data]? = nil) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !suspended else { return }
        let units = try parsedUnits ?? AnnexB.units(in: accessUnit)
        if parameters?.codec != codec { parameters = VideoParameterSets(codec: codec); format = nil }
        var picture: [Data] = []
        var changed = false
        for unit in units {
            if codec.parameterSet(unit) != nil { if parameters!.absorb(unit) { changed = true } }
            else { picture.append(unit) }
        }
        if changed || format == nil, let sets = parameters, sets.isComplete {
            let newFormat = try makeFormat(sets)
            display.stopRequestingMediaData(); requesting = false
            pending.removeAll(); pendingBytes = 0
            holdCurrentImage()
            format = newFormat
            flushOnNextKeyframe = true
            awaitingKeyframe = true
            onLog?(CWL("本机显示层使用 {1}", [String(describing: codec.displayName)]))
        }
        guard !picture.isEmpty else { return }
        guard let format else {
            // Parameter sets were lost (e.g. after a reset); only a new IDR carries them again.
            if !awaitingKeyframe { awaitingKeyframe = true; onKeyframeNeeded?(CWL("缺少参数集")) }
            return
        }
        let keyframe = picture.contains { codec.isRandomAccess($0) }
        let now = ProcessInfo.processInfo.systemUptime
        if rendererNeedsRecovery && !flushOnNextKeyframe {
            // During lock transitions the decoder may stay unavailable for a short time.
            guard now - lastRecovery >= 0.5 else { return }
            recover(reason: CWL("显示层需要恢复：{1}", [String(describing: display.error?.localizedDescription ?? CWL("系统状态变化"))]))
        } else if !flushOnNextKeyframe && (pending.count >= 30 || pendingBytes > 16 * 1024 * 1024) {
            recover(reason: CWL("显示积压 {1} 帧", [String(describing: pending.count)]))
        } else if #available(iOS 17.4, *), !flushOnNextKeyframe {
            if display.isReadyForDisplay {
                checkingDisplaySince = nil
            } else if hasEnqueuedFrame {
                let started = checkingDisplaySince ?? now
                checkingDisplaySince = started
                if now - started >= 1.5, now - lastRecovery >= 1.5 {
                    recover(reason: CWL("收到视频帧后显示层仍未就绪"))
                }
            }
        }
        if awaitingKeyframe {
            guard keyframe else { return }
            if flushOnNextKeyframe {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                display.flush()
                CATransaction.commit()
                flushOnNextKeyframe = false
                hasEnqueuedFrame = false
                lastRecovery = now
                guard !rendererNeedsRecovery else {
                    flushOnNextKeyframe = true
                    onKeyframeNeeded?(CWL("等待系统解码器恢复"))
                    return
                }
                onLog?("preview_decoder_reset idr_ready=1 held_frame=\(heldPixelBuffer != nil)")
                CarLifeDiag.shared.idrEvent(cachedSize: "held=\(heldPixelBuffer != nil)", currentSize: "screen-reset",
                                            ageMs: -1, forced: true)
            }
            awaitingKeyframe = false
        }
        let bytes = try AnnexB.lengthPrefixed(picture)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw ProtocolError.malformed(CWL("无法分配视频缓冲区")) }
        status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) }
        guard status == noErr else { throw ProtocolError.malformed(CWL("无法写入视频缓冲区")) }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw ProtocolError.malformed(CWL("无法创建视频帧")) }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        pending.append((sample, bytes.count)); pendingBytes += bytes.count
        // Retain dependent compressed frames until the decoder is ready. Dropping
        // an arbitrary P-frame corrupts every dependent frame up to the next IDR.
        if !requesting {
            requesting = true
            display.requestMediaDataWhenReady(on: .main) { [weak self] in self?.drain() }
        }
    }

    func suspendForExternalOutput() {
        guard !suspended else { return }
        inactive = true
        holdCurrentImage()
        releaseAllTouches()
        suspended = true
        displayCheckID = UUID(); displayCheckPending = false
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0
        // Decoder reset is deferred until the first fresh IDR after resume.
    }

    private func drain() {
        guard !suspended else { return }
        while display.isReadyForMoreMediaData, !pending.isEmpty {
            let (sample, bytes) = pending.removeFirst(); pendingBytes -= bytes
            display.enqueue(sample)
            carMixLastEnqueueAt = ProcessInfo.processInfo.systemUptime
            hasEnqueuedFrame = true
            onFrameEnqueued?()
            checkForFreshDisplay()
        }
        if pending.isEmpty {
            display.stopRequestingMediaData(); requesting = false
        }
    }

    @objc private func willResignActive() {
        // Capture before backgrounding, not after iOS has revoked decoder resources.
        guard window != nil, format != nil else { return }
        inactive = true
        holdCurrentImage()
    }

    private func holdCurrentImage() {
        guard heldPixelBuffer == nil, hasEnqueuedFrame, !bounds.isEmpty else { return }
        if #available(iOS 17.4, *), let pixel = display.sampleBufferRenderer.displayedPixelBuffer() {
            let image = CIImage(cvPixelBuffer: pixel, options: [.colorSpace: NSNull()])
            guard let cgImage = holdContext.createCGImage(image, from: image.extent, format: .RGBA8,
                                                         colorSpace: CGColorSpaceCreateDeviceRGB()) else { return }
            heldPixelBuffer = pixel
            heldAt = ProcessInfo.processInfo.systemUptime
            CATransaction.begin(); CATransaction.setDisableActions(true)
            lastFrameView.frame = bounds
            lastFrameView.image = UIImage(cgImage: cgImage)
            lastFrameView.isHidden = false
            CATransaction.commit()
            // A retained image is not live input. Do not send touches against stale positions.
            releaseAllTouches(); isUserInteractionEnabled = false
            onLog?("preview_hold captured=1")
        }
    }

    private func checkForFreshDisplay() {
        guard !inactive, !suspended, !awaitingKeyframe, !flushOnNextKeyframe,
              heldPixelBuffer != nil, !displayCheckPending else { return }
        displayCheckPending = true
        let ticket = displayCheckID
        pollFreshDisplay(ticket: ticket, attempt: 0)
    }

    private func pollFreshDisplay(ticket: UUID, attempt: Int) {
        guard displayCheckID == ticket, !inactive, !suspended, let heldPixelBuffer else { return }
        // isReadyForDisplay alone may still describe the OLD retained frame. Comparing buffer
        // identity while holding the old buffer prevents revealing a not-yet-redrawn renderer.
        if #available(iOS 17.4, *), display.isReadyForDisplay,
           let current = display.sampleBufferRenderer.displayedPixelBuffer(), current !== heldPixelBuffer {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - heldAt) * 1000)
            let resumed = Int((ProcessInfo.processInfo.systemUptime - (resumeStartedAt ?? heldAt)) * 1000)
            releaseHeldImage()
            onLog?("preview_resume_live fresh_displayed=1 held_ms=\(elapsed) resume_ms=\(resumed)")
            return
        }
        guard attempt < 60 else {
            displayCheckPending = false
            onLog?("preview_resume_waiting fresh_displayed=0")
            onKeyframeNeeded?(CWL("等待新的预览画面"))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.pollFreshDisplay(ticket: ticket, attempt: attempt + 1)
        }
    }

    private func releaseHeldImage() {
        displayCheckID = UUID(); displayCheckPending = false
        CATransaction.begin(); CATransaction.setDisableActions(true)
        lastFrameView.isHidden = true; lastFrameView.image = nil
        CATransaction.commit()
        heldPixelBuffer = nil
        resumeStartedAt = nil
        isUserInteractionEnabled = true
    }

    // Each UITouch keeps a small id from touchesBegan to touchesEnded, so a finger keeps its HID slot.
    private var fingers: [ObjectIdentifier: (id: Int, touch: UITouch)] = [:]
    private var nextFingerID = 0

    private func normalized(_ touch: UITouch) -> CGPoint? {
        guard let format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let rect = AVMakeRect(aspectRatio: CGSize(width: Int(dimensions.width), height: Int(dimensions.height)), insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let point = touch.location(in: self)
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    private func publish() {
        let points = fingers.values.sorted { $0.id < $1.id }.compactMap { finger in
            normalized(finger.touch).map { TouchPoint(id: finger.id, x: $0.x, y: $0.y) }
        }
        onTouches?(points)
    }

    /// Releases every finger, e.g. when the view leaves the screen mid-gesture.
    func releaseAllTouches() {
        guard !fingers.isEmpty else { return }
        fingers.removeAll(); onTouches?([])
    }

    // MARK: - CarMix 加的：浏览器输出取帧与远程触摸

    /// 取当前正在显示的一帧，给浏览器输出用。iOS 17.4 起可取已显示的画面。
    func carMixSnapshot() -> CGImage? {
        guard #available(iOS 17.4, *) else { return nil }
        guard let pixel = display.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: pixel, options: [.colorSpace: NSNull()])
        return holdContext.createCGImage(image, from: image.extent, format: .RGBA8,
                                         colorSpace: CGColorSpaceCreateDeviceRGB())
    }

    /// 浏览器点画面时走这里，坐标是 0~1 归一化的。
    func carMixTouch(x: Double, y: Double, down: Bool) {
        if down {
            onTouches?([TouchPoint(id: 1, x: min(max(x, 0), 1), y: min(max(y, 0), 1))])
        } else {
            onTouches?([])
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            fingers[ObjectIdentifier(touch)] = (nextFingerID, touch); nextFingerID = (nextFingerID + 1) & 0xff
        }
        publish()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        publish()
        // 拖动过程中也一直盯着有没有新帧，卡住就立刻复位要关键帧，不用等抬手。
        scheduleStallCheck()
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }; publish()
        scheduleStallCheck()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }; publish()
        scheduleStallCheck()
    }

    // MARK: - CarMix 加的：拖动后手机预览卡住的兜底

    /// 手指在车机上滑动时车机跟上了、手机预览却停住，多是 layer 进了 inactive/等待关键帧
    /// 却没人再送帧。这里在抬手 1 秒后检查是否还在进帧，不进就复位并要一张关键帧。
    private func scheduleStallCheck() {
        carMixStallCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.suspended else { return }
            let gap = ProcessInfo.processInfo.systemUptime - self.carMixLastEnqueueAt
            guard gap > 0.8 else { return }
            self.inactive = false
            self.awaitingKeyframe = true
            self.flushOnNextKeyframe = true
            self.releaseHeldImage()
            self.display.stopRequestingMediaData(); self.requesting = false
            self.onLog?("preview_stall_recover gap=\(String(format: "%.2f", gap))")
            self.onKeyframeNeeded?(CWL("预览卡住，重新要关键帧"))
        }
        carMixStallCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }
}
