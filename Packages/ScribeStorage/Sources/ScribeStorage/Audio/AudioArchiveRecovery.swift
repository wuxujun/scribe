@preconcurrency import AVFoundation
import Foundation
import os
import ScribeCore

/// 单轨音频崩溃恢复状态。
public enum AudioTrackRecoveryStatus: String, Sendable, Equatable {
    /// 已有可正常打开的 `.m4a` 文件，无需恢复。
    case alreadyValid
    /// 从残留 `.caf` 修复头信息并成功转码为 `.m4a`（已删除 `.caf`）。
    case recoveredFromCAF
    /// 残留 `.caf` 无有效音频帧（0 帧）或已损坏无法恢复。
    case emptyOrUnrecoverable
    /// 目录中既无 `.m4a` 也无 `.caf`。
    case missing
}

/// 会话音频目录的恢复结果（供 D-7b 在崩溃恢复时调用）。
public struct AudioArchiveRecoveryResult: Sendable, Equatable {
    /// 会话音频目录 URL。
    public let sessionDirectory: URL
    /// 我方（`me`）音轨恢复状态。
    public let meStatus: AudioTrackRecoveryStatus
    /// 对方（`remote`）音轨恢复状态。
    public let remoteStatus: AudioTrackRecoveryStatus

    public init(
        sessionDirectory: URL,
        meStatus: AudioTrackRecoveryStatus,
        remoteStatus: AudioTrackRecoveryStatus
    ) {
        self.sessionDirectory = sessionDirectory
        self.meStatus = meStatus
        self.remoteStatus = remoteStatus
    }

    /// 是否至少有一路音轨可用（原本有效或本次成功恢复）。
    public var hasPlayableAudio: Bool {
        meStatus == .alreadyValid || meStatus == .recoveredFromCAF ||
        remoteStatus == .alreadyValid || remoteStatus == .recoveredFromCAF
    }

    /// 本次是否实际执行过从 `.caf` 到 `.m4a` 的恢复转码。
    public var didRecoverAnyTrack: Bool {
        meStatus == .recoveredFromCAF || remoteStatus == .recoveredFromCAF
    }
}

/// 崩溃安全音频归档恢复与 CAF -> M4A 转码工具。
///
/// ### 设计说明
/// 1. 录制期间 `AudioArchiveWriter` 写入 `me.caf` / `remote.caf`（LPCM 16-bit 单声道），
///    CAF 原生支持未知数据长度（`data` chunk size = `-1`）且无需尾部 `moov` atom；
/// 2. 进程若被 `kill -9` 强杀，已刷盘的 PCM 样本仍完整保留在 `.caf` 中；
/// 3. 调用 `recoverIfNeeded(sessionDirectory:)` 时：
///    - 若对应 `.m4a` 已存在且可被 `AVAudioFile` 正常打开（`length > 0`），直接返回 `.alreadyValid`（幂等）；
///    - 否则若存在 `.caf`，先按实际文件大小修复 CAF `data` chunk 长度（处理 `-1` 或未更新的脏头），
///      再转码为 `.m4a` 并在成功后删除 `.caf`；转码失败时保留 `.caf` 并抛出错误，绝不丢音频。
public enum AudioArchiveRecovery {
    private static let logger = Logger(subsystem: "com.scribe.storage", category: "AudioArchiveRecovery")
    private static let transcodeChunkFrames: AVAudioFrameCount = 65_536

    /// 检测会话音频目录并在需要时从残留 `.caf` 修复并转码为 `.m4a`（幂等，可重复调用）。
    ///
    /// - Parameters:
    ///   - sessionDirectory: 会话音频目录（包含 `me.m4a`/`me.caf`、`remote.m4a`/`remote.caf`）。
    ///   - bitRate: 目标 AAC 比特率（bps），默认 `32_000`。
    /// - Returns: 两路音轨的恢复状态摘要 `AudioArchiveRecoveryResult`。
    public static func recoverIfNeeded(
        sessionDirectory: URL,
        bitRate: Int = AudioArchiveConfiguration.defaultBitRate
    ) async throws -> AudioArchiveRecoveryResult {
        let clampedBitRate = min(max(16_000, bitRate), 128_000)

        let meStatus = try await recoverTrackIfNeeded(
            cafURL: sessionDirectory.appendingPathComponent("me.caf", isDirectory: false),
            m4aURL: sessionDirectory.appendingPathComponent("me.m4a", isDirectory: false),
            bitRate: clampedBitRate
        )
        let remoteStatus = try await recoverTrackIfNeeded(
            cafURL: sessionDirectory.appendingPathComponent("remote.caf", isDirectory: false),
            m4aURL: sessionDirectory.appendingPathComponent("remote.m4a", isDirectory: false),
            bitRate: clampedBitRate
        )

        return AudioArchiveRecoveryResult(
            sessionDirectory: sessionDirectory,
            meStatus: meStatus,
            remoteStatus: remoteStatus
        )
    }

