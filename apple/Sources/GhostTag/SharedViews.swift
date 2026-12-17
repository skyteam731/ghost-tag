import SwiftUI
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

#if os(macOS)
import AppKit
#else
import UIKit
#endif

private enum Palette {
    static func color(_ red: Int, _ green: Int, _ blue: Int) -> Color {
        Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
    }

    static let darkSurface = color(23, 32, 42)
    static let darkBackground = color(13, 20, 28)
    static let lightSurface = color(255, 255, 255)
    static let lightBackground = color(238, 243, 240)
    static let green = color(44, 107, 63)
    static let mint = color(172, 236, 172)
    static let purple = color(107, 64, 149)
    static let lilac = color(214, 186, 248)
}

struct Theme: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .tint(scheme == .dark ? Palette.mint : Palette.green)
            .background((scheme == .dark ? Palette.darkBackground : Palette.lightBackground).ignoresSafeArea())
    }
}

struct Panel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(scheme == .dark ? Palette.darkSurface : Palette.lightSurface, in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.primary.opacity(scheme == .dark ? 0.16 : 0.09), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct RoomScroll<Content: View>: View {
    var width: CGFloat = 720
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) { content }
                .frame(maxWidth: width)
                .padding(16)
                .frame(maxWidth: .infinity)
        }
        .modifier(Theme())
    }
}

struct ScreenHeading: View {
    let title: String
    let subtitle: String?

    init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let subtitle { Text(subtitle).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 8)
    }
}

struct SectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }
}

struct StatusPill: View {
    let text: String
    var symbol: String?
    var tone: Color = .secondary

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(text)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(tone)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tone.opacity(0.1), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct RoleBadge: View {
    let role: GameRole
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        switch role {
        case .human:
            StatusPill(text: role.label, symbol: "person", tone: scheme == .dark ? Palette.mint : Palette.green)
        case .ghost:
            StatusPill(text: role.label, symbol: "moon.stars", tone: scheme == .dark ? Palette.lilac : Palette.purple)
        case .gm:
            StatusPill(text: role.label, symbol: "slider.horizontal.3")
        case .unassigned:
            StatusPill(text: role.label, symbol: "questionmark")
        }
    }
}

