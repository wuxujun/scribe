import AVFoundation
import Foundation
import os
import ScribeCore
import ScribeStorage

/// 历史详情页录音播放声道模式（两路可切换或混合播放）。
///
/// ### 播放器技术方案选择说明（任务 D-6c 第 3 条）
/// - **为什么选择双 `AVAudioPlayer` 同步控制，而非单路或 `AVPlayer`**：
///   1. `AudioArchiveWriter` 产出的本地归档为同目录下的两个单声道 AAC 文件：`me.m4a`（麦克风/我）与 `remote.m4a`（系统声音/对方），
///      二者在录制时已经以同一个 `sessionOrigin` 为 `0.0` 秒起点完成了样本帧级别的静音对齐；
///   2. 本地 `.m4a` 随机跳转（点击任意片段时间戳跳转）需要毫秒级同步定位与零缓冲延迟。`AVAudioPlayer` 直接基于本地文件句柄与 AudioQueue 解码，
///      支持 `prepareToPlay()`、`currentTime` 同步读写以及 `volume` 独立调节，可在「混合（我 + 对方）」「仅我（麦克风）」「仅对方（系统声音）」三种模式间无缝切换，无需重新加载资源；
///   3. **D-5 崩溃恢复与文件容错**：当会话因崩溃恢复导致其中一路文件缺失、截断或损坏无法打开时，双 `AVAudioPlayer` 可自动降级为单路可用播放并给出提示；
///      若两路均不可用，则明确提示「录音文件不完整或不可用」而不崩溃。
public enum AudioPlaybackTrackMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    /// 混合播放：同时播放 `me.m4a` 与 `remote.m4a`。
    case both
    /// 仅播放我方（麦克风 `me.m4a`）。
    case meOnly
    /// 仅播放对方（系统声音 `remote.m4a`）。
    case remoteOnly

    public var id: String { rawValue }

    /// 界面显示名称。
    public var displayName: String {
        switch self {
        case .both:
            return NSLocalizedString("混合（我 + 对方）", comment: "")
        case .meOnly:
            return NSLocalizedString("仅我（麦克风）", comment: "")
        case .remoteOnly:
            return NSLocalizedString("仅对方（系统声音）", comment: "")
        }
    }
}

/// 单轨音频播放器抽象协议（默认由 `AVAudioPlayer` 实现，单元测试可注入确定性替身）。
public protocol SingleTrackAudioPlaying: AnyObject {
    /// 音频文件 URL。
    var url: URL { get }
    /// 音频总时长（秒）。
    var duration: TimeInterval { get }
    /// 当前播放位置（秒）。
    var currentTime: TimeInterval { get set }
    /// 当前是否正在播放。
    var isPlaying: Bool { get }
    /// 播放音量（`0.0 ... 1.0`）。
    var volume: Float { get set }
    /// 预热解码缓冲。
    @discardableResult
    func prepareToPlay() -> Bool
    /// 开始或继续播放。
    @discardableResult
    func play() -> Bool
    /// 暂停播放。
    func pause()
    /// 停止播放。
    func stop()
}

/// 基于 `AVAudioPlayer` 的生产单轨播放器封装。
public final class AVSingleTrackAudioPlayer: SingleTrackAudioPlaying {
    private let player: AVAudioPlayer

    public init(contentsOf url: URL) throws {
        let audioPlayer = try AVAudioPlayer(contentsOf: url)
        audioPlayer.prepareToPlay()
        self.player = audioPlayer
    }

    public var url: URL { player.url ?? URL(fileURLWithPath: "/") }
    public var duration: TimeInterval { max(0, player.duration) }
    public var currentTime: TimeInterval {
        get { max(0, player.currentTime) }
        set { player.currentTime = max(0, min(newValue, max(0, player.duration))) }
    }
    public var isPlaying: Bool { player.isPlaying }
    public var volume: Float {
        get { player.volume }
        set { player.volume = min(max(newValue, 0), 1) }
    }

    @discardableResult
    public func prepareToPlay() -> Bool {
        player.prepareToPlay()
    }

    @discardableResult
    public func play() -> Bool {
        player.play()
    }

    public func pause() {
        player.pause()
    }

    public func stop() {
        player.stop()
    }
}

/// 创建单轨音频播放器的工厂闭包类型（支持单元测试注入替身）。
public typealias SingleTrackAudioPlayerFactory = @Sendable (URL) throws -> any SingleTrackAudioPlaying

/// 会话录音回放状态与可用性快照。
public enum SessionAudioAvailability: Equatable, Sendable {
    /// 该会话未保存录音（`audioPath == nil` 且无归档文件）——界面不显示播放控件。
    case none
    /// 录音可播放（两路完整，或仅单路/部分可用，附带可选提示说明）。
    case playable(hasMeTrack: Bool, hasRemoteTrack: Bool, warningMessage: String?)
    /// 会话记录关联了录音（或为 D-5 恢复会话），但音频文件缺失或因强杀未写入文件尾导致无法解码。
    case unavailable(reason: String)

