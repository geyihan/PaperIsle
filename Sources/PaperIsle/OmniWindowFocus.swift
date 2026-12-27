import AppKit
import Foundation
import SwiftUI
import IsleCore

/// Restore only in the same open sheet and only if the window and focus
/// still match the exact values verified immediately after applying focus.
enum OmniWindowFocus {
    enum Kind: String, Codable, Sendable { case project, folder }
    struct Target: Codable, Equatable, Sendable {
        let kind: Kind
        let id: String
        let parents: [String]

        init(_ key: OmniProjectIndex.Key, catalog: OmniCatalog, scope: PlanWorkScope) throws {
            switch key {
            case .project(let id):
                guard OmniPerspectivePolicy.valid(id),
                      catalog.projects.contains(where: { $0.id == id && $0.status != .dropped }) else { throw OmniSafety.stale }
                kind = .project
                self.id = id
                parents = try OmniSafety.ancestry(id, in: catalog, scope: scope)
            case .folder(let id):
                let work = try scope.resolve(catalog: catalog)
                guard OmniPerspectivePolicy.valid(id), work.allowsFolder(id),
                      let node = catalog.folders.first(where: { $0.id == id }) else { throw OmniSafety.stale }
                if work.active {
                    // An excluded empty folder can acquire projects between
                    // syncs. Check excluded roots, not only visible projects.
                    let parents = catalog.folders.reduce(into: [String: String]()) { $0[$1.id] = $1.parentID }
                    var roots = scope.excludedFolders
                    for project in catalog.projects where scope.excludedProjects.contains(project.id) {
                        if let folder = project.folderID { roots.insert(folder) }
                    }
                    for root in roots {
                        var cursor: String? = root
                        for _ in 0..<PlanPolicy.maxDepth {
                            guard let folder = cursor else { break }
                            guard folder != id else { throw OmniSafety.stale }
                            cursor = parents[folder]
                        }
                        guard cursor == nil else { throw OmniSafety.stale }
                    }
                }
                kind = .folder
                self.id = id
                var chain = [String](), parent = node.parentID
                while let value = parent {
                    guard chain.count < PlanPolicy.maxDepth, !chain.contains(value), value != id,
                          let current = catalog.folders.first(where: { $0.id == value }) else { throw OmniSafety.stale }
                    chain.append(value)
                    parent = current.parentID
                }
                guard scope.includedFolders.isEmpty || scope.includedFolders.contains(id) ||
                      !scope.includedFolders.isDisjoint(with: chain) else { throw OmniSafety.stale }
                parents = chain
            case .inbox: throw OmniSafety.stale
            }
        }
    }

    struct State: Codable, Equatable, Sendable {
        let window: Int
        let focus: [Target]
        func validate(in catalog: OmniCatalog, scope: PlanWorkScope) throws {
            guard window > 0, focus.count <= OmniCompanionRoute.maxSelection else { throw OmniWindowPolicy.changed }
            var seen = Set<OmniProjectIndex.Key>()
            for target in focus {
                let key: OmniProjectIndex.Key = target.kind == .project ? .project(target.id) : .folder(target.id)
                guard seen.insert(key).inserted, try Target(key, catalog: catalog, scope: scope) == target
                else { throw OmniSafety.stale }
            }
        }
    }
    struct Request: Encodable {
        let before: State?
        let desired: [Target]?
        private let blockedFolders: Set<String>
        private let blockedProjects: Set<String>

        init(before: State?, desired: [Target]?, scope: PlanWorkScope = .init()) {
            self.before = before
            self.desired = desired
            let branch = desired?.contains { $0.kind == .folder } == true
            blockedFolders = branch ? scope.excludedFolders : []
            blockedProjects = branch ? scope.excludedProjects : []
        }
    }

