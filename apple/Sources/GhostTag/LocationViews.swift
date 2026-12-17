import CoreLocation
import MapKit
import SwiftUI

@MainActor
final class RoomLocationSampler: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocation, Error>?
    private var pendingID: UUID?
    private var backgroundEnabled = false
    private var latest: CLLocation?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    func sample() async throws -> CLLocation {
        if backgroundEnabled, let latest, abs(latest.timestamp.timeIntervalSinceNow) < 4 { return latest }
        guard continuation == nil else { throw ClientError.message("正在获取当前位置。") }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                pendingID = id
                switch manager.authorizationStatus {
                case .notDetermined: manager.requestWhenInUseAuthorization()
                case .authorizedAlways, .authorizedWhenInUse: startSampling()
                default: finish(.failure(ClientError.message("请在系统设置中允许鬼抓人在使用期间获取位置。")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, pendingID == id else { return }
                finish(.failure(CancellationError()))
            }
        }
    }

    func setBackgroundUpdates(_ enabled: Bool, highAccuracy: Bool) {
        #if os(iOS)
        let wasEnabled = backgroundEnabled
        backgroundEnabled = enabled
        manager.desiredAccuracy = highAccuracy ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyHundredMeters
        manager.distanceFilter = highAccuracy ? kCLDistanceFilterNone : 25
        manager.pausesLocationUpdatesAutomatically = !highAccuracy
        if enabled {
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
                manager.startUpdatingLocation()
            }
        } else if wasEnabled {
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = false
            latest = nil
            if continuation != nil { startSampling() }
        }
        #endif
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard continuation != nil || backgroundEnabled else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: startSampling()
        case .denied, .restricted:
            finish(.failure(ClientError.message("位置权限不可用，请在系统设置中检查。")))
        default: break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let position = locations.last, position.horizontalAccuracy >= 0,
           abs(position.timestamp.timeIntervalSinceNow) < 20 {
            latest = position
            finish(.success(position))
        } else {
            finish(.failure(ClientError.message("当前定位不可用，请重试。")))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<CLLocation, Error>) {
        let pending = continuation
        continuation = nil
        pendingID = nil
        pending?.resume(with: result)
    }

    private func startSampling() {
        if backgroundEnabled { manager.startUpdatingLocation() }
        else { manager.requestLocation() }
    }
}

extension RoomSnapshot {
    // Rebase server deadlines on receipt so a wrong device clock doesn't move a round.
    func locationBoundary(at timestamp: String?, receivedAt: Date) -> Date? {
        guard let date = timestamp.flatMap(Self.date), let serverDate = Self.date(serverNow) else { return nil }
        return receivedAt.addingTimeInterval(date.timeIntervalSince(serverDate))
    }

    func liveMapExpiry(receivedAt: Date) -> Date? {
        guard status == .active, viewer.active, let settings = locationSharing, settings.liveTracking == true,
              settings.sharingDisabled != true, settings.enabled, settings.publicActive == true else { return nil }
        let gameEnd = locationBoundary(at: deadline, receivedAt: receivedAt)
        let windowEnd = locationBoundary(at: settings.endsAt, receivedAt: receivedAt)
        // Never keep showing an offline live map longer than a live point can remain valid.
        return min(gameEnd ?? .distantFuture, windowEnd ?? .distantFuture, receivedAt.addingTimeInterval(20))
    }

    var canDisplaySharedPlayers: Bool {
        if viewer.role == .gm { return true }
        if let canViewLive { return canViewLive }
        return locationSharing?.audienceRule != "reciprocal"
    }

    func visibleMapPositions(at now: Date, timestamps: [String: Date]) -> [SharedPosition] {
        guard locationSharing?.sharingDisabled != true else { return [] }
        let needsOwnPoint = viewer.role != .gm && locationSharing?.audienceRule == "reciprocal" && skipShareActive != true
        let ownIsFresh = positions?.contains { point in
            guard point.id == viewer.id, point.mode == "live", let updated = timestamps[point.id] else { return false }
            return now.timeIntervalSince(updated) < 20
        } == true
        let maySeeOthers = canDisplaySharedPlayers && (!needsOwnPoint || ownIsFresh)
        return (positions ?? []).filter { point in
            if point.id != viewer.id && viewer.role != .gm && (!maySeeOthers || point.mode == "background") { return false }
            guard point.mode == "live" || point.mode == "background" else { return true }
            guard let updated = timestamps[point.id] else { return false }
            return now.timeIntervalSince(updated) < (point.mode == "live" ? 20 : 90)
        }
    }