    /// 是否应当在详情页展示播放控件区（`.playable` 或 `.unavailable` 时展示；`.none` 时完全隐藏，不做假按钮）。
    public var shouldShowPlayerSection: Bool {
        switch self {
        case .none:
            return false
        case .playable, .unavailable:
            return true
        }
    }

    /// 是否具备可播放的音轨。
    public var isPlayable: Bool {
        if case .playable = self { return true }
        return false
    }
}

/// 历史会话双路同步音频回放控制器（`@MainActor`）。
///
/// 职责：
/// - 根据 `SessionRecord` 解析 `<baseDirectoryURL>/Scribe/Audio/<sessionId>/` 下的 `me.m4a` 与 `remote.m4a`；
/// - 支持双轨混合播放与单轨切换（通过 `volume` 与时间对齐实现无缝切换）；
/// - 支持点击任意转写片段时间戳精确跳转到对应秒数播放；
/// - 提供基于 `[Segment]` 的当前播放片段匹配计算（`activeSegmentID(at:in:)`）；
/// - D-5 崩溃恢复会话容错：若其中一轨损坏/为空但另一轨可读，则播放可用部分并给出非阻塞提示；若两轨均不可读，则展示不可用原因。
@MainActor
public final class SessionAudioPlayerController {
    private let playerFactory: SingleTrackAudioPlayerFactory
    public let baseDirectoryURLProvider: @Sendable () -> URL
    private let logger = Logger(subsystem: "com.scribe.app", category: "SessionAudioPlayerController")

    private var mePlayer: (any SingleTrackAudioPlaying)?
    private var remotePlayer: (any SingleTrackAudioPlaying)?

    /// 当前加载的会话可用性状态。
    public private(set) var availability: SessionAudioAvailability = .none
    /// 当前声道模式（混合 / 仅我 / 仅对方）。
    public private(set) var trackMode: AudioPlaybackTrackMode = .both
    /// 当前是否正在播放。
    public private(set) var isPlaying: Bool = false
    /// 当前播放位置（秒，相对会话起点 `0.0`）。
    public private(set) var currentTime: TimeInterval = 0
    /// 录音总时长（秒，取两路可用音轨的最大时长）。
    public private(set) var duration: TimeInterval = 0

    /// 我方音轨是否可用。
    public var hasMeTrack: Bool { mePlayer != nil }
    /// 对方音轨是否可用。
    public var hasRemoteTrack: Bool { remotePlayer != nil }

    public init(
        playerFactory: @escaping SingleTrackAudioPlayerFactory = { url in
            try AVSingleTrackAudioPlayer(contentsOf: url)
        },
        baseDirectoryURLProvider: @escaping @Sendable () -> URL = {
            DatabaseManager.defaultAudioBaseDirectoryURL()
        }
    ) {
        self.playerFactory = playerFactory
        self.baseDirectoryURLProvider = baseDirectoryURLProvider
    }

    /// 为选中的会话加载音频归档。
    /// - Parameters:
    ///   - session: 当前选中的会话记录（`nil` 时卸载并停止播放）。
    ///   - expectedDuration: 会话根据 `endedAt - startedAt` 或最后一条片段估算的预期时长（用于检测 D-5 恢复会话音频是否被截断）。
    ///   - didRecoverAudio: 本次或此前是否通过 `AudioArchiveRecovery` 从残留 `.caf` 恢复过音频（D-7b）。
    public func load(
        session: SessionRecord?,
        expectedDuration: TimeInterval? = nil,
        didRecoverAudio: Bool = false
    ) {
        stopAndUnload()

        guard let session else { return }

        let baseDir = baseDirectoryURLProvider()
        let fm = FileManager.default
        let isRecoveredSession = didRecoverAudio
            || session.endedAt == nil
            || (session.endedAt != nil && session.audioPath == nil)
            || session.title.hasSuffix("(已恢复)")

        // 解析会话音频目录：优先使用 session.audioPath，若为 D-5 崩溃未执行 finish() 的会话则探测默认目录
        let sessionDir: URL
        if let relPath = session.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines), !relPath.isEmpty {
            sessionDir = AudioArchiveWriter.resolveDirectoryURL(relativeAudioPath: relPath, baseDirectoryURL: baseDir)
        } else {
            let candidateDir = AudioArchiveWriter.sessionDirectoryURL(for: session.id, baseDirectoryURL: baseDir)
            if fm.fileExists(atPath: candidateDir.path) {
                sessionDir = candidateDir
            } else {
                // 无 audioPath 且磁盘上也无该会话的音频目录：无音频会话，不显示任何播放控件
                availability = .none
                return
            }
        }