    static let expression = #"""
    function (input) {
        const limit = \#(OmniCompanionRoute.maxSelection)
        const w = document.windows[0]
        const verify = () => {
            if (document.windows.length !== 1 || document.windows[0] !== w || !('focus' in w)) throw Error()
        }
        const describe = obj => {
            const project = obj instanceof Project
            if (!project && !(obj instanceof Folder)) throw Error()
            const parents = []
            let f = project ? obj.parentFolder : obj.parent
            while (f) {
                if (parents.length >= \#(PlanPolicy.maxDepth)) throw Error()
                parents.push(f.id.primaryKey)
                f = f.parent
            }
            return {id:obj.id.primaryKey, kind:project?'project':'folder', parents}
        }
        const snapshot = () => {
            verify()
            const focus = w.focus, items = []
            if (focus === null) return items
            if (!focus || !Number.isInteger(focus.length) || focus.length < 0 || focus.length > limit) throw Error()
            for (let i=0; i<focus.length; ++i) items.push(describe(focus[i]))
            return items
        }
        const matches = (a,b) => a.id === b.id && a.kind === b.kind &&
            JSON.stringify(a.parents) === JSON.stringify(b.parents)
        const check = (values,expected) => {
            if (values.length !== expected.length || !values.every((x,i) => matches(x,expected[i]))) throw Error()
        }
        const before = snapshot()
        if (input.before) {
            check(before,input.before.focus)
            if (!Array.isArray(input.desired) || input.desired.length > limit) throw Error()
            const blockedFolders = new Set(input.blockedFolders)
            const blockedProjects = new Set(input.blockedProjects)
            const visited = new Set()
            let remaining = \#(OmniCatalog.maxFolders + OmniCatalog.maxProjects)
            const checkBranch = (folder,depth) => {
                const key = folder.id.primaryKey
                if (depth >= \#(PlanPolicy.maxDepth) || blockedFolders.has(key)) throw Error()
                if (visited.has(key)) return
                visited.add(key)
                const children = folder.children
                if (!Number.isSafeInteger(children.length) || children.length < 0 || children.length > remaining) throw Error()
                remaining -= children.length
                for (let i = 0; i < children.length; ++i) {
                    const child = children[i]
                    if (child instanceof Folder) checkBranch(child,depth+1)
                    else if (!(child instanceof Project) || blockedProjects.has(child.id.primaryKey)) throw Error()
                }
            }
            const resolved = input.desired.map(x => {
                const obj = x.kind === 'project' ? Project.byIdentifier(x.id) : Folder.byIdentifier(x.id)
                if (!obj || !matches(describe(obj), x)) throw Error()
                if (obj instanceof Folder && (blockedFolders.size || blockedProjects.size)) checkBranch(obj,0)
                return obj
            })
            verify()
            // The host can report null when unfocused. Writing an empty
            // array is the documented way to remove focus.
            w.focus = resolved
            check(snapshot(),input.desired)
        }
        return JSON.stringify(snapshot())
    }
    """#

    static let program = #"""
    ObjC.import('Foundation')
    function run() {
        try {
            const bytes = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
            const raw = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(bytes, $.NSUTF8StringEncoding))
            const input = JSON.parse(raw)
            const app = Application('\#(OmniFocusScript.bundleID)')
            const current = () => {
                const list = app.defaultDocument.documentWindows()
                if (list.length !== 1) throw Error()
                const value = list[0].id()
                if (!Number.isSafeInteger(value) || value <= 0) throw Error()
                return value
            }
            const window = current()
            if (input.before && input.before.window !== window) throw Error()
            const command = `(\#(expression))(JSON.parse(` + JSON.stringify(raw) + '))'
            const focus = JSON.parse(app.evaluateJavascript(command))
            if (current() !== window) throw Error()
            return JSON.stringify({window,focus})
        } catch (_) { return JSON.stringify(null) }
    }
    """#
    static let targetLines = 2
    static let label = "在 OmniFocus 聚焦"
    static let restore = "恢复原聚焦范围"
    static let unknown = "窗口状态无法核实。请在 OmniFocus 检查聚焦范围，不会自动重试。"
}

struct OmniWindowFocusButton: View {
    let model: Workspace
    let key: OmniProjectIndex.Key
    @UIState private var open = false

    var body: some View {
        Button { open = true } label: { Label(OmniWindowFocus.label, systemImage: "scope") }
            .labelStyle(.iconOnly).help(OmniWindowFocus.label)
            .sheet(isPresented: $open) { OmniWindowFocusSheet(model: model, key: key).paperTint() }
    }
}

private struct OmniWindowFocusSheet: View {
    typealias Focus = OmniWindowFocus
    @ObservedObject var model: Workspace
    let key: OmniProjectIndex.Key
    @Environment(\.dismiss) private var dismiss
    @UIState private var original: Focus.State?
    @UIState private var destination: String?
    @UIState private var accessLost = false
    @UIState private var applied: Focus.State?
    @UIState private var issue: String?
    @UIState private var busy = false
    @UIState private var operation: Task<Void, Never>?
    @UIState private var version: UUID
    @UIState private var host: OmniWindowAccess.Host?
    @UIState private var permit: OmniAutomation.Permit

    init(model: Workspace, key: OmniProjectIndex.Key) {
        self.model = model
        self.key = key
        _version = State(initialValue: model.plans.generation)
        _permit = State(initialValue: model.omniRefresh.permit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(Focus.label).font(.headline)
            if let destination, !accessLost, model.companionEnabled, permit.current {
                Text(verbatim: destination).lineLimit(Focus.targetLines).help(destination)
            }
            Text("只调整当前文稿窗口的项目或文件夹范围。关闭后保留聚焦，可在关闭前恢复。")
            if let issue { Text(issue).foregroundStyle(.orange) }
            else if applied != nil { Text("已核对聚焦结果。") }
            else if let original { Text("原聚焦范围有 \(original.focus.count) 项。") }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                if issue == nil, original != nil, !accessLost, model.companionEnabled, permit.current {
                    Button(applied == nil ? Focus.label : Focus.restore) {
                        operation = Task { await run(readOnly: false) }
                    }.disabled(busy)
                }
            }
        }.padding(PlannerLayout.margin).frame(width: OmniWindowTasks.UI.width)
        .task { await run(readOnly: true) }
        .task {
            do { try await MaterialReviewStamp(model, customer: nil).monitorAccess(model.files) }
            catch {
                if !Task.isCancelled {
                    accessLost = true
                    issue = OmniWindowPolicy.changed.message
                    operation?.cancel()
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .onDisappear { operation?.cancel() }
    }

    private func run(readOnly: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let store = model.plans, scope = store.preferences.workScope
            guard let catalog = store.catalog, store.generation == version else { throw OmniSafety.stale }
            let target = try Focus.Target(key, catalog: catalog, scope: scope)
            let current = try OmniWindowAccess.Host.current()
            if readOnly { host = current }
            let prior = applied ?? original
            let desired = applied == nil ? [target] : original?.focus
            let request = Focus.Request(before: prior, desired: readOnly ? nil : desired, scope: scope)
            let data = try await model.planner.windowAccess.perform(.windowFocus, input: JSONEncoder().encode(request),
                model: model, permit: permit) {
                guard try OmniWindowAccess.Host.current() == host else { throw OmniWindowPolicy.changed }
                guard store.generation == version else { throw OmniSafety.stale }
            }
            let result = try await Task.detached(priority: .userInitiated) {
                let value = try JSONDecoder().decode(Focus.State.self, from: data)
                try value.validate(in: catalog, scope: scope)
                return value
            }.value
            try Task.checkCancellation()
            guard !accessLost, permit.current, model.companionEnabled, store.generation == version,
                  try OmniWindowAccess.Host.current() == host else { throw OmniWindowPolicy.changed }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            if readOnly {
                let name: String?
                switch target.kind {
                case .project: name = try catalog.projectFacets().first(where: { $0.id == target.id })?.fullName
                case .folder: name = try OmniFolderIndex(catalog: catalog).label(for: target.id)
                }
                guard let name else { throw OmniSafety.stale }
                destination = name + PlanPolicy.separator + target.id
                original = result
                return
            }
            guard result.window == prior?.window, result.focus == desired else { throw OmniWindowPolicy.changed }
            if applied != nil { dismiss() }
            else {
                applied = result
                if let app = NSRunningApplication(processIdentifier: current.pid), app.bundleURL == current.url {
                    _ = app.activate(options: [])
                }
            }
        } catch { issue = readOnly ? OmniWindowPolicy.host.message : Focus.unknown }
    }
}
