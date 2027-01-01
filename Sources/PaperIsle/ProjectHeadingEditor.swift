import IsleCore
import SwiftUI

struct ProjectHeadingEditor: View {
    struct Submission {
        let edit: ProjectHeadings.Edit
        let current: @MainActor () -> Bool

        @MainActor func validate() throws {
            try Task.checkCancellation()
            guard current() else { throw PlanArchivePolicy.stale }
        }
    }

    private enum EditorMode: Equatable {
        case browsing
        case creating
        case renaming(UUID)
    }

    private enum FocusField: Hashable {
        case createTitle
        case renameTitle(UUID)
    }

    private enum Copy {
        static let title = ProjectHeadingUI.title
        static let taskPrefix = "当前任务  "
        static let unassigned = ProjectHeadingUI.none
        static let newHeading = "新建分节"
        static let titlePlaceholder = "输入分节名称"
        static let assignOnCreate = "创建后将当前任务移入此分节"
        static let createAction = "创建"
        static let saveAction = "保存"
        static let cancel = "取消"
        static let renameAction = "重命名"
        static let moveUpAction = "上移"
        static let moveDownAction = "下移"
        static let deleteAction = "删除分节…"
        static let moreActions = "更多操作"
        static let deleteConfirmTitle = "删除分节？"
        static let deleteConfirmAction = "删除分节"
        static let localOnlyNote = "仅在本机整理，删除分节会保留任务。"
        static let emptyTitleError = "分节名称不能为空。"
        static let multilineTitleError = "分节名称不能包含换行。"

        static func deleteConfirmMessage(_ headingTitle: String) -> String {
            "将从整个项目中删除分节“\(headingTitle)”。该分节下的任务会保留，并转为“未分节”。"
        }
    }

    private enum Symbol {
        static let project = "folder"
        static let checkmark = "checkmark"
        static let more = "ellipsis"
        static let add = "plus"
        static let rename = "pencil"
        static let moveUp = "arrow.up"
        static let moveDown = "arrow.down"
        static let delete = "trash"
        static let error = "exclamationmark.triangle.fill"
    }

    private enum Layout {
        static let sheetWidth: CGFloat = 440
        static let rowHeight: CGFloat = 38
        static let listMaxHeight: CGFloat = 260
        static let checkmarkWidth: CGFloat = 16
        static let rowVerticalPadding: CGFloat = 5
        static let menuButtonSize: CGFloat = 24
    }

    private let projectName: String
    private let taskTitle: String?
    private let headings: [ProjectHeadings.Heading]
    private let selected: UUID?
    private let directCreate: Bool
    private let member: UUID?
    private let submit: @MainActor (Submission) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: FocusField?

    @UIState private var mode: EditorMode
    @UIState private var draftTitle: String = ""
    @UIState private var assignOnCreate: Bool = true
    @UIState private var saving: Task<Void, Never>?
    @UIState private var errorMessage: String?
    @UIState private var pendingDelete: ProjectHeadings.Heading?

    init(
        projectName: String,
        taskTitle: String?,
        headings: [ProjectHeadings.Heading],
        selected: UUID?,
        member: UUID?,
        startCreating: Bool,
        submit: @escaping @MainActor (Submission) async throws -> Void
    ) {
        self.projectName = projectName
        self.taskTitle = taskTitle
        self.headings = headings
        self.selected = selected
        self.directCreate = startCreating || headings.isEmpty
        self.member = member
        self.submit = submit
        self._mode = UIState(wrappedValue: (startCreating || headings.isEmpty) ? .creating : .browsing)
    }

    private var isEditing: Bool {
        mode != .browsing
    }

