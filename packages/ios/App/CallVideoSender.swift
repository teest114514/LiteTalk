import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Standard VideoToolbox output. Convert the length-prefixed access unit to
/// the upstream media worker's Annex-B form, with parameter sets on each IDR.
enum CallVideoAccessUnit {
    static func make(_ sample: CMSampleBuffer, codec: CallVideoFrame.Codec) throws -> Data {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample),
              (1...CallVideoFrame.limit).contains(CMBlockBufferGetDataLength(block))
        else { throw CallVideoError.invalidUnit }
        let expected = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        guard CMFormatDescriptionGetMediaSubType(format) == expected else { throw CallVideoError.invalidFormat }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
        let isKey = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
        let startCode: [UInt8] = [0, 0, 0, 1]
        var payload = Data()
        var count = 0
        var width: Int32 = 0
        func parameter(_ index: Int, _ pointer: inout UnsafePointer<UInt8>?, _ length: inout Int) -> OSStatus {
            if codec == .h264 {
                return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &width)
            }
            return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                parameterSetPointerOut: &pointer, parameterSetSizeOut: &length,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &width)
        }
        var set: UnsafePointer<UInt8>?
        var length = 0
        guard parameter(0, &set, &length) == noErr, (1...4).contains(width),
              count == (codec == .h264 ? 2 : 3) else { throw CallVideoError.invalidFormat }
        if isKey {
            for idx in 0..<count {
                guard parameter(idx, &set, &length) == noErr, let set, (1...4096).contains(length)
                else { throw CallVideoError.invalidFormat }
                payload.append(contentsOf: startCode)
                payload.append(set, count: length)
            }
        }
        let dataLength = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: dataLength)
        let copied = bytes.withUnsafeMutableBytes { pointer in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: dataLength, destination: pointer.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { throw CallVideoError.invalidUnit }
        let header = Int(width)
        var offset = 0
        var parts = 0
        while offset < dataLength {
            guard offset + header <= dataLength, parts < 120 else { throw CallVideoError.invalidUnit }
            var len = 0
            for byte in bytes[offset..<(offset + header)] { len = (len << 8) | Int(byte) }
            offset += header
            guard len > 0, len <= dataLength - offset,
                  payload.count + len + 4 <= CallVideoFrame.limit else { throw CallVideoError.invalidUnit }
            payload.append(contentsOf: startCode)
            payload.append(contentsOf: bytes[offset..<(offset + len)])
            offset += len
            parts += 1
        }
        guard parts > 0 else { throw CallVideoError.invalidUnit }
        return payload
    }
}

/// One standard-codec session, never shared across camera generations.
final class CallVideoEncoder {
    private let session: VTCompressionSession
    private let codec: CallVideoFrame.Codec
    let width: Int
    let height: Int

    init(codec: CallVideoFrame.Codec, width: Int, height: Int) throws {
        guard (16...640).contains(width), (16...640).contains(height), width % 2 == 0, height % 2 == 0
        else { throw CallVideoError.invalidFormat }
        self.codec = codec
        self.width = width
        self.height = height
        var result: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height), codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &result)
        guard status == noErr, let result else { throw CallVideoError.invalidFormat }
        session = result
        let profile = codec == .h264 ? kVTProfileLevel_H264_Baseline_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
        let properties: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: 30,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: 15,
            kVTCompressionPropertyKey_AverageBitRate as String: 350_000,
            kVTCompressionPropertyKey_ProfileLevel as String: profile as Any,
        ]
        guard VTSessionSetProperties(result, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(result) == noErr else {
            VTCompressionSessionInvalidate(result)
            throw CallVideoError.invalidFormat
        }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func encode(_ pixel: CVImageBuffer, time: CMTime, forceIDR: Bool,
                output: @escaping @Sendable (Data?) -> Void) -> Bool {
        let properties = forceIDR ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let codec = codec
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixel,
            presentationTimeStamp: time, duration: CMTime(value: 1, timescale: 15),
            frameProperties: properties, infoFlagsOut: nil) { status, flags, buffer in
                if status == noErr, let buffer, !flags.contains(.frameDropped) {
                    output(try? CallVideoAccessUnit.make(buffer, codec: codec))
                } else { output(nil) }
            }
        return status == noErr
    }

    func finish() { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
}

#if os(iOS)
import OSLog

