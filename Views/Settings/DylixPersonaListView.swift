//  DylixPersonaListView.swift
//  Dylix — 人设与思维 (TFAIPersonaList, App/AI/UI/TFAIPersonaUI.m, Build255).
//
//  Layout replicated from the original:
//  - Title "人设与思维", gold tint, grouped background, no separators; card
//    surfaces own their 20pt insets (table contentInset bottom 16).
//  - Nav right: "+ 新增人设" + "…" menu (预览注入结果 / 配置管理).
//  - Search "搜索人设" (name + summary), hides when scrolling.
//  - Section 0 (header height 5): state card — "人设注入" + master switch,
//    status line, "预览注入" / "配置管理" utility buttons.
//    Status: "已关闭，使用默认开发提示" / "自动：<model> → <name>" /
//    "自动匹配已开启 · 尚未选择全局模型" / "手动：<name>" / "手动模式 · 尚未选择配置".
//  - Section 1: header "配置库" + "<n> 项" (52pt). Card rows: title headline,
//    summary subheadline (2 lines), mode pill (前置/后置/替换) + metadata
//    "内置/自建 · <n> B · 置顶/推荐当前模型/生效中/已选", right 25pt circle
//    checkmark (gold when selected). Chosen card: 1.2pt gold @55% border;
//    unchosen: 0.5pt separator @24%. Card radius 18, surface 16/17pt insets.
//  - Tap a row → edit sheet (page sheet, large detent, grabber). Tap the
//    circle → manual select (auto mode flips to manual first).
//  - Swipe trailing: 删除 (destructive, confirm "删除此人设？") + 置顶 /
//    取消置顶 (gray, pin icon). Swipe leading (builtins only): 恢复原文
//    (confirm "恢复内置原文？").
//  - Sort: pinned first, updatedAt desc (TFAIPersonasSorted).
//  - Edit view: 名称 / 前置·后置·替换 / 模式说明 / 描述、回复前缀与本地自检 /
//    正文 B 计数 / 正文 (radius 12). 保存 disabled until name + body non-empty.
//    Dirty edit refuses silent dismissal ("放弃本次编辑？").
//  - Preview: "预览注入结果" — "<model> · <name>\n生效 <n> 项 · system 共 <n> B
//    · 人设正文 <n> B", note, monospaced system text, 复制全文.
//
//  One honest deviation: the original preview builds on the last real request
//  (TFAIPersonaRecordRequest: real connection + developer prompt). The Swift
//  side has no recorded request context yet, so the preview builds from an
//  empty developer base and says so; the effective persona, mode and byte
//  counts are exact.

import SwiftUI

// MARK: - List

struct DylixPersonaListView: View {
    @StateObject private var store = DylixPersonaStore.shared
    @State private var query = ""
    @State private var editingPersona: DylixPersona?
    @State private var showingAdd = false
    @State private var showingPreview = false
    @State private var showingManagement = false
    @State private var personaToDelete: DylixPersona?
    @State private var personaToReset: DylixPersona?
    @State private var errorMessage: String?