    private var isDeleteConfirmPresented: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { presented in
                if !presented {
                    pendingDelete = nil
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            header
            Divider()
            if mode != .creating { headingList }
            createSection
            if let errorMessage {
                Label(errorMessage, systemImage: Symbol.error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .padding(PlannerLayout.margin)
        .frame(width: Layout.sheetWidth)
        .mistSheet()
        .disabled(saving != nil)
        .interactiveDismissDisabled(saving != nil)
        .onDisappear { saving?.cancel() }
        .onAppear {
            if mode == .creating {
                focusedField = .createTitle
            }
        }
        .onChange(of: draftTitle) { _, _ in
            if errorMessage != nil {
                errorMessage = nil
            }
        }
        .alert(
            Copy.deleteConfirmTitle,
            isPresented: isDeleteConfirmPresented,
            presenting: pendingDelete
        ) { heading in
            Button(Copy.deleteConfirmAction, role: .destructive) {
                pendingDelete = nil
                perform(.delete(heading.id))
            }
            Button(Copy.cancel, role: .cancel) {
                pendingDelete = nil
            }
        } message: { heading in
            Text(Copy.deleteConfirmMessage(heading.title))
        }
    }

    private var header: some View {
        let trimmedProject = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTask = taskTitle?.clean

        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                Text(Copy.title)
                    .font(.headline)
                    .foregroundStyle(Ink.primary)
                if !trimmedProject.isEmpty {
                    Spacer(minLength: MistLayout.interval)
                    Label(trimmedProject, systemImage: Symbol.project)
                        .font(.subheadline)
                        .foregroundStyle(Ink.secondary)
                        .lineLimit(ProjectHeadingUI.lineLimit)
                        .truncationMode(.middle)
                }
            }
            if let trimmedTask, !trimmedTask.isEmpty {
                Text("\(Copy.taskPrefix)\(trimmedTask)")
                    .font(.caption)
                    .foregroundStyle(Ink.secondary)
                    .lineLimit(ProjectHeadingUI.lineLimit)
                    .truncationMode(.middle)
            }
        }
    }

    private var headingList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                if let member { assignment(nil, member: member) }
                ForEach(Array(headings.enumerated()), id: \.element.id) { index, heading in
                    if mode == .renaming(heading.id) {
                        renameRow(for: heading.id)
                    } else {
                        HStack(spacing: MistLayout.interval) {
                            if let member {
                                assignment(heading, member: member)
                            } else {
                                Text(verbatim: heading.title)
                                    .lineLimit(ProjectHeadingUI.lineLimit)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .help(heading.title)
                            }
                            headingMenu(for: heading, index: index)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(Layout.listMaxHeight, Layout.rowHeight * CGFloat(headings.count + (member == nil ? 0 : 1))))
    }

    private func assignment(_ heading: ProjectHeadings.Heading?, member: UUID) -> some View {
        let isSelected = selected == heading?.id
        let title = heading?.title ?? Copy.unassigned
        return Button {
            guard !isSelected else { return }
            perform(.assign(member, to: heading?.id))
        } label: {
            HStack(spacing: MistLayout.interval) {
                selectionIndicator(isSelected: isSelected)
                Text(verbatim: title)
                    .foregroundStyle(heading == nil && !isSelected ? Ink.secondary : Ink.primary)
                    .lineLimit(ProjectHeadingUI.lineLimit)
                Spacer(minLength: .zero)
            }
            .padding(.vertical, Layout.rowVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isEditing)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(title)
    }

    private func selectionIndicator(isSelected: Bool) -> some View {
        Image(systemName: Symbol.checkmark)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Ink.accent)
            .opacity(isSelected ? 1 : 0)
            .frame(width: Layout.checkmarkWidth, alignment: .center)
    }

    private func headingMenu(for heading: ProjectHeadings.Heading, index: Int) -> some View {
        Menu {
            Button {
                beginRenaming(heading)
            } label: {
                Label(Copy.renameAction, systemImage: Symbol.rename)
            }
            Divider()
            Button {
                perform(.move(heading.id, .up))
            } label: {
                Label(Copy.moveUpAction, systemImage: Symbol.moveUp)
            }
            .disabled(index == headings.startIndex)
            Button {
                perform(.move(heading.id, .down))
            } label: {
                Label(Copy.moveDownAction, systemImage: Symbol.moveDown)
            }
            .disabled(heading.id == headings.last?.id)
            Divider()
            Button(role: .destructive) {
                pendingDelete = heading
            } label: {
                Label(Copy.deleteAction, systemImage: Symbol.delete)
            }
        } label: {
            Image(systemName: Symbol.more)
                .foregroundStyle(Ink.secondary)
                .frame(width: Layout.menuButtonSize, height: Layout.menuButtonSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isEditing)
        .accessibilityLabel(Copy.moreActions)
    }

    private func renameRow(for id: UUID) -> some View {
        HStack(spacing: MistLayout.interval) {
            TextField(Copy.titlePlaceholder, text: $draftTitle)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .renameTitle(id))
                .onSubmit { submitRename(id) }
            Button(Copy.saveAction) {
                submitRename(id)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button(Copy.cancel) {
                cancelEditing()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.vertical, Layout.rowVerticalPadding)
    }

    @ViewBuilder
    private var createSection: some View {
        if mode == .creating {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                HStack(spacing: MistLayout.interval) {
                    TextField(Copy.titlePlaceholder, text: $draftTitle)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .createTitle)
                        .onSubmit(submitCreate)
                    Button(Copy.createAction, action: submitCreate)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button(Copy.cancel, action: cancelEditing)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                }
                if member != nil {
                    Toggle(Copy.assignOnCreate, isOn: $assignOnCreate)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .foregroundStyle(Ink.secondary)
                }
            }
        } else {
            Button(action: beginCreating) {
                Label(Copy.newHeading, systemImage: Symbol.add)
                    .foregroundStyle(Ink.accent)
            }
            .buttonStyle(.plain)
            .disabled(isEditing)
        }
    }

    private var footer: some View {
        HStack(spacing: MistLayout.gap) {
            Text(Copy.localOnlyNote)
                .font(.caption)
                .foregroundStyle(Ink.secondary)
            Spacer(minLength: MistLayout.interval)
            if !isEditing {
                Button(Copy.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func beginCreating() {
        pendingDelete = nil
        errorMessage = nil
        draftTitle = ""
        assignOnCreate = true
        mode = .creating
        focusedField = .createTitle
    }

    private func beginRenaming(_ heading: ProjectHeadings.Heading) {
        pendingDelete = nil
        errorMessage = nil
        draftTitle = heading.title
        mode = .renaming(heading.id)
        focusedField = .renameTitle(heading.id)
    }

    private func cancelEditing() {
        if directCreate { dismiss(); return }
        errorMessage = nil
        draftTitle = ""
        focusedField = nil
        mode = .browsing
    }

    private func submitCreate() {
        guard let title = validatedTitle() else { return }
        perform(.create(title, member: assignOnCreate ? member : nil))
    }

    private func submitRename(_ id: UUID) {
        guard let title = validatedTitle() else { return }
        perform(.rename(id, title))
    }

    private func validatedTitle() -> String? {
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            errorMessage = Copy.emptyTitleError
            return nil
        }
        if draftTitle.rangeOfCharacter(from: .newlines) != nil {
            errorMessage = Copy.multilineTitleError
            return nil
        }
        do {
            try ProjectHeadings.checkTitle(trimmed)
            return trimmed
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func perform(_ edit: ProjectHeadings.Edit) {
        guard saving == nil else { return }
        errorMessage = nil
        let input = draftTitle, assign = assignOnCreate, editing = mode
        let submission = Submission(edit: edit) {
            editing == mode && input.utf8.elementsEqual(draftTitle.utf8) && assign == assignOnCreate
        }
        saving = Task { @MainActor in
            defer { saving = nil }
            do {
                try await submit(submission)
                guard !Task.isCancelled else { return }
                guard submission.current() else { throw PlanArchivePolicy.savedWithNewInput }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
