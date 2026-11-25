#if DEBUG
import AVFoundation
import Foundation
import ScribeCore

/// 轻量级采集服务桩（仅供 SwiftUI Preview 使用）。
public final class PreviewCaptureService: AudioCaptureService, @unchecked Sendable {
    public let remoteAudio: AsyncStream<TimedBuffer>
    public let micAudio: AsyncStream<TimedBuffer>
    public let events: AsyncStream<CaptureEvent>
    public let levels: AsyncStream<AudioLevels>

    public init() {
        self.remoteAudio = AsyncStream { _ in }
        self.micAudio = AsyncStream { _ in }
        self.events = AsyncStream { _ in }
        self.levels = AsyncStream { _ in }
    }

    public func start(filter: CaptureFilter) async throws {}
    public func pause() async {}
    public func resume() async throws {}
    public func stop() async {}
}

/// 轻量级转写器桩（仅供 SwiftUI Preview 使用）。
public final class PreviewTranscriber: Transcriber, @unchecked Sendable {
    public let segments: AsyncThrowingStream<Segment, Error>

    public init() {
        self.segments = AsyncThrowingStream { _ in }
    }

    public func start(sessionOrigin: UInt64) async throws {}
    public func feed(_ input: TimedBuffer) {}
    public func finish() async {}
}
#endif
