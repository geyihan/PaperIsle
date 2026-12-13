import AppKit
import IsleCore
import SwiftUI

private enum TaskUI {
    static let gap: CGFloat = 12
    static let inset: CGFloat = 22
    static let width: CGFloat = 508
    static let linkHeight: CGFloat = 32
    static let visibleLinks = 3
}

struct ExtensionSettings: View {
    @AppStorage(OmniFocusExtension.enabledKey) private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: TaskUI.gap / 2) {
            Toggle(isOn: $enabled) {
                Label(OmniFocusExtension.descriptor.name, systemImage: "checkmark.circle")
            }
            .toggleStyle(.switch)
            .onChange(of: enabled) { _, value in
                OmniFocusExtension.log.info("Extension enabled \(value)")
            }
            Text(OmniFocusExtension.descriptor.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct OmniFocusSheet: View {
    let libraryID: UUID
    let documentID: UUID
    @Environment(\.dismiss) private var dismiss
    @AppStorage(OmniFocusExtension.enabledKey) private var enabled = false
    @UIState private var taskName: String
    @UIState private var pastedLink = ""
    @UIState private var links = [URL]()
    @UIState private var opening = false
    @UIState private var lastDraft: URL?
    @UIState private var message: String?

    init(libraryID: UUID, documentID: UUID, title: String) {
        self.libraryID = libraryID
        self.documentID = documentID
        _taskName = State(initialValue: title)
    }

    private var store: OmniFocusExtension.Links {
        .init(libraryID: libraryID, documentID: documentID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TaskUI.gap) {
            HStack {
                Text("关联任务").font(.title2.weight(.semibold))
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ExtensionSettings()
            if enabled {
                Divider()
                draft
                Divider()
                associations
            }
            if let message {
                Text(message)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(TaskUI.inset)
        .frame(width: TaskUI.width)
        .onChange(of: enabled, initial: true) { _, value in
            message = nil
            if value { perform { links = try store.read() } }
        }
    }

    private var draft: some View {
        VStack(alignment: .leading, spacing: TaskUI.gap / 2) {
            Text("新建任务").font(.headline)
            HStack {
                TextField("任务名称", text: $taskName)
                Button("前往 OmniFocus") {
                    perform {
                        let url = try OmniFocusExtension.draftURL(
                            title: taskName, libraryID: libraryID, documentID: documentID
                        )
                        guard lastDraft != url else { throw Problem("同名任务已发送，请先在 OmniFocus 核对。") }
                        try open(url, draft: true)
                    }
                }
                .disabled(opening || taskName.clean.isEmpty)
            }
            Text(lastDraft == nil
                ? "文档回链会附在任务备注中。请在 OmniFocus 中确认保存。"
                : "已打开 OmniFocus。纸屿无法确认任务是否保存，保存后可在下方粘贴任务链接。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var associations: some View {
        VStack(alignment: .leading, spacing: TaskUI.gap / 2) {
            Text("已有关联").font(.headline)
            if !links.isEmpty {
                ScrollView {
                    VStack(spacing: .zero) {
                        ForEach(links, id: \.self) { link in
                            HStack {
                                Button {
                                    perform { try open(OmniFocusExtension.taskURL(link.absoluteString), draft: false) }
                                } label: {
                                    Label(link.absoluteString, systemImage: "arrow.up.forward.square")
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                .buttonStyle(.link)
                                .disabled(opening)
                                Spacer()
                                Button("解除关联") { perform { links = try store.remove(link) } }
                                    .help("保留 OmniFocus 中的任务")
                            }
                            .frame(height: TaskUI.linkHeight)
                        }
                    }
                }
                .frame(height: TaskUI.linkHeight * CGFloat(min(links.count, TaskUI.visibleLinks)))
            }
            HStack {
                TextField("粘贴 OmniFocus 任务链接", text: $pastedLink)
                Button("关联") {
                    perform {
                        links = try store.add(pastedLink)
                        pastedLink = ""
                    }
                }
                .disabled(pastedLink.clean.isEmpty)
            }
            Text("在 OmniFocus 中选中任务，使用“复制为链接”。纸屿只保存链接，不读取任务列表或完成状态。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func perform(_ action: () throws -> Void) {
        message = nil
        do { try action() }
        catch {
            OmniFocusExtension.log.error("Local extension action failed")
            message = error.localizedDescription
        }
    }

    private func open(_ url: URL, draft: Bool) throws {
        guard enabled, !opening else { return }
        let workspace = NSWorkspace.shared
        guard let app = OmniFocusExtension.bundleIDs.lazy.compactMap({
            workspace.urlForApplication(withBundleIdentifier: $0)
        }).first else { throw Problem("没有找到 OmniFocus 4 或 3。请确认应用已安装。") }
        opening = true
        OmniFocusExtension.log.info("Requesting external action. Draft \(draft)")
        Task { @MainActor in
            defer { opening = false }
            do {
                _ = try await workspace.open([url], withApplicationAt: app, configuration: .init())
                if draft { lastDraft = url }
                OmniFocusExtension.log.info("OmniFocus handoff accepted")
            } catch {
                OmniFocusExtension.log.error("OmniFocus handoff failed")
                message = "无法打开 OmniFocus。请检查安装状态，重试前先核对是否已有任务。"
            }
        }
    }
}
