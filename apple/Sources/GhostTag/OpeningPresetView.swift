#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

struct OpeningPresetView: View {
    @Binding var preset: OpeningPreset?
    @Binding var name: String
    @Binding var minutes: Int
    @Binding var ghosts: Int
    @State private var importing = false
    @State private var editTasks = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu("组局预设", systemImage: "square.stack.3d.up") {
                    ForEach(OpeningPreset.builtIns, id: \.name) { kit in
                        Button("\(kit.name) · \(kit.durationMinutes) 分钟 · \(kit.taskIds.count) 张") { apply(kit) }
                    }
                    Divider()
                    Button("自选开场任务…") {
                        startPreset()
                        editTasks = true
                    }
                }.fixedSize()
                Button("导入预设…", systemImage: "square.and.arrow.down") { importing = true }
                Spacer()
                if preset != nil {
                    Button("移除预设") { preset = nil; message = nil }
                } else if let link = URL(string: "https://insetext.com/ghost/#preset") {
                    Link("去网页选题", destination: link)
                }
            }
            if preset == nil {
                Button("设置位置共享与时刻表", systemImage: "location", action: startPreset)
            }
            if let kit = preset {
                Picker("位置共享", selection: Binding(
                    get: { preset?.locationMode ?? kit.locationMode },
                    set: { preset?.locationMode = $0 }
                )) {
                    ForEach(OpeningPreset.LocationMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if kit.locationMode == .timetable {
                    GMLocationSchedule(minutes: Binding(
                        get: { preset?.scheduleMinutes ?? [] },
                        set: { preset?.scheduleMinutes = $0 }
                    ), duration: minutes)
                }
                if kit.locationMode != .off {
                    GMLocationRules(audience: Binding(
                        get: { preset?.audienceRule ?? "all" },
                        set: { preset?.audienceRule = $0 }
                    ), retainLastPoint: Binding(
                        get: { preset?.retainLastPoint ?? false },
                        set: { preset?.retainLastPoint = $0 }
                    ), locked: false)
                }
                HStack {
                    Button("开场任务 · \(kit.taskIds.count) 张", systemImage: "checklist") { editTasks = true }
                    Spacer()
                    Button("另存为预设…") {
                        var snapshot = kit
                        snapshot.name = name
                        snapshot.durationMinutes = minutes
                        snapshot.ghostCount = ghosts
                        do { try savePreset(snapshot); message = nil }
                        catch { message = error.localizedDescription }
                    }
                }
                if !kit.taskIds.isEmpty {
                    Text(kit.taskIds.map { id in OpeningPreset.catalog.first { $0.id == id }?.title ?? id }
                        .joined(separator: " · ")).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                }
                Text("时刻表、观看规则和按轮回看需要新版服务端。").font(.caption).foregroundStyle(.secondary)
            }
            if let message { Text(message).foregroundStyle(.red).font(.callout) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { selection in
            do { apply(try OpeningPreset.read(from: selection.get())) }
            catch { message = error.localizedDescription }
        }
        .sheet(isPresented: $editTasks) {
            OpeningTaskSelection(selected: preset?.taskIds ?? []) { preset?.taskIds = $0 }
        }
    }

    private func startPreset() {
        if preset == nil {
            preset = OpeningPreset(version: 1, name: name, durationMinutes: minutes,
                                   ghostCount: ghosts, locationMode: .manual, taskIds: [])
        }
    }

    private func apply(_ candidate: OpeningPreset) {
        do {
            let kit = try candidate.validated()
            preset = kit
            name = kit.name
            minutes = kit.durationMinutes
            ghosts = kit.ghostCount
            message = nil
        } catch { message = error.localizedDescription }
    }
}

private struct OpeningTaskSelection: View {
    @Environment(\.dismiss) private var dismiss
    @State var selected: [String]
    var apply: ([String]) -> Void
    @State private var search = ""
    @State private var onlySelected = false

    private var entries: [OpeningPreset.Entry] {
        OpeningPreset.catalog.filter { task in
            (!onlySelected || selected.contains(task.id)) && (search.trimmed.isEmpty ||
             [task.id, task.title, task.category].contains { $0.localizedStandardContains(search.trimmed) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("开场任务").font(.title2.bold())
            HStack {
                TextField("搜索名称、类别或编号", text: $search).textFieldStyle(.roundedBorder)
                Toggle("只看已选", isOn: $onlySelected)
            }
            List(entries) { entry in
                Toggle(isOn: Binding(
                    get: { selected.contains(entry.id) },
                    set: { checked in
                        selected.removeAll { $0 == entry.id }
                        if checked { selected.append(entry.id) }
                    }
                )) {
                    HStack {
                        Text(entry.title)
                        Spacer()
                        Text(entry.category).foregroundStyle(.secondary)
                        Text("\(entry.points) 分").monospacedDigit()
                    }
                }
                .toggleStyle(.checkbox)
                .padding(.vertical, 3)
            }
            HStack {
                Text("已选 \(selected.count) 张")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") { apply(selected); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 480, height: 510)
    }
}

@MainActor
private func savePreset(_ preset: OpeningPreset) throws {
    let bytes = try preset.encoded()
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "GhostTag-" + preset.name.replacingOccurrences(of: "/", with: "-") + ".json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    try bytes.write(to: url, options: .atomic)
}

struct ExportOpeningPreset: View {
    let room: RoomSnapshot
    @State private var message: String?

    var body: some View {
        Button("导出组局预设…", systemImage: "square.and.arrow.up") {
            let sharing = room.locationSharing
            let automatic = sharing?.enabled == true && sharing?.publicationMode == "automatic" &&
                sharing?.startsAt == nil && sharing?.participantIds == nil
            // A timed or restricted audience must not become all players in the next game.
            let timetable = sharing?.enabled == true && sharing?.publicationMode == "timetable" && sharing?.participantIds == nil
            let mode: OpeningPreset.LocationMode = if sharing?.sharingDisabled == true { .off }
                else if timetable { .timetable }
                else if automatic { .automatic }
                else { .manual }
            let allowed = Set(OpeningPreset.catalog.map(\.id))
            let ids = room.tasks.filter { $0.published && $0.expired != true && allowed.contains($0.id) }.map(\.id)
            let template = OpeningPreset(version: 1, name: room.name, durationMinutes: room.durationMinutes,
                                         ghostCount: room.ghostCount, locationMode: mode, taskIds: ids,
                                         scheduleMinutes: timetable ? sharing?.scheduleMinutes : nil,
                                         audienceRule: sharing?.audienceRule, retainLastPoint: sharing?.retainLastPoint)
            do { try savePreset(template) }
            catch { message = error.localizedDescription }
        }
        .help("保存赛制、共享规则和内置任务编号，不含位置和名单。限时、分轮或指定名单的共享改为手动发起。")
        .alert("预设未保存", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("关闭") {}
        } message: { Text(message ?? "") }
    }
}
#endif
