#if os(macOS)
import SwiftUI
import CryptoKit

private struct MatchReport: Decodable, Identifiable {
    let id: String
    let name: String
    let finishedAt: String
    let durationMinutes: Int
    let scores: Scores
    let result: GameResult
    let players: [Player]
    let taskCount: Int
    var date: String {
        RoomSnapshot.date(finishedAt)?.formatted(date: .abbreviated, time: .shortened) ?? finishedAt
    }
}

private struct ReportAccess: Decodable, Identifiable {
    let id: String
    let name: String
    let matchIds: [String]
}

private struct ArchiveReply: Decodable {
    let owner: Bool
    let matches: [MatchReport]
    let keys: [ReportAccess]
}

struct ArchiveCenter: View {
    @State private var host: String
    @State private var identity: LocalOwner?
    @State private var ownerMode = false
    @State private var credential = ""
    @State private var data: ArchiveReply?
    @State private var busy = false
    @State private var error: String?
    @State private var selection: String?
    @State private var managing = false
    @State private var editing: ReportAccess?
    @State private var revoke: ReportAccess?
    @State private var issued: String?

    init(initialHost: String) {
        _host = State(initialValue: initialHost.isEmpty ? PlayerInvitation.standardServer : initialHost)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("云端赛报", systemImage: "archivebox").font(.title2.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let data {
                    Text(data.owner ? "本机管理员" : "个人密钥").foregroundStyle(.secondary)
                    Button("刷新") { Task { await fetch() } }
                    Button("退出") { disconnect() }
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let data {
                if data.owner {
                    Picker("内容", selection: $managing) {
                        Text("比赛记录 · \(data.matches.count)").tag(false)
                        Text("个人密钥 · \(data.keys.count)").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 350)
                }
                if managing && data.owner { grants(data) } else { reports(data) }
            } else { signIn }
        }
        .padding(20)
        .disabled(busy)
        .onDisappear { disconnect() }
        .sheet(item: $editing) { item in
            GrantEditor(access: item, matches: data?.matches ?? []) { body, newKey in
                if await fetch(body) {
                    editing = nil
                    issued = newKey
                    return nil
                }
                return error
            }
        }
        .sheet(isPresented: Binding(get: { issued != nil }, set: { if !$0 { issued = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text("个人密钥已创建").font(.headline)
                Text("密钥只显示这一次。请将它交给对应持有人，遗失时撤销并重新创建。")
                Text(issued ?? "").font(.body.monospaced()).textSelection(.enabled)
                Button("已保存，关闭") { issued = nil }
            }.padding(24).frame(width: 480)
        }
        .confirmationDialog("撤销「\(revoke?.name ?? "")」的访问权限？",
                            isPresented: Binding(get: { revoke != nil }, set: { if !$0 { revoke = nil } }),
                            presenting: revoke) { key in
            Button("立即撤销", role: .destructive) {
                Task { await fetch(["action": "revoke", "id": key.id]) }
            }
        }
    }

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("选择想回看的比赛").font(.title.bold())
            Text("比赛结算时自动保存赛果和个人得分。赛报不含位置、提交内容或附件。")
                .foregroundStyle(.secondary)
            TextField("服务器地址", text: $host).textFieldStyle(.roundedBorder)
            Picker("登录身份", selection: $ownerMode) {
                Text("个人密钥").tag(false)
                Text("本机管理员").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if ownerMode {
                if let identity {
                    Text(identity.id).monospaced().textSelection(.enabled)
                    DisclosureGroup("服务器绑定信息（只含 UUID 和公钥）") {
                        Text(identity.configuration).font(.caption.monospaced()).textSelection(.enabled)
                    }
                } else {
                    Button("读取或创建本机管理员身份") {
                        do { identity = try LocalOwner.load(create: true); error = nil }
                        catch { self.error = error.localizedDescription }
                    }
                    Text("私钥仅保存在本机钥匙串。服务器绑定对应公钥后才能管理密钥。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else { SecureField("输入个人密钥", text: $credential).textFieldStyle(.roundedBorder) }
            Button(ownerMode ? "管理赛报与密钥" : "查看已授权的赛报") { Task { await fetch() } }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(host.trimmed.isEmpty || (ownerMode ? identity == nil : credential.trimmed.isEmpty))
            Spacer()
        }
        .frame(maxWidth: 470).frame(maxWidth: .infinity)
    }

    private func reports(_ data: ArchiveReply) -> some View {
        HSplitView {
            List(data.matches, selection: $selection) { match in
                VStack(alignment: .leading) {
                    Text(match.name).font(.headline)
                    Text(match.date).font(.caption)
                }.padding(.vertical, 4).tag(match.id)
            }.frame(minWidth: 205, idealWidth: 260)
            if let match = data.matches.first(where: { $0.id == selection }) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(match.name).font(.title2.bold())
                    Text("\(match.date)  ·  设定 \(match.durationMinutes) 分钟  ·  \(match.taskCount) 个任务")
                        .foregroundStyle(.secondary)
                    Text("\(match.result.headline)  ·  \(match.result.reason == "capture" ? "确认抓捕" : "按分结算")").font(.headline)
                    Text("人类  \(match.scores.human)    /    鬼  \(match.scores.ghost)").font(.title.monospacedDigit())
                    List(match.players.sorted { $0.score > $1.score }) { player in
                        HStack {
                            Text(player.nickname)
                            Text(player.role.label).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(player.score) 分").monospacedDigit()
                        }
                    }
                }.padding(.leading, 16).frame(minWidth: 360)
            } else {
                Text(data.matches.isEmpty ? "还没有可查看的赛报" : "选择左侧的比赛")
                    .foregroundStyle(.secondary).frame(minWidth: 360, maxWidth: .infinity)
            }
        }
    }

    private func grants(_ data: ArchiveReply) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text("每把密钥只能查看勾选的比赛，不能主持或查看历史位置。").foregroundStyle(.secondary)
                Spacer()
                Button("新增个人密钥") {
                    editing = .init(id: "", name: "", matchIds: [])
                }.disabled(data.matches.isEmpty)
            }
            if data.matches.isEmpty { Text("结算首场比赛后即可授权。") }
            List(data.keys) { key in
                HStack {
                    VStack(alignment: .leading) {
                        Text(key.name).font(.headline)
                        Text(key.id).monospaced().font(.caption).textSelection(.enabled)
                    }
                    Spacer()
                    Text("\(key.matchIds.count) 场")
                    Button("编辑") { editing = key }
                    Button("撤销", role: .destructive) { revoke = key }
                }.padding(.vertical, 5)
            }
        }
    }

