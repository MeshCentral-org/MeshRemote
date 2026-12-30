import Foundation
import Observation

struct FileEntry: Identifiable, Hashable {
    enum Kind: Int {
        case drive = 1
        case directory = 2
        case file = 3
    }

    var id: String { name }
    let name: String
    let kind: Kind
    let size: Int64
    let modified: Date?
    let driveType: String?
    let freeBytes: Int64?

    init?(json: [String: Any]) {
        guard let name = json["n"] as? String,
              let typeRaw = json["t"] as? Int else { return nil }
        self.name = name
        self.kind = Kind(rawValue: min(typeRaw, 3)) ?? .file
        self.size = (json["s"] as? NSNumber)?.int64Value ?? 0
        self.driveType = json["dt"] as? String
        self.freeBytes = (json["f"] as? NSNumber)?.int64Value

        if let seconds = json["d"] as? NSNumber {
            self.modified = Date(timeIntervalSince1970: seconds.doubleValue)
        } else if let iso = json["d"] as? String {
            self.modified = ISO8601DateFormatter.meshFormatter.date(from: iso)
        } else {
            self.modified = nil
        }
    }
}

private extension ISO8601DateFormatter {
    static let meshFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

enum FilesSessionState: Equatable {
    case connecting
    case ready
    case closed(String?)
}

struct FileTransferProgress: Equatable {
    var fileName: String
    var transferred: Int64
    var total: Int64
    var isUpload: Bool

    var fraction: Double {
        total > 0 ? Double(transferred) / Double(total) : 0
    }
}

/// File browsing over a meshrelay p=5 tunnel: JSON commands as binary frames,
/// download chunks as raw binary with a 4-byte header.
@Observable
@MainActor
final class FilesSession {
    private(set) var state: FilesSessionState = .connecting
    private(set) var entries: [FileEntry] = []
    private(set) var pathComponents: [String] = []
    private(set) var isLoading = false
    private(set) var transfer: FileTransferProgress?
    private(set) var lastError: String?

    let node: MeshNode
    private let connection: MeshServerConnection
    private var socket: MeshWebSocket?
    private var sender: OrderedSender?
    private var receiveTask: Task<Void, Never>?
    private var requestCounter = 1
    private var stopped = false

    // Active download (plain HTTPS via devicefile.ashx — see HTTPSDownloader).
    private var downloader: HTTPSDownloader?

    // Active upload state. The agent applies no flow control on uploads — it
    // writes whatever arrives and acks each chunk — so we keep a window of
    // chunks in flight instead of the naive 1-chunk-per-round-trip.
    private let uploadWindow = 16          // × 64 KB = ~1 MB in flight
    private var uploadInFlight = 0
    private var uploadFile: FileHandle?
    private var uploadSize = 0
    private var uploadOffset = 0
    private var uploadReqId = 0
    private var uploadContinuation: CheckedContinuation<Void, Error>?

    // Progress updates are throttled: SwiftUI re-rendering per chunk steals
    // main-thread time from the transfer itself.
    private var lastProgressUpdate = Date.distantPast

    init(connection: MeshServerConnection, node: MeshNode) {
        self.connection = connection
        self.node = node
    }

    /// Windows agents list drives at the empty path; everything else starts at /.
    private var isWindows: Bool { node.osFamily == .windows }

    var currentPath: String {
        if pathComponents.isEmpty { return isWindows ? "" : "/" }
        return pathComponents.joined(separator: "/")
    }

    var displayPath: String {
        pathComponents.isEmpty ? (isWindows ? "This PC" : "/") : pathComponents.joined(separator: "/")
    }

