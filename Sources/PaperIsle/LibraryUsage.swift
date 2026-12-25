import SwiftUI
import IsleCore
import IsleStorage

struct LibraryUsageSheet: View {
    private enum Layout {
        static let width: CGFloat = 538
        static let listHeight: CGFloat = 168
        static let padding: CGFloat = 22
        static let gap: CGFloat = 13
        static let percent: Double = 0.9

        static func bytes(_ value: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
        }
    }

    let library: Library
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var stats: LibraryUsage?
    @UIState private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text("知识库用量").font(.title2.weight(.semibold))
                Spacer()
                Text(library.name).foregroundStyle(.secondary).lineLimit(1)
            }
            if let stats {
                Text("\(library.folders.count) 个文件夹　\(stats.originals.count) 份原件　清单版本 \(stats.schema)")
                    .foregroundStyle(.secondary)
                gauge("文档", library.documents.count, Policy.maxTopics, format: { "\($0) 篇" })
                gauge("正文与原件", stats.contentBytes, Policy.maxLibrary, format: Layout.bytes)
                if library.hierarchical {
                    gauge("分层 Markdown 与配图", stats.wikiBytes, Policy.maxLibrary, format: Layout.bytes)
                }
                gauge("目录与文档清单", stats.manifestBytes, Policy.maxManifest, format: Layout.bytes)
                Divider()
                HStack {
                    Text("原件").font(.headline)
                    Spacer()
                    Text("合计 " + Layout.bytes(stats.originalBytes)).foregroundStyle(.secondary)
                }
                if stats.originals.isEmpty {
                    Text("库中尚无附件。").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: Layout.gap) {
                            ForEach(stats.originals) { item in
                                Button {
                                    dismiss()
                                    model.navigate(EntryKey(library: library.id, document: item.document))
                                } label: {
                                    HStack {
                                        Image(systemName: "paperclip").foregroundStyle(Ink.secondary)
                                        Text(item.name).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if item.references > 1 {
                                            Text("\(item.references) 篇共用").foregroundStyle(.secondary)
                                        }
                                        Text(Layout.bytes(item.bytes)).monospacedDigit()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).help("打开引用此原件的文档")
                            }
                        }.padding(.trailing, Layout.gap)
                    }.frame(height: Layout.listHeight)
                }
                Text("按清单引用的实际文件大小统计，共用原件只计一次。历史版本、回收站和本机索引另外占用磁盘。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !error.isEmpty {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView("正在核对文件大小…").controlSize(.small)
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(Layout.padding).frame(width: Layout.width)
            .task(id: library.revision) {
                let library = library
                let task = Task.detached(priority: .userInitiated) { try LibraryStore.usage(of: library) }
                do {
                    stats = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                  onCancel: { task.cancel() })
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
    }

    private func gauge(_ title: String, _ used: Int, _ total: Int, format: (Int) -> String) -> some View {
        let share = Double(used) / Double(total)
        return VStack(spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(format(used) + " / " + format(total)).monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: min(share, 1)).paperTint(share >= Layout.percent ? .orange : Ink.accent)
        }
    }
}
