#if os(macOS)
import SwiftUI

struct GMSharingControl: View {
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    let sharing: LocationSettings

    var body: some View {
        if room.status == .active, sharing.enabled {
            if sharing.publicActive == true {
                if sharing.publicationMode == "automatic" && room.canEndAutomaticWindow != true {
                    Text("暂停比赛后可关闭自动共享。").font(.callout).foregroundStyle(.secondary)
                } else if sharing.scheduleMinutes != nil, let window = room.liveWindowId {
                    Button("结束本轮共享", systemImage: "stop.circle") {
                        Task {
                            let message = sharing.publicationMode == "automatic"
                                ? "自动共享已结束。下次可手动发起。" : "本轮共享已结束。"
                            await session.action("/v2/location/end", ["windowId": window], success: message)
                        }
                    }.disabled(session.busy)
                        .help(sharing.publicationMode == "automatic" ? "停止公开展示，后续改为手动发起。比赛继续计时。" : "只结束本轮，保留后续安排。")
                } else if sharing.publicationMode == "manual" {
                    manualButton(active: true)
                }
            } else if sharing.publicationMode == "manual" {
                manualButton(active: false)
            }
        }
    }

    private func manualButton(active: Bool) -> some View {
        Button(active ? "结束本轮共享" : "开始本轮共享", systemImage: active ? "stop.circle" : "play.circle") {
            Task {
                var fields: [String: Any] = ["enabled": true, "intervalMinutes": sharing.intervalMinutes,
                                              "publicationMode": "manual", "publicActive": !active]
                if sharing.scheduleMinutes != nil {
                    fields["audienceRule"] = sharing.audienceRule ?? "all"
                    fields["retainLastPoint"] = sharing.retainLastPoint == true
                }
                await session.action("/v2/location/settings", fields,
                                     success: active ? "本轮共享已结束。" : "本轮共享已开始。")
            }
        }.disabled(session.busy)
    }
}

