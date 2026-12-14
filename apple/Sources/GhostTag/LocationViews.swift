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

struct RoomLocationContent: View {
    let room: RoomSnapshot
    @StateObject private var localSampler = RoomLocationSampler()
    @State private var localPosition: SharedPosition?
    @State private var locationError: String?
    @State private var locating = false
    @State private var filter = ""
    @State private var focus: SharedPosition?

    var body: some View {
        if room.locationSharing?.enabled == true || (room.locationSharing?.liveTracking == true &&
            [.active, .paused].contains(room.status) && (room.viewer.role == .gm || room.liveAutoConsent == true)) {
            let received = room.positions ?? []
            let own = localPosition.flatMap { local in
                received.contains { $0.id == local.id } ? nil : local
            }
            let positions = (received + (own.map { [$0] } ?? [])).filter { position in
                filter.isEmpty || role(for: position)?.rawValue == filter
            }
            Panel {
                SectionTitle(room.viewer.role == .gm ? "已收到的位置" : room.locationSharing?.publicActive == true ? "全场共享位置" : room.locationSharing?.publicationMode == nil ? "我方共享位置" : "我的共享位置")
                HStack {
                    Picker("地图筛选", selection: $filter) {
                        Text("全部").tag("")
                        Text("人类").tag("human")
                        Text("鬼").tag("ghost")
                        Text("主持人").tag("gm")
                    }.pickerStyle(.segmented)
                    Button("定位我", systemImage: "location") { Task { await locateLocally() } }
                        .disabled(locating)
                }
                if let locationError { Text(locationError).font(.callout).foregroundStyle(.secondary) }
                LocationMap(positions: positions, players: room.players, focus: focus)
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                if positions.isEmpty { Text("暂无新位置。").foregroundStyle(.secondary) }
                else {
                    ForEach(positions.sorted { $0.nickname < $1.nickname }) { position in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Button("\(position.nickname) · \(role(for: position)?.label ?? "玩家")") { focus = position }
                                    .buttonStyle(.borderless)
                                Spacer()
                                CoordinateLink(name: "外部地图", latitude: position.latitude, longitude: position.longitude)
                            }
                            if let time = RoomSnapshot.date(position.updatedAt) {
                                let age = max(0, Int(Date.now.timeIntervalSince(time)))
                                HStack {
                                    Text(age < 10 ? "刚更新" : "\(age) 秒前更新")
                                    Text("约 \(Int(position.accuracy)) 米精度")
                                    if position.mode == "local" { Text("仅本机") }
                                    else if room.viewer.role == .gm {
                                        Text(position.mode == "live" && room.locationSharing?.publicActive == true ? "全房可见" : "主持台记录")
                                    }
                                }.font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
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
                        Text("结束于 \(end.formatted(date: .abbreviated, time: .shortened))").font(.callout).foregroundStyle(.secondary)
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

private struct LocationMap: View {
    let positions: [SharedPosition]
    let players: [Player]
    let focus: SharedPosition?
    @State private var region: MKCoordinateRegion

    init(positions: [SharedPosition], players: [Player], focus: SharedPosition?) {
        self.positions = positions
        self.players = players
        self.focus = focus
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
        .accessibilityLabel("共享位置地图")
        .onChange(of: positions.isEmpty) { _ in
            if !positions.isEmpty { region = Self.fittedRegion(positions) }
        }
        .onChange(of: focus?.updatedAt) { _ in
            if let focus { region.center = displayCoordinate(for: focus) }
        }
        .onChange(of: focus?.id) { _ in
            if let focus { region.center = displayCoordinate(for: focus) }
        }
        .overlay(alignment: .topTrailing) {
            Button("查看全部玩家", systemImage: "scope") { region = Self.fittedRegion(positions) }
                .buttonStyle(.borderedProminent).padding(8)
        }
    }

    private func marker(for point: SharedPosition) -> some View {
        let role = point.id == "gm" ? GameRole.gm : players.first { $0.id == point.id }?.role
        let color: Color = role == .human ? .green : role == .ghost ? .purple : .blue
        return VStack(spacing: 2) {
            Image(systemName: "mappin.circle.fill").font(.title2).foregroundStyle(color)
            Text("\(role?.label ?? "玩家") · \(point.nickname)")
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
