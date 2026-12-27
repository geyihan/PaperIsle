import Foundation
import IsleCore

extension MeetingReconciliation {
    /// Only rows from this occurrence participate. Keep hidden and unfinished
    /// rows in the position index so their source lines cannot be reassigned.
    struct Index: Sendable {
        private typealias Rule = MeetingActionLedgerPolicy
        let ledger: MeetingActionLedger
        let rows: [Row]
        private let claims: [UUID: MeetingActionBinding]

        init(ledger: MeetingActionLedger, key: EntryKey, occurrence: String, body: String,
             items: [PlanItem], links: [TaskLink] = [], catalog: OmniCatalog? = nil,
             work: PlanWorkScope = .init(), lastSync: Date? = nil, enabled: Bool = true,
             hasPlanArchive: Bool = false) throws {
            guard LibraryFormat.validDigest(occurrence), body.utf8.count <= Policy.maxRecord, !body.clean.isEmpty,
                  !ledger.rows.contains(where: { ($0.key == key) != ($0.occurrence == occurrence) })
            else { throw Rule.stale }
            let bindings = ledger.rows.filter { $0.key == key }
            let actions = try MeetingActionLocator.parse(body)
            let locations = try MeetingActionLocator.resolve(bindings.map(\.anchor), in: actions)
            let directory = try Directory(key: key, items: items, links: links, catalog: enabled ? catalog : nil,
                                          work: work, lastSync: lastSync, enabled: enabled)
            let matches = try bindings.map { try directory.match($0) }
            var owners = [Int: UUID](), protected = Set<String>()
            for (binding, pair) in zip(bindings, zip(locations, matches)) {
                let (location, match) = pair
                switch location {
                case .exact(let row), .candidate(let row):
                    guard owners.updateValue(binding.id, forKey: row.id) == nil else { throw Rule.duplicate }
                case .ambiguous, .missing:
                    if match.status != .bound || binding.state == .reserved || binding.reviewIdentity == nil {
                        protected.insert(binding.anchor.titleDigest)
                    }
                }
            }
            let available = actions.filter { !protected.contains($0.anchor.titleDigest) }
            let free = available.filter { owners[$0.id] == nil }
            var rows = [Row](), claims = [UUID: MeetingActionBinding]()
            for (binding, pair) in zip(bindings, zip(locations, matches)) {
                try Task.checkCancellation()
                let (location, match) = pair
                let choices: [MeetingActionLocator.Row]
                switch location {
                case .exact: choices = []
                case .candidate where match.status == .bound:
                    choices = available.filter { owners[$0.id] == nil || owners[$0.id] == binding.id }
                default: choices = match.status == .bound ? free : []
                }
                claims[binding.id] = match.claim
                let remote: Bool
                switch binding.task {
                case .local: remote = false
                case .remote: remote = true
                }
                rows.append(Row(id: binding.id, line: binding.anchor.lineNumber, location: location,
                                remote: remote, status: match.status, taskTitle: match.title, project: match.project,
                                instance: match.instance, choices: choices,
                                deletedLocal: match.deletedLocal && hasPlanArchive, remoteUnlink: match.remoteUnlink))
            }
            self.ledger = ledger
            self.rows = rows
            self.claims = claims
        }

        @discardableResult
        func apply(_ action: Action, verify: () throws -> Void = {}) throws -> MeetingActionLedger {
            try Task.checkCancellation()
            guard let row = rows.first(where: { $0.id == action.id }), let original = ledger[row.id]
            else { throw Rule.stale }
            switch action {
            case .claim:
                guard row.status == .claimable || row.status == .moved, let next = claims[row.id]
                else { throw Rule.stale }
                return try ledger.update(next, replacing: original, verify: verify)
            case .relocate(_, let line):
                guard row.status == .bound, let selected = row.choices.first(where: { $0.id == line })
                else { throw Rule.stale }
                var next = original
                next.anchor = selected.anchor
                return try ledger.update(next, replacing: original, verify: verify)
            case .unlink:
                guard row.canUnlink, original.state == .bound else { throw Rule.stale }
                if row.remoteUnlink != nil {
                    guard case .remote(_, _?) = original.task, row.instance == original.reviewIdentity
                    else { throw Rule.stale }
                }
                return try ledger.unlink(original, verify: verify)
            case .release:
                guard row.status == .orphaned, original.state == .reserved else { throw Rule.stale }
                return try ledger.unlink(original, verify: verify)
            }
        }
    }

    private struct Match {
        let status: Status
        var title: String?
        var project: String?
        var instance: UUID?
        var claim: MeetingActionBinding?
        var deletedLocal = false
        var remoteUnlink: RemoteUnlink?
    }