struct GMLiveMap: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var session: GameSession
    @StateObject private var sampler = RoomLocationSampler()
    @State private var sharingWindow: String?
    @State private var locationError: String?
    @State private var locating = false

    private var sendingWindow: String? {
        guard let room = session.room, scenePhase == .active, room.status == .active,
              room.locationSharing?.publicActive == true, room.liveLocationJoined == true,
              sharingWindow == room.liveWindowId, session.pendingGMExit == nil else { return nil }
        return sharingWindow
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SectionTitle("实时地图")
                Spacer()
                if let room = session.room, let sharing = room.locationSharing {
                    GMSharingControl(session: session, room: room, sharing: sharing)
                }
                Button(sharingWindow != nil || session.room?.liveLocationJoined == true ? "停止我的共享并返回" : "返回主持台",
                       action: leaveMap).keyboardShortcut(.cancelAction)
                    .disabled(session.busy)
            }.padding()
            Divider()
            RoomScroll(width: 780) {
                SessionFeedback(session: session)
                if let room = session.room, let sharing = room.locationSharing, room.status == .active {
                    mapControls(room, sharing)
                    RoomLocationContent(room: room, showPenalties: false, receivedAt: session.receivedAt)
                } else {
                    Text("比赛未在进行，实时地图已关闭。").foregroundStyle(.secondary)
                }
            }
        }
        .frame(minWidth: 570, idealWidth: 740, minHeight: 460, idealHeight: 625)
        .interactiveDismissDisabled(session.busy || sharingWindow != nil || session.room?.liveLocationJoined == true)
        .onChange(of: session.room?.status) { status in
            if status != .active { dismiss() }
        }
        .onChange(of: session.room?.liveWindowId) { newWindow in
            if newWindow == nil || displayedRound != nil { dismiss() }
            displayedRound = newWindow
            sharingWindow = nil
            locationError = nil
        }
        .onAppear { displayedRound = session.room?.liveWindowId }
        .task(id: expiry) {
            guard let end = expiry else { return }
            do { try await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled && expiry == end { leaveMap() }
        }
        .task(id: sendingWindow) {
            if let window = sendingWindow { await sendLiveLocation(window) }
        }
    }

    @ViewBuilder
    private func mapControls(_ room: RoomSnapshot, _ sharing: LocationSettings) -> some View {
        if sharing.liveTracking == true, sharing.publicActive == true, let window = room.liveWindowId {
            if session.pendingGMExit == window {
                Label("已停止上报，等待服务器确认撤回。", systemImage: "location.slash")
                Button("重试撤回") { Task { await session.retryGMExit() } }
            } else if room.liveLocationJoined == true {
                if sharingWindow == window {
                    Label("正在公开我的位置", systemImage: "location.fill")
                } else {
                    Label("本轮已授权，本机尚未上报。", systemImage: "location")
                    Button("在本机恢复上报") { sharingWindow = window }
                        .disabled(session.busy)
                }
                Button("只停止我的共享", role: .destructive) { stopSending(window) }
            } else {
                Button("公开我的位置", systemImage: "location") {
                    Task {
                        if await changeConsent(true, window: window), session.room?.liveWindowId == window,
                           session.pendingGMExit == nil { sharingWindow = window }
                    }
                }.disabled(session.busy)
            }
            Text(sharing.audienceRule == "reciprocal" ? "开启后约每 5 秒更新，参与者可见。退出地图即停止共享。" :
                    "开启后约每 5 秒更新，全场可见。退出地图即停止共享。")
                .font(.callout).foregroundStyle(.secondary)
        } else if sharing.liveTracking != true, sharing.enabled {
            Button("共享一次当前位置", systemImage: "location.circle") {
                Task {
                    locating = true
                    defer { locating = false }
                    locationError = nil
                    do { try await session.sendLocation(sampler.sample(), mode: "once") }
                    catch { locationError = error.localizedDescription }
                }
            }.disabled(locating || session.busy)
        } else {
            Label("本轮尚未开启，私下回传仅主持人可见。", systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
        }
        if let locationError { Text(locationError).foregroundStyle(.orange) }
    }

    private func changeConsent(_ enabled: Bool, window: String) async -> Bool {
        await session.action("/v2/location/consent", ["scope": "liveJoin", "enabled": enabled, "windowId": window])
    }

    @State private var displayedRound: String?

    private var expiry: Date? { session.room?.liveMapExpiry(receivedAt: session.receivedAt) }

    private func stopSending(_ window: String) {
        sharingWindow = nil
        locationError = nil
        session.requestGMExit(window: window)
    }

    private func leaveMap() {
        let window = sharingWindow ?? session.room?.liveWindowId
        let shouldWithdraw = sharingWindow != nil || session.room?.liveLocationJoined == true
        if shouldWithdraw, let window { stopSending(window) }
        dismiss()
    }

    private func sendLiveLocation(_ window: String) async {
        let clock = ContinuousClock()
        while !Task.isCancelled, sendingWindow == window {
            let next = clock.now + .seconds(5)
            do {
                guard let expiry = session.room?.liveMapExpiry(receivedAt: session.receivedAt), expiry > .now else {
                    locationError = "正在等待房间同步，已暂停发送。"
                    try await clock.sleep(until: next)
                    continue
                }
                let position = try await sampler.sample()
                guard !Task.isCancelled, sendingWindow == window else { return }
                guard let currentExpiry = session.room?.liveMapExpiry(receivedAt: session.receivedAt), currentExpiry > .now else {
                    continue
                }
                try await session.submitLocation(position, mode: "live")
                locationError = nil
            } catch {
                if !Task.isCancelled { locationError = error.localizedDescription }
            }
            do { try await clock.sleep(until: next) }
            catch { return }
        }
    }
}

struct GMHistoryPanel: View {
    let room: RoomSnapshot
    @ObservedObject var session: GameSession
    @State private var showing = false

