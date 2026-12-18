#if os(macOS)
import Foundation

/// V1 is also used by the portal. V2 contains portable game content only.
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
        var prompt: String?
        var estimatedMinutes: Int?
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
    var cards: [KitCard]?
    var tasks: [KitTask]?
    var events: [KitEvent]?

    func hasValidSchedule(for minutes: Int) -> Bool {
        guard (events ?? []).allSatisfy({ $0.minute > 0 && $0.minute < minutes }) else { return false }
        guard locationMode == .timetable else { return true }
        guard let scheduleMinutes, !scheduleMinutes.isEmpty else { return false }
        return scheduleMinutes.allSatisfy { $0 > 0 && $0 < minutes }
    }

    static let maxBytes = 1024 * 1024
    static let catalog: [Entry] = load("catalog")
    static let builtIns: [OpeningPreset] = load("presets") + [.relay]
    static let allowedIDs = Set((1...52).map { String(format: "t%02d", $0) })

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
        guard data.count <= maxBytes else { throw PresetError("活动预设不能超过 1 MB。") }
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              validKeys(document),
              let preset = try? JSONDecoder().decode(Self.self, from: data) else {
            throw PresetError("预设格式有误或包含不支持的字段。请选择鬼抓人导出的 JSON。")
        }
        if preset.version == 1 && data.count > 16 * 1024 { throw PresetError("第 1 版预设不能超过 16 KB。") }
        return try preset.validated()
    }

    func validated() throws -> Self {
        guard version == 1 || version == 2 else { throw PresetError("暂不支持这个版本的组局预设。") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, name.unicodeScalars.count <= 60,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw PresetError("名称需为 1 至 60 个字。")
        }
        guard (1...720).contains(durationMinutes), (1...49).contains(ghostCount) else {
            throw PresetError("时长需为 1 至 720 分钟，鬼队需有 1 至 49 人。")
        }
        if version == 2 {
            try validateActivity()
        } else if cards != nil || tasks != nil || events != nil || taskIds.count > 52 ||
                    Set(taskIds).count != taskIds.count || !Self.allowedIDs.isSuperset(of: taskIds) {
            throw PresetError("开场任务有重复或未知编号。")
        }
        if let audienceRule, !["all", "reciprocal"].contains(audienceRule) {
            throw PresetError("请选择全场可看或参与者互见。")
        }
        guard hasValidSchedule(for: durationMinutes) else {
            throw PresetError("请核对比赛时长。所有预告与共享时刻须在开赛后、结束前。")
        }
        var copy = self
        copy.scheduleMinutes = locationMode == .timetable ? scheduleMinutes.map { Set($0).sorted() } : nil
        copy.name = trimmed
        return copy
    }

    func updating(name: String, minutes: Int, ghosts: Int) -> Self {
        var copy = self
        copy.name = name
        copy.durationMinutes = minutes
        copy.ghostCount = ghosts
        return copy
    }

    func makePayload() throws -> [String: Any] {
        guard var fields = try JSONSerialization.jsonObject(with: encoded()) as? [String: Any] else {
            throw PresetError("未能生成建房数据。")
        }
        for key in ["name", "durationMinutes", "ghostCount"] { fields.removeValue(forKey: key) }
        return fields
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let candidate = try validated()
        let data = try encoder.encode(candidate)
        if data.count <= (version == 1 ? 16 * 1024 : Self.maxBytes) { return data }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let compact = try encoder.encode(candidate)
        guard compact.count <= (version == 1 ? 16 * 1024 : Self.maxBytes) else {
            throw PresetError("预设文件过大，请减少题面、提示或事件内容。")
        }
        return compact
    }
}

struct PresetError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
#endif