    func start() async {
        do {
            let socket = try await connection.openTunnel(nodeId: node.id, relayProtocol: .files)
            // The view may have been dismissed during the connect await.
            guard !stopped else { socket.close(); return }
            self.socket = socket
            sender = OrderedSender(socket: socket)
            state = .ready
            startReceiveLoop(socket: socket)
            await list()
        } catch {
            guard !stopped else { return }
            state = .closed(error.localizedDescription)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        sendControlText(["ctrlChannel": "102938", "type": "close"])
        receiveTask?.cancel()
        // Let anything queued (e.g. the "close" above) go out before the socket shuts.
        if let socket {
            if let sender { sender.finish(closing: socket) } else { socket.close() }
        }
        sender = nil
        socket = nil
        downloader?.cancel()
        downloader = nil
        uploadContinuation?.resume(throwing: MeshError.notConnected)
        uploadContinuation = nil
        if case .closed = state {} else { state = .closed(nil) }
    }

    // MARK: - Navigation

    private var canOperate: Bool {
        state == .ready && !stopped && !isLoading && transfer == nil
    }

    func list() async {
        guard state == .ready, !stopped else { return }
        isLoading = true
        lastError = nil
        requestCounter += 1
        latestListReqId = requestCounter
        sendJSON(["action": "ls", "reqid": requestCounter, "path": currentPath])
    }

    /// reqid of the newest listing asked for. Replies to older ones are dropped:
    /// tapping into A then quickly into B, A's slower reply would otherwise show
    /// A's files under B's path — and enter, rename or delete would then act on
    /// B/<name>, a path that's missing or, worse, a different file.
    private var latestListReqId: Int?

    func enter(_ entry: FileEntry) async {
        guard canOperate, entries.contains(entry) else { return }
        guard entry.kind != .file else { return }
        entries = []
        pathComponents.append(entry.name)
        await list()
    }

    func goUp() async {
        guard canOperate, !pathComponents.isEmpty else { return }
        entries = []
        pathComponents.removeLast()
        await list()
    }

    // MARK: - Operations

    func makeDirectory(named name: String) async {
        guard canOperate else { return }
        let path = childPath(name)
        requestCounter += 1
        sendJSON(["action": "mkdir", "reqid": requestCounter, "path": path])
        await refreshAfterMutation()
    }

    func delete(_ entry: FileEntry, recursive: Bool) async {
        guard canOperate, entries.contains(entry) else { return }
        requestCounter += 1
        sendJSON(["action": "rm", "reqid": requestCounter, "path": currentPath,
                  "delfiles": [entry.name], "rec": recursive])
        await refreshAfterMutation()
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        guard canOperate, entries.contains(entry) else { return }
        sendJSON(["action": "rename", "path": currentPath,
                  "oldname": entry.name, "newname": newName])
        await refreshAfterMutation()
    }

    // Mutations generally have no reply. Queue ls behind the command, then
    // retry once if the first listing was unchanged and no refresh superseded it.
    private func refreshAfterMutation() async {
        let previous = entries
        await list()
        let request = latestListReqId
        guard (try? await Task.sleep(for: .seconds(2))) != nil,
              latestListReqId == request, entries == previous, transfer == nil else { return }
        await list()
    }

    private func childPath(_ name: String) -> String {
        if pathComponents.isEmpty { return isWindows ? name : "/\(name)" }
        return currentPath + "/" + name
    }

    // MARK: - Download

    /// Downloads a remote file over plain HTTPS (devicefile.ashx) and returns a
    /// local temporary URL. This is what the web UI uses too — the relay
    /// download protocol is capped by the agent at one 16 KB chunk per round trip.
    func download(_ entry: FileEntry) async throws -> URL {
        guard transfer == nil else { throw MeshError.relayFailed("Another transfer is in progress.") }
        guard canOperate, entries.contains(entry) else { throw MeshError.notConnected }
        let path = childPath(entry.name)
        let downloader = HTTPSDownloader(allowSelfSigned: connection.profile.allowSelfSigned,
                                         host: connection.profile.baseURL?.host ?? "")
        self.downloader = downloader
        transfer = FileTransferProgress(fileName: entry.name, transferred: 0,
                                        total: entry.size, isUpload: false)
        defer {
            if self.downloader === downloader {
                transfer = nil
                self.downloader = nil
            }
        }
        let cookies = try await connection.relayCookies()
        guard self.downloader === downloader else { throw CancellationError() }
        // Ids look like "node/<domain>/<hash>" — the domain segment is EMPTY on
        // default-domain servers ("node//hash"), so empty parts must be kept.
        let meshParts = node.meshId.split(separator: "/", omittingEmptySubsequences: false)
        let nodeParts = node.id.split(separator: "/", omittingEmptySubsequences: false)
        // httpsURL adds the domain ?key= when the profile has one.
        guard meshParts.count == 3, nodeParts.count == 3,
              let base = connection.profile.httpsURL(path: "devicefile.ashx", query: [
                URLQueryItem(name: "c", value: cookies.auth),
                URLQueryItem(name: "m", value: String(meshParts[2])),
                URLQueryItem(name: "n", value: String(nodeParts[2])),
                URLQueryItem(name: "f", value: path)
              ]),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw MeshError.badServerAddress
        }
        // '+' survives URLComponents encoding but the server decodes it as a
        // space (form encoding); escape it so filenames with '+' work.
        comps.percentEncodedQuery = comps.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = comps.url else { throw MeshError.badServerAddress }

        let expectedTotal = entry.size
        downloader.onProgress = { [weak self, weak downloader] received, reported in
            Task { @MainActor [weak self, weak downloader] in
                guard let downloader, self?.downloader === downloader else { return }
                self?.updateProgress(received, total: reported > 0 ? reported : expectedTotal)
            }
        }

        let tempURL = try await downloader.download(from: url)
        guard self.downloader === downloader else {
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshRemoteDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let localURL = directory.appendingPathComponent(entry.name)
        try? FileManager.default.removeItem(at: localURL)
        try FileManager.default.moveItem(at: tempURL, to: localURL)
        return localURL
    }

    func cancelTransfer() {
        downloader?.cancel()
        downloader = nil
        if transfer?.isUpload == true {
            if uploadContinuation != nil {
                sendJSON(["action": "uploadcancel", "reqid": uploadReqId])
            }
            uploadContinuation?.resume(throwing: CancellationError())
            uploadContinuation = nil
            uploadFile = nil
            uploadReqId = 0
        }
        transfer = nil
    }

    private func updateProgress(_ transferred: Int64, total: Int64? = nil) {
        guard transfer != nil else { return }
        let now = Date()
        let finished = total != nil && transferred >= (total ?? 0)
        guard finished || now.timeIntervalSince(lastProgressUpdate) > 0.1 else { return }
        lastProgressUpdate = now
        transfer?.transferred = transferred
        if let total, total > 0 { transfer?.total = total }
    }

    // MARK: - Upload

    func upload(fileURL: URL) async throws {
        guard transfer == nil else { throw MeshError.relayFailed("Another transfer is in progress.") }
        guard canOperate, sender != nil else { throw MeshError.notConnected }
        let accessing = fileURL.startAccessingSecurityScopedResource()
        defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }

        let name = fileURL.lastPathComponent
        requestCounter += 1
        let id = requestCounter
        uploadReqId = id
        transfer = FileTransferProgress(fileName: name, transferred: 0, total: 0, isUpload: true)
        defer {
            if uploadReqId == id {
                transfer = nil
                uploadFile = nil
            }
        }

        let (file, size) = try await Self.openUpload(fileURL)
        guard uploadReqId == id, state == .ready, !stopped else { throw CancellationError() }
        uploadFile = file
        uploadSize = size
        uploadOffset = 0
        uploadInFlight = 0
        transfer?.total = Int64(size)
        sendJSON(["action": "upload", "reqid": uploadReqId, "path": currentPath,
                  "name": name, "size": size, "append": false])

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            uploadContinuation = cont
        }
        await list()
    }

