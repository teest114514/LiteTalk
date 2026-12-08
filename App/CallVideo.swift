import AVFoundation
import CoreMedia
import Foundation
#if os(iOS)
import AVKit
import UIKit
#endif

/// Presentation follows the exact currently connected video call. This type
/// cannot start, end or mutate a call, and carries no media ownership.
struct VideoCallPresentation {
    enum Mode: Equatable { case docked, floating, fullscreen }

    struct Anchor: Equatable {
        enum Side: Equatable { case leading, trailing }
        let side: Side
        let vertical: CGFloat

        init(side: Side, vertical: CGFloat) {
            self.side = side
            self.vertical = vertical.isFinite ? min(1, max(0, vertical)) : 1
        }

        static let initial = Self(side: .trailing, vertical: 1)
    }

    private(set) var callID: String?
    private(set) var mode: Mode = .docked
    private var floatingAnchor: Anchor = .initial

    mutating func observe(_ currentID: String?) {
        guard callID != currentID else { return }
        callID = currentID
        mode = .docked
        floatingAnchor = .initial
    }

    func layout(for currentID: String?) -> Mode {
        guard let currentID, callID == currentID else { return .docked }
        return mode
    }

    mutating func select(_ mode: Mode, for capturedID: String, currentID: String?) {
        guard capturedID == currentID else { return }
        observe(currentID)
        self.mode = mode
    }

    func anchor(for currentID: String?) -> Anchor {
        guard let currentID, callID == currentID else { return .initial }
        return floatingAnchor
    }

    mutating func move(_ anchor: Anchor, for capturedID: String, currentID: String?) {
        guard capturedID == currentID, callID == capturedID, mode == .floating else { return }
        floatingAnchor = anchor
    }
}

/// Geometry is recomputed from the current safe-area proposal. The normalized
/// edge anchor persists across keyboard and orientation changes in one call.
struct FloatingCallLayout {
    let region: CGRect
    let size: CGSize
    let showsVideo: Bool
    private let left: CGFloat
    private let right: CGFloat
    private let top: CGFloat
    private let bottom: CGFloat

    init(viewport: CGSize) {
        let width = viewport.width.isFinite ? max(0, viewport.width) : 0
        let height = viewport.height.isFinite ? max(0, viewport.height) : 0
        let horizontal = min(12, width / 2)
        let vertical = min(10, height / 2)
        // In the normal portrait viewport leave the call strip and tab rail
        // reachable. When the keyboard or landscape constrains height, shrink
        // these reserves and the card before clamping its center.
        let spareHeight = max(0, height - 182 - 2 * vertical)
        let topInset = vertical + min(64, spareHeight * 0.55)
        let bottomInset = vertical + min(52, spareHeight * 0.45)
        let region = CGRect(x: horizontal, y: topInset, width: max(0, width - 2 * horizontal),
                            height: max(0, height - topInset - bottomInset))
        self.region = region
        showsVideo = region.height >= 182 && region.width >= 140
        size = .init(width: min(176, region.width), height: min(showsVideo ? 182 : 44, region.height))
        left = region.minX + size.width / 2
        right = region.maxX - size.width / 2
        top = region.minY + size.height / 2
        bottom = region.maxY - size.height / 2
    }

    func center(for anchor: VideoCallPresentation.Anchor, drag: CGSize = .zero) -> CGPoint {
        let dx = drag.width.isFinite ? drag.width : 0
        let dy = drag.height.isFinite ? drag.height : 0
        let baseX = anchor.side == .leading ? left : right
        let baseY = top + (bottom - top) * anchor.vertical
        return .init(x: min(right, max(left, baseX + dx)), y: min(bottom, max(top, baseY + dy)))
    }

    func snapped(_ position: CGPoint, from anchor: VideoCallPresentation.Anchor) -> VideoCallPresentation.Anchor {
        let side: VideoCallPresentation.Anchor.Side = right > left && position.x.isFinite
            ? (position.x < (left + right) / 2 ? .leading : .trailing)
            : anchor.side
        let vertical = bottom > top && position.y.isFinite ? (position.y - top) / (bottom - top) : anchor.vertical
        return .init(side: side, vertical: vertical)
    }
}

