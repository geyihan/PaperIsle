import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GanttExportSheet: View {
    let document: GanttExportDocument
    let protectedRoots: () -> [URL]
    @UIState private var options: GanttExportOptions
    @UIState private var exporting = false
    @UIState private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(document: GanttExportDocument, protectedRoots: @escaping () -> [URL], initialOptions: GanttExportOptions) {
        self.document = document
        self.protectedRoots = protectedRoots
        _options = SwiftUI.State(initialValue: initialOptions)
    }

    private var pageSummary: String {
        switch options.format {
        case .pdf:
            if let plan = try? GanttExportRenderer.paginate(
                lineCount: document.listing.lines.count,
                paper: options.paper,
                includeWorkload: options.showWorkload
            ) {
                return "共 \(document.listing.lines.count) 行 · 预计 \(plan.ranges.count) 页矢量 PDF"
            }
            return "超出页数上限，请缩小筛选范围"
        case .png:
            return "共 \(document.listing.lines.count) 行 · 2× Retina 长图"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Label("导出甘特图", systemImage: "square.and.arrow.up").font(.title3.weight(.semibold))
                Spacer()
                Text(document.periodTitle).font(.callout).foregroundStyle(Ink.secondary)
            }
            Divider()

            Picker("导出格式", selection: $options.format) {
                ForEach(GanttExportFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if options.format == .pdf {
                Picker("纸张尺寸", selection: $options.paper) {
                    ForEach(GanttExportPaper.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Toggle("按项目配色", isOn: $options.colorByProject)
                Toggle("包含依赖连线", isOn: $options.showDependencies)
                if options.showDependencies {
                    Toggle("包含 OmniFocus 顺序依赖", isOn: $options.showSequential)
                        .padding(.leading, 18)
                }
                Toggle("包含基线对比", isOn: $options.showBaseline)
                    .disabled(document.baselines.isEmpty)
                Toggle("包含底部负荷柱状图", isOn: $options.showWorkload)
                Toggle("在页眉附带筛选范围说明", isOn: $options.includeScopeHeader)
            }
            .toggleStyle(.checkbox)

            Text(pageSummary).font(.caption).foregroundStyle(Ink.secondary)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                if exporting { ProgressView().controlSize(.small) }
                Spacer()
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(exporting)
                Button("导出…", action: exportFile)
                    .mistPrimaryAction()
                    .disabled(exporting || document.listing.lines.isEmpty)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 440)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func exportFile() {
        let panel = NSSavePanel()
        let ext = options.format == .pdf ? "pdf" : "png"
        panel.allowedContentTypes = [options.format == .pdf ? .pdf : .png]
        panel.nameFieldStringValue = "纸屿甘特图-\(PlanReport.Format.date(document.exportedAt)).\(ext)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        exporting = true
        error = nil
        let snapshot = document
        let chosen = options
        Task {
            do {
                let bytes: Data = try await Task.detached(priority: .userInitiated) {
                    switch chosen.format {
                    case .pdf: try GanttExportRenderer.renderPDF(document: snapshot, options: chosen)
                    case .png: try GanttExportRenderer.renderPNG(document: snapshot, options: chosen)
                    }
                }.value
                let roots = protectedRoots()
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.write(bytes, as: chosen.format == .pdf ? .pdf : .png,
                                             to: destination, excluding: roots)
                }.value
                exporting = false
                dismiss()
            } catch {
                exporting = false
                self.error = error.localizedDescription
            }
        }
    }
}