    @State private var generation = 0

    private func disconnect() {
        generation += 1
        data = nil
        editing = nil
        issued = nil
        credential = ""
        selection = nil
        identity = nil
        error = nil
        managing = false
        busy = false
    }

    @discardableResult
    private func fetch(_ body: [String: Any] = ["action": "list"]) async -> Bool {
        guard !busy else { return false }
        let start = generation
        busy = true
        error = nil
        defer { if start == generation { busy = false } }
        do {
            let client = try APIClient(host: host)
            var request = client.request("/archive", bearer: ownerMode ? nil : credential.trimmed,
                                         httpBody: try JSONSerialization.data(withJSONObject: body), key: UUID())
            if ownerMode {
                guard let identity else { throw ClientError.message("请先读取管理员身份。") }
                try identity.authorize(&request)
            }
            let reply = try await client.decode(ArchiveReply.self, request: request)
            guard generation == start else { return false }
            data = reply
            if !reply.matches.contains(where: { $0.id == selection }) { selection = reply.matches.first?.id }
            return true
        } catch {
            guard generation == start else { return false }
            if (error as? ClientError)?.sessionEnded == true { disconnect() }
            self.error = error.localizedDescription
            return false
        }
    }
}

private struct GrantEditor: View {
    @State var access: ReportAccess
    let matches: [MatchReport]
    let save: @MainActor ([String: Any], String?) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var ids: Set<String> = []
    @State private var busy = false
    @State private var error: String?
    @State private var id = UUID().uuidString.lowercased()
    @State private var token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(access.id.isEmpty ? "新增个人密钥" : "编辑个人密钥").font(.title2.bold())
            TextField("持有人或备注", text: $name)
            Text("授权查看的比赛").font(.headline)
            List(matches) { match in
                Toggle("\(match.name)  ·  \(match.date)", isOn: Binding(
                    get: { ids.contains(match.id) }, set: { value in
                        if value { ids.insert(match.id) } else { ids.remove(match.id) }
                    }))
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("保存") {
                    busy = true
                    Task {
                        var body: [String: Any] = ["action": "save", "id": access.id.isEmpty ? id : access.id,
                                                   "name": name.trimmed, "matchIds": ids.sorted()]
                        let key = access.id.isEmpty ? id + "." + token : nil
                        if let key { body["digest"] = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString() }
                        error = await save(body, key)
                        busy = false
                    }
                }.disabled(ids.isEmpty || name.trimmed.isEmpty || name.trimmed.unicodeScalars.count > 60)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 450, height: 400).padding(20).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { name = access.name; ids = Set(access.matchIds) }
    }
}
#endif
