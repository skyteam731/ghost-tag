#if os(macOS)
import SwiftUI

struct ActivityPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preview: ActivityPreview
    var apply: ((OpeningPreset) -> Void)?
    @State private var tab = 0
    @State private var includeHints = false
    @State private var error: String?

    private var kit: OpeningPreset { preview.kit }
    private var saving: Bool { preview.purpose == .save }
    private var featured: [OpeningPreset.Entry] {
        let relevant = Set(kit.taskIds + Array(kit.releaseMinutes.keys) + (kit.tasks ?? []).map(\.ref))
        return kit.entries.filter { relevant.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(kit.name).font(.title.bold()).lineLimit(2)
                Spacer()
                Text(saving ? "导出预设" : "导入预览").foregroundStyle(.secondary)
            }
            HStack(spacing: 22) {
                Label("\(kit.durationMinutes) 分钟", systemImage: "clock")
                Label("\(kit.ghostCount) 名鬼", systemImage: "person.2")
                Label(kit.locationMode.title, systemImage: "location")
            }
            if kit.locationMode != .off {
                Text((kit.audienceRule == "reciprocal" ? "参与者互见" : "全场可看") +
                     (kit.retainLastPoint == true ? " · 回看须参与者另行同意，赛后 24 小时删除" : " · 不保留回看"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Picker("查看内容", selection: $tab) {
                Text("流程 · \(kit.timeline.count) 个事件").tag(0)
                Text("任务 · \(featured.count)").tag(1)
                Text("卡片 · \(kit.cards?.count ?? 0)").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    switch tab {
                    case 0: flow
                    case 1: tasks
                    default: cards
                    }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .id(tab)
            if !preview.warnings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(preview.warnings, id: \.self) { text in
                            Label(text, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 76)
            }
            if saving && kit.hasHints {
                Toggle("一并保存任务提示（持有文件的人可直接阅读）", isOn: $includeHints)
                if !includeHints {
                    Text("提示不会写入文件。下一局要使用线索券，请勾选或重新补充提示。").font(.callout)
                }
            }
            Text(saving ? "仅保存玩法和内容。转发前请检查题面、卡片和公开备注中的个人信息。" :
                    "应用后替换当前建房设置。你仍可调整开场任务，建房后可编辑比赛计划。")
                .font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Text("预设 V\(kit.version)").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "选择保存位置…" : "应用到建房设置", action: accept)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(minWidth: 550, idealWidth: 600, maxWidth: 800, minHeight: 500, idealHeight: 610, maxHeight: 800)
    }

    private func accept() {
        do {
            if saving {
                guard try savePreset(includeHints ? kit : kit.removingHints()) else { return }
            } else { apply?(try kit.validated()) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private var flow: some View {
        let entries = Dictionary(uniqueKeysWithValues: kit.entries.map { ($0.id, $0.title) })
        slot("开赛", "开场任务 · \(kit.taskIds.count) 张", icon: "flag",
             detail: kit.taskIds.map { entries[$0] ?? $0 }.joined(separator: "、"))
        ForEach(kit.timeline) { event in
            Divider()
            let kind = GMEventKind(rawValue: event.kind)
            let titles = (event.taskIds ?? []).map { entries[$0] ?? $0 }.joined(separator: "、")
            let suffix = kind == .tasks ? (titles.isEmpty ? "待配题，到点仍为空则发提醒" :
                (event.showDetails == true ? "预告公开题面" : "预告隐藏题面")) : nil
            let detail = [event.title, event.publicNote, suffix, titles].compactMap { $0 }.filter { !$0.isEmpty }
            slot("+\(event.minute) 分", kind?.label ?? event.kind, icon: kind?.icon ?? "calendar",
                 detail: detail.joined(separator: " · "))
        }
        Divider()
        slot("+\(kit.durationMinutes) 分", "比赛结束", icon: "flag.checkered", detail: "")
    }

    private func slot(_ time: String, _ title: String, icon: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(time).monospacedDigit().frame(width: 68, alignment: .trailing).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                Label(title, systemImage: icon).font(.headline)
                if !detail.isEmpty { Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    @ViewBuilder private var tasks: some View {
        let minutes = kit.releaseMinutes
        if featured.isEmpty { Text("没有预选任务，建房后仍可手动发布。").foregroundStyle(.secondary) }
        ForEach(featured) { entry in
            let custom = kit.tasks?.first { $0.ref == entry.id }
            let card = kit.cards?.first { $0.ref == custom?.rewardRef }
            let time = minutes[entry.id].map { "第 \($0) 分钟" } ?? (kit.taskIds.contains(entry.id) ? "开场" : "暂不发布")
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.title).font(.headline)
                    Spacer()
                    Text(card?.title ?? "\(entry.points) 分").foregroundStyle(.secondary)
                }
                Text([time, entry.category, custom?.teamOnce == true ? "每队一次" : "",
                      custom?.durationMinutes.map { $0 > 0 ? "限时 \($0) 分钟" : "" } ?? "",
                      custom?.tags?.joined(separator: "、") ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                Text(entry.prompt ?? "").fixedSize(horizontal: false, vertical: true)
                if let hint = custom?.hint, !hint.isEmpty {
                    DisclosureGroup("查看提示") { Text(hint).frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
            Divider()
        }
    }

    @ViewBuilder private var cards: some View {
        if kit.cards?.isEmpty != false { Text("未预设卡片，建房后可在卡牌页添加。").foregroundStyle(.secondary) }
        ForEach(kit.cards ?? []) { card in
            let effect = ["taskHint": "任务提示", "skipShare": "免共享", "bonus3": "积分补给", "stay3": "原地停留"][card.effect ?? ""] ?? "主持核验"
            HStack {
                Text(card.title).font(.headline)
                Spacer()
                Text("\(card.price) 分 · \(CardAvailability(rawValue: card.status)?.label ?? card.status) · \(effect)")
                    .foregroundStyle(.secondary)
            }
            if !card.description.isEmpty { Text(card.description) }
            Divider()
        }
    }
}
#endif