/// Capture only after a verified server AV update and an explicit user action.
/// Native frame callbacks cannot resurrect an old generation after camera-off.
final class CallCameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let capacity: DispatchSemaphore
        init(_ capacity: DispatchSemaphore) { self.capacity = capacity }
        func release() {
            lock.lock()
            defer { lock.unlock() }
            if !finished { finished = true; capacity.signal() }
        }
    }
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "xiaomei.call.camera", qos: .userInitiated)
    private let port: CallVideoPort
    private let generation: UInt32
    private let codec: CallVideoFrame.Codec
    private let failure: @Sendable () -> Void
    private let ready: @Sendable (Bool, AVCaptureVideoPreviewLayer) -> Void
    private var encoder: CallVideoEncoder?
    private var output: AVCaptureVideoDataOutput?
    private var captureStart: CMTime?
    private var lastFrameMS: UInt32?
    private let metrics = Metrics()
    private final class Metrics: @unchecked Sendable {
        private let lock = NSLock()
        private var captured = 0, encoded = 0, queued = 0
        func input() { lock.lock(); captured += 1; lock.unlock() }
        func output(valid: Bool, accepted: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if valid { encoded += 1 }
            if accepted { queued += 1 }
            return accepted && queued == 1
        }
        func counts() -> (Int, Int, Int) {
            lock.lock(); defer { lock.unlock() }
            return (captured, encoded, queued)
        }
    }
    private let log = Logger(subsystem: "dev.agentwechat.xiaomei", category: "video-uplink")
    private var lastReport = ContinuousClock.now
    private var firstHandoffLogged = false
    private let packetBaseline: UInt64
    @MainActor func diagnosticSnapshot() -> CallVideoDiagnostic.Uplink {
        let (captured, encoded, queued) = metrics.counts()
        return .init(codec: codec, captured: captured, encoded: encoded, queued: queued,
                     totalPackets: port.sentCameraPackets, baseline: packetBaseline)
    }

    @MainActor func reportIfDue() {
        let packets = port.sentCameraPackets
        if !firstHandoffLogged, packets > packetBaseline {
            firstHandoffLogged = true
            log.notice("stage=first_udp_handoff codec=\(self.codec.rawValue, privacy: .public)")
        }
        let now = ContinuousClock.now
        guard now - lastReport >= .seconds(5) else { return }
        lastReport = now
        let (captured, encoded, queued) = metrics.counts()
        log.notice("codec=\(self.codec.rawValue, privacy: .public) captured=\(captured, privacy: .public) encoded=\(encoded, privacy: .public) queued=\(queued, privacy: .public) udp_packets=\(self.port.sentCameraPackets, privacy: .public)")
    }
    private var firstFrame = true
    private var failed = false
    private let capacity = DispatchSemaphore(value: 2)

    init(port: CallVideoPort, generation: UInt32, codec: CallVideoFrame.Codec,
         ready: @escaping @Sendable (Bool, AVCaptureVideoPreviewLayer) -> Void, failure: @escaping @Sendable () -> Void) {
        self.port = port
        self.generation = generation
        self.codec = codec
        self.packetBaseline = port.sentCameraPackets
        self.failure = failure
        self.ready = ready
    }

    func start() {
        log.notice("stage=switch_av_confirmed codec=\(self.codec.rawValue, privacy: .public)")
        queue.async { [self] in
            do {
                guard port.cameraGeneration == generation,
                      AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                      let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                else { throw CallVideoError.invalidFormat }
                try configure(device)
                guard port.cameraGeneration == generation else { return }
                // Make the capture connection once, on the session queue. Layout changes
                // only move this same layer between main-thread presentation hosts.
                let preview = AVCaptureVideoPreviewLayer(session: session)
                preview.videoGravity = .resizeAspectFill
                session.startRunning()
                if session.isRunning, port.cameraGeneration == generation { ready(session.isMultitaskingCameraAccessEnabled, preview) }
                else if !session.isRunning { signalFailure() }
            } catch { signalFailure() }
        }
    }

    private func configure(_ device: AVCaptureDevice) throws {
        let input = try AVCaptureDeviceInput(device: device)
        let data = AVCaptureVideoDataOutput()
        data.alwaysDiscardsLateVideoFrames = true
        data.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canSetSessionPreset(.vga640x480), session.canAddInput(input), session.canAddOutput(data)
        else { throw CallVideoError.invalidFormat }
        session.sessionPreset = .vga640x480
        session.addInput(input)
        session.addOutput(data)
        if session.isMultitaskingCameraAccessSupported { session.isMultitaskingCameraAccessEnabled = true }
        guard let connection = data.connection(with: .video) else { throw CallVideoError.invalidFormat }
        // The upstream direct video path signals a +90° display correction.
        // Apply the inverse adjustment to the device's upright capture angle.
        let orientation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        let angle = (orientation.videoRotationAngleForHorizonLevelCapture + 270).truncatingRemainder(dividingBy: 360)
        guard connection.isVideoRotationAngleSupported(angle) else { throw CallVideoError.invalidFormat }
        connection.videoRotationAngle = angle
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        data.setSampleBufferDelegate(self, queue: queue)
        output = data
    }

    func stop() {
        queue.async { [self] in
            output?.setSampleBufferDelegate(nil, queue: nil)
            if session.isRunning { session.stopRunning() }
            encoder?.finish()
            encoder = nil
        }
    }

    private func signalFailure() {
        guard !failed else { return }
        failed = true
        failure()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !failed, port.cameraGeneration == generation, let pixel = CMSampleBufferGetImageBuffer(buffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard pts.isNumeric else { return }
        let origin = captureStart ?? pts
        captureStart = origin
        let millis = CMTimeConvertScale(CMTimeSubtract(pts, origin), timescale: 1000, method: .roundHalfAwayFromZero)
        guard millis.isNumeric, let captureMS = UInt32(exactly: millis.value),
              lastFrameMS.map({ Int64(captureMS) - Int64($0) >= 65 }) ?? true else { return }
        metrics.input()
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        if encoder?.width != width || encoder?.height != height {
            do {
                encoder?.finish()
                encoder = try CallVideoEncoder(codec: codec, width: width, height: height)
                firstFrame = true
            } catch { signalFailure(); return }
        }
        guard let encoder else { return }
        guard capacity.wait(timeout: .now()) == .success else { return }
        let permit = Permit(capacity)
        let requested = port.needKeyframe(generation: generation)
        let force = firstFrame || requested
        firstFrame = false
        lastFrameMS = captureMS
        let submitted = encoder.encode(pixel, time: pts, forceIDR: force) {
            [port, generation, permit, metrics, log, codec] data in
            defer { permit.release() }
            let queued = data.map { port.sendCamera($0, generation: generation, captureMS: captureMS) } ?? false
            // Rust accepts a generation's first frame only if the IDR includes all parameter sets.
            if metrics.output(valid: data != nil, accepted: queued) {
                log.notice("stage=first_configured_keyframe_queued codec=\(codec.rawValue, privacy: .public)")
            }
        }
        if !submitted { permit.release(); signalFailure() }
    }
}
#endif
