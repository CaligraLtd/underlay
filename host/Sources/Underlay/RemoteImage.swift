// Downloads a compressed ULIMAGE1 disk image described by a JSON manifest,
// verifies its SHA-256 while streaming through LZFSE decompression directly
// into a sparse APFS base disk, and clones that base disk for each machine.
import Compression
import CryptoKit
import Foundation

struct RemoteManifest: Codable, Equatable {
    var version: String
    var url: String
    var sha256: String
    var compressedBytes: UInt64?
    var uncompressedBytes: UInt64?
    var minAppVersion: String?
    var latestAppVersion: String?
    var dmgURL: String?
}

private struct BaseMeta: Codable, Equatable {
    var version: String
    var sha256: String
}

enum RemoteImage {
    private static let lock = NSLock()
    private static var active: StreamSession?

    static var base: URL { Bundled.support.appendingPathComponent("base-remote.img") }
    static var meta: URL { Bundled.support.appendingPathComponent("base-remote.img.meta") }
    static var log: URL { Bundled.consoleLog.deletingLastPathComponent().appendingPathComponent("image-download.log") }

    static func cancel() {
        lock.lock()
        let current = active
        lock.unlock()
        current?.cancel()
    }

    private static func failure(_ message: String) -> NSError {
        appendLog("error: \(message)")
        return NSError(domain: "Underlay.RemoteImage", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func appendLog(_ line: String) {
        let dir = log.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entry = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: log.path),
           let h = try? FileHandle(forWritingTo: log) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
            try? h.close()
        } else {
            try? data.write(to: log)
        }
    }

    static func manifestURL(for config: BrandConfig.RemoteImageConfig) throws -> URL {
        let raw = ProcessInfo.processInfo.environment["UNDERLAY_MANIFEST_URL"] ?? config.manifestURL
        guard let url = URL(string: raw) else {
            throw failure("Invalid manifest URL: \(raw)")
        }
        return url
    }

    static func fetchManifest(from url: URL) throws -> RemoteManifest {
        appendLog("fetching manifest \(url.absoluteString)")
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("\(BrandConfig.current.resolvedAppName)/1", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        var result: Result<(Data, URLResponse), Error>?
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: req) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let data, let response {
                result = .success((data, response))
            } else {
                result = .failure(failure("Empty response from manifest URL."))
            }
            sem.signal()
        }
        task.resume()
        sem.wait()