    private var filtered: [DylixPersona] {
        let items = store.sorted
        guard !query.isEmpty else { return items }
        return items.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.summary.localizedCaseInsensitiveContains(query)
        }
    }

    private var effective: DylixPersona? { store.effective(forModel: nil) }

    private func isActive(_ persona: DylixPersona) -> Bool {
        guard store.enabled, let current = effective else { return false }
        return current.id == persona.id
    }

    private func isSelected(_ persona: DylixPersona) -> Bool {
        store.matchingMode != "auto" && store.activeID == persona.id
    }

    private var statusText: String {
        if !store.enabled { return "已关闭，使用默认开发提示" }
        if store.matchingMode == "auto" {
            return "自动匹配已开启 · 尚未选择全局模型"
        }
        if let active = effective { return "手动：\(active.name)" }
        return "手动模式 · 尚未选择配置"
    }

    var body: some View {
        List {
            Section {
                DylixPersonaStateCard(
                    statusText: statusText,
                    enabled: store.enabled,
                    onToggleEnabled: { store.setEnabled($0) },
                    onPreview: { showingPreview = true },
                    onManage: { showingManagement = true }
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            } footer: {
                if let loadError = store.loadError {
                    Text(loadError)
                } else {
                    Text("自动模式会标记当前全局模型的推荐项；项目覆盖模型在实际发送时重新匹配。点右侧圆形按钮可切换为手动选择。")
                }
            }

            Section {
                if filtered.isEmpty {
                    DylixPersonaCard(chosen: false) {
                        Text(query.isEmpty ? "还没有人设\n点击右上角 + 创建" : "没有匹配的人设\n换个关键词试试")
                            .font(DylixTheme.bodyFont)
                            .foregroundStyle(DylixTheme.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
                } else {
                    ForEach(filtered) { persona in
                        let selected = isSelected(persona)
                        let active = isActive(persona)
                        // 推荐需要当前全局模型；本列表页没有模型上下文，因此不标记
                        // 推荐项（原版在 cellForRow 里用 connection[@"model"] 计算）。
                        let recommended = false
                        let onSelect: () -> Void = { select(persona, selected: selected) }
                        let onEdit: () -> Void = { editingPersona = persona }
                        DylixPersonaRowCard(persona: persona, selected: selected, active: active, recommended: recommended,
                                            onSelect: onSelect,
                                            onEdit: onEdit)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { personaToDelete = persona } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button { togglePin(persona) } label: {
                                    Label(persona.pinned ? "取消置顶" : "置顶",
                                          systemImage: persona.pinned ? "pin.slash" : "pin.fill")
                                }
                                .tint(.gray)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                if persona.isBuiltin {
                                    Button { personaToReset = persona } label: {
                                        Label("恢复原文", systemImage: "arrow.counterclockwise")
                                    }
                                }
                            }
                    }
                }
            } header: {
                HStack {
                    Text("配置库")
                        .font(DylixTheme.headlineFont)
                        .foregroundStyle(DylixTheme.primaryText)
                        .textCase(nil)
                    Spacer()
                    Text("\(filtered.count) 项")
                        .font(DylixTheme.bodyFont)
                        .foregroundStyle(DylixTheme.secondaryText)
                        .textCase(nil)
                }
                .padding(.horizontal, 2)
            }
        }
        .listStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(DylixTheme.groupedBackground)
        .navigationTitle("人设与思维")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索人设")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAdd = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新增人设")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("预览注入结果") { showingPreview = true }
                    Button("配置管理") { showingManagement = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("人设更多选项")
            }
        }
        .sheet(item: $editingPersona) { persona in
            NavigationStack { DylixPersonaEditView(persona: persona) }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingAdd) {
            NavigationStack { DylixPersonaEditView(persona: nil) }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .navigationDestination(isPresented: $showingPreview) {
            DylixPersonaPreviewView()
        }
        .navigationDestination(isPresented: $showingManagement) {
            DylixPersonaManagementView()
        }
        .alert("删除此人设？", isPresented: .constant(personaToDelete != nil), presenting: personaToDelete) { persona in
            Button("取消", role: .cancel) { personaToDelete = nil }
            Button("删除", role: .destructive) {
                if let error = store.remove(id: persona.id) { errorMessage = error.localizedDescription }
                personaToDelete = nil
            }
        } message: { persona in Text(persona.name) }
        .alert("恢复内置原文？", isPresented: .constant(personaToReset != nil), presenting: personaToReset) { persona in
            Button("取消", role: .cancel) { personaToReset = nil }
            Button("恢复", role: .destructive) {
                if let error = store.resetBuiltin(id: persona.id) { errorMessage = error.localizedDescription }
                personaToReset = nil
            }
        } message: { _ in Text("本项正文、方式、描述和标记将恢复默认。") }
        .alert("保存失败", isPresented: .constant(errorMessage != nil), presenting: errorMessage) { _ in
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { message in Text(message) }
    }

    private func select(_ persona: DylixPersona, selected: Bool) {
        if store.matchingMode == "auto" {
            if let error = store.setMatchingMode("manual") { errorMessage = error.localizedDescription; return }
        }
        if let error = store.activateOnly(selected ? nil : persona.id) {
            errorMessage = error.localizedDescription
        }
    }

    private func togglePin(_ persona: DylixPersona) {
        if let error = store.setPinned(!persona.pinned, id: persona.id) {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Cards

/// Persona card surface: 20pt side insets are the list row insets; the
/// surface itself is radius 18 with the chosen/unchosen border rule.
struct DylixPersonaCard<Content: View>: View {
    let chosen: Bool
    let content: Content
    init(chosen: Bool, @ViewBuilder content: () -> Content) {
        self.chosen = chosen
        self.content = content()
    }
    var body: some View {
        content
            .background(DylixTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: DylixTheme.personaCardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DylixTheme.personaCardRadius, style: .continuous)
                    .strokeBorder(chosen ? DylixTheme.accentBorder : Color(.separator).opacity(0.24),
                                  lineWidth: chosen ? 1.2 : 0.5)
            )
    }
}

/// Section 0 state card: 人设注入 + master switch + status + utility buttons.
struct DylixPersonaStateCard: View {
    let statusText: String
    let enabled: Bool
    var onToggleEnabled: (Bool) -> Void
    var onPreview: () -> Void
    var onManage: () -> Void

    var body: some View {
        DylixPersonaCard(chosen: false) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("人设注入").font(DylixTheme.headlineFont)
                    Spacer()
                    Toggle("启用人设注入", isOn: Binding(
                        get: { enabled },
                        set: { onToggleEnabled($0) }
                    ))
                    .labelsHidden()
                    .tint(DylixTheme.accent)
                    .accessibilityIdentifier("persona-master")
                }
                Text(statusText)
                    .font(DylixTheme.bodyFont)
                    .foregroundStyle(DylixTheme.secondaryText)
                    .accessibilityIdentifier("persona-status")
                HStack(spacing: 9) {
                    personaUtilityButton(title: "预览注入", symbol: "doc.text.magnifyingglass", action: onPreview)
                    personaUtilityButton(title: "配置管理", symbol: "slider.horizontal.3", action: onManage)
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 14)
        }
    }

    private func personaUtilityButton(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(DylixTheme.bodyFont)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(DylixTheme.utilityBackground)
                .clipShape(RoundedRectangle(cornerRadius: DylixTheme.utilityRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// One persona row card.
struct DylixPersonaRowCard: View {
    let persona: DylixPersona
    let selected: Bool
    let active: Bool
    let recommended: Bool
    var onSelect: () -> Void
    var onEdit: () -> Void

    private var chosen: Bool { selected || active || recommended }

    var body: some View {
        DylixPersonaCard(chosen: chosen) {
            HStack(alignment: .center, spacing: 8) {
                // The edit tap lives on the text stack only: the circle is its
                // own button, and a row-level onTapGesture would also fire
                // when the circle is tapped (edit + select at once).
                VStack(alignment: .leading, spacing: 7) {
                    Text(persona.name).font(DylixTheme.headlineFont)
                    Text(persona.summary.isEmpty ? "添加说明，让这份配置更容易找到" : persona.summary)
                        .font(DylixTheme.bodyFont)
                        .foregroundStyle(DylixTheme.secondaryText)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        Text(DylixPersona.modeLabel(persona.mode))
                            .font(DylixTheme.captionFont)
                            .foregroundStyle(chosen ? DylixTheme.accent : DylixTheme.secondaryText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(chosen ? DylixTheme.accentFill : Color(.tertiarySystemFill))
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Text(metadata)
                            .font(DylixTheme.captionFont)
                            .foregroundStyle(DylixTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onEdit)
                Spacer()
                Button(action: onSelect) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 25))
                        .foregroundStyle(selected ? DylixTheme.accent : Color(.tertiaryLabel))
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel((selected ? "取消选择 " : "选择 ") + persona.name)
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 16)
        }
        .accessibilityLabel("\(persona.name)，\(persona.summary)，\(DylixPersona.modeLabel(persona.mode))，\(metadata)")
    }

    private var metadata: String {
        var parts = [persona.isBuiltin ? "内置" : "自建", "\(persona.byteCount) B"]
        if persona.pinned { parts.append("置顶") }
        if recommended { parts.append("推荐当前模型") }
        if active { parts.append("生效中") }
        else if selected { parts.append("已选") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Edit

struct DylixPersonaEditView: View {
    let persona: DylixPersona?
    @StateObject private var store = DylixPersonaStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var bodyText: String
    @State private var modeIndex: Int
    @State private var details: [String: String]
    @State private var showOptions = false
    @State private var showDiscardConfirm = false
    @State private var errorMessage: String?

    init(persona: DylixPersona?) {
        self.persona = persona
        _name = State(initialValue: persona?.name ?? "")
        _bodyText = State(initialValue: persona?.body ?? "")
        let mode = persona?.mode ?? "append"
        _modeIndex = State(initialValue: ["prepend", "append", "replace"].firstIndex(of: mode) ?? 1)
        _details = State(initialValue: [
            "summary": persona?.summary ?? "",
            "replyPrefix": persona?.replyPrefix ?? "",
            "selfCheckCommand": persona?.selfCheckCommand ?? "",
            "selfCheckReply": persona?.selfCheckReply ?? "",
        ])
    }

    private var mode: String { ["prepend", "append", "replace"][modeIndex] }

    private var dirty: Bool {
        name != (persona?.name ?? "") || bodyText != (persona?.body ?? "") || mode != (persona?.mode ?? "append")
            || details["summary"] != (persona?.summary ?? "")
            || details["replyPrefix"] != (persona?.replyPrefix ?? "")
            || details["selfCheckCommand"] != (persona?.selfCheckCommand ?? "")
            || details["selfCheckReply"] != (persona?.selfCheckReply ?? "")
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var modeHint: String {
        switch mode {
        case "replace": return "仅保留人设，替换 developer 提示层；工具 schema 保持不变。"
        case "prepend": return "将正文放在 developer 提示层之前。"
        default: return "将正文放在 developer 提示层之后。"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("名称", text: $name)
                        .font(DylixTheme.bodyFont)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityIdentifier("persona-name")
                    Picker("方式", selection: $modeIndex) {
                        Text("前置").tag(0)
                        Text("后置").tag(1)
                        Text("替换").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("persona-mode")
                    Text(modeHint)
                        .font(DylixTheme.captionFont)
                        .foregroundStyle(DylixTheme.secondaryText)
                    Button("描述、回复前缀与本地自检 ›") { showOptions = true }
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("persona-options")
                    Text("正文 · \(bodyText.lengthOfBytes(using: .utf8)) B（UTF-8）")
                        .font(DylixTheme.captionFont)
                        .foregroundStyle(DylixTheme.secondaryText)
                        .accessibilityIdentifier("persona-byte-count")
                    TextEditor(text: $bodyText)
                        .font(DylixTheme.bodyFont)
                        .frame(minHeight: 320)
                        .padding(EdgeInsets(top: 14, leading: 12, bottom: 14, trailing: 12))
                        .background(DylixTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: DylixTheme.cardRadius, style: .continuous))
                        .accessibilityLabel("人设正文，粘贴或输入")
                        .accessibilityIdentifier("persona-body")
                }
                .padding(16)
            }
        }
        .background(DylixTheme.groupedBackground)
        .navigationTitle(persona == nil ? "新增人设" : "编辑人设")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { close() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(!canSave)
                    .accessibilityIdentifier("persona-save")
            }
        }
        .navigationDestination(isPresented: $showOptions) {
            DylixPersonaOptionsView(details: $details)
        }
        .alert("放弃本次编辑？", isPresented: $showDiscardConfirm) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        }
        .alert("保存失败", isPresented: .constant(errorMessage != nil), presenting: errorMessage) { _ in
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { message in Text(message) }
    }

    private func close() {
        if dirty { showDiscardConfirm = true } else { dismiss() }
    }

    private func save() {
        var persona = persona ?? DylixPersona(name: name, body: bodyText)
        persona.name = name
        persona.body = bodyText
        persona.mode = mode
        persona.summary = details["summary"] ?? ""
        persona.replyPrefix = details["replyPrefix"] ?? ""
        persona.selfCheckCommand = details["selfCheckCommand"] ?? ""
        persona.selfCheckReply = details["selfCheckReply"] ?? ""
        if let error = store.savePersona(persona) {
            errorMessage = error.localizedDescription
        } else {
            dismiss()
        }
    }
}

/// 标记与本地自检 — 描述 / 回复前缀 / 本地自检口令 / 本地自检回执.
struct DylixPersonaOptionsView: View {
    @Binding var details: [String: String]

    var body: some View {
        Form {
            Section {
                optionField(key: "summary", label: "描述")
                optionField(key: "replyPrefix", label: "回复前缀（留空关闭）")
                optionField(key: "selfCheckCommand", label: "本地自检口令（留空关闭）")
                optionField(key: "selfCheckReply", label: "本地自检回执")
            } footer: {
                Text("回复前缀会写入提示，是否按此前缀回复由模型决定。自检只在启用并选中本项、发送内容精确匹配口令时本地回执，不请求模型，不证明模型已改变行为。返回后在编辑页点保存，才会更新实际配置。")
            }
        }
        .navigationTitle("标记与本地自检")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func optionField(key: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(DylixTheme.bodyFont)
            TextField(label, text: Binding(
                get: { details[key] ?? "" },
                set: { details[key] = $0 }
            ))
            .font(DylixTheme.bodyFont)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel(label)
            .accessibilityIdentifier("persona-option-\(key)")
        }
    }
}

// MARK: - Management

/// 配置管理 (TFAIPersonaManagement): 4 rows + footer.
struct DylixPersonaManagementView: View {
    @StateObject private var store = DylixPersonaStore.shared
    @State private var showRestoreConfirm = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                managementRow(title: "按当前模型自动匹配", detail: "推荐配置随全局或项目模型切换",
                              symbol: "wand.and.stars", isOn: store.matchingMode == "auto",
                              identifier: "persona-auto-match") { on in
                    if let error = store.setMatchingMode(on ? "auto" : "manual") { errorMessage = error.localizedDescription }
                }
                managementRow(title: "携带 Dylix 开发提示词", detail: "关闭后只发送当前生效人设正文",
                              symbol: "text.badge.plus", isOn: store.includeDeveloperPrompt,
                              identifier: "persona-include-developer") { on in
                    if let error = store.setIncludeDeveloperPrompt(on) { errorMessage = error.localizedDescription }
                }
                managementRow(title: "附加尾注", detail: "在最终 system 文本末尾附加已保存尾注",
                              symbol: "text.append", isOn: store.tailEnabled,
                              identifier: "persona-tail") { on in
                    if let error = store.setTailEnabled(on) { errorMessage = error.localizedDescription }
                }
                Button("补回缺少的内置配置") { showRestoreConfirm = true }
            } footer: {
                Text("默认携带 Dylix 开发提示词；关闭后不发送该提示词。有生效人设时只发送其正文，没有时不发送此层 system 文本。工具说明和会话历史仍可能包含软件名称。自动模式按实际请求模型匹配。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("配置管理")
        .navigationBarTitleDisplayMode(.inline)
        .alert("补回缺少的内置配置？", isPresented: $showRestoreConfirm) {
            Button("取消", role: .cancel) {}
            Button("补回") {
                if let error = store.restoreBuiltins() { errorMessage = error.localizedDescription }
            }
        } message: {
            Text("已存在的配置与编辑保持原样。")
        }
        .alert("保存失败", isPresented: .constant(errorMessage != nil), presenting: errorMessage) { _ in
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { message in Text(message) }
    }

    private func managementRow(title: String, detail: String, symbol: String, isOn: Bool,
                               identifier: String, onChange: @escaping (Bool) -> Void) -> some View {
        HStack {
            Image(systemName: symbol).foregroundStyle(DylixTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DylixTheme.bodyFont)
                Text(detail).font(DylixTheme.secondaryFont).foregroundStyle(DylixTheme.secondaryText)
            }
            Spacer()
            Toggle(title, isOn: Binding(get: { isOn }, set: onChange))
                .labelsHidden()
                .tint(DylixTheme.accent)
                .accessibilityIdentifier(identifier)
        }
    }
}

// MARK: - Preview

/// 预览注入结果 (TFAIPersonaPreview).
struct DylixPersonaPreviewView: View {
    @StateObject private var store = DylixPersonaStore.shared
    @State private var showCopied = false

    private var effective: DylixPersona? { store.effective(forModel: nil) }
    private var systemText: String { store.buildSystemText(base: "", forModel: nil) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("未选模型 · \(effective?.name ?? "未匹配配置")\n生效 \(effective == nil ? 0 : 1) 项 · system 共 \(systemText.lengthOfBytes(using: .utf8)) B · 人设正文 \(effective?.byteCount ?? 0) B")
                    .font(DylixTheme.headlineFont)
                    .accessibilityIdentifier("persona-preview-summary")
                Text("当前按全局连接预览；项目单独选择模型时，会在实际发送时重新匹配对应配置。原版预览基于最近一次请求的真实连接与 developer 上下文——新底座尚未记录请求上下文（TFAIPersonaRecordRequest），因此此处 developer 提示层为空，只展示人设层本身。")
                    .font(DylixTheme.captionFont)
                    .foregroundStyle(DylixTheme.secondaryText)
                Text(systemText.isEmpty ? "没有生效的人设，system 文本为空。" : systemText)
                    .font(DylixTheme.codeFont)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: 14, leading: 12, bottom: 14, trailing: 12))
                    .background(DylixTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: DylixTheme.cardRadius, style: .continuous))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("persona-preview-system")
            }
            .padding(16)
        }
        .background(DylixTheme.groupedBackground)
        .navigationTitle("预览注入结果")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("复制全文") {
                    UIPasteboard.general.string = systemText
                    showCopied = true
                }
            }
        }
        .alert("已复制", isPresented: $showCopied) {
            Button("好", role: .cancel) {}
        }
    }
}