    nonisolated private static func openUpload(_ url: URL) async throws -> (FileHandle, Int) {
        let file = try FileHandle(forReadingFrom: url)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        return (file, Int(size))
    }

    nonisolated private static func readChunk(_ file: FileHandle, count: Int) async throws -> Data {
        guard let data = try file.read(upToCount: count), !data.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    // The receive loop awaits each refill, so reads stay ordered across acknowledgements.
    private func pumpUpload() async {
        guard let file = uploadFile else { return }
        while uploadInFlight < uploadWindow && uploadOffset < uploadSize {
            var chunk: Data
            do {
                chunk = try await Self.readChunk(file, count: min(65536, uploadSize - uploadOffset))
            } catch {
                guard uploadFile === file, uploadContinuation != nil else { return }
                sendJSON(["action": "uploadcancel", "reqid": uploadReqId])
                uploadContinuation?.resume(throwing: error)
                uploadContinuation = nil
                return
            }
            guard uploadFile === file, uploadContinuation != nil else { return }
            uploadOffset += chunk.count
            uploadInFlight += 1
            // Escape chunks that could be mistaken for JSON commands.
            if let first = chunk.first, first == 0x7B || first == 0x00 {
                chunk.insert(0x00, at: chunk.startIndex)
            }
            sender?.send(data: chunk)
        }
        // Show acknowledged progress (bytes the agent has written), approximately.
        let acknowledged = max(0, uploadOffset - uploadInFlight * 65536)
        updateProgress(Int64(acknowledged), total: Int64(uploadSize))
        if uploadOffset >= uploadSize && uploadInFlight == 0 {
            sendJSON(["action": "uploaddone", "reqid": uploadReqId])
        }
    }

    // MARK: - Receive

    private func startReceiveLoop(socket: MeshWebSocket) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    switch message {
                    case .text(let text):
                        await self?.handleText(text)
                    case .binary(let data):
                        guard !data.isEmpty else { continue }
                        if data.first == 0x7B {   // '{' → JSON command
                            if let text = String(data: data, encoding: .utf8) {
                                await self?.handleText(text)
                            }
                        }
                        // Other binary frames were relay download chunks;
                        // downloads now go over HTTPS (devicefile.ashx).
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        // Release an in-flight upload so its overlay doesn't hang.
                        self.uploadContinuation?.resume(throwing: MeshError.relayFailed("The connection dropped during the transfer."))
                        self.uploadContinuation = nil
                        self.cancelTransfer()
                        if case .closed = self.state { return }
                        self.state = .closed("The file session ended.")
                    }
                    return
                }
            }
        }
    }

    private func handleText(_ text: String) async {
        guard text.hasPrefix("{"), let json = MeshServerConnection.parseJSON(text) else { return }

        if json["ctrlChannel"] != nil {
            if json["type"] as? String == "ping" {
                sendControlText(["ctrlChannel": "102938", "type": "pong"])
            }
            return
        }

        let action = json["action"] as? String
        if action?.hasPrefix("upload") == true {
            guard uploadContinuation != nil, json["reqid"] as? Int == uploadReqId else { return }
        }
        switch action {
        case "ls":
            handleListing(json)
        case "uploadstart":
            await pumpUpload()
        case "uploadack":
            uploadInFlight = max(0, uploadInFlight - 1)
            await pumpUpload()
        case "uploaddone":
            uploadContinuation?.resume()
            uploadContinuation = nil
        case "uploaderror":
            uploadContinuation?.resume(throwing: MeshError.relayFailed("The device could not write the file."))
            uploadContinuation = nil
        case "refresh":
            Task { await list() }
        default:
            // ls responses have no action field; detect by presence of dir/path.
            if json["dir"] != nil || (json["path"] != nil && json["reqid"] != nil) {
                handleListing(json)
            }
        }
    }

    private func handleListing(_ json: [String: Any]) {
        // Stale: a newer listing is on its way, and it owns the spinner too.
        if let reqid = json["reqid"] as? Int, let latest = latestListReqId, reqid != latest { return }
        isLoading = false
        guard let dir = json["dir"] as? [[String: Any]] else {
            lastError = "This folder can't be read."
            entries = []
            return
        }
        var list = dir.compactMap { FileEntry(json: $0) }
        list.sort { a, b in
            if a.kind.rawValue != b.kind.rawValue { return a.kind.rawValue < b.kind.rawValue }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        entries = list
    }

    // MARK: - Send helpers

    /// JSON commands go to the agent as binary UTF-8 frames (first byte '{').
    private func sendJSON(_ object: [String: Any]) {
        sender?.sendJSON(object, asBinary: true)
    }

    /// Control-channel messages (ping/pong/close) travel as text frames.
    private func sendControlText(_ object: [String: Any]) {
        sender?.sendJSON(object)
    }
}