struct CallVideoFrame {
    enum Codec: UInt8 { case h264 = 9, hevc = 15 }

    static let limit = 512 * 1024
    let bytes: Data
    let codec: Codec
    let timestamp: UInt32
    let orientation: UInt8
    let flags: UInt8

    var keyframe: Bool { flags & 1 != 0 }
    var config: Bool { flags & 2 != 0 }
    var reset: Bool { flags & 4 != 0 }
}

enum CallCameraStatus: String { case unavailable, off, waiting, on, failed }

/// Counts only what the local pipeline observed, not playback or peer delivery.
struct CallVideoDiagnostic: Equatable {
    struct Uplink: Equatable {
        let codec: CallVideoFrame.Codec
        let captured: Int
        let encoded: Int
        let queued: Int
        let packets: UInt64

        init(codec: CallVideoFrame.Codec, captured: Int, encoded: Int, queued: Int,
             totalPackets: UInt64, baseline: UInt64) {
            self.codec = codec
            self.captured = captured
            self.encoded = encoded
            self.queued = queued
            packets = totalPackets >= baseline ? totalPackets - baseline : 0
        }
    }

    struct Downlink: Equatable {
        private(set) var submitted = 0
        private(set) var rejected = 0

        mutating func record(submitted: Bool) {
            if submitted { self.submitted += 1 }
            else { rejected += 1 }
        }
    }

    let camera: CallCameraStatus
    let uplink: Uplink?
    let downlink: Downlink?
    let downlinkIsSelectedGroupStream: Bool

    func report(build: String) -> String {
        let bytes = build.utf8
        let validBuild = !bytes.isEmpty && bytes.count <= 24 && bytes.allSatisfy { $0 == 46 || (48...57).contains($0) }
        var lines = ["XiaoeMei call video diagnostic v1", "build=\(validBuild ? build : "unknown")",
                     "camera=\(camera.rawValue)"]
        if let uplink {
            let codec = uplink.codec == .hevc ? "hevc" : "h264"
            lines.append("uplink.codec=\(codec) captured=\(uplink.captured) encoded=\(uplink.encoded) queued=\(uplink.queued) udp_packets=\(uplink.packets)")
        } else {
            lines.append("uplink=unavailable")
        }
        let stream = downlinkIsSelectedGroupStream ? "selected_group" : "direct"
        if let downlink {
            lines.append("downlink.stream=\(stream) renderer_submitted=\(downlink.submitted) renderer_rejected=\(downlink.rejected)")
        } else {
            lines.append("downlink.stream=\(stream) status=unavailable")
        }
        return lines.joined(separator: "\n")
    }
}

enum CallVideoError: Error { case invalidUnit, missingKeyframe, invalidFormat }

/// Converts already authenticated Annex-B units into Core Media samples.
/// Maintains one bounded decoder configuration; never opens a file or URL.
struct CallVideoSamples {
    private var codec: CallVideoFrame.Codec?
    private var description: CMVideoFormatDescription?
    private var parameterSets: [Data] = []

    mutating func clear() { self = .init() }

