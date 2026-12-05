import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// HEVC/Annex-B encoder for ReplayKit frames. LTR is intentionally not enabled in this first port;
/// a receiver Recover request causes the next encoded frame to be an IDR.
final class PDVideoEncoder {
    private let session: VTCompressionSession
    private let lock = NSLock()
    private var forceKeyFrame = true

    var onOutput: ((UInt32, UInt64, Data, Bool) -> Void)?
    var onDrop: ((UInt32) -> Void)?

    init(width: Int, height: Int, fps: Int = 60, bitrate: Int = 18_000_000) throws {
        var created: VTCompressionSession?
        var encoderSpecification: [CFString: Any] = [:]
        if #available(iOS 17.4, *) {
            encoderSpecification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpecification.isEmpty ? nil : encoderSpecification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw NSError(domain: "PopkaDisplayHost.Video", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "VideoToolbox HEVC encoder unavailable (\(status))"])
        }
        session = created

        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps)),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 5)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 5))
        ]
        for (key, value) in properties {
            let result = VTSessionSetProperty(created, key: key, value: value)
            if result != noErr { NSLog("[PopkaDisplayHost] encoder property %@ rejected: %d", String(describing: key), result) }
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func requestKeyFrame() {
        lock.lock(); forceKeyFrame = true; lock.unlock()
    }

    func encode(_ pixelBuffer: CVPixelBuffer, frameID: UInt32, displayTime: UInt64, pts: CMTime) {
        lock.lock()
        let makeKey = forceKeyFrame
        forceKeyFrame = false
        lock.unlock()

        let options: CFDictionary? = makeKey
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: options,
            infoFlagsOut: nil
        ) { [weak self] status, flags, sampleBuffer in
            guard let self else { return }
            guard status == noErr, !flags.contains(.frameDropped), let sampleBuffer else {
                if makeKey { self.requestKeyFrame() }
                self.onDrop?(frameID)
                return
            }
            let (data, keyFrame) = Self.annexB(sampleBuffer)
            guard !data.isEmpty else {
                if makeKey { self.requestKeyFrame() }
                self.onDrop?(frameID)
                return
            }
            self.onOutput?(frameID, displayTime, data, keyFrame)
        }
        if status != noErr {
            if makeKey { requestKeyFrame() }
            onDrop?(frameID)
        }
    }

    private static func annexB(_ sampleBuffer: CMSampleBuffer) -> (Data, Bool) {
        let startCode = Data([0, 0, 0, 1])
        let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        var output = Data(capacity: CMSampleBufferGetTotalSampleSize(sampleBuffer) + 256)

        if !notSync, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var length = 0
                let result = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                if result == noErr, let pointer, length > 0 {
                    output.append(startCode)
                    output.append(pointer, count: length)
                }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return (output, !notSync) }
        var totalLength = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let result = CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &pointer
        )
        guard result == kCMBlockBufferNoErr, let pointer else { return (output, !notSync) }

        var offset = 0
        while offset + 4 <= totalLength {
            let length = Int(UInt32(bigEndian: UnsafeRawPointer(pointer + offset).loadUnaligned(as: UInt32.self)))
            guard length > 0, length <= totalLength - offset - 4 else { break }
            output.append(startCode)
            output.append(Data(bytes: pointer + offset + 4, count: length))
            offset += 4 + length
        }
        return (output, !notSync)
    }
}