    /// Match identities before exposing a title or path. Normalized text is
    /// never a lookup key, even for a reservation interrupted before its receipt.
    private struct Directory {
        let enabled: Bool
        let lastSync: Date?
        let catalog: OmniCatalog?
        let scope: MeetingTaskScope
        private var byID = [UUID: PlanItem]()
        private var remote = [String: PlanItem]()
        private var links = [UUID: TaskLink]()
        private var series = Set<String>()
        private var repeatingProjects = Set<String>()
        private var instances = [UUID: UUID]()
        private var receipts = [String: UUID]()
        private var occupiedTitles = Set<String>()

        init(key: EntryKey, items: [PlanItem], links: [TaskLink], catalog: OmniCatalog?, work: PlanWorkScope,
             lastSync: Date?, enabled: Bool) throws {
            guard items.count <= PlanPolicy.maxItems, links.count <= TaskLinkArchivePolicy.maxItems
            else { throw PlanArchivePolicy.full }
            try PlanPolicy.validateDate(lastSync)
            try catalog?.validate(items: items)
            self.enabled = enabled
            self.catalog = catalog
            self.lastSync = lastSync
            scope = try MeetingTaskScope(catalog: catalog, work: work)
            for item in items {
                try Task.checkCancellation()
                try item.validate()
                guard byID.updateValue(item, forKey: item.id) == nil,
                      instances.updateValue(item.id, forKey: item.reviewIdentity) == nil
                else { throw PlanArchivePolicy.invalidSync }
                if item.key == key, item.origin != .markdown { occupiedTitles.insert(Self.digest(item.title)) }
                if let id = item.remoteID {
                    guard remote.updateValue(item, forKey: id) == nil else { throw PlanArchivePolicy.invalidSync }
                    if let source = TaskLinkPolicy.occurrenceSource(id) { series.insert(source) }
                }
            }
            for link in links {
                try Task.checkCancellation()
                try link.validate()
                guard self.links.updateValue(link, forKey: link.id) == nil,
                      link.remoteID.map({ receipts.updateValue(link.id, forKey: $0) == nil }) ?? true
                else { throw TaskLinkArchivePolicy.unavailable }
                if link.key == key { occupiedTitles.insert(Self.digest(link.title)) }
            }
            for project in catalog?.projects ?? [] where project.repeating == true {
                repeatingProjects.insert(project.id)
            }
        }

        private static func digest(_ title: String) -> String {
            LibraryFormat.sha(Data(Organization.key(title).utf8))
        }

        // A title can veto release, never identify a task. Even a missing
        // task/link cannot establish non-delivery. The sheet also requires a
        // manual host check and a separate destructive confirmation.
        private func absent(_ original: MeetingActionBinding, slot: UUID) throws -> Match {
            guard byID[slot] == nil, instances[slot] == nil, links[slot] == nil,
                  !occupiedTitles.contains(original.anchor.titleDigest) else { return Match(status: .missing) }
            let deletedLocal = original.task == .local(id: slot) && original.state == .bound &&
                original.reviewIdentity == slot
            guard deletedLocal || (original.state == .reserved && original.reviewIdentity == nil)
            else { return Match(status: .missing) }
            if case .remote = original.task, lastSync == nil || catalog == nil { return Match(status: .unsynced) }
            guard scope.allows(original.projectID),
                  try scope.folderPath(for: original.projectID) == original.folderPath,
                  original.customerID.map({ scope.directory?.label(for: $0) != nil }) ?? true
            else { return Match(status: .restricted) }
            // Keep this state ineligible for recovery, relocation and checkbox
            // writes. Only the explicitly confirmed unlink may remove the row.
            if deletedLocal { return Match(status: .missing, deletedLocal: true) }
            return Match(status: .orphaned)
        }

        // A retired reference can only be removed. It cannot claim the new
        // instance, disclose its title, move a source line or write a checkbox.
        private func retirement(_ original: MeetingActionBinding) throws -> Match? {
            guard original.state == .bound, let instance = original.reviewIdentity,
                  case let .remote(slot, id?) = original.task, let catalog, let lastSync,
                  let current = remote[id], current.anchor == nil, scope.includes(current),
                  catalog.completionStates?[id]?.past == false,
                  current.project?.id == original.projectID,
                  try scope.folderPath(for: original.projectID) == original.folderPath,
                  original.customerID.map({ original.folderPath?.contains($0) == true &&
                      scope.directory?.label(for: $0) != nil }) ?? true else { return nil }
            let retained = links[slot] != nil
            if !retained, byID[slot] != nil || instances[slot] != nil { return nil }
            if let linkID = receipts[id], let link = links[linkID] {
                guard !retained || slot == link.id, link.key == original.key, link.anchor == nil,
                      current.key == original.key, link.status != .missing,
                      let observed = link.observedAt, observed <= lastSync else { return nil }
            } else {
                guard !retained, current.key == nil else { return nil }
            }
            if current.reviewIdentity == instance {
                guard !retained else { return nil }
                return Match(status: .missing, instance: instance, remoteUnlink: .detached)
            }
            if let owner = instances[instance] {
                // The synchronizer transfers a proven timeline to its own
                // historical occurrence. An unrelated or missing owner vetoes it.
                guard current.reviewID != nil, let past = byID[owner], let copy = past.remoteID, !past.missing,
                      TaskLinkPolicy.isOccurrence(copy, of: id), catalog.completionStates?[copy]?.past == true,
                      past.reviewID == instance, past.status == .done, past.completed != nil,
                      catalog.taskMeta == nil || catalog.taskMeta?[copy]?.availability == .completed,
                      past.project?.id == original.projectID, past.key == nil, past.anchor == nil,
                      byID[instance] == nil || instance == current.id || instance == past.id else { return nil }
                return Match(status: .replaced, instance: instance, remoteUnlink: .historical)
            }
            // Clearing the plan copy loses its local UUIDs. Only the original
            // document link and receipt can prove continuity in a rebuilt plan.
            guard retained, byID[instance] == nil, current.reviewIdentity == current.id else { return nil }
            return Match(status: .replaced, instance: instance, remoteUnlink: .refreshed)
        }