    static func units(_ data: Data) throws -> [Range<Int>] {
        guard !data.isEmpty, data.count <= CallVideoFrame.limit else { throw CallVideoError.invalidUnit }
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var spans: [Range<Int>] = []
            var start: Int?
            var zeros = 0
            for (index, byte) in bytes.enumerated() {
                if byte == 1, zeros >= 2 {
                    let end = index - zeros
                    if let start {
                        guard end > start, spans.count < 127 else { throw CallVideoError.invalidUnit }
                        spans.append(start..<end)
                    } else if end != 0 {
                        throw CallVideoError.invalidUnit
                    }
                    start = index + 1
                }
                zeros = byte == 0 ? zeros + 1 : 0
            }
            guard let start, bytes.count - zeros > start else { throw CallVideoError.invalidUnit }
            spans.append(start..<(bytes.count - zeros))
            return spans
        }
    }

    mutating func sample(_ frame: CallVideoFrame) throws -> CMSampleBuffer {
        let units = try Self.units(frame.bytes)
        if frame.reset || codec != frame.codec { clear() }
        let tags = frame.codec == .h264 ? [7, 8] : [32, 33, 34]
        var settings: [Int: Data] = [:]
        var payload = Data()
        var hasSlice = false
        var hasIDR = false
        for range in units {
            let start = frame.bytes.index(frame.bytes.startIndex, offsetBy: range.lowerBound)
            let end = frame.bytes.index(frame.bytes.startIndex, offsetBy: range.upperBound)
            let first = frame.bytes[start]
            guard first & 0x80 == 0, frame.codec == .h264 || range.count >= 2 else { throw CallVideoError.invalidUnit }
            let type = frame.codec == .h264 ? Int(first & 0x1f) : Int((first >> 1) & 0x3f)
            if tags.contains(type) {
                guard range.count <= 4096, settings[type] == nil else { throw CallVideoError.invalidFormat }
                settings[type] = frame.bytes.subdata(in: start..<end)
                continue
            }
            let slice = frame.codec == .h264 ? (1...5).contains(type) : (0...31).contains(type)
            hasSlice = hasSlice || slice
            hasIDR = hasIDR || (frame.codec == .h264 ? type == 5 : (16...21).contains(type))
            var size = UInt32(range.count).bigEndian
            withUnsafeBytes(of: &size) { payload.append(contentsOf: $0) }
            payload.append(contentsOf: frame.bytes[start..<end])
        }
        guard hasSlice, !payload.isEmpty else { throw CallVideoError.invalidUnit }
        if !settings.isEmpty {
            let sets = tags.compactMap { settings[$0] }
            guard frame.keyframe, frame.config, hasIDR, sets.count == tags.count else { throw CallVideoError.missingKeyframe }
            if sets != parameterSets || description == nil {
                description = try Self.format(frame.codec, sets: sets)
                parameterSets = sets
            }
        }
        guard let format = description, !frame.reset || (frame.keyframe && hasIDR)
        else { throw CallVideoError.missingKeyframe }
        codec = frame.codec

        var output: CMBlockBuffer?
        let count = payload.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &output) == kCMBlockBufferNoErr,
              let output else { throw CallVideoError.invalidUnit }
        let copy = payload.withUnsafeBytes { source -> OSStatus in
            guard let bytes = source.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: output, offsetIntoDestination: 0, dataLength: count)
        }
        guard copy == kCMBlockBufferNoErr else { throw CallVideoError.invalidUnit }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: .init(value: Int64(frame.timestamp), timescale: 1000), decodeTimeStamp: .invalid)
        var sampleSize = count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: output, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr, let sample else {
            throw CallVideoError.invalidUnit
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) == 1 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static func format(_ codec: CallVideoFrame.Codec, sets: [Data]) throws -> CMVideoFormatDescription {
        var out: CMFormatDescription?
        var storage: [UInt8] = []
        var offsets: [Int] = []
        for set in sets { offsets.append(storage.count); storage.append(contentsOf: set) }
        let lengths = sets.map(\.count)
        let result = storage.withUnsafeBufferPointer { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            let pointers = offsets.map { base.advanced(by: $0) }
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count, parameterSetPointers: pointers,
                    parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: lengths,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
        }
        guard result == noErr, let out else { throw CallVideoError.invalidFormat }
        let size = CMVideoFormatDescriptionGetDimensions(out)
        guard (1...1920).contains(size.width), (1...1920).contains(size.height),
              Int64(size.width) * Int64(size.height) <= 2_073_600 else { throw CallVideoError.invalidFormat }
        return out
    }
}

#if os(iOS)
final class CallVideoPort: @unchecked Sendable {
    private let handle: OpaquePointer
    init(owning handle: OpaquePointer) { self.handle = handle }
    deinit { xm_call_video_free(handle) }

    func next() -> CallVideoFrame? {
        let frame = xm_call_video_pop(handle)
        defer { xm_call_video_frame_free(frame) }
        guard let data = frame.bytes, (1...CallVideoFrame.limit).contains(frame.len),
              let codec = CallVideoFrame.Codec(rawValue: frame.codec) else { return nil }
        return .init(bytes: Data(bytes: data, count: frame.len), codec: codec,
                     timestamp: frame.timestamp_ms, orientation: frame.orientation, flags: frame.flags)
    }