        let (data, response) = try result!.get()
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw failure("Manifest server returned HTTP \(http.statusCode).")
        }
        do {
            return try JSONDecoder().decode(RemoteManifest.self, from: data)
        } catch {
            throw failure("Could not parse image manifest: \(error.localizedDescription)")
        }
    }

    /// Prepares a new machine disk at `dst` from the configured remote manifest,
    /// reusing the cached APFS base image when its SHA-256 matches.
    @discardableResult
    static func prepareDisk(_ config: BrandConfig.RemoteImageConfig, to dst: URL,
                            progress: ((Double, String) -> Void)? = nil) throws -> RemoteManifest? {
        let fm = FileManager.default
        try fm.createDirectory(at: Bundled.support, withIntermediateDirectories: true)
        let title = config.resolvedDistroTitle
        let existingMeta: BaseMeta? = (try? Data(contentsOf: meta)).flatMap { try? JSONDecoder().decode(BaseMeta.self, from: $0) }
        let hasBase = fm.fileExists(atPath: base.path)

        progress?(0, "Checking for \(title)")
        let manifestURL = try manifestURL(for: config)
        let manifest: RemoteManifest
        do {
            manifest = try fetchManifest(from: manifestURL)
        } catch {
            if hasBase, existingMeta != nil {
                appendLog("manifest fetch failed (\(error.localizedDescription)); cloning cached base")
                progress?(1, "Cloning \(title)")
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: base, to: dst)
                return nil
            }
            throw error
        }

        let wantedSHA = manifest.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hasBase, existingMeta?.sha256.lowercased() == wantedSHA {
            appendLog("base cache hit (\(manifest.version), \(wantedSHA.prefix(12)))")
            progress?(1, "Cloning \(title)")
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: base, to: dst)
            return manifest
        }

        guard let imageURL = URL(string: manifest.url, relativeTo: manifestURL)?.absoluteURL else {
            throw failure("Invalid image URL in manifest: \(manifest.url)")
        }
        let partial = base.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        do {
            try streamDownloadAndUnpack(
                from: imageURL,
                to: partial,
                expectedSHA256: wantedSHA,
                expectedCompressed: manifest.compressedBytes,
                expectedUncompressed: manifest.uncompressedBytes,
                title: title,
                progress: progress
            )
            try? fm.removeItem(at: base)
            try fm.moveItem(at: partial, to: base)
            let saved = try JSONEncoder().encode(BaseMeta(version: manifest.version, sha256: wantedSHA))
            try saved.write(to: meta, options: .atomic)
            appendLog("cached base \(manifest.version) (\(wantedSHA.prefix(12)))")
        } catch {
            appendLog("error: \(error.localizedDescription)")
            try? fm.removeItem(at: partial)
            throw error
        }

        progress?(1, "Cloning \(title)")
        try? fm.removeItem(at: dst)
        try fm.copyItem(at: base, to: dst)
        return manifest
    }

    /// Streams a ULIMAGE1 LZFSE payload over HTTP(S), computes its SHA-256 on
    /// the compressed wire bytes, and writes non-zero 1 MiB chunks sparsely to `dst`.
    static func streamDownloadAndUnpack(
        from url: URL,
        to dst: URL,
        expectedSHA256: String,
        expectedCompressed: UInt64?,
        expectedUncompressed: UInt64?,
        title: String,
        progress: ((Double, String) -> Void)?
    ) throws {
        appendLog("downloading \(url.absoluteString)")
        let stream = StreamSession(url: url, expectedCompressed: expectedCompressed)
        lock.lock()
        active = stream
        lock.unlock()
        defer {
            stream.finish()
            lock.lock()
            if active === stream { active = nil }
            lock.unlock()
        }
        stream.start()

        try unpackFromReader(
            read: { count in try stream.read(upTo: count) },
            finishHash: { try stream.waitForHash() },
            progressSource: { (stream.downloadedBytes, stream.totalBytes) },
            to: dst,
            expectedSHA256: expectedSHA256,
            expectedUncompressed: expectedUncompressed,
            title: title,
            progress: progress
        )
    }

    /// Core ULIMAGE1 streaming unpacker + SHA-256 verifier (unit-testable offline).
    static func unpackFromReader(
        read: @escaping (Int) throws -> Data?,
        finishHash: () throws -> String,
        progressSource: () -> (done: UInt64, total: UInt64),
        to dst: URL,
        expectedSHA256: String,
        expectedUncompressed: UInt64?,
        title: String,
        progress: ((Double, String) -> Void)?
    ) throws {
        var header = Data()
        while header.count < 16 {
            guard let part = try read(16 - header.count), !part.isEmpty else {
                throw failure("Image stream ended before header completed.")
            }
            header.append(part)
        }
        guard Array(header.prefix(8)) == ImagePack.magic else {
            throw failure("Downloaded file is not a valid ULIMAGE1 disk image.")
        }
        let size = header.suffix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        if let expectedUncompressed, expectedUncompressed != size {
            throw failure("Image size mismatch (header says \(size), manifest says \(expectedUncompressed)).")
        }

        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }

        let filter = try InputFilter(.decompress, using: .lzfse) { length in
            try read(length)
        }

        var offset: UInt64 = 0
        let chunk = ImagePack.chunk
        while let data = try filter.readData(ofLength: chunk), !data.isEmpty {
            if !isAllZero(data) {
                try out.seek(toOffset: offset)
                try out.write(contentsOf: data)
            }
            offset += UInt64(data.count)
            let (done, total) = progressSource()
            if total > 0 {
                let frac = min(0.99, Double(done) / Double(total))
                progress?(frac, "Downloading \(title), \(formatMB(done)) of \(formatMB(total))")
            } else if size > 0 {
                let frac = min(0.99, Double(offset) / Double(size))
                progress?(frac, "Downloading \(title), \(Int(frac * 100))%")
            }
        }

        guard offset == size else {
            throw failure("Image ended at \(offset) of \(size) bytes.")
        }
        try out.truncate(atOffset: size)

        progress?(0.99, "Verifying \(title)")
        let actualSHA = try finishHash().lowercased()
        guard actualSHA == expectedSHA256.lowercased() else {
            throw failure("Checksum mismatch (expected \(expectedSHA256.prefix(12)), got \(actualSHA.prefix(12))).")
        }
    }

    private static func isAllZero(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let count = raw.count
            let words = count / 8
            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt64.self) {
                for i in 0..<words where base[i] != 0 { return false }
            }
            for i in (words * 8)..<count where raw[i] != 0 { return false }
            return true
        }
    }

    private static func formatMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_000_000.0
        if mb >= 1000 {
            return String(format: "%.2f GB", mb / 1000.0)
        }
        return "\(Int(mb.rounded())) MB"
    }
}

