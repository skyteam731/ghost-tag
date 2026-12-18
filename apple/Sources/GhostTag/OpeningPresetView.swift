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
    @State private var preview: ActivityPreview?
    @State private var scheduleChange: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu("组局预设", systemImage: "square.stack.3d.up") {
                    ForEach(OpeningPreset.builtIns, id: \.name) { kit in
                        Button("\(kit.name) · \(kit.durationMinutes) 分钟 · \(kit.taskIds.count) 张开场") {
                            preview = .init(kit: kit, purpose: .apply)
                        }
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
                    Button("移除预设") { preset = nil; message = nil; scheduleChange = nil }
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
                    set: { changeSharing($0, schedule: kit.scheduleMinutes ?? []) }
                )) {
                    ForEach(OpeningPreset.LocationMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if kit.locationMode == .timetable {
                    GMLocationSchedule(minutes: Binding(
                        get: { preset?.scheduleMinutes ?? [] },
                        set: { changeSharing(.timetable, schedule: $0) }
                    ), duration: minutes)
                }
                if let scheduleChange {
                    Label(scheduleChange, systemImage: "calendar.badge.exclamationmark").foregroundStyle(.secondary)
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
                        let snapshot = kit.updating(name: name, minutes: minutes, ghosts: ghosts)
                        do { preview = .init(kit: try snapshot.validated(), purpose: .save); message = nil }
                        catch { message = error.localizedDescription }
                    }
                }
                if !kit.taskIds.isEmpty {
                    let entries = kit.entries
                    Text(kit.taskIds.map { id in entries.first { $0.id == id }?.title ?? id }
                        .joined(separator: " · ")).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                }
                if kit.version == 2 {
                    Text("\(kit.timeline.count) 个计划事件 · \(kit.releaseMinutes.count) 张定时任务 · \(kit.cards?.count ?? 0) 张卡片")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !kit.hasValidSchedule(for: minutes) {
                    Label("计划时刻须早于比赛结束，请调整时长或共享时刻。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            if let message { Text(message).foregroundStyle(.red).font(.callout) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { selection in
            if case let .success(url) = selection {
                do { preview = .init(kit: try OpeningPreset.read(from: url), purpose: .apply) }
                catch { message = error.localizedDescription }
            }
        }
        .sheet(isPresented: $editTasks) {
            if let kit = preset {
                OpeningTaskSelection(selected: kit.taskIds, kit: kit) { preset?.taskIds = $0 }
            }
        }
        .sheet(item: $preview) { ActivityPreviewSheet(preview: $0, apply: apply) }
    }

    private func changeSharing(_ mode: OpeningPreset.LocationMode, schedule: [Int]) {
        let count = preset?.events?.count ?? 0
        preset?.changeSharing(mode, schedule: schedule)
        let removed = count - (preset?.events?.count ?? 0)
        scheduleChange = removed > 0 ? "已同步移除 \(removed) 条不再排期的共享预告。原文件未改变。" : nil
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
            scheduleChange = nil
        } catch { message = error.localizedDescription }
    }
}

private struct OpeningTaskSelection: View {
    @Environment(\.dismiss) private var dismiss
    @State var selected: [String]
    let kit: OpeningPreset
    var apply: ([String]) -> Void
    @State private var search = ""
    @State private var onlySelected = false

    private var entries: [OpeningPreset.Entry] {
        kit.entries.filter { task in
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
            let releases = kit.releaseMinutes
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
                        if let minute = releases[entry.id] { Text("第 \(minute) 分钟放题") }
                        else if let reward = kit.tasks?.first(where: { $0.ref == entry.id })?.rewardRef,
                                let card = kit.cards?.first(where: { $0.ref == reward }) { Text(card.title) }
                        else { Text("\(entry.points) 分").monospacedDigit() }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(releases[entry.id] != nil)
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
func savePreset(_ preset: OpeningPreset) throws -> Bool {
    let bytes = try preset.encoded()
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "GhostTag-" + preset.name.replacingOccurrences(of: "/", with: "-") + ".json"
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    try bytes.write(to: url, options: .atomic)
    return true
}

struct ExportOpeningPreset: View {
    let room: RoomSnapshot
    @State private var message: String?
    @State private var preview: ActivityPreview?

    var body: some View {
        Button("导出组局预设…", systemImage: "square.and.arrow.up") {
            do { preview = try ActivityPreview.export(room) }
            catch { message = error.localizedDescription }
        }
        .help("先预览任务、卡片和比赛计划。名单、坐标和私密备注不随预设导出。")
        .sheet(item: $preview) { ActivityPreviewSheet(preview: $0) }
        .alert("预设未保存", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("关闭") {}
        } message: { Text(message ?? "") }
    }
}
#endif
