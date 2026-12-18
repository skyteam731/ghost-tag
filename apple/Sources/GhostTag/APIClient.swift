import Combine
import CoreLocation
import CryptoKit
import Foundation
import Security

enum ClientError: LocalizedError {
    case message(String)
    case server(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case let .message(message), let .server(_, message): message
        }
    }

    var sessionEnded: Bool {
        switch self {
        case .server(401, _), .server(403, _), .server(404, _): true
        default: false
        }
    }

    var definitive: Bool {
        switch self {
        case let .server(status, _): (400..<500).contains(status) && status != 408 && status != 429
        case .message: true
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct APIClient {
    private static let connection = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    let origin: URL

    init(host: String) throws {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: value),
              let domain = parts.host?.lowercased(), !domain.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            throw ClientError.message("请输入完整的服务器地址，例如 https://game.example.com。")
        }
        let scheme = parts.scheme?.lowercased()
        #if DEBUG
        let debugLocal = scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(domain)
        #else
        let debugLocal = false
        #endif
        guard scheme == "https" || debugLocal else {
            throw ClientError.message("请使用 HTTPS 服务器地址。")
        }
        parts.scheme = scheme
        parts.host = domain
        parts.path = ""
        guard let origin = parts.url else { throw ClientError.message("服务器地址无效。") }
        self.origin = origin
    }

    func request(_ path: String, bearer: String? = nil, httpBody: Data? = nil, key: UUID? = nil) -> URLRequest {
        var request = URLRequest(url: origin.appendingPathComponent("api/v1" + path))
        request.timeoutInterval = 12
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let httpBody {
            request.httpMethod = "POST"
            request.httpBody = httpBody
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let key { request.setValue(key.uuidString, forHTTPHeaderField: "Idempotency-Key") }
        return request
    }

    func socket(_ path: String, bearer: String) throws -> URLSessionWebSocketTask {
        var request = request(path, bearer: bearer)
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ClientError.message("实时连接地址无效。")
        }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        guard let socketURL = parts.url else { throw ClientError.message("实时连接地址无效。") }
        request.url = socketURL
        let task = Self.connection.webSocketTask(with: request)
        task.maximumMessageSize = 16_384
        return task
    }

    func decode<T: Decodable & Sendable>(_ type: T.Type, request: URLRequest) async throws -> T {
        let data = try await fetch(request)
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw ClientError.message("服务器响应格式无法识别。") }
    }

    func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await Self.connection.data(for: request)
        try Self.check(response, failureBody: data)
        return data
    }

    func upload(_ source: URL, kind: String, path: String, bearer: String) async throws -> AnnouncementAttachment {
        var request = request(path, bearer: bearer)
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ClientError.message("附件地址无效。")
        }
        parts.queryItems = [URLQueryItem(name: "kind", value: kind), URLQueryItem(name: "name", value: source.lastPathComponent)]
        request.url = parts.url
        request.httpMethod = "POST"
        request.timeoutInterval = 720
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.connection.upload(for: request, fromFile: source)
        try Self.check(response, failureBody: data)
        return try JSONDecoder().decode(AnnouncementAttachment.self, from: data)
    }

    func download(_ path: String, name: String, bearer: String) async throws -> URL {
        var request = request(path, bearer: bearer)
        request.timeoutInterval = 720
        let (temporary, response) = try await Self.connection.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let failure = (200..<300).contains(status) ? Data() : (try? Data(contentsOf: temporary)) ?? Data()
        try Self.check(response, failureBody: failure)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GhostTag-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let filename = URL(fileURLWithPath: name).lastPathComponent
        let destination = folder.appendingPathComponent(filename.isEmpty || [".", "..", "/"].contains(filename) ? "附件" : filename)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    private static func check(_ response: URLResponse, failureBody: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.message("服务器没有返回有效响应。")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try? JSONDecoder().decode(APIErrorBody.self, from: failureBody)
            throw ClientError.server(status: http.statusCode, message: body?.error.message ?? "请求失败（\(http.statusCode)）。")
        }
    }
}

