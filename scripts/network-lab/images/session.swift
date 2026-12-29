import Foundation
import ImageIO
import CryptoKit
import Darwin

let art = "/c/260x260_80/img-master/img/2025/06/19/17/30/01/131734918_p0_square1200.jpg"
let urls = ["https://app-api.pixiv.net/v1/illust/recommended", "https://s.pximg.net" + art, "https://s.pximg.net" + art, "https://s.pximg.net" + art]
final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let lock = NSLock()
    var metrics: [Int: String] = [:]
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock(); defer { lock.unlock() }
        self.metrics[task.taskIdentifier] = metrics.transactionMetrics.map { "\($0.networkProtocolName ?? "none")/reused=\($0.isReusedConnection)" }.joined(separator: ",")
    }
}
let config = URLSessionConfiguration.ephemeral
if #available(macOS 15.4, *) {
    config.usesClassicLoadingMode = true
}
config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
config.timeoutIntervalForRequest = 6
config.timeoutIntervalForResource = 6
config.requestCachePolicy = .reloadIgnoringLocalCacheData
let delegate = Delegate()
let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
let group = DispatchGroup()
let lock = NSLock()
let start = ProcessInfo.processInfo.systemUptime
var first: Double? = nil
var firstImage: Double? = nil
var last: Double = 0
var bodies: [Int: Data] = [:]
var statuses: [Int: Int] = [:]
var cancelStart: Double?
for (index, value) in urls.enumerated() {
    var request = URLRequest(url: URL(string: value)!)
    request.setValue("https://www.pixiv.net/", forHTTPHeaderField: "Referer")
    if index > 0 { request.setValue("i.pximg.net", forHTTPHeaderField: "Host"); request.assumesHTTP3Capable = false }
    if index == 3 { request.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
    group.enter()
    let task = session.dataTask(with: request) { data, response, error in
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let bytes = data?.count ?? 0
        var details = ""
        var decoded = false
        if (index == 1 || index == 2), error == nil, status == 200, let data {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            decoded = image != nil
            details = " sha256=\(hash) decoded=\(decoded ? "yes" : "no")"
            if let image { details += " dimensions=\(image.width)x\(image.height)" }
        }
        lock.lock()
        first = min(first ?? elapsed, elapsed)
        last = max(last, elapsed)
        if decoded { firstImage = min(firstImage ?? elapsed, elapsed) }
        statuses[index] = status
        if index == 1, let cancelStart, (error as NSError?)?.code == NSURLErrorCancelled {
            print("cancel_callback_ms=\(String(format: "%.3f", (elapsed - cancelStart) * 1000))")
        }
        if error == nil && (decoded || index == 3) { bodies[index] = data }
        print("request=\(index) status=\(status) bytes=\(bytes) elapsed=\(String(format: "%.3f", elapsed)) error=\((error as NSError?)?.code ?? 0)\(details)")
        lock.unlock(); group.leave()
    }
    task.resume()
    if index == 1 && ProcessInfo.processInfo.environment["LAB_CANCEL"] != nil {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            lock.lock()
            cancelStart = ProcessInfo.processInfo.systemUptime - start
            lock.unlock()
            task.cancel()
        }
    }
}
group.wait()
session.finishTasksAndInvalidate()
var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
print("peak_rss_bytes=\(usage.ru_maxrss)")
let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
let full = bodies[1] ?? bodies[2]
let rangeOK = statuses[3] == 206 && bodies[3]?.count == 1024 && full?.prefix(1024) == bodies[3]
print("summary mode=URLSession first=\(String(format: "%.3f", first ?? -1)) first_image=\(String(format: "%.3f", firstImage ?? -1)) all=\(String(format: "%.3f", last)) cpu=\(String(format: "%.3f", cpu)) range_matches=\(rangeOK ? "yes" : "no")")
delegate.lock.lock(); print("transactions=\(delegate.metrics.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";"))"); delegate.lock.unlock()