    /// 检查并修复单个 CAF 文件的 `data` chunk 长度（当 `mChunkSize == -1` 或与实际文件大小不一致时按文件大小回填）。
    ///
    /// - Parameter cafURL: 待检查/修复的 `.caf` 文件路径。
    /// - Returns: 对齐到完整帧边界后的有效 PCM 音频字节数。
    @discardableResult
    public static func repairCAFHeaderIfNeeded(at cafURL: URL) throws -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cafURL.path) else {
            throw StorageError.recordNotFound("CAF file not found at \(cafURL.lastPathComponent)")
        }

        let attrs = try fm.attributesOfItem(atPath: cafURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize >= 8 else {
            throw StorageError.invalidData("CAF file too small (\(fileSize) bytes)")
        }

        let readHandle = try FileHandle(forReadingFrom: cafURL)
        defer { try? readHandle.close() }

        guard let headerData = try readHandle.read(upToCount: 8), headerData.count == 8 else {
            throw StorageError.invalidData("Failed to read CAF header")
        }
        // CAF magic: "caff"
        guard headerData[0] == 0x63, headerData[1] == 0x61, headerData[2] == 0x66, headerData[3] == 0x66 else {
            throw StorageError.invalidData("Invalid CAF magic bytes")
        }

        var offset: Int64 = 8
        var bytesPerPacket: Int64 = 0

        while offset + 12 <= fileSize {
            try readHandle.seek(toOffset: UInt64(offset))
            guard let chunkHeader = try readHandle.read(upToCount: 12), chunkHeader.count == 12 else {
                break
            }

            let chunkType = String(bytes: chunkHeader[0..<4], encoding: .ascii) ?? ""
            let chunkSize = readInt64BigEndian(chunkHeader, at: 4)

            if chunkType == "desc" {
                let payloadSize = min(chunkSize, fileSize - (offset + 12))
                if payloadSize >= 20, let descData = try readHandle.read(upToCount: 32), descData.count >= 20 {
                    let bpp = readUInt32BigEndian(descData, at: 16)
                    bytesPerPacket = Int64(bpp)
                }
            } else if chunkType == "data" {
                let dataHeaderSize: Int64 = 12
                let editCountSize: Int64 = 4
                let audioStartOffset = offset + dataHeaderSize + editCountSize
                let rawAudioBytes = max(0, fileSize - audioStartOffset)
                let alignedAudioBytes: Int64
                if bytesPerPacket > 0 {
                    alignedAudioBytes = (rawAudioBytes / bytesPerPacket) * bytesPerPacket
                } else {
                    alignedAudioBytes = rawAudioBytes
                }

                let expectedChunkSize = editCountSize + alignedAudioBytes
                if chunkSize == -1 || chunkSize != expectedChunkSize {
                    try readHandle.close()
                    let writeHandle = try FileHandle(forUpdating: cafURL)
                    defer { try? writeHandle.close() }
                    try writeHandle.seek(toOffset: UInt64(offset + 4))
                    var bigEndianSize = expectedChunkSize.bigEndian
                    let sizeData = Data(bytes: &bigEndianSize, count: 8)
                    try writeHandle.write(contentsOf: sizeData)
                    try writeHandle.synchronize()
                    logger.info("Repaired CAF data chunk size for \(cafURL.lastPathComponent, privacy: .public): old=\(chunkSize, privacy: .public), new=\(expectedChunkSize, privacy: .public)")
                }
                return alignedAudioBytes
            }

            guard chunkSize >= 0 else {
                throw StorageError.invalidData("Unexpected negative CAF chunk size in \(chunkType)")
            }
            offset += 12 + chunkSize
        }

        throw StorageError.invalidData("CAF missing data chunk")
    }

    /// 将 `.caf` 文件修复（如需）并转码为 AAC `.m4a`（先写临时文件再原子替换，成功后不自动删 `.caf`，由调用方决定）。
    public static func transcodeCAFToM4A(
        from cafURL: URL,
        to m4aURL: URL,
        sampleRate: Double? = nil,
        bitRate: Int = AudioArchiveConfiguration.defaultBitRate
    ) async throws {
        try await Task.detached(priority: .utility) {
            let audioBytes = try repairCAFHeaderIfNeeded(at: cafURL)
            guard audioBytes > 0 else {
                throw StorageError.invalidData("CAF contains no audio frames: \(cafURL.lastPathComponent)")
            }

            let inputFile = try AVAudioFile(forReading: cafURL)
            guard inputFile.length > 0 else {
                throw StorageError.invalidData("CAF has zero readable frames: \(cafURL.lastPathComponent)")
            }

            let processingFormat = inputFile.processingFormat
            let targetSampleRate = sampleRate ?? processingFormat.sampleRate
            let clampedBitRate = min(max(16_000, bitRate), 128_000)

            let aacSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: Int(processingFormat.channelCount),
                AVEncoderBitRateKey: clampedBitRate,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ]

            let fm = FileManager.default
            let tmpURL = m4aURL.deletingLastPathComponent()
                .appendingPathComponent(".\(m4aURL.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
            var didMoveTmp = false
            defer {
                if !didMoveTmp {
                    try? fm.removeItem(at: tmpURL)
                }
            }

            var outputFile: AVAudioFile? = try AVAudioFile(
                forWriting: tmpURL,
                settings: aacSettings,
                commonFormat: processingFormat.commonFormat,
                interleaved: processingFormat.isInterleaved
            )

            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: processingFormat,
                frameCapacity: transcodeChunkFrames
            ) else {
                throw StorageError.invalidData("Failed to allocate transcode PCM buffer")
            }

            while inputFile.framePosition < inputFile.length {
                buffer.frameLength = 0
                try inputFile.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try outputFile?.write(from: buffer)
            }

            outputFile?.close()
            outputFile = nil

            if fm.fileExists(atPath: m4aURL.path) {
                _ = try fm.replaceItemAt(m4aURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: m4aURL)
            }
            didMoveTmp = true
        }.value
    }

    // MARK: - 内部辅助

    private static func recoverTrackIfNeeded(
        cafURL: URL,
        m4aURL: URL,
        bitRate: Int
    ) async throws -> AudioTrackRecoveryStatus {
        if isValidAudioFile(at: m4aURL) {
            return .alreadyValid
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: cafURL.path) else {
            return .missing
        }

        let audioBytes: Int64
        do {
            audioBytes = try repairCAFHeaderIfNeeded(at: cafURL)
        } catch {
            logger.error("Failed to inspect/repair CAF \(cafURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }

        guard audioBytes > 0 else {
            return .emptyOrUnrecoverable
        }

        do {
            try await transcodeCAFToM4A(from: cafURL, to: m4aURL, bitRate: bitRate)
        } catch {
            logger.error("Failed to transcode \(cafURL.lastPathComponent, privacy: .public) to M4A (CAF preserved): \(error.localizedDescription, privacy: .public)")
            throw error
        }

        do {
            try fm.removeItem(at: cafURL)
        } catch {
            logger.warning("Recovered M4A but failed to remove staging CAF \(cafURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        return .recoveredFromCAF
    }

    /// 检查 `.m4a` 文件是否存在且可被 `AVAudioFile` 正常打开并包含有效音频帧。
    static func isValidAudioFile(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            let file = try AVAudioFile(forReading: url)
            return file.length > 0
        } catch {
            return false
        }
    }

    private static func readInt64BigEndian(_ data: Data, at offset: Int) -> Int64 {
        var value: Int64 = 0
        for i in 0..<8 {
            value = (value << 8) | Int64(data[data.startIndex + offset + i])
        }
        return value
    }

    private static func readUInt32BigEndian(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value = (value << 8) | UInt32(data[data.startIndex + offset + i])
        }
        return value
    }
}