enum SessionMode: String {
    case gm, player

    var label: String { self == .gm ? "主持台" : "玩家端" }
}

struct SavedRoom: Codable, Equatable {
    let host: String
    let code: String
    let nickname: String
    let playerID: String?
    var usesOwner: Bool? = nil
}

struct TaskDraft: Codable {
    var answer = ""
    var photo: Data?
    var removedPhoto: Bool?
    var captureTargetID: String?
    var editedLocally: Bool?
}

@MainActor
final class GameSession: ObservableObject {
    let mode: SessionMode
    @Published private(set) var room: RoomSnapshot?
    @Published private(set) var receivedAt = Date()
    @Published private(set) var saved: SavedRoom?
    @Published private(set) var busy = false
    @Published private(set) var syncState = "正在连接"
    @Published var errorMessage: String?
    @Published var feedback: String?
    #if os(macOS)
    @Published private(set) var pendingGMExit: String?
    private var withdrawingGM = false
    #endif

    private let defaults: UserDefaults
    private var credential: String?
    private var socket: URLSessionWebSocketTask?
    private var socketLoop: Task<Void, Never>?
    private var pollLoop: Task<Void, Never>?
    private var generation = 0
    private var nextFetch = 0
    private var appliedFetch = 0
    private var socketReady = false
    private var lastRefreshError: String?
    private var requestKeys: [String: UUID] = [:]
    private var renewingOwner = false

    init(mode: SessionMode, defaults: UserDefaults = .standard) {
        self.mode = mode
        self.defaults = defaults
        if let data = defaults.data(forKey: "lastRoom.\(mode.rawValue)"),
           let saved = try? JSONDecoder().decode(SavedRoom.self, from: data),
           let credential = Keychain.read("session.\(mode.rawValue)") {
            self.saved = saved
            self.credential = credential
        }
    }

    var lastHost: String { defaults.string(forKey: "lastHost.\(mode.rawValue)") ?? "" }
    var lastGMSecret: String {
        guard mode == .gm, let secret = Keychain.read("session.gm"), !secret.hasPrefix("gto.") else { return "" }
        return secret
    }

    func reconnect() async {
        errorMessage = nil
        await enterSavedRoom()
    }

    func restore() async {
        guard saved != nil, socketLoop == nil, pollLoop == nil else { return }
        await enterSavedRoom()
    }

    func disconnect() {
        generation += 1
        #if os(macOS)
        pendingGMExit = nil
        #endif
        socket?.cancel(with: .goingAway, reason: nil)
        socketLoop?.cancel()
        pollLoop?.cancel()
        socket = nil
        socketLoop = nil
        pollLoop = nil
        socketReady = false
    }

    func clearSession() {
        disconnect()
        removeDrafts()
        defaults.removeObject(forKey: "lastRoom.\(mode.rawValue)")
        if mode == .player { Keychain.store(nil, key: "session.player") }
        credential = nil
        saved = nil
        room = nil
        errorMessage = nil
        feedback = nil
        syncState = "正在连接"
    }