    func liveMapIdentity(receivedAt: Date, now: Date = .now) -> String? {
        guard let expiry = liveMapExpiry(receivedAt: receivedAt), expiry > now,
              liveLocationJoined == true || canDisplaySharedPlayers else { return nil }
        return "\(code)/\(viewer.id)/\(liveWindowId ?? "legacy")/\(liveLocationJoined == true)"
    }
}

struct LiveLocationStatus: View {
    let room: RoomSnapshot
    let sharing: LocationSettings
    let receivedAt: Date
    let expired: Bool

    var body: some View {
        Label(title, systemImage: icon)
            .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
        if sharing.enabled, room.canConfigure {
            if !expired, let countdown {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let elapsed = room.playerClockElapsed(at: tick.date, receivedAt: receivedAt)
                    let seconds = max(0, Int(ceil(countdown.seconds - elapsed)))
                    if seconds == 0 {
                        Text("正在同步共享状态…").foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(countdown.label).font(.subheadline).foregroundStyle(.secondary)
                            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                                .font(.largeTitle.weight(.semibold)).monospacedDigit()
                                .accessibilityLabel("\(seconds / 60) 分 \(seconds % 60) 秒")
                        }
                    }
                }
            }
            if let plan {
                if sharing.publicationMode == "timetable", (sharing.scheduleMinutes?.count ?? 0) > 10, sharing.publicActive != true {
                    DisclosureGroup("查看完整时刻表") { Text(plan).font(.callout).foregroundStyle(.secondary) }
                } else { Text(plan).font(.callout).foregroundStyle(.secondary) }
            }
            Label(sharing.audienceRule == "reciprocal" ? "参与者互见" : "全场可看", systemImage: "eye")
                .font(.subheadline.weight(.medium))
        }
    }

    private var title: String {
        switch room.status {
        case .ended, .settling: "位置共享已结束"
        case .paused: "比赛已暂停"
        case .waiting: "等待开赛"
        case .active:
            if !sharing.enabled { "公开共享未开启" }
            else if expired { "等待同步共享状态" }
            else if sharing.publicActive == true { "位置共享进行中" }
            else if countdown != nil { "等待下一场共享" }
            else if sharing.publicationMode == "timetable" || sharing.endsAt != nil { "暂无后续场次" }
            else { "等待主持人开启" }
        }
    }

    private var icon: String {
        if room.status == .paused { return "pause.circle" }
        if room.status == .active && sharing.publicActive == true && !expired { return "location.fill" }
        return room.canConfigure ? "clock" : "checkmark.circle"
    }

    private var countdown: (label: String, seconds: TimeInterval)? {
        if sharing.publicActive != true, let seconds = sharing.nextInSeconds {
            return ("距下一场共享", TimeInterval(seconds))
        }
        guard room.status == .active else { return nil }
        let active = sharing.publicActive == true
        guard let date = room.locationBoundary(at: active ? sharing.endsAt : sharing.startsAt, receivedAt: receivedAt),
              date > receivedAt else { return nil }
        return (active ? "距本轮结束" : "距下一场共享", date.timeIntervalSince(receivedAt))
    }

    private var plan: String? {
        switch sharing.publicationMode {
        case "rounds": "每 \(sharing.intervalMinutes) 分钟共享 1 分钟"
        case "timetable" where sharing.publicActive == true: "本轮由主持人结束"
        case "timetable":
            if let minutes = sharing.scheduleMinutes, !minutes.isEmpty {
                "比赛第 \(minutes.map(String.init).joined(separator: "、")) 分钟开启"
            } else { nil }
        case "manual" where sharing.publicActive == true: "本轮由主持人结束"
        case "automatic" where sharing.startsAt == nil && sharing.endsAt == nil: "比赛期间自动开启"
        default: nil
        }
    }
}

struct RoomLocationContent: View {
    let room: RoomSnapshot
    var showMap = true
    var showPenalties = true
    var receivedAt: Date?
    var localOnly = false
    @StateObject private var localSampler = RoomLocationSampler()
    @State private var localPosition: SharedPosition?
    @State private var locationError: String?
    @State private var locating = false
    @State private var filter = ""
    @State private var focus: SharedPosition?