        let meURL = sessionDir.appendingPathComponent("me.m4a", isDirectory: false)
        let remoteURL = sessionDir.appendingPathComponent("remote.m4a", isDirectory: false)
        let meExists = fm.fileExists(atPath: meURL.path)
        let remoteExists = fm.fileExists(atPath: remoteURL.path)

        guard meExists || remoteExists else {
            if session.audioPath != nil {
                availability = .unavailable(
                    reason: NSLocalizedString("录音文件不存在或已被移除，无法播放。", comment: "")
                )
            } else {
                availability = .none
            }
            return
        }

        var loadedMe: (any SingleTrackAudioPlaying)?
        var loadedRemote: (any SingleTrackAudioPlaying)?
        var meLoadError: Error?
        var remoteLoadError: Error?

        if meExists {
            do {
                let p = try playerFactory(meURL)
                if p.duration > 0 {
                    loadedMe = p
                }
            } catch {
                meLoadError = error
                logger.warning("Failed to open me.m4a for session \(session.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if remoteExists {
            do {
                let p = try playerFactory(remoteURL)
                if p.duration > 0 {
                    loadedRemote = p
                }
            } catch {
                remoteLoadError = error
                logger.warning("Failed to open remote.m4a for session \(session.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        guard loadedMe != nil || loadedRemote != nil else {
            let reason: String
            if isRecoveredSession {
                reason = NSLocalizedString("该恢复会话的录音文件未正常收尾或已损坏，无法播放。", comment: "")
            } else if meLoadError != nil || remoteLoadError != nil {
                reason = NSLocalizedString("录音文件不完整或已损坏，无法播放。", comment: "")
            } else {
                reason = NSLocalizedString("录音文件时长为 0，无法播放。", comment: "")
            }
            availability = .unavailable(reason: reason)
            return
        }

        self.mePlayer = loadedMe
        self.remotePlayer = loadedRemote
        let maxDur = max(loadedMe?.duration ?? 0, loadedRemote?.duration ?? 0)
        self.duration = maxDur
        self.currentTime = 0
        self.isPlaying = false

        // 若单路缺失，自动把默认声道切到可用那一轨（或保持 both）
        if loadedMe != nil && loadedRemote == nil {
            self.trackMode = .meOnly
        } else if loadedRemote != nil && loadedMe == nil {
            self.trackMode = .remoteOnly
        } else {
            self.trackMode = .both
        }
        applyTrackModeVolumes()

        // 计算部分可用/恢复截断提示
        var warning: String?
        if (meExists && loadedMe == nil) || (remoteExists && loadedRemote == nil) {
            warning = NSLocalizedString("部分音轨不完整，当前仅播放可用音轨。", comment: "")
        } else if isRecoveredSession, let expected = expectedDuration, expected > maxDur + 2.0 {
            warning = String(
                format: NSLocalizedString("该恢复会话的录音文件仅完整保存前 %@，可播放已有部分。", comment: ""),
                HistoryTimeFormatter.formatTimestamp(maxDur)
            )
        }

        self.availability = .playable(
            hasMeTrack: loadedMe != nil,
            hasRemoteTrack: loadedRemote != nil,
            warningMessage: warning
        )
    }

    /// 停止播放并卸载当前播放器句柄。
    public func stopAndUnload() {
        mePlayer?.stop()
        remotePlayer?.stop()
        mePlayer = nil
        remotePlayer = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        availability = .none
    }

    /// 切换播放 / 暂停。
    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    /// 开始或继续播放（若当前已位于末尾则从头开始）。
    public func play() {
        guard availability.isPlayable else { return }
        if duration > 0 && currentTime >= duration - 0.05 {
            seek(to: 0, autoPlay: false)
        } else {
            syncPlayersTime(to: currentTime)
        }
        applyTrackModeVolumes()

        var started = false
        if let mePlayer, currentTime < mePlayer.duration {
            started = mePlayer.play() || started
        }
        if let remotePlayer, currentTime < remotePlayer.duration {
            started = remotePlayer.play() || started
        }
        isPlaying = started
    }

    /// 暂停播放。
    public func pause() {
        refreshCurrentTimeFromActivePlayers()
        mePlayer?.pause()
        remotePlayer?.pause()
        isPlaying = false
    }

    /// 跳转到指定相对时间戳（秒）。
    /// - Parameters:
    ///   - timestamp: 目标相对秒数（自动夹紧在 `[0, duration]` 范围内）。
    ///   - autoPlay: 跳转后是否立即开始播放。
    /// - Returns: 夹紧后的实际跳转秒数。
    @discardableResult
    public func seek(to timestamp: TimeInterval, autoPlay: Bool) -> TimeInterval {
        guard availability.isPlayable else {
            let clamped = max(0, timestamp)
            currentTime = clamped
            return clamped
        }
        let target = Self.clampedSeekTime(requested: timestamp, duration: duration)
        currentTime = target
        syncPlayersTime(to: target)

        if autoPlay {
            applyTrackModeVolumes()
            var started = false
            if let mePlayer, target < mePlayer.duration {
                started = mePlayer.play() || started
            } else {
                mePlayer?.pause()
            }
            if let remotePlayer, target < remotePlayer.duration {
                started = remotePlayer.play() || started
            } else {
                remotePlayer?.pause()
            }
            isPlaying = started
        }
        return target
    }

    /// 切换声道模式（混合 / 仅我 / 仅对方）。
    public func setTrackMode(_ mode: AudioPlaybackTrackMode) {
        trackMode = mode
        applyTrackModeVolumes()
    }

    /// 周期性轮询同步底层播放器的当前进度，并检测是否自然播放完毕。
    /// - Returns: 最新播放秒数。
    @discardableResult
    public func pollPlaybackProgress() -> TimeInterval {
        guard availability.isPlayable else { return currentTime }
        let mePlaying = mePlayer?.isPlaying ?? false
        let remotePlaying = remotePlayer?.isPlaying ?? false

        if mePlaying || remotePlaying {
            refreshCurrentTimeFromActivePlayers()
        } else if isPlaying {
            // 底层播放器已自然播放结束
            isPlaying = false
            currentTime = duration
        }
        return currentTime
    }

    // MARK: - 时间戳跳转与高亮匹配纯函数（便于确定性单元测试）

    /// 计算跳转目标时间（夹紧至 `[0, max(0, duration)]`）。
    public nonisolated static func clampedSeekTime(requested: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let upper = max(0, duration)
        guard upper > 0 else { return max(0, requested) }
        return min(max(0, requested), upper)
    }

    /// 根据当前播放时间戳匹配正在播放的片段 ID。
    ///
    /// 匹配规则：
    /// 1. 优先匹配满足 `segment.start <= time && time <= max(segment.end, segment.start + 0.15)` 的片段（若有多条重叠，取 `start` 最新的一条）；
    /// 2. 若当前处于两句之间的极短停顿（`0.35s` 内刚结束的片段，且下一句尚未开始），保持高亮刚结束的片段，避免高亮闪烁。
    public nonisolated static func activeSegmentID(
        at time: TimeInterval,
        in segments: [Segment]
    ) -> UUID? {
        guard !segments.isEmpty, time >= 0 else { return nil }

        // 1. 直接落在 [start, end] 区间内
        var activeCandidate: Segment?
        for seg in segments {
            let effectiveEnd = max(seg.end, seg.start + 0.15)
            if time >= seg.start - 0.05 && time <= effectiveEnd + 0.05 {
                if let existing = activeCandidate {
                    if seg.start >= existing.start {
                        activeCandidate = seg
                    }
                } else {
                    activeCandidate = seg
                }
            }
        }
        if let activeCandidate {
            return activeCandidate.id
        }

        // 2. 短暂句间停顿容忍（刚结束不超过 0.35 秒）
        var trailingCandidate: Segment?
        for seg in segments {
            let effectiveEnd = max(seg.end, seg.start + 0.15)
            if time > effectiveEnd && (time - effectiveEnd) <= 0.35 {
                if let existing = trailingCandidate {
                    if effectiveEnd >= max(existing.end, existing.start + 0.15) {
                        trailingCandidate = seg
                    }
                } else {
                    trailingCandidate = seg
                }
            }
        }
        return trailingCandidate?.id
    }

    // MARK: - 内部同步辅助

    private func syncPlayersTime(to target: TimeInterval) {
        if let mePlayer {
            mePlayer.currentTime = min(target, max(0, mePlayer.duration))
        }
        if let remotePlayer {
            remotePlayer.currentTime = min(target, max(0, remotePlayer.duration))
        }
    }

    private func refreshCurrentTimeFromActivePlayers() {
        var times: [TimeInterval] = []
        if let mePlayer, mePlayer.isPlaying {
            times.append(mePlayer.currentTime)
        }
        if let remotePlayer, remotePlayer.isPlaying {
            times.append(remotePlayer.currentTime)
        }
        if times.isEmpty {
            if let mePlayer { times.append(mePlayer.currentTime) }
            if let remotePlayer { times.append(remotePlayer.currentTime) }
        }
        if let maxTime = times.max() {
            currentTime = min(max(0, maxTime), duration)
        }
    }

    private func applyTrackModeVolumes() {
        switch trackMode {
        case .both:
            mePlayer?.volume = 1.0
            remotePlayer?.volume = 1.0
        case .meOnly:
            mePlayer?.volume = 1.0
            remotePlayer?.volume = 0.0
        case .remoteOnly:
            mePlayer?.volume = 0.0
            remotePlayer?.volume = 1.0
        }
    }
}