    func open(host: String, code: String, secret: String, usesOwner: Bool = false) async {
        await perform {
            let client = try APIClient(host: host)
            let token = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw ClientError.message("请输入主持密钥。") }
            let code = try validCode(code)
            let snapshot = try await client.decode(RoomSnapshot.self, request: client.request("/rooms/\(code)", bearer: token))
            guard snapshot.viewer.role == .gm else { throw ClientError.message("此密钥无法以主持人身份打开房间。") }
            remember(.init(host: client.origin.absoluteString, code: code, nickname: "", playerID: nil, usesOwner: usesOwner), credential: token)
            applyInitial(snapshot)
            startUpdates()
        }
    }

    func create(host: String, secret: String, name: String, minutes: Int, ghosts: Int,
                preset: [String: Any]? = nil, usesOwner: Bool = false) async {
        await perform {
            let client = try APIClient(host: host)
            let token = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw ClientError.message("请输入主持密钥。") }
            guard !name.isEmpty else { throw ClientError.message("请输入房间名称。") }
            var payload: [String: Any] = ["name": name, "durationMinutes": minutes, "ghostCount": ghosts, "rulesVersion": 2]
            if let preset { payload["preset"] = preset }
            let response: CodeResponse
            do {
                response = try await post(CodeResponse.self, using: client, path: "/rooms", bearer: token, body: payload)
            } catch ClientError.server(400, let message) where preset != nil {
                throw ClientError.message("未能导入预设。\(message) 若使用旧服务端，请升级或移除预设后建房。")
            }
            remember(.init(host: client.origin.absoluteString, code: try validCode(response.code), nickname: "", playerID: nil, usesOwner: usesOwner), credential: token)
            await enterSavedRoom()
        }
    }

    func join(host: String, code: String, nickname: String) async {
        await perform {
            let client = try APIClient(host: host)
            let code = try validCode(code)
            let nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nickname.isEmpty else { throw ClientError.message("请输入昵称。") }
            let response = try await post(JoinResponse.self, using: client, path: "/rooms/\(code)/join", bearer: nil,
                body: ["nickname": nickname])
            remember(.init(host: client.origin.absoluteString, code: code, nickname: nickname, playerID: response.playerId),
                     credential: response.token)
            await enterSavedRoom()
        }
    }

    @discardableResult
    func action(_ path: String, _ body: [String: Any] = [:], success: String? = nil) async -> Bool {
        await perform {
            guard let saved, let credential else { throw ClientError.message("请先连接房间。") }
            let client = try APIClient(host: saved.host)
            do {
                let _: APIEnvelope = try await post(APIEnvelope.self, using: client, path: "/rooms/\(saved.code)\(path)", bearer: credential, body: body)
            } catch ClientError.server(409, let message) {
                await refresh(showError: false)
                throw ClientError.server(status: 409, message: message)
            }
            if path == "/leave" {
                clearSession()
            } else {
                feedback = success
                await refresh(showError: false)
            }
        }
    }

    #if os(macOS)
    private func issueOwnerTicket(_ client: APIClient) async throws -> String {
        struct Ticket: Decodable { let hostTicket: String }
        guard mode == .gm, let identity = try LocalOwner.load() else {
            throw ClientError.message("请先在「云端赛报与密钥」中创建并绑定本机管理员。")
        }
        let body = try JSONSerialization.data(withJSONObject: ["action": "host"])
        var request = client.request("/archive", httpBody: body, key: UUID())
        try identity.authorize(&request)
        let ticket = try await client.decode(Ticket.self, request: request)
        guard ticket.hostTicket.hasPrefix("gto.") else { throw ClientError.message("主持凭证无效。") }
        return ticket.hostTicket
    }

    func ownerHostingTicket(host: String) async -> String? {
        var token: String?
        await perform {
            token = try await issueOwnerTicket(APIClient(host: host))
        }
        return token
    }

    private var gmExitKey: String? {
        guard mode == .gm, let saved else { return nil }
        return "gmLocationExit." + SHA256.hash(data: Data("\(saved.host)\n\(saved.code)".utf8)).description
    }

    func requestGMExit(window: String) {
        guard let key = gmExitKey, room?.liveWindowId == window else { return }
        defaults.set(window, forKey: key)
        pendingGMExit = window
    }

    private func reconcileGMExit(_ current: RoomSnapshot) {
        guard let key = gmExitKey, saved?.code == current.code, let window = defaults.string(forKey: key) else { return }
        if current.status != .active || current.liveWindowId != window || current.liveLocationJoined != true {
            defaults.removeObject(forKey: key)
            pendingGMExit = nil
        } else if pendingGMExit != window {
            pendingGMExit = window
        }
    }

    // Retrying a withdrawal must not block the GM's other controls or clear
    // feedback about a review. No point or credential goes into this queue.
    func retryGMExit() async {
        guard !withdrawingGM, let window = pendingGMExit, room?.liveWindowId == window,
              let saved, let credential, let client = try? APIClient(host: saved.host) else { return }
        withdrawingGM = true
        defer { withdrawingGM = false }
        let request: [String: Any] = ["scope": "liveJoin", "windowId": window, "enabled": false]
        let _: APIEnvelope? = try? await post(APIEnvelope.self, using: client,
                                            path: "/rooms/\(saved.code)/v2/location/consent",
                                            bearer: credential, body: request)
        if pendingGMExit == window && !Task.isCancelled { await refresh(showError: false) }
    }

    func locationHistory() async throws -> LocationHistoryReply {
        guard mode == .gm, let saved, let credential else { throw ClientError.message("请先连接主持房间。") }
        let client = try APIClient(host: saved.host)
        let request = client.request("/rooms/\(saved.code)/v2/location/history", bearer: credential)
        let reply = try await client.decode(LocationHistoryReply.self, request: request)
        guard self.saved?.code == saved.code, self.saved?.host == saved.host else { throw CancellationError() }
        return reply
    }
    #endif

    func photo(for submission: Submission) async throws -> Data {
        guard let saved, let credential else { throw ClientError.message("请先连接房间。") }
        let client = try APIClient(host: saved.host)
        return try await client.fetch(client.request("/rooms/\(saved.code)/submissions/\(submission.id)/photo", bearer: credential))
    }

    func photo(for review: RoomReview) async throws -> Data {
        guard let saved, let credential else { throw ClientError.message("请先连接房间。") }
        let client = try APIClient(host: saved.host)
        let path = "/rooms/\(saved.code)/v2/reviews/\(review.id)/photo"
        var request = client.request(path, bearer: credential)
        if let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.queryItems = [URLQueryItem(name: "revision", value: String(review.revision ?? 0))]
            request.url = parts.url
        }
        return try await client.fetch(request)
    }

    func upload(_ source: URL, kind: String) async throws -> AnnouncementAttachment {
        guard let saved, let credential else { throw ClientError.message("请先连接房间。") }
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let client = try APIClient(host: saved.host)
        return try await client.upload(source, kind: kind, path: "/rooms/\(saved.code)/v2/media", bearer: credential)
    }

    func download(_ attachment: AnnouncementAttachment) async throws -> URL {
        guard let saved, let credential, let id = attachment.id else { throw ClientError.message("附件暂不可用。") }
        let client = try APIClient(host: saved.host)
        return try await client.download("/rooms/\(saved.code)/v2/media/\(id)", name: attachment.name ?? "附件", bearer: credential)
    }

    @discardableResult
    func sendLocation(_ location: CLLocation, mode: String) async -> Bool {
        if mode == "once" {
            return await perform {
                try await submitLocation(location, mode: mode)
                feedback = "已共享当前位置。"
                await refresh(showError: false)
            }
        }
        do { return try await submitLocation(location, mode: mode) }
        catch { return false }
    }

    @discardableResult
    func submitLocation(_ location: CLLocation, mode: String) async throws -> Bool {
        try Task.checkCancellation()
        guard let saved, let credential else { throw ClientError.message("请先连接房间。") }
        let client = try APIClient(host: saved.host)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var body: [String: Any] = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "sampledAt": formatter.string(from: location.timestamp),
            "mode": mode
        ]
        if mode == "live", room?.canViewLive != nil {
            guard let window = room?.liveWindowId, room?.liveLocationJoined == true else {
                throw ClientError.message("本轮已结束，请刷新位置共享。")
            }
            body["windowId"] = window
        }
        let encoded = try JSONSerialization.data(withJSONObject: body)
        let request = client.request("/rooms/\(saved.code)/v2/location",
                                     bearer: credential, httpBody: encoded, key: UUID())
        let receipt = try await client.decode(APIEnvelope.self, request: request)
        return receipt.ok && receipt.accepted != false
    }

    func draft(for taskID: String) -> TaskDraft {
        guard room?.status.acceptsDrafts == true, let url = draftURL(taskID),
              let data = try? Data(contentsOf: url),
              let draft = try? PropertyListDecoder().decode(TaskDraft.self, from: data) else { return TaskDraft() }
        return draft
    }

    func saveDraft(_ draft: TaskDraft, taskID: String) {
        guard room?.status.acceptsDrafts == true, let url = draftURL(taskID) else { return }
        do {
            if draft.answer.isEmpty, draft.photo == nil, draft.removedPhoto != true,
               draft.captureTargetID?.isEmpty != false, draft.editedLocally != true {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                return
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try encoder.encode(draft).write(to: url, options: options)
        } catch {
            errorMessage = "这份草稿暂时无法保存在本机。"
        }
    }

    func refresh(showError: Bool = true) async {
        guard let saved, let credential, let client = try? APIClient(host: saved.host) else { return }
        let expectedGeneration = generation
        nextFetch += 1
        let sequence = nextFetch
        do {
            let snapshot = try await client.decode(RoomSnapshot.self, request: client.request("/rooms/\(saved.code)", bearer: credential))
            guard !Task.isCancelled, expectedGeneration == generation else { return }
            let currentRevision = room?.revision ?? -1
            guard snapshot.revision > currentRevision || (snapshot.revision == currentRevision && sequence >= appliedFetch) else { return }
            appliedFetch = max(appliedFetch, sequence)
            if errorMessage == lastRefreshError { errorMessage = nil }
            lastRefreshError = nil
            applyInitial(snapshot)
        } catch {
            guard !Task.isCancelled, expectedGeneration == generation, sequence >= appliedFetch else { return }
            #if os(macOS)
            // An expired owner ticket can be renewed with a fresh signature.
            // Never upgrade a player or a regular host to the owner's identity.
            if case ClientError.server(401, _) = error, mode == .gm, saved.usesOwner == true,
               credential.hasPrefix("gto.") {
                guard !renewingOwner else { return }
                renewingOwner = true
                defer { renewingOwner = false }
                do {
                    let newToken = try await issueOwnerTicket(client)
                    guard expectedGeneration == generation, !Task.isCancelled else { return }
                    let request = client.request("/rooms/\(saved.code)", bearer: newToken)
                    let state = try await client.decode(RoomSnapshot.self, request: request)
                    guard expectedGeneration == generation, !Task.isCancelled else { return }
                    guard state.viewer.role == .gm, state.code == saved.code else {
                        throw ClientError.message("续签后房间身份不一致，请重新打开。")
                    }
                    self.credential = newToken
                    Keychain.store(newToken, key: "session.gm")
                    errorMessage = nil
                    lastRefreshError = nil
                    applyInitial(state)
                    startUpdates()
                    return
                } catch {
                    guard expectedGeneration == generation, !Task.isCancelled else { return }
                    disconnect()
                    room = nil
                    syncState = "主持凭证已过期"
                    errorMessage = "本机管理员续签失败，请重试。\(error.localizedDescription)"
                    lastRefreshError = errorMessage
                    return
                }
            }
            #endif
            appliedFetch = sequence
            syncState = "连接中断 · 重试中"
            if let failure = error as? ClientError, failure.sessionEnded {
                disconnect()
                room = nil
                syncState = "连接已失效"
                errorMessage = failure.localizedDescription
                lastRefreshError = errorMessage
            } else if showError || room == nil {
                errorMessage = error.localizedDescription
                lastRefreshError = errorMessage
            }
        }
    }

    private func applyInitial(_ snapshot: RoomSnapshot) {
        if !snapshot.status.acceptsDrafts, room?.status != snapshot.status { removeDrafts() }
        receivedAt = Date()
        room = snapshot
        #if os(macOS)
        reconcileGMExit(snapshot)
        #endif
        syncState = socketReady ? "实时连接" : "自动同步"
    }

    private func remember(_ saved: SavedRoom, credential: String) {
        disconnect()
        self.saved = saved
        self.credential = credential
        room = nil
        defaults.set(try? JSONEncoder().encode(saved), forKey: "lastRoom.\(mode.rawValue)")
        defaults.set(saved.host, forKey: "lastHost.\(mode.rawValue)")
        Keychain.store(credential, key: "session.\(mode.rawValue)")
    }

    private func enterSavedRoom() async {
        let expectedGeneration = generation
        await refresh()
        if expectedGeneration == generation, !Task.isCancelled { startUpdates() }
    }

    private func startUpdates() {
        disconnect()
        guard let saved, let credential, let client = try? APIClient(host: saved.host) else { return }
        let expectedGeneration = generation
        socketLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let task = try? client.socket("/rooms/\(saved.code)/events", bearer: credential) else { return }
                self?.socket = task
                task.resume()
                do {
                    while !Task.isCancelled {
                        let message = try await task.receive()
                        guard let self, generation == expectedGeneration, !Task.isCancelled else { break }
                        let data: Data?
                        switch message {
                        case let .string(value): data = Data(value.utf8)
                        case let .data(value): data = value
                        @unknown default: data = nil
                        }
                        guard let data, let event = try? JSONDecoder().decode(RoomEvent.self, from: data) else { continue }
                        socketReady = true
                        if event.revision > (room?.revision ?? -1) {
                            await refresh(showError: false)
                        } else {
                            syncState = "实时连接"
                        }
                    }
                } catch {
                    guard let self, generation == expectedGeneration, !Task.isCancelled else { return }
                    socketReady = false
                    task.cancel(with: .goingAway, reason: nil)
                    await refresh(showError: false)
                }
                task.cancel(with: .goingAway, reason: nil)
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
        pollLoop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                await self?.refresh(showError: false)
            }
        }
    }

    private func validCode(_ value: String) throws -> String {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        guard !code.isEmpty, code.count <= 16, code.unicodeScalars.allSatisfy(allowed.contains) else {
            throw ClientError.message("请输入有效的房间码。")
        }
        return code
    }

    @discardableResult
    private func perform(_ operation: () async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        errorMessage = nil
        feedback = nil
        defer { busy = false }
        do { try await operation(); return true }
        catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
            return false
        }
    }

    private func post<T: Decodable & Sendable>(_ type: T.Type, using client: APIClient, path: String, bearer: String?, body: [String: Any]) async throws -> T {
        let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        var fingerprint = SHA256()
        fingerprint.update(data: Data("\(client.origin.absoluteString)\n\(path)\n\(bearer ?? "")\n".utf8))
        fingerprint.update(data: encoded)
        let identity = fingerprint.finalize().description
        let key = requestKeys[identity] ?? UUID()
        requestKeys[identity] = key
        let request = client.request(path, bearer: bearer, httpBody: encoded, key: key)
        do {
            let result: T
            do { result = try await client.decode(type, request: request) }
            catch let error as URLError where [.networkConnectionLost, .timedOut].contains(error.code) && !Task.isCancelled {
                result = try await client.decode(type, request: request)
            }
            requestKeys.removeValue(forKey: identity)
            return result
        } catch {
            if let failure = error as? ClientError, failure.definitive { requestKeys.removeValue(forKey: identity) }
            throw error
        }
    }

    private var draftDirectory: URL? {
        guard let saved, let playerID = saved.playerID,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let scope = hash("\(saved.host)\n\(saved.code)\n\(playerID)")
        return support.appendingPathComponent("GhostTag/Drafts/\(scope)", isDirectory: true)
    }

    private func draftURL(_ taskID: String) -> URL? {
        draftDirectory?.appendingPathComponent(hash(taskID) + ".plist")
    }

    private func removeDrafts() {
        guard let draftDirectory else { return }
        try? FileManager.default.removeItem(at: draftDirectory)
    }

    private func hash(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private enum Keychain {
    static func store(_ value: String?, key: String) {
        let query = identity(key)
        guard let value else { SecItemDelete(query as CFDictionary); return }
        let attributes = [kSecValueData as String: Data(value.utf8)]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            let item = query.merging(attributes) { _, replacement in replacement }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func read(_ key: String) -> String? {
        var query = identity(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func identity(_ key: String) -> [String: Any] {
        let identifier = Bundle.main.bundleIdentifier ?? "com.zephyracle.ghosttag.cli"
        #if DEBUG
        let service = identifier + ".debug"
        #else
        let service = identifier
        #endif
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key]
    }
}
