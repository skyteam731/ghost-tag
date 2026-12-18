import SwiftUI

@main
struct GhostTagApp: App {
    #if os(macOS)
    @StateObject private var session = GameSession(mode: .gm)
    #else
    @StateObject private var session = GameSession(mode: .player)
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("鬼抓人 · 主持台", id: "host") {
            RootView(session: session)
                .frame(minWidth: 820, minHeight: 560)
        }
        .defaultSize(width: 1050, height: 720)
        Window("云端赛报与个人密钥", id: "archives") {
            ArchiveCenter(initialHost: session.saved?.host ?? session.lastHost)
                .frame(minWidth: 760, minHeight: 530)
        }
        .defaultSize(width: 880, height: 620)
        #else
        WindowGroup { RootView(session: session) }
        #endif
    }
}

struct RootView: View {
    @ObservedObject var session: GameSession
    @Environment(\.scenePhase) private var scenePhase
    @State private var previousRoom: RoomSnapshot?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    #if os(iOS)
    @State private var invitation: PlayerInvitation?
    @State private var inviteMessage: String?
    #endif

    var body: some View {
        Group {
            if let room = session.room {
                #if os(macOS)
                GMRoomView(session: session, room: room)
                #else
                PlayerRoomView(session: session, room: room)
                #endif
            } else if session.saved != nil {
                SavedConnectionView(session: session)
            } else {
                #if os(iOS)
                ConnectionView(session: session, invitation: $invitation)
                #else
                ConnectionView(session: session)
                #endif
            }
        }
        #if os(macOS)
        .toolbar {
            Button { openWindow(id: "archives") } label: {
                Label("云端赛报与密钥", systemImage: "archivebox")
            }
        }
        #endif
        .task {
            RoomNotificationPresenter.shared.enablePresentation()
            await session.restore()
        }
        .onChange(of: session.room?.revision) { _ in
            if let previousRoom, let room = session.room {
                RoomNotificationPresenter.shared.sendUpdates(from: previousRoom, to: room)
            }
            previousRoom = session.room
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active, session.room != nil {
                Task { await session.refresh(showError: false) }
            }
        }
        #if os(iOS)
        .onOpenURL { url in
            guard url.scheme?.lowercased() == "ghosttag"
                || (url.scheme == "https" && url.host?.lowercased() == "ghost.insetext.com") else { return }
            guard let code = PlayerInvitation.code(from: url) else {
                inviteMessage = "这个邀请链接没有有效的房间码。"
                return
            }
            if let saved = session.saved {
                if saved.code != code || saved.host != PlayerInvitation.standardServer {
                    invitation = PlayerInvitation(code: code)
                    inviteMessage = "目前已有一个房间。离开后，可以在加入页使用这个邀请。"
                }
            } else {
                invitation = PlayerInvitation(code: code)
            }
        }
        .alert("房间邀请", isPresented: Binding(
            get: { inviteMessage != nil }, set: { if !$0 { inviteMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(inviteMessage ?? "")
        }
        #endif
    }
}

struct PlayerInvitation: Equatable {
    static let standardServer = "https://ghost.insetext.com"
    let code: String
    private let event = UUID()

    static func roomCode(_ text: String) -> String? {
        let input = text.trimmed
        guard input.utf8.count == 6, input.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        let code = input.uppercased()
        let allowed = CharacterSet(charactersIn: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return code.unicodeScalars.allSatisfy(allowed.contains) ? code : nil
    }

    static func code(from url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil else { return nil }
        let portal = parts.scheme?.lowercased() == "https" && parts.host?.lowercased() == "insetext.com"
            && ["/ghost", "/ghost/"].contains(parts.path)
        if portal, parts.query == nil, let fragment = parts.fragment, fragment.hasPrefix("join=") {
            return roomCode(String(fragment.dropFirst(5)))
        }
        guard parts.fragment == nil else { return nil }
        let custom = parts.scheme?.lowercased() == "ghosttag" && parts.host?.lowercased() == "join"
            && (parts.path.isEmpty || parts.path == "/")
        let web = parts.scheme?.lowercased() == "https" && parts.host?.lowercased() == "ghost.insetext.com"
            && parts.path == "/join"
        guard custom || web || portal, let items = parts.queryItems, items.count == 1, items[0].name == "room",
              let value = items[0].value else { return nil }
        return roomCode(value)
    }
}

struct ConnectionView: View {
    @ObservedObject var session: GameSession
    #if os(iOS)
    @Binding var invitation: PlayerInvitation?
    #endif
    @State private var host = ""
    @State private var secret = ""
    @State private var code = ""
    @State private var nickname = ""
    @State private var name = ""
    @State private var minutes = 45
    @State private var ghosts = 1
    @State private var create = true
    @State private var showServer = false
    #if os(macOS)
    @State private var preset: OpeningPreset?
    @State private var useOwner = false
    #endif

    var body: some View {
        RoomScroll(width: 550) {
            brand
            #if os(macOS)
            gmForm
            #else
            playerForm
            #endif
        }
        .onAppear {
            if host.isEmpty {
                host = session.lastHost.isEmpty && session.mode == .player ? PlayerInvitation.standardServer : session.lastHost
            }
            if secret.isEmpty { secret = session.lastGMSecret }
            #if os(iOS)
            applyInvite()
            #endif
        }
        #if os(iOS)
        .onChange(of: invitation) { _ in applyInvite() }
        #endif
    }

    private var brand: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "moon.stars")
                .font(.title)
                .padding(10)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            ScreenHeading("鬼抓人", subtitle: session.mode.label)
        }
        .padding(.top, 16)
    }

    #if os(macOS)
    private var gmForm: some View {
        Panel {
            Picker("房间操作", selection: $create) {
                Text("创建新房间").tag(true)
                Text("打开已有房间").tag(false)
            }
            .pickerStyle(.segmented)
            .disabled(session.busy)
            commonHost
            Picker("主持身份", selection: $useOwner) {
                Text("主持密钥").tag(false)
                Text("本机管理员").tag(true)
            }.pickerStyle(.segmented).disabled(session.busy)
            if useOwner {
                Text("使用本机钥匙串签名。首次绑定请打开工具栏的「云端赛报与密钥」。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                SecureField("输入主持密钥", text: $secret)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("主持密钥")
            }
            if create {
                OpeningPresetView(preset: $preset, name: $name, minutes: $minutes, ghosts: $ghosts)
                    .disabled(session.busy)
                entry("房间名称", placeholder: "为这局游戏命名", value: $name)
                numericEntry("游戏时长（分钟）", value: $minutes, range: 1...720)
                numericEntry("鬼的数量", value: $ghosts, range: 1...49)
            } else {
                entry("房间码", placeholder: "输入已有房间码", value: $code).roomCodeTraits()
            }
            SessionFeedback(session: session)
            Button(create ? "创建房间" : "打开房间") {
                let address = host
                Task {
                    var token = secret
                    if useOwner {
                        guard let issued = await session.ownerHostingTicket(host: address) else { return }
                        token = issued
                    }
                    if create {
                        do {
                            let body = try preset?.updating(name: name, minutes: minutes, ghosts: ghosts).makePayload()
                            await session.create(host: address, secret: token, name: name, minutes: minutes, ghosts: ghosts,
                                                 preset: body, usesOwner: useOwner)
                        } catch { session.errorMessage = error.localizedDescription }
                    }
                    else { await session.open(host: address, code: code, secret: token, usesOwner: useOwner) }
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(session.busy || host.trimmed.isEmpty || (!useOwner && secret.trimmed.isEmpty)
                      || (create ? name.trimmed.isEmpty || name.trimmed.unicodeScalars.count > 60
                          || !(1...720).contains(minutes) || !(1...49).contains(ghosts)
                          || preset?.hasValidSchedule(for: minutes) == false : code.trimmed.isEmpty))
        }
    }

    #endif

    private var playerForm: some View {
        Panel {
            SectionTitle("加入房间")
            entry("房间码或邀请链接", placeholder: "输入 6 位房间码，或粘贴链接", value: $code).roomCodeTraits()
            entry("昵称", placeholder: "局内公开显示", value: $nickname)
            if !code.trimmed.isEmpty, playerCode == nil {
                Text("请输入有效的 6 位房间码或邀请链接。").font(.callout)
            }
            if nickname.trimmed.unicodeScalars.count > 24 {
                Text("昵称最多 24 个字符。").font(.callout)
            }
            DisclosureGroup(isExpanded: $showServer) {
                commonHost.padding(.top, 8)
            } label: {
                Text("服务器 · \(URLComponents(string: host)?.host ?? "未设置")")
                    .fixedSize(horizontal: false, vertical: true)
            }
            SessionFeedback(session: session)
            Button {
                guard let playerCode else { return }
                Task { await session.join(host: host, code: playerCode, nickname: nickname) }
            } label: {
                Text("加入房间").frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(session.busy || host.trimmed.isEmpty || playerCode == nil
                      || nickname.trimmed.isEmpty || nickname.trimmed.unicodeScalars.count > 24)
        }
        .onChange(of: code) { value in
            guard let url = URL(string: value.trimmed), let invitedCode = PlayerInvitation.code(from: url) else { return }
            host = PlayerInvitation.standardServer
            code = invitedCode
        }
    }

    private var playerCode: String? { PlayerInvitation.roomCode(code) }

    #if os(iOS)
    private func applyInvite() {
        guard let invitation else { return }
        host = PlayerInvitation.standardServer
        code = invitation.code
        self.invitation = nil
    }
    #endif

    private var commonHost: some View {
        entry("服务器地址", placeholder: "https://game.example.com", value: $host)
            .serverAddressTraits()
    }

    private func numericEntry(_ label: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.subheadline.weight(.medium))
            Spacer()
            TextField(label, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 70)
            Stepper(label, value: value, in: range).labelsHidden()
        }
    }

    private func entry(_ label: String, placeholder: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline.weight(.medium))
            TextField(placeholder, text: value)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