struct RoomSummary: View {
    let room: RoomSnapshot
    let receivedAt: Date
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Panel {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top) {
                    name
                    Spacer(minLength: 16)
                    state
                }
                VStack(alignment: .leading, spacing: 8) {
                    name
                    state
                }
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    clock
                    Spacer(minLength: 4)
                    teams
                }
                VStack(alignment: .leading, spacing: 16) {
                    clock
                    teams
                }
            }
        }
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(room.name).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("房间码 \(room.code)").font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var state: some View {
        StatusPill(text: room.status.label, symbol: room.status == .active ? "waveform" : "clock")
            .fixedSize(horizontal: true, vertical: false)
    }

    private var clock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("剩余时间").font(.subheadline).foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let seconds = room.remaining(at: timeline.date, receivedAt: receivedAt)
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
                    .monospacedDigit()
                    .accessibilityLabel("\(seconds / 60) 分 \(seconds % 60) 秒")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var teams: some View {
        HStack(alignment: .top, spacing: 22) {
            score("人类", value: room.scores.human, tone: scheme == .dark ? Palette.mint : Palette.green)
            score("鬼", value: room.scores.ghost, tone: scheme == .dark ? Palette.lilac : Palette.purple)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func score(_ label: String, value: Int, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value, format: .number).font(.title.weight(.semibold).monospacedDigit()).foregroundStyle(tone)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ResultPanel: View {
    let result: GameResult

    var body: some View {
        Panel {
            Label(result.headline, systemImage: "flag.checkered")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(result.detail)
        }
    }
}

struct SessionFeedback: View {
    @ObservedObject var session: GameSession

    var body: some View {
        if let error = session.errorMessage {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.primary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("operation-error")
        } else if let feedback = session.feedback {
            Label(feedback, systemImage: "checkmark.circle")
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        }
        if session.busy {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在处理…").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct SyncIndicator: View {
    let state: String

    var body: some View {
        Label(state, systemImage: state == "实时连接" ? "antenna.radiowaves.left.and.right" : "arrow.triangle.2.circlepath")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

struct PlayerRow: View {
    let player: Player

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                name
                Spacer(minLength: 0)
                details
            }
            VStack(alignment: .leading, spacing: 5) {
                name
                details
            }
        }
    }

    private var name: some View {
        Text(player.nickname).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
    }

    private var details: some View {
        HStack(spacing: 8) {
            RoleBadge(role: player.role)
            Text(player.active ? "\(player.score) 分" : "已离开")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct TaskCardText: View {
    let task: GameTask
    var reward: String? = nil
    var pausedDeadlineSeconds: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.categoryLabel.uppercased())
                if task.points > 0 { Text("+\(task.points) 分").monospacedDigit() }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            Text(task.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(task.prompt).fixedSize(horizontal: false, vertical: true)
            if let tags = task.tags, !tags.isEmpty { Text(tags.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary) }
            if let reward { Label(reward, systemImage: "gift").font(.callout) }
            if let seconds = pausedDeadlineSeconds {
                Label("截止计时已暂停 · 剩 \(seconds / 60) 分 \(seconds % 60) 秒", systemImage: "pause.circle")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let endsAt = task.endsAt.flatMap(RoomSnapshot.date) {
                Label { Text("截止 \(endsAt.formatted(date: .abbreviated, time: .shortened))") } icon: { Image(systemName: "clock") }
                    .font(.callout).foregroundStyle(.secondary)
            } else if let minutes = task.durationMinutes, minutes > 0 {
                Label("发布后 \(minutes) 分钟截止", systemImage: "clock").font(.callout).foregroundStyle(.secondary)
            }
            if let rule = task.penalty {
                Label("逾期区域限制 · \(rule.radiusMeters) 米 · \(rule.durationMinutes) 分钟", systemImage: "location.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct AnnouncementList: View {
    let announcements: [Announcement]
    var session: GameSession? = nil

    var body: some View {
        if announcements.isEmpty {
            Panel { Text("暂无公告").foregroundStyle(.secondary) }
        }
        ForEach(announcements.sorted { $0.createdAt > $1.createdAt }) { item in
            if let session { AnnouncementPanel(item: item, session: session) }
            else { Panel { Text(item.message).textSelection(.enabled) } }
        }
    }
}

struct AnnouncementPanel: View {
    let item: Announcement
    @ObservedObject var session: GameSession

    var body: some View {
        Panel {
            Text(item.message).textSelection(.enabled)
            ForEach(Array((item.attachments ?? []).enumerated()), id: \.offset) { _, attachment in
                AnnouncementAttachmentView(attachment: attachment, announcementID: item.id, packetClaimed: item.packetClaimed == true, session: session)
            }
            if let date = RoomSnapshot.date(item.createdAt) {
                Text(date, format: .dateTime.month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AnnouncementAttachmentView: View {
    let attachment: AnnouncementAttachment
    let announcementID: String
    let packetClaimed: Bool
    @ObservedObject var session: GameSession
    @State private var preview: URL?
    @State private var localFile: URL?
    @State private var downloading = false
    @State private var downloadError: String?

    var body: some View {
        switch attachment.kind {
        case "location":
            if let latitude = attachment.latitude, let longitude = attachment.longitude {
                CoordinateLink(name: attachment.name ?? "公告位置", latitude: latitude, longitude: longitude)
            }
        case "redPacket":
            let points = attachment.points ?? 0
            let rewards = [points > 0 ? "\(points) 积分" : nil, attachment.cardId.map { session.room?.cardName($0) ?? "卡片" }].compactMap { $0 }
            Label("游戏红包 · \(rewards.joined(separator: " + "))", systemImage: "gift")
            if session.mode == .player {
                Button(packetClaimed ? "已领取" : "领取游戏红包") {
                    Task {
                        await session.action("/v2/announcements/\(announcementID)/claim", success: "已领取游戏红包。")
                    }
                }
                .buttonStyle(.bordered).controlSize(.large)
                .disabled(packetClaimed || session.busy || session.room?.status != .active)
            }
        case "file", "photo", "video":
            Button {
                Task { await openAttachment() }
            } label: {
                Label(downloading ? "正在下载…" : attachment.name ?? "打开附件", systemImage: icon)
            }
            .buttonStyle(.bordered).controlSize(.large).disabled(downloading)
            .quickLookPreview($preview)
            .onChange(of: preview) { value in
                if value == nil { removeDownload() }
            }
            if let downloadError { Text(downloadError).font(.callout).foregroundStyle(.secondary) }
        default:
            EmptyView()
        }
    }

    private var icon: String {
        ["file": "doc", "photo": "photo", "video": "video"][attachment.kind] ?? "paperclip"
    }

    private func openAttachment() async {
        downloading = true
        downloadError = nil
        defer { downloading = false }
        do {
            let file = try await session.download(attachment)
            localFile = file
            preview = file
        } catch {
            downloadError = error.localizedDescription
        }
    }

    private func removeDownload() {
        guard let localFile else { return }
        try? FileManager.default.removeItem(at: localFile.deletingLastPathComponent())
        self.localFile = nil
    }
}

struct CoordinateLink: View {
    let name: String
    let latitude: Double
    let longitude: Double
    @Environment(\.openURL) private var openURL

    var body: some View {
        Menu {
            if let appleURL { Link("在 Apple 地图中打开", destination: appleURL) }
            Button("高德步行路线") { openAmap() }
        } label: {
            Label(name, systemImage: "map").frame(minHeight: 24)
        }
        .controlSize(.large)
    }

    private var appleURL: URL? {
        let coordinate = chinaDisplayCoordinate(latitude: latitude, longitude: longitude)
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.queryItems = [URLQueryItem(name: "ll", value: "\(coordinate.latitude),\(coordinate.longitude)"), URLQueryItem(name: "q", value: name)]
        return components.url
    }

    private func openAmap() {
        guard let web = amapWebURL else { return }
        #if os(iOS)
        var native = URLComponents()
        native.scheme = "iosamap"
        native.host = "path"
        native.queryItems = [URLQueryItem(name: "sourceApplication", value: "GhostTag"),
                             URLQueryItem(name: "dlat", value: String(latitude)),
                             URLQueryItem(name: "dlon", value: String(longitude)),
                             URLQueryItem(name: "dname", value: name),
                             URLQueryItem(name: "dev", value: "1"), URLQueryItem(name: "t", value: "2")]
        if let nativeURL = native.url {
            openURL(nativeURL) { accepted in
                if !accepted { openURL(web) }
            }
        } else { openURL(web) }
        #else
        openURL(web)
        #endif
    }

    private var amapWebURL: URL? {
        let coordinate = chinaDisplayCoordinate(latitude: latitude, longitude: longitude)
        var components = URLComponents()
        components.scheme = "https"
        components.host = "uri.amap.com"
        components.path = "/navigation"
        components.queryItems = [URLQueryItem(name: "to", value: "\(coordinate.longitude),\(coordinate.latitude),\(name.replacingOccurrences(of: ",", with: "，"))"),
                                 URLQueryItem(name: "mode", value: "walk"), URLQueryItem(name: "src", value: "GhostTag")]
        return components.url
    }
}

// Map data and map links in mainland China use GCJ-02. Device samples and server rules stay WGS-84.
func chinaDisplayCoordinate(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
    guard (0.8293...55.8271).contains(latitude), (72.004...137.8347).contains(longitude) else {
        return (latitude, longitude)
    }
    let x = longitude - 105
    let y = latitude - 35
    let oscillation = (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
    let north = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x)) + oscillation
        + (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
        + (160 * sin(y / 12 * .pi) + 320 * sin(y / 30 * .pi)) * 2 / 3
    let east = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x)) + oscillation
        + (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
        + (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
    let latitudeRadians = latitude / 180 * .pi
    let eccentricity = 0.006693421622965943
    let axis = 6378245.0
    let scale = 1 - eccentricity * pow(sin(latitudeRadians), 2)
    let latitudeOffset = (north * 180) / ((axis * (1 - eccentricity)) / (scale * sqrt(scale)) * .pi)
    let longitudeOffset = (east * 180) / (axis / sqrt(scale) * cos(latitudeRadians) * .pi)
    return (latitude + latitudeOffset, longitude + longitudeOffset)
}

struct CardStatusPill: View {
    let status: CardAvailability
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        switch status {
        case .available:
            StatusPill(text: status.label, symbol: "checkmark", tone: scheme == .dark ? Palette.mint : Palette.green)
        case .waitlist:
            StatusPill(text: status.label, symbol: "hourglass", tone: scheme == .dark ? Palette.color(255, 217, 116) : Palette.color(120, 82, 0))
        case .blocked:
            StatusPill(text: status.label, symbol: "slash.circle")
        }
    }
}

struct ReviewEvidence: View {
    let item: RoomReview
    @ObservedObject var session: GameSession
    @State private var photo: Data?
    @State private var photoError: String?
    @State private var loading = false

    var body: some View {
        if let answer = item.answer, !answer.isEmpty { Text(answer).textSelection(.enabled) }
        if item.hasPhoto == true {
            if let photo { PlatformImage(data: photo, label: "审核附图") }
            else if loading { ProgressView("正在载入照片…") }
            else {
                if let photoError { Text(photoError).font(.callout).foregroundStyle(.secondary) }
                Button("查看附图", systemImage: "photo") { Task { await loadPhoto() } }
                    .buttonStyle(.bordered).controlSize(.large)
            }
        }
    }

    private func loadPhoto() async {
        loading = true
        defer { loading = false }
        do { photo = try await session.photo(for: item) }
        catch { photoError = error.localizedDescription }
    }
}

struct SavedConnectionView: View {
    @ObservedObject var session: GameSession

    var body: some View {
        RoomScroll(width: 520) {
            ScreenHeading("连接房间", subtitle: session.saved.map { "房间码 \($0.code)" })
            Panel {
                SyncIndicator(state: session.syncState)
                SessionFeedback(session: session)
                Button("重新连接") { Task { await session.reconnect() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button(session.mode == .gm ? "返回主持台登录" : "返回加入页") { session.clearSession() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
    }
}

struct PlatformImage: View {
    let data: Data
    let label: String

    var body: some View {
        Group {
            #if os(macOS)
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit()
            } else { Text("无法预览照片") }
            #else
            if let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit()
            } else { Text("无法预览照片") }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: 280)
        .accessibilityLabel(label)
    }
}

enum JPEGPhoto {
    static let limit = 2 * 1024 * 1024

    static func resize(_ data: Data) throws -> Data {
        let inputOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, inputOptions) else {
            throw ClientError.message("无法读取这张照片。")
        }
        for pixels in [1440, 1100, 800] {
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
            ] as CFDictionary
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions),
                  let output = CFDataCreateMutable(nil, 0),
                  let encoder = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw ClientError.message("无法转换这张照片。")
            }
            CGImageDestinationAddImage(encoder, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(encoder), CFDataGetLength(output) <= limit { return output as Data }
        }
        throw ClientError.message("照片过大，请选择另一张。")
    }
}

extension View {
    @ViewBuilder
    func serverAddressTraits() -> some View {
        #if os(iOS)
        self.keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }

    @ViewBuilder
    func roomCodeTraits() -> some View {
        #if os(iOS)
        self.keyboardType(.asciiCapable).textInputAutocapitalization(.characters).autocorrectionDisabled()
        #else
        self
        #endif
    }
}

struct RoomAlertSettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("notificationOptIn") private var notificationsEnabled = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("系统通知") {
                    Toggle("接收房间通知", isOn: Binding(get: { notificationsEnabled }, set: { enabled in
                        if !enabled { notificationsEnabled = false }
                        else { Task { await requestPermission() } }
                    }))
                    Text("应用连接房间时在本机生成提醒。应用被系统暂停、关闭或断网时，可能收不到新的提醒。")
                    if let error { Text(error).foregroundStyle(.secondary) }
                }
            }.formStyle(.grouped)
            .navigationTitle("通知设置")
            .toolbar { Button("完成") { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 270)
        #endif
    }

    private func requestPermission() async {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            notificationsEnabled = allowed
            error = allowed ? nil : "请在系统设置中允许鬼抓人的通知。"
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
final class RoomNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = RoomNotificationPresenter()

    func enablePresentation() {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                           withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func sendUpdates(from previous: RoomSnapshot, to room: RoomSnapshot) {
        guard previous.code == room.code, UserDefaults.standard.bool(forKey: "notificationOptIn") else { return }
        let knownNotices = Set(previous.announcements.map(\.id))
        let knownTasks = Set(previous.tasks.filter(\.published).map(\.id))
        let knownCards = Dictionary(uniqueKeysWithValues: (previous.cards ?? []).map { ($0.id, $0.status) })
        let knownReviews = Dictionary(uniqueKeysWithValues: previous.reviewItems.map { ($0.id, $0.status) })
        let knownPenalties = Dictionary(uniqueKeysWithValues: (previous.penalties ?? []).map { ($0.id, $0.status) })
        room.announcements.filter { !knownNotices.contains($0.id) }.forEach { send("主持人公告", $0.message) }
        room.tasks.filter { $0.published && !knownTasks.contains($0.id) }.forEach { send("新任务", $0.title) }
        (room.cards ?? []).filter { knownCards[$0.id] != $0.status }.forEach {
            send("卡片 · \($0.status.label)", $0.title)
        }
        room.reviewItems.filter { $0.status != .draft && knownReviews[$0.id] != $0.status }.forEach {
            send("\($0.kindLabel) · \($0.status.label)", $0.title)
        }
        (room.penalties ?? []).filter { knownPenalties[$0.id] != $0.status }.forEach {
            send("区域处罚 · \($0.statusLabel)", room.taskTitle($0.taskId))
        }
        if room.status != previous.status { send("比赛 · \(room.status.label)", room.result?.headline ?? room.name) }
        if room.locationSharing?.enabled != previous.locationSharing?.enabled {
            send("位置共享设置更新", room.locationSharing?.enabled == true ? "主持人请求共享位置。打开位置共享选择如何参加。" : "主持人已结束位置共享请求。")
        } else if (room.locationSharing?.publicActive == true) != (previous.locationSharing?.publicActive == true) {
            send("全场位置展示", room.locationSharing?.publicActive == true ? "全场现可看到同意公开的玩家位置。" : "主持人已结束全场位置展示。")
        }
    }

    private func send(_ title: String, _ text: String) {
        let body = UNMutableNotificationContent()
        body.title = title
        body.body = text
        body.sound = .default
        let request = UNNotificationRequest(identifier: "ghost-tag-\(UUID())", content: body, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }
}