    var active: Bool { xm_call_video_active(handle) == 1 }
    func setWatching(_ enabled: Bool) -> Bool {
        xm_call_video_set_watching(handle, enabled ? 1 : 0) == 1
    }
    func requestKeyframe() { xm_call_video_request_keyframe(handle) }
    func resync() { xm_call_video_resync(handle) }
    var cameraCodec: CallVideoFrame.Codec? { .init(rawValue: xm_call_video_camera_codec(handle)) }
    var cameraStatus: UInt8 { xm_call_video_camera_status(handle) }
    var cameraGeneration: UInt32 { xm_call_video_camera_generation(handle) }
    func requestCamera(_ enabled: Bool, mic: Bool) -> Bool {
        xm_call_video_camera_request(handle, enabled ? 1 : 0, mic ? 1 : 0, 0) == 1
    }
    func updateMic(_ enabled: Bool) {
        _ = xm_call_video_camera_request(handle, 0, enabled ? 1 : 0, 1)
    }
    func needKeyframe(generation: UInt32) -> Bool { xm_call_video_camera_keyframe(handle, generation) == 1 }
    var sentCameraPackets: UInt64 { xm_call_video_camera_sent_packets(handle) }
    func sendCamera(_ data: Data, generation: UInt32, captureMS: UInt32) -> Bool {
        data.withUnsafeBytes { bytes in
            let input = bytes.bindMemory(to: UInt8.self)
            return xm_call_video_camera_frame(handle, generation, captureMS, input.baseAddress, input.count) == 1
        }
    }
}

final class ConferenceVideoPort: @unchecked Sendable {
    private let handle: OpaquePointer
    init(owning handle: OpaquePointer) { self.handle = handle }
    deinit { xm_conference_video_free(handle) }

    func tickets() -> [UInt32] {
        var buffer = [UInt32](repeating: 0, count: 9)
        let count = buffer.withUnsafeMutableBufferPointer {
            xm_conference_video_tracks(handle, $0.baseAddress, $0.count)
        }
        return Array(buffer.prefix(count))
    }
    func identity(_ ticket: UInt32) -> String? {
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = bytes.withUnsafeMutableBufferPointer {
            xm_conference_video_identity(handle, ticket, $0.baseAddress, $0.count)
        }
        return count > 0 ? String(bytes: bytes.prefix(count), encoding: .utf8) : nil
    }
    func track(_ ticket: UInt32) -> CallVideoPort? {
        xm_conference_video_port(handle, ticket).map { CallVideoPort(owning: $0) }
    }
    func watch(_ ticket: UInt32?) -> Bool {
        xm_conference_video_set_watching(handle, ticket ?? 0) == 1
    }
    var failed: Bool { xm_conference_video_failed(handle) == 1 }
}

struct ConferenceVideoChoice: Identifiable, Equatable {
    let id: UInt32
    let name: String
}

@MainActor
final class CallVideoReceiver {
    let layer = AVSampleBufferDisplayLayer()
    private var samples = CallVideoSamples()
    private var inlineReference = false
    private(set) var diagnostic = CallVideoDiagnostic.Downlink()

    func recordRejection() { diagnostic.record(submitted: false) }

    init() { layer.videoGravity = .resizeAspect }

    func clear() {
        samples.clear()
        clearInline()
    }

