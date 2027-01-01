import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    func filters(_ page: PlanProjection, backlogCount: Int, unfinishedCount: Int) -> some View {
        let spacing = plain ? Layout.Plain.filterSpacing : MistLayout.gap
        let narrow = plannerWorkWidth < Layout.min.width
        let showTags = group == .tag && !page.chooserBuckets.isEmpty
        let layout = scrollsWeek
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: MistLayout.gap))
            : AnyLayout(HStackLayout(spacing: spacing))
        return layout {
            filterChoices(page, unfinishedCount: unfinishedCount, showTags: showTags, spacing: spacing)
            filterControls(page, backlogCount: backlogCount, narrow: narrow, spacing: spacing)
        }
    }

    private func filterChoices(_ page: PlanProjection, unfinishedCount: Int, showTags: Bool,
                               spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Menu {
                ForEach(PlanGroup.allCases) { option in
                    Button {
                        guard option != group else { return }
                        perform {
                            var next = store.preferences
                            next.group = option
                            try store.configure(next)
                            filter.selected.removeAll()
                        }
                    } label: {
                        if group == option { Label(option.label, systemImage: "checkmark") }
                        else { Text(option.label) }
                    }
                }
                if model.omniEnabled, store.catalog != nil {
                    Divider()
                    Button(CustomerUI.title) { dialog = .customer }
                }
            } label: { Text("按" + group.label) }.planMenu(plain: plain)
            pill("全部", page.count, selected: page.selected.isEmpty && !request.onlyUnfinished && request.activeBreakdown == nil) {
                filter.selected.removeAll()
                weekBreakdown = nil
                if filter.scope != .review { onlyUnfinished = false }
            }.fixedSize()
            if filter.scope != .review {
                pill(Layout.unfinished, unfinishedCount, selected: onlyUnfinished) {
                    clearFeedback()
                    focusedTaskID = nil
                    weekBreakdown = nil
                    onlyUnfinished.toggle()
                    PlanArchivePolicy.log.debug("Calendar unfinished filter changed, active \(onlyUnfinished, privacy: .public)")
                }.fixedSize().help(Layout.unfinishedHelp)
            }
            if showTags || !page.buckets.isEmpty {
                // Keep a single set of controls. A dynamic ForEach of alternative
                // button rows in ViewThatFits can cycle when macOS asks for AXChildren.
                GeometryReader { area in
                    let limit = PlanProjectStrip.limit(for: page.buckets, selected: page.selected,
                                                       width: area.size.width, spacing: spacing,
                                                       plain: plain, group: group, showTags: showTags)
                    HStack(spacing: spacing) {
                        choices(page, limit: limit, showTags: showTags)
                    }
                    .frame(height: Layout.stripHeight)
                }.frame(minWidth: ControlLayout.width)
            } else {
                Spacer(minLength: .zero)
            }
        }
        .frame(height: Layout.stripHeight)
    }

    private func filterControls(_ page: PlanProjection, backlogCount: Int, narrow: Bool,
                                spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            if !narrow, group == .project { projectDisplayMenu }
            if filter.scope != .review && (model.omniEnabled || !store.dependencies.isEmpty) {
                Button {
                    filter.hideUnavailable.toggle()
                } label: {
                    Image(systemName: filter.hideUnavailable ? "eye.slash.fill" : "eye")
                        .foregroundStyle(filter.hideUnavailable ? Ink.accent : Ink.secondary)
                        .navigationTarget()
                }
                .buttonStyle(.plain)
                .help(filter.hideUnavailable ? "已隐藏不可用任务（推迟/阻塞/暂停）" : "隐藏不可用任务（推迟/阻塞/暂停）")
                .accessibilityLabel(filter.hideUnavailable ? "显示不可用任务" : "隐藏不可用任务")
            }
            if filter.scope == .day {
                Picker("日视图模式", selection: $dayMode) {
                    Text("清单").tag("list")
                    Text("时间轴").tag("timeline")
                }
                .navigationSegments().fixedSize()
                if dayMode == PlanRequest.dayTimeline && inspector.item == nil && plannerWorkWidth >= Layout.dayRailThreshold {
                    Button { dayBacklogOpen.toggle() } label: {
                        Image(systemName: "sidebar.left")
                            .foregroundStyle(dayBacklogOpen ? Ink.accent : Ink.secondary)
                            .navigationTarget()
                    }
                    .buttonStyle(.plain)
                    .help("展开或收起时间轴待排栏")
                }
                if compact {
                    IconButton(Layout.morningIcon, Layout.morning) { dialog = .dayMorning }
                    IconButton(Layout.eveningIcon, Layout.evening) { dialog = .dayEvening }
                } else {
                    Button { dialog = .dayMorning } label: { Text(Layout.morning).navigationTarget() }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    Button { dialog = .dayEvening } label: { Text(Layout.evening).navigationTarget() }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                }
            }
            if filter.scope == .week {
                Picker("周视图模式", selection: $weekMode) {
                    Text("任务列").tag("columns")
                    Text("时间网格").tag("grid")
                }
                .navigationSegments().fixedSize()
                Button(action: toggleBacklogRail) {
                    HStack(spacing: MistLayout.verticalInset) {
                        Image(systemName: "sidebar.right")
                        if !compact { Text("待排栏") }
                        if backlogCount > .zero {
                            Text("\(backlogCount)").font(.caption.monospacedDigit())
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, MistLayout.gap)
                    .frame(height: Layout.stripHeight)
                    .foregroundStyle(backlogVisible ? Ink.sheet : Ink.primary)
                    .background(backlogVisible ? Ink.accent : Ink.sheet, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(backlogVisible ? Ink.accent : Ink.edge, lineWidth: MistLayout.separator)
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("展开或收起右侧待排任务栏")
            }
            if request.supportsInline {
                Menu {
                    PlannerSortChoices(raw: $calendarSortRaw) { focusedTaskID = nil }
                } label: {
                    Image(systemName: PlannerDisplayPolicy.sortSymbol).navigationTarget()
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(entering)
                .help(TaskBoardUI.sortTitle + PlanPolicy.separator +
                      PlannerDisplayPolicy.label(TaskBoardSortPreset.resolve(calendarSortRaw), board: false))
                .accessibilityLabel(TaskBoardUI.sortTitle)
            }
            if showsCalendarSync {
                CalendarSyncIndicator(controller: calendarSync, compact: compact) { openCalendarSync(filter: $0) }
                    .disabled(!canOpenCalendarSync)
            }
            if includeCalendar {
                IconButton(CalendarBusyFeed.readable ? "calendar.badge.clock" : "calendar.badge.exclamationmark",
                           CalendarBusyFeed.readable ? "刷新日历忙碌时段" : "检查日历读取权限") {
                    if CalendarBusyFeed.readable {
                        NotificationCenter.default.post(name: CalendarBusyFeed.refresh, object: calendarSync)
                    } else {
                        calendarFirst = true
                        capacityPopover = true
                    }
                }
            }
            Button { calendarFirst = false; capacityPopover = true } label: {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .foregroundStyle(store.preferences.capacitySettings != nil ? Ink.accent : Ink.secondary)
                    .navigationTarget()
            }
            .buttonStyle(.plain)
            .help(PlanCapacityPopover.help)
            .accessibilityLabel("每日容量设置")
            if narrow {
                Menu {
                    if filter.customer == nil { sourceMenu }
                    if group == .project { projectDisplayMenu }
                    Button(Layout.labelSettings) { dialog = .settings(page.tree) }
                } label: {
                    Image(systemName: Layout.compactChooserIcon).navigationTarget()
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize().help(Layout.compactFilters).accessibilityLabel(Layout.compactFilters)
            } else {
                IconButton("slider.horizontal.3", Layout.labelSettings) { dialog = .settings(page.tree) }
                if filter.customer == nil { sourceMenu }
            }
        }
        .frame(height: Layout.stripHeight)
    }

    var sourceMenu: some View {
        Menu {
            Button("全部来源") { filter.source = nil; filter.selected.removeAll() }
            Divider()
            ForEach(PlanOrigin.allCases.filter { $0 != .omniFocus || model.omniEnabled }) { origin in
                Button(origin.label) { filter.source = origin; filter.selected.removeAll() }
            }
        } label: {
            Text(filter.source?.label ?? "全部来源")
        }.planMenu(plain: plain)
    }

    private var projectDisplayMenu: some View {
        Menu {
            Picker(PlanProjectDisplay.label, selection: $model.appearance.projectDisplay) {
                ForEach(PlanProjectDisplay.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }.pickerStyle(.inline)
        } label: {
            Text(PlanProjectDisplay.label)
        }
        .planMenu(plain: plain)
        .help(Layout.projectDisplayHelp)
        .accessibilityValue(model.appearance.projectDisplay.title)
    }

    @ViewBuilder private func choices(_ page: PlanProjection, limit: Int, showTags: Bool) -> some View {
        let visible = page.buckets.prefix(limit)
        ForEach(visible) { choice in
            pill(choice.label, choice.count, selected: page.selected.contains(choice.id), pin: choice.pinned,
                 project: group == .project) {
                if filter.selected.remove(choice.id) == nil { filter.selected.insert(choice.id) }
            }
            .help(choice.displayPath + Layout.unionHint)
            .accessibilityLabel(Text(verbatim: choice.displayPath))
            .accessibilityValue(Text(String(choice.count)))
        }
        if showTags || page.buckets.count > limit {
            let others = page.selected.subtracting(visible.map(\.id))
            let title = showTags ? Layout.tagChooser : Layout.moreGroups
            let label = PlanProjectStrip.chooserTitle(title, hidden: others.count)
            Button { dialog = .groups(page.chooserBuckets) } label: {
                ViewThatFits(in: .horizontal) {
                    Text(label).fixedSize()
                    Image(systemName: Layout.compactChooserIcon)
                }.navigationTarget()
            }
            .foregroundStyle(others.isEmpty ? Ink.secondary : Ink.accent).buttonStyle(.plain)
            .accessibilityLabel(label).help(showTags ? Layout.tagChooserHelp : label)
        }
    }

    private func pill(_ label: String, _ count: Int, selected: Bool, pin: Bool = false,
                      project: Bool = false, action: @escaping () -> Void) -> some View {
        let width = PlanProjectStrip.labelWidth(label, group: group)
        let active = plain ? Ink.primary : Ink.accent
        return Button(action: action) {
            HStack(spacing: MistLayout.verticalInset) {
                if pin { Image(systemName: "pin.fill").font(.caption2) }
                Text(verbatim: label).lineLimit(1)
                    .truncationMode(project ? .middle : .tail)
                    .frame(maxWidth: width)
                Text("\(count)").font(.caption.monospacedDigit()).fixedSize()
                    .foregroundStyle(plain ? (selected ? Ink.sheet.opacity(Layout.Plain.countTint) : Ink.secondary)
                                           : (selected ? Ink.sheet : Ink.primary))
            }.font(plain ? .body : .callout)
                .padding(.horizontal, MistLayout.interval).frame(height: Layout.stripHeight)
                .foregroundStyle(selected ? Ink.sheet : Ink.primary)
                .background(selected ? active : Ink.sheet, in: Capsule())
                .overlay { Capsule().strokeBorder(selected ? active : Ink.edge, lineWidth: MistLayout.separator) }
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension View {
    @ViewBuilder func planMenu(plain: Bool) -> some View {
        if plain {
            menuStyle(.borderlessButton).foregroundStyle(Ink.secondary).fixedSize()
        } else {
            fixedSize()
        }
    }
}