    var body: some View {
        if showMap, localOnly || canShowSharedMap {
            let timestamps = (localOnly ? [] : room.positions ?? []).reduce(into: [String: Date]()) { result, point in
                result[point.id] = RoomSnapshot.date(point.updatedAt)
            }
            let serverDate = RoomSnapshot.date(room.serverNow)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let elapsed = receivedAt.map { max(0, timeline.date.timeIntervalSince($0)) } ?? 0
                let now = serverDate?.addingTimeInterval(elapsed) ?? timeline.date
                mapPanel(at: timeline.date, serverNow: now, timestamps: timestamps)
            }
        }
        if showPenalties { penalties }
    }

    private var canShowSharedMap: Bool {
        guard let sharing = room.locationSharing, sharing.sharingDisabled != true else { return false }
        return sharing.enabled || (sharing.liveTracking == true && [.active, .paused].contains(room.status)
            && (room.viewer.role == .gm || room.liveAutoConsent == true))
    }

    private func mapPanel(at date: Date, serverNow now: Date, timestamps: [String: Date]) -> some View {
        let received = localOnly ? [] : room.visibleMapPositions(at: now, timestamps: timestamps)
        let own = localPosition.flatMap { local -> SharedPosition? in
            guard local.id == room.viewer.id else { return nil }
            if !localOnly {
                guard let stamp = RoomSnapshot.date(local.updatedAt), date.timeIntervalSince(stamp) < 20,
                      !received.contains(where: { $0.id == local.id }) else { return nil }
            }
            return local
        }
        let positions = (received + (own.map { [$0] } ?? [])).filter { position in
            filter.isEmpty || role(for: position)?.rawValue == filter
        }
        return Panel {
            HStack {
                SectionTitle(mapTitle)
                Spacer()
                Button("定位我", systemImage: "location") { Task { await locateLocally() } }
                    .disabled(locating).frame(minHeight: 44)
            }
            if !localOnly {
                Picker("地图筛选", selection: $filter) {
                    Text("全部").tag("")
                    Text("人类").tag("human")
                    Text("鬼").tag("ghost")
                    Text("主持人").tag("gm")
                }.pickerStyle(.segmented)
            }
            if let locationError { Text(locationError).font(.callout).foregroundStyle(.secondary) }
            LocationMap(positions: positions, players: localOnly ? [] : room.players, viewerID: room.viewer.id,
                        focus: focus, localOnly: localOnly)
                .frame(height: room.viewer.role == .gm ? 260 : 340)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            if positions.isEmpty { Text("暂无新位置。可用「定位我」查看本机位置。").foregroundStyle(.secondary) }
            else {
                ForEach(positions.sorted { $0.nickname < $1.nickname }) { position in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Button("\(position.id == room.viewer.id ? "我" : position.nickname) · \(role(for: position)?.label ?? "玩家")") { focus = position }
                                .buttonStyle(.borderless)
                            Spacer()
                            if !localOnly { CoordinateLink(name: "外部地图", latitude: position.latitude, longitude: position.longitude) }
                        }
                        if let time = position.mode == "local" ? RoomSnapshot.date(position.updatedAt) : timestamps[position.id] {
                            let age = max(0, Int((position.mode == "local" ? date : now).timeIntervalSince(time)))
                            HStack {
                                Text(age < 10 ? "刚更新" : "\(age) 秒前更新")
                                Text("约 \(Int(position.accuracy)) 米精度")
                                if position.mode == "local" { Text("仅本机") }
                                else if position.mode == "background" {
                                    Text(room.viewer.role == .gm ? "私下回传" : "仅主持人可见")
                                } else if room.viewer.role == .gm, position.mode == "live" {
                                    Text(room.locationSharing?.audienceRule == "reciprocal" ? "参与者互见" : "全场可看")
                                }
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var mapTitle: String {
        if localOnly { return "我的位置" }
        if room.viewer.role == .gm { return "已收到的位置" }
        if room.locationSharing?.publicActive == true { return "本轮位置" }
        return room.locationSharing?.publicationMode == nil ? "我方共享位置" : "我的共享位置"
    }

    @ViewBuilder
    private var penalties: some View {
        if let penalties = room.penalties, !penalties.isEmpty {
            SectionTitle("区域处罚")
            ForEach(penalties) { rule in
                Panel {
                    HStack {
                        Text(room.taskTitle(rule.taskId)).font(.headline)
                        Spacer()
                        StatusPill(text: rule.statusLabel)
                    }
                    if room.viewer.role == .gm { Text(room.playerName(rule.playerId)) }
                    Text("半径 \(rule.radiusMeters) 米 · 越界后\(rule.effect.label)")
                    if let end = RoomSnapshot.date(rule.endsAt) {
                        if rule.status == "active", let pause = room.playerPauseReference {
                            let seconds = max(0, Int(ceil(end.timeIntervalSince(pause))))
                            Text("暂停中 · 剩 \(seconds / 60) 分 \(seconds % 60) 秒").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("结束于 \(end.formatted(date: .abbreviated, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    CoordinateLink(name: "打开区域中心", latitude: rule.latitude, longitude: rule.longitude)
                }
            }
        }
    }

    private func role(for position: SharedPosition) -> GameRole? {
        position.id == "gm" ? .gm : room.players.first { $0.id == position.id }?.role
    }

    private func locateLocally() async {
        locating = true
        defer { locating = false }
        do {
            let sample = try await localSampler.sample()
            let position = SharedPosition(playerId: room.viewer.id, nickname: "我的位置",
                latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude,
                accuracy: sample.horizontalAccuracy, updatedAt: ISO8601DateFormatter().string(from: sample.timestamp), mode: "local")
            localPosition = position
            locationError = nil
            filter = ""
            focus = position
        } catch {
            locationError = error.localizedDescription
        }
    }
}

struct LocationMap: View {
    let positions: [SharedPosition]
    let players: [Player]
    let viewerID: String
    let focus: SharedPosition?
    let localOnly: Bool
    @State private var region: MKCoordinateRegion

    init(positions: [SharedPosition], players: [Player], viewerID: String = "", focus: SharedPosition?, localOnly: Bool = false) {
        self.positions = positions
        self.players = players
        self.viewerID = viewerID
        self.focus = focus
        self.localOnly = localOnly
        _region = State(initialValue: Self.fittedRegion(positions))
    }

    private static func fittedRegion(_ positions: [SharedPosition]) -> MKCoordinateRegion {
        if positions.isEmpty {
            return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 35, longitude: 105),
                                      span: MKCoordinateSpan(latitudeDelta: 28, longitudeDelta: 38))
        }
        let coordinates = positions.map { chinaDisplayCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        let latitudes = coordinates.map(\.latitude)
        let longitudes = coordinates.map(\.longitude)
        let lowLatitude = latitudes.min() ?? 0
        let highLatitude = latitudes.max() ?? 0
        let lowLongitude = longitudes.min() ?? 0
        let highLongitude = longitudes.max() ?? 0
        let center = CLLocationCoordinate2D(latitude: (highLatitude + lowLatitude) / 2, longitude: (highLongitude + lowLongitude) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max(0.006, (highLatitude - lowLatitude) * 1.25),
                                   longitudeDelta: max(0.006, (highLongitude - lowLongitude) * 1.25))
        return MKCoordinateRegion(center: center, span: span)
    }

    var body: some View {
        Map(coordinateRegion: $region, annotationItems: positions) { point in
            MapAnnotation(coordinate: displayCoordinate(for: point)) {
                marker(for: point)
            }
        }
        .accessibilityLabel(localOnly ? "仅本机地图" : "共享位置地图")
        .onChange(of: Set(positions.map(\.id))) { ids in
            if !ids.isEmpty && (focus == nil || !ids.contains(focus?.id ?? "")) {
                region = Self.fittedRegion(positions)
            }
        }
        .onChange(of: focus?.updatedAt) { _ in
            if let focus { region.center = displayCoordinate(for: focus) }
        }
        .onChange(of: focus?.id) { _ in
            if let focus { region.center = displayCoordinate(for: focus) }
        }
        .overlay(alignment: .topTrailing) {
            Button(localOnly ? "查看我的位置" : "查看全部玩家", systemImage: "scope") { region = Self.fittedRegion(positions) }
                .labelStyle(.iconOnly).controlSize(.large)
                .buttonStyle(.borderedProminent).padding(8)
        }
    }

    private func marker(for point: SharedPosition) -> some View {
        let role = point.id == "gm" ? GameRole.gm : players.first { $0.id == point.id }?.role
        let own = point.id == viewerID
        let color: Color = own ? .blue : role == .human ? .green : role == .ghost ? .purple : .orange
        return VStack(spacing: 2) {
            Image(systemName: own ? "location.circle.fill" : "mappin.circle.fill").font(.title2).foregroundStyle(color)
            Text(own ? "我" : "\(role?.label ?? "玩家") · \(point.nickname)")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.regularMaterial, in: Capsule())
        }
    }

    private func displayCoordinate(for point: SharedPosition) -> CLLocationCoordinate2D {
        let coordinate = chinaDisplayCoordinate(latitude: point.latitude, longitude: point.longitude)
        return CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}