    func clearInline() {
        inlineReference = false
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func render(_ frame: CallVideoFrame, inline: Bool, pictureInPicture: CallPictureInPicture?,
                current: () -> Bool) async throws {
        let renderer = layer.sampleBufferRenderer
        if frame.reset {
            inlineReference = false
            samples.clear()
            if inline {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    renderer.flush(removingDisplayedImage: true) { continuation.resume() }
                }
            } else {
                renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
        guard current(), !Task.isCancelled else { throw CancellationError() }
        let sendInline = inline && renderer.isReadyForMoreMediaData && !renderer.requiresFlushToResumeDecoding
            && (frame.keyframe || inlineReference)
        if !sendInline { inlineReference = false }
        let sample = try samples.sample(frame)
        if sendInline {
            renderer.enqueue(sample)
            inlineReference = true
        }
        let sentPiP = pictureInPicture?.enqueue(sample, frame: frame) ?? false
        guard sendInline || sentPiP else { throw CallVideoError.missingKeyframe }
        diagnostic.record(submitted: true)
    }
}

@MainActor
final class CallPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    enum End { case unavailable, stopped(restoring: Bool) }

    private final class Surface: UIView {
        let video = AVSampleBufferDisplayLayer()
        private var rotated = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.addSublayer(video)
        }

        required init?(coder: NSCoder) { nil }

        func orient(_ rotated: Bool) {
            guard self.rotated != rotated else { return }
            self.rotated = rotated
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.bounds = .init(origin: .zero, size: rotated
                ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            video.position = CGPoint(x: bounds.midX, y: bounds.midY)
            video.setAffineTransform(rotated ? CGAffineTransform(rotationAngle: .pi / 2) : .identity)
            CATransaction.commit()
        }
    }

    let callID: String
    let attempt = UUID()
    private let surface = Surface(frame: .zero)
    private let controller: AVPictureInPictureController
    private weak var source: UIView?
    private var observation: NSKeyValueObservation?
    private var deadline: Task<Void, Never>?
    private var ended: ((End) -> Void)?
    private var started = false
    private var didStart = false
    private var restoring = false
    private var hasKeyframe = false
    private var refreshKeyframe = true
    private var nextRefreshAfter: ContinuousClock.Instant?

    var hasSystemWindow: Bool { didStart || controller.isPictureInPictureActive }

    init?(callID: String, source: UIView) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), source.window != nil else { return nil }
        self.callID = callID
        self.source = source
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width: 320, height: 240)
        content.view.backgroundColor = .black
        content.view.clipsToBounds = true
        surface.frame = content.view.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.video.videoGravity = .resizeAspect
        content.view.addSubview(surface)
        let input = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: source, contentViewController: content)
        controller = AVPictureInPictureController(contentSource: input)
        super.init()
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.delegate = self
    }

    func begin(onEnd: @escaping (End) -> Void) {
        ended = onEnd
        observation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.startWhenReady() }
        }
        deadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, !self.hasSystemWindow else { return }
            self.finish(.unavailable)
        }
    }

    private func startWhenReady() {
        guard !started, ended != nil, hasKeyframe, controller.isPictureInPicturePossible,
              UIApplication.shared.applicationState == .active, source?.window != nil else { return }
        started = true
        controller.startPictureInPicture()
    }

    func takeKeyframeRequest() -> Bool {
        let now = ContinuousClock.now
        guard refreshKeyframe, nextRefreshAfter.map({ now >= $0 }) ?? true else { return false }
        refreshKeyframe = false
        nextRefreshAfter = now.advanced(by: .milliseconds(600))
        return true
    }

    func clearVideo(requestKeyframe: Bool = true) {
        hasKeyframe = false
        refreshKeyframe = requestKeyframe
        surface.video.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func enqueue(_ sample: CMSampleBuffer, frame: CallVideoFrame) -> Bool {
        guard ended != nil else { return false }
        let renderer = surface.video.sampleBufferRenderer
        if frame.reset || renderer.requiresFlushToResumeDecoding {
            clearVideo(requestKeyframe: !frame.keyframe)
        }
        guard hasKeyframe || frame.keyframe else { return false }
        guard renderer.isReadyForMoreMediaData else {
            if !refreshKeyframe { clearVideo() }
            return false
        }
        surface.orient(frame.orientation == 1)
        renderer.enqueue(sample)
        hasKeyframe = true
        startWhenReady()
        return true
    }

    func invalidate() {
        ended = nil
        deadline?.cancel()
        observation?.invalidate()
        observation = nil
        controller.delegate = nil
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        controller.contentSource = nil
        clearVideo(requestKeyframe: false)
    }

    private func finish(_ result: End) {
        let callback = ended
        invalidate()
        callback?(result)
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.ended != nil else { return }
            self.didStart = true
            self.deadline?.cancel()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.finish(.unavailable) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.finish(.stopped(restoring: self.restoring))
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.ended != nil else { completion(false); return }
            self.restoring = self.source?.window != nil && UIApplication.shared.isProtectedDataAvailable
            completion(self.restoring)
        }
    }
}
#endif
