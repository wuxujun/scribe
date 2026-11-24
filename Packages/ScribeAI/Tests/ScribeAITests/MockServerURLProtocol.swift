import Foundation
import XCTest

/// 用于在单元测试中拦截 URLSession 请求的本地假服务器协议。
///
/// 模拟 HTTP 状态码、响应头与网络分包数据，不发起真实网络连接。
final class MockServerURLProtocol: URLProtocol {
    typealias ResponseProvider = @Sendable (URLRequest) throws -> (HTTPURLResponse, [Data])

    private static let lock = NSLock()
    private static var _requestHandler: ResponseProvider?
    private static var _recordedRequests: [URLRequest] = []
    private static var _onStopLoading: (@Sendable () -> Void)?

    static var requestHandler: ResponseProvider? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _requestHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _requestHandler = newValue
        }
    }

    static var recordedRequests: [URLRequest] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _recordedRequests
        }
    }

    static var onStopLoading: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStopLoading
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onStopLoading = newValue
        }
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        _requestHandler = nil
        _recordedRequests.removeAll()
        _onStopLoading = nil
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        MockServerURLProtocol.lock.lock()
        MockServerURLProtocol._recordedRequests.append(request)
        let handler = MockServerURLProtocol._requestHandler
        MockServerURLProtocol.lock.unlock()

        guard let handler = handler else {
            let error = NSError(domain: "MockServerURLProtocol", code: -1, userInfo: [NSLocalizedDescriptionKey: "requestHandler not set"])
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        do {
            let (response, chunks) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        MockServerURLProtocol.lock.lock()
        let onStop = MockServerURLProtocol._onStopLoading
        MockServerURLProtocol.lock.unlock()
        onStop?()
    }
}
