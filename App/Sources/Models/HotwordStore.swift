import Foundation
import Observation
import os
import ScribeASR
import ScribeCore
import ScribeStorage

/// 热词添加或批量粘贴结果。
public struct HotwordBatchResult: Sendable, Equatable {
    /// 本次成功添加的热词条数。
    public var addedCount: Int
    /// 因与已有热词（或本批次内前序词）大小写不敏感重复而跳过的条数。
    public var duplicateCount: Int
    /// 因单条超过长度上限（32 字符）而被拒绝的条数。
    public var tooLongCount: Int
    /// 因达到总数上限（200 条）而未能添加的条数。
    public var limitExceededCount: Int

    public init(
        addedCount: Int = 0,
        duplicateCount: Int = 0,
        tooLongCount: Int = 0,
        limitExceededCount: Int = 0
    ) {
        self.addedCount = addedCount
        self.duplicateCount = duplicateCount
        self.tooLongCount = tooLongCount
        self.limitExceededCount = limitExceededCount
    }

    /// 是否有任何词条被拒绝或跳过。
    public var hasWarnings: Bool {
        duplicateCount > 0 || tooLongCount > 0 || limitExceededCount > 0
    }
}

/// 热词管理存储（`@Observable`, `@MainActor`）。
///
/// ## 职责与线程约束
/// - 管理 `ScribeStorage` 中 `hotwords` 表的增删改查；
/// - 所有数据库读写操作均通过串行后台任务链（`Task.detached(priority: .utility)`）在非主线程执行，绝不阻塞主线程；
/// - 校验规则：
///   - 去首尾空白并清除 Whisper 特殊 token，拒绝空串；
///   - 与已有词按大小写不敏感（`lowercased()`）比较视为重复（提示「已存在」，不写库）；
///   - 单词长度上限 32 字符（超出提示，不写库）；
///   - 总数上限 200 条（超出提示，不写库）；
///   - 权重范围 `0.5 ... 3.0`，步长 `0.5`，默认 `1.0`；
/// - 隐私日志规范（AGENTS.md §1-10 / §1-17）：
///   - 热词可能包含人名、公司名等敏感信息，日志**只记录热词条数或截断条数**（`privacy: .public`），**严禁记录热词文本内容**。
@Observable
@MainActor
public final class HotwordStore {
    /// 单个热词最大字符长度上限。
    nonisolated public static let maxWordLength: Int = 32
    /// 热词总条数上限。
    nonisolated public static let maxHotwordCount: Int = 200
    /// 最小允许权重。
    nonisolated public static let minWeight: Double = 0.5
    /// 最大允许权重。
    nonisolated public static let maxWeight: Double = 3.0
    /// 权重调整步长。
    nonisolated public static let weightStep: Double = 0.5
    /// 默认热词权重。
    nonisolated public static let defaultWeight: Double = 1.0

