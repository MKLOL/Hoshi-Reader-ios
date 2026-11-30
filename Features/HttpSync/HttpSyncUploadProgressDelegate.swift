import Foundation

/// Keep authenticated sync requests and uploaded library content on the selected service.
nonisolated final class PrivateLibraryRequestDelegate: NSObject, URLSessionTaskDelegate {
    private let progress: (@Sendable (Int64) -> Void)?
    init(progress: (@Sendable (Int64) -> Void)? = nil) { self.progress = progress }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress?(totalBytesSent)
    }
}
