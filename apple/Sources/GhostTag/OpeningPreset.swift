#if os(macOS)
import Foundation

/// Public configuration exchanged with the portal. Never encode a room snapshot.
struct OpeningPreset: Codable, Equatable {
    enum LocationMode: String, Codable, CaseIterable {
        case manual, automatic, timetable, off
        var title: String {
            switch self {
            case .manual: "主持人手动发起"
            case .automatic: "开赛时自动发起"
            case .timetable: "按时刻表发起"
            case .off: "关闭位置共享"
            }
        }
    }

    struct Entry: Decodable, Identifiable {
        let id: String
        let title: String
        let category: String
        let points: Int
    }

    let version: Int
    var name: String
    var durationMinutes: Int
    var ghostCount: Int
    var locationMode: LocationMode
    var taskIds: [String]
    var scheduleMinutes: [Int]?
    var audienceRule: String?
    var retainLastPoint: Bool?

    func hasValidSchedule(for minutes: Int) -> Bool {
        guard locationMode == .timetable else { return true }
        guard let scheduleMinutes, !scheduleMinutes.isEmpty else { return false }
        return scheduleMinutes.allSatisfy { $0 > 0 && $0 < minutes }
    }

    static let maxBytes = 16 * 1024
    static let catalog: [Entry] = load("catalog")
    static let builtIns: [OpeningPreset] = load("presets")
    private static let allowedIDs = Set((1...52).map { String(format: "t%02d", $0) })

    private static func load<T: Decodable>(_ name: String) -> [T] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let result = try? JSONDecoder().decode([T].self, from: data) else { return [] }
        return result
    }

    static func read(from url: URL) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw PresetError("请选择一个 JSON 文件。")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try decode(handle.read(upToCount: maxBytes + 1) ?? Data())
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw PresetError("预设文件不能超过 16 KB。") }
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(document.keys).isSubset(of: ["version", "name", "durationMinutes", "ghostCount", "locationMode",
                                              "taskIds", "scheduleMinutes", "audienceRule", "retainLastPoint"]),
              let preset = try? JSONDecoder().decode(Self.self, from: data) else {
            throw PresetError("预设格式有误，请选择鬼抓人导出的 JSON。")
        }
        return try preset.validated()
    }

    func validated() throws -> Self {
        guard version == 1 else { throw PresetError("暂不支持这个版本的组局预设。") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, name.unicodeScalars.count <= 60,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw PresetError("名称需为 1 至 60 个字。")
        }
        guard (1...720).contains(durationMinutes), (1...49).contains(ghostCount) else {
            throw PresetError("时长需为 1 至 720 分钟，鬼队需有 1 至 49 人。")
        }
        guard taskIds.count <= 52, Set(taskIds).count == taskIds.count, Self.allowedIDs.isSuperset(of: taskIds) else {
            throw PresetError("开场任务有重复或未知编号。")
        }
        if let audienceRule, !["all", "reciprocal"].contains(audienceRule) {
            throw PresetError("请选择全场可看或参与者互见。")
        }
        guard hasValidSchedule(for: durationMinutes) else {
            throw PresetError("至少设置一个开赛后、比赛结束前的共享时刻。")
        }
        var copy = self
        copy.scheduleMinutes = locationMode == .timetable ? scheduleMinutes.map { Set($0).sorted() } : nil
        copy.name = trimmed
        return copy
    }

    var payload: [String: Any] {
        var fields: [String: Any] = ["version": version, "locationMode": locationMode.rawValue, "taskIds": taskIds]
        if locationMode == .timetable { fields["scheduleMinutes"] = Set(scheduleMinutes ?? []).sorted() }
        if let audienceRule { fields["audienceRule"] = audienceRule }
        if let retainLastPoint { fields["retainLastPoint"] = retainLastPoint }
        return fields
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(validated())
    }
}

private struct PresetError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
#endif