    /// 可选的权重档位列表（0.5 - 3.0，步长 0.5）。
    nonisolated public static let weightOptions: [Double] = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0]

    /// 当前已保存的热词列表（按稳定顺序排列：按 weight 降序，同权重按字母序）。
    public private(set) var hotwords: [HotwordRecord] = []

    /// 最近一次操作的用户提示或校验反馈（如「已存在」、超出长度或数量上限等；`nil` 表示无提示）。
    public var validationMessage: String?

    /// 最近一次操作提示是否为错误/警告性质。
    public var isValidationWarning: Bool = false

    private let repository: (any ScribeRepository)?
    private let logger = Logger(subsystem: "com.scribe.app", category: "HotwordStore")
    private var dbTaskTail: Task<Void, Never>?
    private var initialLoadTask: Task<Void, Never>?
    private var isMutatedBeforeInitialLoad: Bool = false
    private var nextTemporaryID: Int64 = -1

    /// 初始化 `HotwordStore`。
    /// - Parameters:
    ///   - repository: `ScribeStorage` 仓储；在测试宿主进程中默认连接 `DatabaseManager.shared` 的内存数据库。
    ///   - autoLoad: 是否在初始化时异步加载数据库中的热词。
    public init(
        repository: (any ScribeRepository)? = nil,
        autoLoad: Bool = true
    ) {
        self.repository = repository
        if autoLoad {
            self.initialLoadTask = Task { @MainActor [weak self] in
                await self?.loadFromDatabase(respectLocalMutations: true)
            }
        }
    }

    // MARK: - 快照与排序

    /// 按「weight 降序、同权重按字母序（`utf8` / 标准字符串字典序升序）」生成稳定排序的 `[WeightedHotword]` 快照。
    public var orderedWeightedHotwords: [WeightedHotword] {
        Self.sortWeightedHotwords(
            hotwords.map { WeightedHotword(word: $0.word, weight: $0.weight) }
        )
    }

    /// 对热词记录列表按「weight 降序、同权重按字母序」稳定排序。
    nonisolated public static func sortRecords(_ records: [HotwordRecord]) -> [HotwordRecord] {
        records.sorted { lhs, rhs in
            if abs(lhs.weight - rhs.weight) > 1e-9 {
                return lhs.weight > rhs.weight
            }
            let cmp = lhs.word.localizedStandardCompare(rhs.word)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.word < rhs.word
        }
    }

    /// 对 `WeightedHotword` 列表按「weight 降序、同权重按字母序」稳定排序。
    nonisolated public static func sortWeightedHotwords(_ items: [WeightedHotword]) -> [WeightedHotword] {
        items.sorted { lhs, rhs in
            if abs(lhs.weight - rhs.weight) > 1e-9 {
                return lhs.weight > rhs.weight
            }
            return lhs.word < rhs.word
        }
    }

    /// 将规范化权重对齐到 `0.5 ... 3.0`（步长 `0.5`）。
    nonisolated public static func clampAndSnapWeight(_ weight: Double) -> Double {
        guard !weight.isNaN, !weight.isInfinite else { return defaultWeight }
        let clamped = min(max(weight, minWeight), maxWeight)
        let snapped = (clamped / weightStep).rounded() * weightStep
        return min(max(snapped, minWeight), maxWeight)
    }

    /// 清洗单个候选词：去除 `<|...|>` 特殊 token 并修剪首尾空白与换行。
    nonisolated public static func sanitizeWord(_ raw: String) -> String {
        WhisperEngine.sanitizeSpecialTokens(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 将批量输入文本按换行、英文逗号 `,`、中文逗号 `，`、顿号 `、`、分号 `;` / `；` 拆分为候选词列表（修剪空白并过滤空串）。
    nonisolated public static func splitBatchInput(_ input: String) -> [String] {
        let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: ",，、;；"))
        return input
            .components(separatedBy: separators)
            .map { sanitizeWord($0) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 增删改操作

    /// 清除当前界面上的校验提示。
    public func clearValidationMessage() {
        validationMessage = nil
        isValidationWarning = false
    }

    /// 添加单个热词（若输入中含有换行 / 逗号 / 顿号，自动按批量拆分处理）。
    /// - Parameters:
    ///   - rawInput: 输入文本。
    ///   - weight: 初始权重（默认 1.0）。
    /// - Returns: 批量处理结果统计。
    @discardableResult
    public func addHotwordInput(_ rawInput: String, weight: Double = HotwordStore.defaultWeight) -> HotwordBatchResult {
        let candidates = Self.splitBatchInput(rawInput)
        guard !candidates.isEmpty else {
            validationMessage = NSLocalizedString("请输入有效的热词（不能为空）", comment: "")
            isValidationWarning = true
            return HotwordBatchResult()
        }
        if candidates.count == 1 {
            return addSingleWord(candidates[0], weight: weight)
        } else {
            return addBatchWords(candidates, weight: weight)
        }
    }

    /// 批量粘贴并添加热词（按换行 / 逗号 / 顿号拆分）。
    /// - Parameters:
    ///   - rawText: 粘贴的原始文本。
    ///   - weight: 初始权重（默认 1.0）。
    /// - Returns: 批量处理结果统计。
    @discardableResult
    public func pasteBatch(_ rawText: String, weight: Double = HotwordStore.defaultWeight) -> HotwordBatchResult {
        let candidates = Self.splitBatchInput(rawText)
        guard !candidates.isEmpty else {
            validationMessage = NSLocalizedString("未检测到有效热词", comment: "")
            isValidationWarning = true
            return HotwordBatchResult()
        }
        return addBatchWords(candidates, weight: weight)
    }

    private func addSingleWord(_ rawWord: String, weight: Double) -> HotwordBatchResult {
        let word = Self.sanitizeWord(rawWord)
        guard !word.isEmpty else {
            validationMessage = NSLocalizedString("请输入有效的热词（不能为空）", comment: "")
            isValidationWarning = true
            return HotwordBatchResult()
        }

        if word.count > Self.maxWordLength {
            validationMessage = String(
                format: NSLocalizedString("单个热词长度不能超过 %d 个字符", comment: ""),
                Self.maxWordLength
            )
            isValidationWarning = true
            return HotwordBatchResult(tooLongCount: 1)
        }

        if containsDuplicate(of: word) {
            validationMessage = NSLocalizedString("已存在相同热词（不区分大小写）", comment: "")
            isValidationWarning = true
            return HotwordBatchResult(duplicateCount: 1)
        }

        if hotwords.count >= Self.maxHotwordCount {
            validationMessage = String(
                format: NSLocalizedString("热词总数已达上限（最多 %d 个）", comment: ""),
                Self.maxHotwordCount
            )
            isValidationWarning = true
            return HotwordBatchResult(limitExceededCount: 1)
        }

        let normalizedWeight = Self.clampAndSnapWeight(weight)
        let tempID = allocateTemporaryID()
        let record = HotwordRecord(id: tempID, word: word, weight: normalizedWeight)

        isMutatedBeforeInitialLoad = true
        hotwords.append(record)
        hotwords = Self.sortRecords(hotwords)
        validationMessage = nil
        isValidationWarning = false

        persistInsert(word: word, weight: normalizedWeight, temporaryID: tempID)
        logger.info("Hotword added (totalCount=\(self.hotwords.count, privacy: .public))")
        return HotwordBatchResult(addedCount: 1)
    }

    private func addBatchWords(_ candidates: [String], weight: Double) -> HotwordBatchResult {
        let normalizedWeight = Self.clampAndSnapWeight(weight)
        var existingLowercased = Set(hotwords.map { $0.word.lowercased() })
        var currentCount = hotwords.count

        var addedRecords: [(word: String, weight: Double, tempID: Int64)] = []
        var duplicateCount = 0
        var tooLongCount = 0
        var limitExceededCount = 0

        for raw in candidates {
            let word = Self.sanitizeWord(raw)
            guard !word.isEmpty else { continue }

            if word.count > Self.maxWordLength {
                tooLongCount += 1
                continue
            }

            let lower = word.lowercased()
            if existingLowercased.contains(lower) {
                duplicateCount += 1
                continue
            }

            if currentCount >= Self.maxHotwordCount {
                limitExceededCount += 1
                continue
            }

            existingLowercased.insert(lower)
            currentCount += 1
            let tempID = allocateTemporaryID()
            let record = HotwordRecord(id: tempID, word: word, weight: normalizedWeight)
            hotwords.append(record)
            addedRecords.append((word: word, weight: normalizedWeight, tempID: tempID))
        }

        if !addedRecords.isEmpty {
            isMutatedBeforeInitialLoad = true
            hotwords = Self.sortRecords(hotwords)
            for item in addedRecords {
                persistInsert(word: item.word, weight: item.weight, temporaryID: item.tempID)
            }
            logger.info("Batch hotwords added (addedCount=\(addedRecords.count, privacy: .public), totalCount=\(self.hotwords.count, privacy: .public))")
        }

        let result = HotwordBatchResult(
            addedCount: addedRecords.count,
            duplicateCount: duplicateCount,
            tooLongCount: tooLongCount,
            limitExceededCount: limitExceededCount
        )
        updateBatchValidationMessage(for: result)
        return result
    }

    private func updateBatchValidationMessage(for result: HotwordBatchResult) {
        var parts: [String] = []
        if result.addedCount > 0 {
            parts.append(String(format: NSLocalizedString("已添加 %d 个热词", comment: ""), result.addedCount))
        }
        if result.duplicateCount > 0 {
            parts.append(String(format: NSLocalizedString("%d 个已存在被跳过", comment: ""), result.duplicateCount))
        }
        if result.tooLongCount > 0 {
            parts.append(String(format: NSLocalizedString("%d 个超过 %d 字符上限", comment: ""), result.tooLongCount, Self.maxWordLength))
        }
        if result.limitExceededCount > 0 {
            parts.append(String(format: NSLocalizedString("%d 个超出总数上限（%d）", comment: ""), result.limitExceededCount, Self.maxHotwordCount))
        }

        if parts.isEmpty {
            validationMessage = nil
            isValidationWarning = false
        } else {
            validationMessage = parts.joined(separator: "，")
            isValidationWarning = result.hasWarnings
        }
    }

    /// 更新指定热词的权重（范围 `0.5 ... 3.0`，步长 `0.5`）。
    /// - Parameters:
    ///   - word: 目标热词文本（按大小写不敏感匹配现有词条）。
    ///   - weight: 新权重值。
    public func updateWeight(forWord word: String, weight: Double) {
        let lower = word.lowercased()
        guard let index = hotwords.firstIndex(where: { $0.word.lowercased() == lower }) else {
            return
        }
        let normalizedWeight = Self.clampAndSnapWeight(weight)
        guard abs(hotwords[index].weight - normalizedWeight) > 1e-9 else { return }

        isMutatedBeforeInitialLoad = true
        hotwords[index].weight = normalizedWeight
        let updatedRecord = hotwords[index]
        hotwords = Self.sortRecords(hotwords)

        persistUpdate(record: updatedRecord)
    }

    /// 删除指定热词。
    /// - Parameter record: 要删除的热词记录。
    public func deleteHotword(_ record: HotwordRecord) {
        isMutatedBeforeInitialLoad = true
        let targetLower = record.word.lowercased()
        let removedWords = hotwords
            .filter { $0.word.lowercased() == targetLower }
            .map(\.word)
        let removedIDs = hotwords
            .filter { $0.word.lowercased() == targetLower }
            .compactMap { $0.id }
            .filter { $0 > 0 }

        hotwords.removeAll { $0.word.lowercased() == targetLower }
        persistDelete(ids: removedIDs, words: removedWords.isEmpty ? [record.word] : removedWords)
        logger.info("Hotword deleted (totalCount=\(self.hotwords.count, privacy: .public))")
    }

    /// 按词文本删除热词（大小写不敏感匹配）。
    public func deleteHotword(word: String) {
        let lower = word.lowercased()
        guard let record = hotwords.first(where: { $0.word.lowercased() == lower }) else {
            return
        }
        deleteHotword(record)
    }

    /// 判断是否已存在大小写不敏感相同的热词。
    public func containsDuplicate(of candidate: String) -> Bool {
        let trimmed = Self.sanitizeWord(candidate)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        return hotwords.contains { $0.word.lowercased() == lower }
    }

    // MARK: - 异步加载与队列同步

    /// 等待初始化加载与当前排队的后台数据库任务完成。
    public func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    /// 等待所有排队中的后台数据库写入任务完成（用于单元测试与录制启动前同步）。
    public func flushPendingWrites() async {
        await initialLoadTask?.value
        await dbTaskTail?.value
    }

    /// 从数据库重新加载热词列表（后台线程执行，不阻塞主线程）。
    public func reload() async {
        await dbTaskTail?.value
        await loadFromDatabase(respectLocalMutations: false)
    }

    private func loadFromDatabase(respectLocalMutations: Bool) async {
        guard let repo = repository else { return }
        if respectLocalMutations && isMutatedBeforeInitialLoad {
            return
        }

        let loaded = await Task.detached(priority: .utility) { [logger] () -> [HotwordRecord]? in
            do {
                return try repo.fetchHotwords()
            } catch {
                logger.error("Failed to fetch hotwords from database: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }.value

        guard let loaded else { return }
        if respectLocalMutations && isMutatedBeforeInitialLoad {
            return
        }

        // 从数据库加载时同样做大小写不敏感去重与范围规整，保证内存态严格符合约束
        var deduplicated: [HotwordRecord] = []
        var seen = Set<String>()
        for var item in loaded {
            let sanitized = Self.sanitizeWord(item.word)
            guard !sanitized.isEmpty, sanitized.count <= Self.maxWordLength else { continue }
            let key = sanitized.lowercased()
            guard seen.insert(key).inserted else { continue }
            item.word = sanitized
            item.weight = Self.clampAndSnapWeight(item.weight)
            deduplicated.append(item)
            if deduplicated.count >= Self.maxHotwordCount {
                break
            }
        }

        self.hotwords = Self.sortRecords(deduplicated)
        logger.info("Hotwords loaded from database (totalCount=\(self.hotwords.count, privacy: .public))")
    }

    // MARK: - 后台串行持久化

    private func allocateTemporaryID() -> Int64 {
        let id = nextTemporaryID
        nextTemporaryID -= 1
        return id
    }

    private func persistInsert(word: String, weight: Double, temporaryID: Int64) {
        guard let repo = repository else { return }
        enqueueDBOperation { [weak self, logger] in
            do {
                let saved = try repo.saveHotword(HotwordRecord(id: nil, word: word, weight: weight))
                if let assignedID = saved.id {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if let idx = self.hotwords.firstIndex(where: { $0.id == temporaryID || $0.word.lowercased() == word.lowercased() }) {
                            self.hotwords[idx].id = assignedID
                        }
                    }
                }
            } catch {
                logger.error("Failed to save hotword to database: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistUpdate(record: HotwordRecord) {
        guard let repo = repository else { return }
        let word = record.word
        let weight = record.weight
        let validID: Int64? = (record.id ?? -1) > 0 ? record.id : nil

        enqueueDBOperation { [logger] in
            do {
                if let validID {
                    _ = try repo.saveHotword(HotwordRecord(id: validID, word: word, weight: weight))
                } else {
                    // 若记录刚插入尚未回填真实 rowID，先按词名查找或删除重建
                    let existing = try repo.fetchHotwords().first(where: { $0.word.lowercased() == word.lowercased() })
                    let target = HotwordRecord(id: existing?.id, word: existing?.word ?? word, weight: weight)
                    _ = try repo.saveHotword(target)
                }
            } catch {
                logger.error("Failed to update hotword weight in database: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistDelete(ids: [Int64], words: [String]) {
        guard let repo = repository else { return }
        enqueueDBOperation { [logger] in
            do {
                for id in ids where id > 0 {
                    try repo.deleteHotword(id: id)
                }
                for word in words {
                    try repo.deleteHotword(word: word)
                }
            } catch {
                logger.error("Failed to delete hotword from database: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func enqueueDBOperation(_ operation: @escaping @Sendable () async -> Void) {
        let previous = dbTaskTail
        dbTaskTail = Task.detached(priority: .utility) {
            await previous?.value
            await operation()
        }
    }
}
