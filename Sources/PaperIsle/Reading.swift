import SwiftUI
import IsleCore
import IsleStorage

struct Paragraph: Identifiable, Equatable {
    enum Role { case heading, body, code }
    let id: Int
    let text: String
    let role: Role
    var level: Int = 0
    var language: String?
    private static let quotePrefix = "> "
    var blockQuote: Paragraph? {
        guard role == .body, text.hasPrefix(Self.quotePrefix) else { return nil }
        let lines = text.components(separatedBy: ReadingPolicy.separator)
        guard lines.allSatisfy({ $0.hasPrefix(Self.quotePrefix) }) else { return nil }
        let value = lines.map { $0.dropFirst(Self.quotePrefix.count) }.joined(separator: ReadingPolicy.separator)
        return Paragraph(id: id, text: value, role: .body)
    }
    static func heading(_ line: String) -> (text: String, depth: Int)? {
        let markers = line.prefix { $0 == ReadingPolicy.headingPrefix }
        guard !markers.isEmpty, markers.count <= ReadingPolicy.maxHeadingDepth,
              line[markers.endIndex...].first?.isWhitespace == true else { return nil }
        let value = String(line[markers.endIndex...]).clean
        return value.isEmpty ? nil : (value, markers.count)
    }

    /// Keep prose inert. Preserve literal link targets rather than opening external URLs.
    var styled: AttributedString {
        guard role != .code, !text.contains("]("), !text.contains("<"),
              var value = try? AttributedString(markdown: text,
                  options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(text)
        }
        value.foundation.link = nil
        return value
    }

    static func parse(_ body: String) -> [Self] {
        var output = [Self]()
        var activeFence: WikiLinks.Fence?
        var language: String?
        var block = [String]()
        func flush() {
            guard !block.isEmpty else { return }
            output.append(.init(id: output.count, text: block.joined(separator: "\n"),
                                role: activeFence == nil ? .body : .code, language: language))
            block.removeAll()
        }
        for line in WikiLinks.lines(in: body) {
            let content = line.drop(while: WikiLinks.indentation.contains)
            if let fence = activeFence {
                if fence.ends(at: content) {
                    flush()
                    activeFence = nil
                    language = nil
                } else {
                    block.append(line)
                }
            } else if let fence = WikiLinks.Fence(content) {
                flush()
                activeFence = fence
                language = CodeSyntax.language(content)
            } else if line.clean.isEmpty {
                flush()
            } else if let section = heading(line) {
                flush()
                output.append(.init(id: output.count, text: section.text, role: .heading, level: section.depth))
            } else {
                block.append(line.hasPrefix("- ") ? "• " + String(line.dropFirst(2)) : line)
            }
        }
        flush()
        return output
    }
}

struct SourceSheet: View {
    let entry: Entry
    let source: Source
    @UIState private var filter: String
    @UIState private var page = 0
    @UIState private var error = ""
    @Environment(\.dismiss) private var dismiss

    init(entry: Entry, source: Source, query: String) {
        self.entry = entry
        self.source = source
        _filter = UIState(initialValue: query)
    }

    private var segments: [Segment] {
        let query = filter.clean
        if query.isEmpty { return source.segments }
        return source.segments.filter { $0.text.localizedCaseInsensitiveContains(query) || $0.locator == query }
    }

    var body: some View {
        let hits = segments
        let pageCount = max(1, (hits.count + Policy.textPageSize - 1) / Policy.textPageSize)
        VStack(alignment: .leading, spacing: 14) {
            Text(source.name).font(.title2.weight(.semibold)).lineLimit(2)
            HStack {
                TextField("搜索正文或定位到行、页", text: $filter)
                    .onChange(of: filter) { _, value in
                        if value.count > Policy.maxQuery { filter = String(value.prefix(Policy.maxQuery)) }
                        page = 0
                    }
                Button("全部") { filter = "" }
                Text("\(hits.count) 段").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    ForEach(Array(hits.dropFirst(page * Policy.textPageSize).prefix(Policy.textPageSize)), id: \.locator) { part in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(part.locator).font(.caption).foregroundStyle(Ink.accent)
                            Text(part.text).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.vertical, 6)
            }.id("\(filter)-\(page)")
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Button("在访达中显示副本") {
                    Task {
                        do {
                            let url = try await Task.detached { try LibraryStore.sourceURL(source, in: entry.library) }.value
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } catch { self.error = error.localizedDescription }
                    }
                }
                Spacer()
                if pageCount > 1 {
                    Button("上一页") { page -= 1 }.disabled(page == 0)
                    Text("\(page + 1) / \(pageCount)")
                    Button("下一页") { page += 1 }.disabled(page + 1 >= pageCount)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: Desktop.sheetWidth, height: 500)
    }
}