        func match(_ original: MeetingActionBinding) throws -> Match {
            try Task.checkCancellation()
            var next = original
            let item: PlanItem
            switch original.task {
            case .local(let id):
                guard let local = byID[id] else { return try absent(original, slot: id) }
                guard local.origin == .local, local.reviewIdentity == id else { return Match(status: .replaced) }
                item = local
            case let .remote(linkID, receipt):
                guard enabled else { return Match(status: .restricted) }
                guard let link = links[linkID] else {
                    if let match = try retirement(original) { return match }
                    return try absent(original, slot: linkID)
                }
                guard link.key == original.key else { return Match(status: .replaced) }
                guard let id = link.remoteID else { return Match(status: .pending) }
                guard SOPRun.validID(id), receipt == nil || receipt == id else { return Match(status: .replaced) }
                if original.state == .reserved {
                    guard link.snapshotAt == nil, Self.digest(link.title) == original.anchor.titleDigest
                    else { return Match(status: .replaced) }
                }
                guard let catalog, let lastSync, let observed = link.observedAt, lastSync >= observed,
                      let states = catalog.completionStates else { return Match(status: .unsynced) }
                guard let synced = remote[id], !synced.missing else { return Match(status: .missing) }
                guard states[id] != nil else { return Match(status: .unsynced) }
                guard synced.anchor == link.anchor, ExistingTaskLink.isCurrent(id, catalog: catalog),
                      original.reviewIdentity != nil || firstInstance(id, in: catalog)
                else { return Match(status: .replaced) }
                if let instance = original.reviewIdentity, instance != synced.reviewIdentity,
                   let match = try retirement(original) { return match }
                next.task = .remote(linkID: linkID, remoteID: id)
                item = synced
            }
            guard item.key == original.key, original.reviewIdentity != nil || item.anchor == nil,
                  original.reviewIdentity == nil || original.reviewIdentity == item.reviewIdentity
            else { return Match(status: .replaced) }
            guard scope.includes(item) else { return Match(status: .restricted) }
            let project = item.project?.id, path = try scope.folderPath(for: project)
            // A local task may have been regrouped in the Gantt chart. The
            // old unassigned reference can be removed, never silently moved.
            if item.origin == .local, original.state == .bound, original.reviewIdentity == item.id,
               original.projectID == nil, let project, scope.allowsUnassigned, item.anchor == nil {
                return Match(status: .moved, title: item.title, project: scope.directory?.projectNames[project],
                             instance: item.reviewIdentity)
            }
            let moved = item.origin == .omniFocus && original.projectID == nil && project != nil
            // An inbox task may acquire a project only by explicit confirmation.
            // A customer-specific source cannot follow a project across branches.
            guard moved || (original.projectID == project && original.folderPath == path),
                  original.customerID.map({ path?.contains($0) == true && scope.directory?.label(for: $0) != nil }) ?? true
            else { return Match(status: .restricted) }
            next.projectID = project
            next.folderPath = path
            next.reviewIdentity = item.reviewIdentity
            next.state = .bound
            let status: Status = moved ? .moved : (next == original ? .bound : .claimable)
            return Match(status: status, title: item.title, project: project.flatMap { scope.directory?.projectNames[$0] },
                         instance: item.reviewIdentity, claim: status == .bound ? nil : next)
        }

        // Without a recorded instance a recurring source and its current child
        // are indistinguishable from the next execution of the same task.
        private func firstInstance(_ id: String, in catalog: OmniCatalog) -> Bool {
            var cursor: String? = id
            while let key = cursor {
                guard let task = remote[key], task.reviewID == nil, !series.contains(key),
                      task.project.map({ !repeatingProjects.contains($0.id) }) ?? true,
                      catalog.completionStates?[key]?.repeating == false else { return false }
                cursor = catalog.parents[key]
            }
            return true
        }
    }
}
