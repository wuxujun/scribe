import Foundation

/// 基于字节缓冲的 Server-Sent Events (SSE) 流式解析器。
///
/// 核心特性：
/// 1. 按字节缓冲（`[UInt8]`），严格定位 `\n` (0x0A) 切割行后再进行 UTF-8 字符串解码。
///    有效解决网络分包导致中文等多字节 UTF-8 字符被跨 chunk 截断时的解码乱码问题。
/// 2. 完整遵循 SSE 协议规范：
///    - 支持注释行（以 `:` 开头并忽略）；
///    - 支持多行 `data:` 拼接（同事件内多行数据以 `\n` 连接）；
///    - 识别空行作为事件分发边界（dispatch）；
///    - 忽略空数据（如 `data: \n\n`）；
///    - 识别 `data: [DONE]` 结束标志。
public struct SSEByteParser: Sendable {
    private var buffer: [UInt8] = []
    private var accumulatedDataLines: [String] = []

    /// 创建一个空的 SSE 字节解析器。
    public init() {}

    /// 输入单个字节并解析事件。
    /// - Parameter byte: 接收到的单字节。
    /// - Returns: 本次输入产生的完整数据载荷列表（包含 `"[DONE]"` 标记）。
    public mutating func feed(byte: UInt8) -> [String] {
        buffer.append(byte)
        if byte == 0x0A {
            return processBufferForLines()
        }
        return []
    }

    /// 输入字节数组并解析事件。
    /// - Parameter bytes: 接收到的原始字节序列。
    /// - Returns: 本次输入产生的完整数据载荷列表（包含 `"[DONE]"` 标记）。
    public mutating func feed(bytes: [UInt8]) -> [String] {
        buffer.append(contentsOf: bytes)
        return processBufferForLines()
    }

    /// 输入 Data 并解析事件。
    /// - Parameter data: 接收到的二进制数据块。
    /// - Returns: 本次输入产生的完整数据载荷列表（包含 `"[DONE]"` 标记）。
    public mutating func feed(data: Data) -> [String] {
        buffer.append(contentsOf: data)
        return processBufferForLines()
    }

    /// 从内部字节缓冲区中扫描并提取完整行，进行 UTF-8 解码与事件状态机推进。
    private mutating func processBufferForLines() -> [String] {
        var dispatchedEvents: [String] = []

        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            var lineBytes = Array(buffer[..<newlineIndex])
            buffer.removeSubrange(..<(newlineIndex + 1))

            // 去除末尾的 '\r' (CRLF 格式支持)
            if lineBytes.last == 0x0D {
                lineBytes.removeLast()
            }

            guard let line = String(bytes: lineBytes, encoding: .utf8) else {
                // 若该行包含损坏的非 UTF-8 字节，跳过该行
                continue
            }

            // 1. 注释行（以 ':' 开头）：直接丢弃
            if line.hasPrefix(":") {
                continue
            }

            // 2. 空行：分发当前已累积的事件
            if line.isEmpty {
                if !accumulatedDataLines.isEmpty {
                    let combined = accumulatedDataLines.joined(separator: "\n")
                    accumulatedDataLines.removeAll()
                    if !combined.isEmpty {
                        dispatchedEvents.append(combined)
                    }
                }
                continue
            }

            // 3. 数据行（以 "data:" 开头）
            if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                // SSE 规范：若冒号后紧跟一个空格，则移除该单个空格
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }

                if value == "[DONE]" {
                    // 若之前有尚未触发空行分发的多行数据，先将其分发
                    if !accumulatedDataLines.isEmpty {
                        let combined = accumulatedDataLines.joined(separator: "\n")
                        accumulatedDataLines.removeAll()
                        if !combined.isEmpty {
                            dispatchedEvents.append(combined)
                        }
                    }
                    dispatchedEvents.append("[DONE]")
                } else {
                    accumulatedDataLines.append(value)
                }
            }
        }

        return dispatchedEvents
    }

    /// 流结束时冲刷剩余缓冲区。
    /// - Returns: 冲刷出的最后数据载荷。
    public mutating func finish() -> [String] {
        var dispatchedEvents: [String] = []

        if !buffer.isEmpty {
            if buffer.last == 0x0D {
                buffer.removeLast()
            }
            if let line = String(bytes: buffer, encoding: .utf8) {
                if !line.hasPrefix(":") && line.hasPrefix("data:") {
                    var value = String(line.dropFirst(5))
                    if value.hasPrefix(" ") {
                        value.removeFirst()
                    }
                    if value == "[DONE]" {
                        dispatchedEvents.append("[DONE]")
                    } else if !value.isEmpty {
                        accumulatedDataLines.append(value)
                    }
                }
            }
            buffer.removeAll()
        }

        if !accumulatedDataLines.isEmpty {
            let combined = accumulatedDataLines.joined(separator: "\n")
            accumulatedDataLines.removeAll()
            if !combined.isEmpty {
                dispatchedEvents.append(combined)
            }
        }

        return dispatchedEvents
    }
}
