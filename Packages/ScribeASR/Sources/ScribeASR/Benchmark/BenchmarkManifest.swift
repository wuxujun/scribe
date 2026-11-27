import Foundation

/// 0-4 评测素材条目定义。
///
/// 对应 Benchmarks/manifest.json 中的 items 字段。
public struct BenchmarkItem: Codable, Sendable, Identifiable {
    /// 评测样本唯一标识（如 meeting-01）
    public let id: String
    /// 音频文件相对路径（相对于 manifest 所在目录，如 audio/meeting-01.wav）
    public let audio: String
    /// 人工逐字校对参考文本文件相对路径（如 audio/meeting-01.txt）
    public let reference: String
    /// 评测场景标签（如 meeting, video, bgm, mixed, names, accent, long）
    public let scene: String
    /// 备注说明（场景描述、语速、环境底噪等）
    public let notes: String?
    /// 音频时长（秒，可选）
    public let durationSec: Double?
    /// 说话人数量（可选）
    public let speakers: Int?
    /// 该样本专属的评测热词列表（可选，任务 B-5）
    public let hotwords: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case audio
        case reference
        case scene
        case notes
        case durationSec = "duration_sec"
        case speakers
        case hotwords
    }

    public init(
        id: String,
        audio: String,
        reference: String,
        scene: String,
        notes: String? = nil,
        durationSec: Double? = nil,
        speakers: Int? = nil,
        hotwords: [String]? = nil
    ) {
        self.id = id
        self.audio = audio
        self.reference = reference
        self.scene = scene
        self.notes = notes
        self.durationSec = durationSec
        self.speakers = speakers
        self.hotwords = hotwords
    }
}

/// 0-4 中文识别评测素材清单配置。
public struct BenchmarkManifest: Codable, Sendable {
    /// 清单配置版本
    public let version: Int
    /// 清单描述
    public let description: String
    /// 全局默认评测热词列表（可选，任务 B-5）
    public let defaultHotwords: [String]?
    /// 素材条目列表
    public let items: [BenchmarkItem]

    enum CodingKeys: String, CodingKey {
        case version
        case description
        case defaultHotwords = "default_hotwords"
        case items
    }

    public init(
        version: Int = 1,
        description: String = "",
        defaultHotwords: [String]? = nil,
        items: [BenchmarkItem] = []
    ) {
        self.version = version
        self.description = description
        self.defaultHotwords = defaultHotwords
        self.items = items
    }

    /// 从指定 JSON 数据解析清单。
    public static func load(from data: Data) throws -> BenchmarkManifest {
        let decoder = JSONDecoder()
        return try decoder.decode(BenchmarkManifest.self, from: data)
    }

    /// 从指定 URL 加载清单 JSON。
    public static func load(from url: URL) throws -> BenchmarkManifest {
        let data = try Data(contentsOf: url)
        return try load(from: data)
    }

    /// 从指定文件路径加载清单 JSON。
    public static func load(fromPath path: String) throws -> BenchmarkManifest {
        try load(from: URL(fileURLWithPath: path))
    }
}