/// Bounded streaming bridge from URLSessionDataDelegate to a synchronous reader
/// with SHA-256 hashing over all raw wire bytes and backpressure at 16 MiB.
private final class StreamSession: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let expectedCompressed: UInt64?
    private let cond = NSCondition()
    private let queue = OperationQueue()
    private var session: URLSession?
    private var task: URLSessionDataTask?

    private var chunks: [Data] = []
    private var chunkIndex = 0
    private var chunkOffset = 0
    private var bufferedBytes = 0

    private var hasher = SHA256()
    private var finished = false
    private var cancelled = false
    private var failure: Error?
    private var _downloadedBytes: UInt64 = 0
    private var _totalBytes: UInt64 = 0

    private let highWater = 16 << 20

    init(url: URL, expectedCompressed: UInt64?) {
        self.url = url
        self.expectedCompressed = expectedCompressed
        self._totalBytes = expectedCompressed ?? 0
        self.queue.maxConcurrentOperationCount = 1
        super.init()
    }

    var downloadedBytes: UInt64 {
        cond.lock(); defer { cond.unlock() }
        return _downloadedBytes
    }

    var totalBytes: UInt64 {
        cond.lock(); defer { cond.unlock() }
        return _totalBytes
    }

    func start() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 7200
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("\(BrandConfig.current.resolvedAppName)/1", forHTTPHeaderField: "User-Agent")
        let t = s.dataTask(with: req)
        cond.lock()
        session = s
        task = t
        cond.unlock()
        t.resume()
    }

    func cancel() {
        cond.lock()
        cancelled = true
        let t = task
        cond.broadcast()
        cond.unlock()
        t?.cancel()
    }

    func finish() {
        cond.lock()
        cancelled = true
        let s = session
        session = nil
        task = nil
        cond.broadcast()
        cond.unlock()
        s?.invalidateAndCancel()
    }

    func read(upTo count: Int) throws -> Data? {
        cond.lock()
        defer { cond.unlock() }
        while chunkIndex >= chunks.count && !finished && !cancelled && failure == nil {
            cond.wait()
        }
        if cancelled {
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                          userInfo: [NSLocalizedDescriptionKey: "Download cancelled."])
        }
        if let failure, chunkIndex >= chunks.count {
            throw failure
        }
        guard chunkIndex < chunks.count else { return nil }

        var out = Data()
        out.reserveCapacity(min(count, bufferedBytes))
        while out.count < count && chunkIndex < chunks.count {
            let current = chunks[chunkIndex]
            let avail = current.count - chunkOffset
            let take = min(count - out.count, avail)
            out.append(current[chunkOffset..<(chunkOffset + take)])
            chunkOffset += take
            bufferedBytes -= take
            if chunkOffset >= current.count {
                chunks[chunkIndex] = Data()
                chunkIndex += 1
                chunkOffset = 0
            }
        }
        if chunkIndex > 32 {
            chunks.removeFirst(chunkIndex)
            chunkIndex = 0
        }
        cond.broadcast()
        return out
    }

    func waitForHash() throws -> String {
        cond.lock()
        defer { cond.unlock() }
        chunks.removeAll()
        chunkIndex = 0
        chunkOffset = 0
        bufferedBytes = 0
        cond.broadcast()
        while !finished && !cancelled && failure == nil {
            cond.wait()
        }
        if cancelled {
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                          userInfo: [NSLocalizedDescriptionKey: "Download cancelled."])
        }
        if let failure { throw failure }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            cond.lock()
            failure = NSError(domain: "Underlay.RemoteImage", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode)."])
            finished = true
            cond.broadcast()
            cond.unlock()
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0 {
            cond.lock()
            _totalBytes = UInt64(response.expectedContentLength)
            cond.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        cond.lock()
        while bufferedBytes >= highWater && !cancelled {
            cond.wait()
        }
        guard !cancelled else {
            cond.unlock()
            return
        }
        hasher.update(data: data)
        _downloadedBytes += UInt64(data.count)
        chunks.append(data)
        bufferedBytes += data.count
        cond.broadcast()
        cond.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        cond.lock()
        if let error, !cancelled, failure == nil {
            failure = error
        }
        finished = true
        cond.broadcast()
        cond.unlock()
    }
}