    var body: some View {
        Panel {
            SectionTitle("按轮回看")
            Text("仅主持人可看。每轮仅保留另行同意回看的玩家最后一个公开点，赛后 24 小时删除。")
                .font(.callout).foregroundStyle(.secondary)
            let expiry = room.locationBoundary(at: room.historyExpiresAt, receivedAt: session.receivedAt) ?? session.receivedAt.addingTimeInterval(86400)
            let now = Date.now
            TimelineView(.explicit(expiry > now ? [now, expiry] : [now])) { tick in
                if tick.date >= expiry {
                    Text("回看已过期。").foregroundStyle(.secondary)
                } else if let count = room.locationHistoryCount, count > 0 {
                    VStack(alignment: .leading, spacing: 12) {
                        Button(showing ? "收起历史" : "查看历史 · \(count) 轮", systemImage: "clock.arrow.circlepath") {
                            showing.toggle()
                        }
                        if showing {
                            GMHistoryContent(session: session, count: count)
                        }
                    }
                } else {
                    Text("暂无可回看的位置。").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct GMHistoryContent: View {
    @ObservedObject var session: GameSession
    let count: Int
    @State private var selection: String?
    @State private var reply: LocationHistoryReply?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("重试") { attempt += 1 }
            } else if let rounds = reply?.locationHistory {
                if let latest = rounds.last {
                    let current = rounds.first { $0.id == selection } ?? latest
                    Picker("共享轮次", selection: Binding(get: { current.id }, set: { selection = $0 })) {
                        ForEach(rounds.indices.reversed(), id: \.self) { index in
                            let round = rounds[index]
                            Text("第 \(index + 1) 轮 · \(time(round.startedAt)) – \(time(round.endedAt)) · \(round.positions.count) 人")
                                .tag(round.id)
                        }
                    }
                    GMHistoryMap(round: current, players: session.room?.players ?? []).id(current.id)
                } else {
                    Text("暂无可回看的位置。").foregroundStyle(.secondary)
                }
            } else {
                ProgressView("正在读取共享历史…")
            }
        }
        .task(id: "\(count)/\(attempt)/\(session.room?.historyExpiresAt ?? "")") {
            reply = nil
            error = nil
            do {
                let response = try await session.locationHistory()
                try Task.checkCancellation()
                if let value = response.historyExpiresAt ?? session.room?.historyExpiresAt {
                    guard let expiry = session.room?.locationBoundary(at: value, receivedAt: session.receivedAt),
                          expiry > .now else {
                        error = "回看已过期。"
                        return
                    }
                    reply = response
                    try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                    try Task.checkCancellation()
                    reply = nil
                    error = "回看已过期。"
                } else {
                    reply = response
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onDisappear { reply = nil }
    }

    private func time(_ timestamp: String) -> String {
        RoomSnapshot.date(timestamp)?.formatted(date: .omitted, time: .standard) ?? "—"
    }
}

private struct GMHistoryMap: View {
    let round: LocationHistoryRound
    let players: [Player]
    @State private var focusedID: String?

    var body: some View {
        if round.positions.isEmpty {
            Text("本轮没有获准保留的公开点。").foregroundStyle(.secondary)
        } else {
            LocationMap(positions: round.positions, players: players, focus: round.positions.first { $0.id == focusedID })
                .frame(height: 330).clipShape(RoundedRectangle(cornerRadius: 12))
            ForEach(round.positions) { point in
                HStack {
                    Button(point.nickname) { focusedID = point.id }.buttonStyle(.borderless)
                    Spacer()
                    if let stamp = RoomSnapshot.date(point.updatedAt) {
                        Text(stamp, format: .dateTime.hour().minute().second())
                    }
                    Text("精度约 \(Int(point.accuracy)) 米")
                }.monospacedDigit()
            }
        }
    }
}
#endif
