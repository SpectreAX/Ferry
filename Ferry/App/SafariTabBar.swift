import AppKit
import SwiftUI

/// What the tab bar shows, and what its clicks do. Owned by a `TabWindowController`.
final class TabBarStore: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id: UUID
        var title: String
        var edited: Bool
        var fileURL: URL?
    }

    struct Actions {
        weak var controller: TabWindowController?
        func select(_ id: UUID) { controller?.select(id) }
        func close(_ id: UUID) { controller?.closeTab(id) }
        func closeOthers(_ id: UUID) { controller?.closeOtherTabs(keeping: id) }
        func moveToNewWindow(_ id: UUID) { controller?.moveTabToNewWindow(id) }
        func move(_ id: UUID, to index: Int) { controller?.move(id, to: index) }
        func newTab() { FerryDocument.newTab() }
    }

    @Published private(set) var strip = TabStripModel()
    @Published private(set) var items: [Item] = []
    @Published var leadingInset: CGFloat = 78
    @Published var isKeyWindow = true
    /// How far the tab row is scrolled when the tabs don't all fit (trackpad, wheel, or to show the shown tab).
    @Published var scrollOffset: CGFloat = 0
    /// Set by the bar from its layout; scrolling stays within 0…this.
    var maxScrollOffset: CGFloat = 0
    var actions = Actions()

    /// Scrolls the row; false when there's nothing to scroll (the event can go elsewhere).
    @discardableResult
    func scroll(by delta: CGFloat) -> Bool {
        guard maxScrollOffset > 0 else { return false }
        scrollOffset = min(max(0, scrollOffset + delta), maxScrollOffset)
        return true
    }

    func update(strip: TabStripModel, items: [Item]) {
        if self.strip != strip {
            // A plain switch (same tabs, same order) is one animated change: the capsule glides and, in a compact
            // row, the two tabs resize with it on the same curve. Order changes have their own two-step animation.
            if self.strip.tabs == strip.tabs, self.strip.activeID != strip.activeID {
                withAnimation(.smooth(duration: 0.22)) { self.strip = strip }
            } else {
                self.strip = strip
            }
        }
        if self.items != items { self.items = items }
    }
}

/// The 38 pt bar at the top of a document window, in the style of Safari's compact tabs.
/// One document: just its name, centered (no tabs, no +). Two or more: equal-width tabs and a + button.
struct SafariTabBar: View {
    @ObservedObject var store: TabBarStore
    @State private var hoveredID: UUID?

    /// A tab being dragged: where it started in the row, its width, and how far the pointer has moved.
    private struct DragState: Equatable {
        let id: UUID
        let startX: CGFloat
        let width: CGFloat
        var translation: CGFloat
        var x: CGFloat { startX + translation }
    }

    @State private var drag: DragState?
    /// True while a drag gesture is live; turns false on its own when the gesture is cancelled (focus lost).
    @GestureState private var gestureActive = false

    /// Capsules 28 pt tall: the title bar's control height, centered on the window buttons.
    private let tabHeight: CGFloat = 28
    private let spacing: CGFloat = 3
    private let minTabWidth: CGFloat = 100
    /// Compact row (tabs don't fit at `minTabWidth`): other tabs are icons, the shown one keeps its name. An icon
    /// tab shares out the room left (never narrower than this: the × on the left and the icon in the middle must
    /// stay apart, one to close, the other to select).
    private let minIconTabWidth: CGFloat = 64
    private let compactTitleWidth: ClosedRange<CGFloat> = 140...220
    /// Where tabs are cut off by the row's ends, they fade out over this width.
    private let edgeFade: CGFloat = 18
    /// Room at both ends of the row for the glass edge and shadow.
    private let edgePadding: CGFloat = 4

    var body: some View {
        ZStack(alignment: .bottom) {
            WindowDragArea(menu: titleMenu)
            if store.strip.showsTabBar { tabRow } else { title }
        }
        .frame(height: TabWindowController.barHeight)
    }

    // MARK: One document

    private var title: some View {
        HStack(spacing: 5) {
            Image(systemName: "doc.text").font(.system(size: 13)).foregroundStyle(.tertiary)
            Text(store.items.first?.title ?? "").font(.system(size: 12.5, weight: .medium))
            if store.items.first?.edited == true {
                Text("— Edited").font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .foregroundStyle(store.isKeyWindow ? .primary : .secondary)
        .padding(.horizontal, store.leadingInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false) // clicks fall through to the drag area: move, double-click to zoom, right-click
    }

    private func titleMenu() -> NSMenu? {
        guard let url = store.items.first?.fileURL, !store.strip.showsTabBar else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: "Reveal in Finder", action: #selector(RevealTarget.reveal(_:)), keyEquivalent: "")
        item.target = RevealTarget.shared
        item.representedObject = url
        menu.addItem(item)
        return menu
    }

    // MARK: Tabs

    /// A tab's place in the row: its leading x and width.
    private struct Frame: Equatable {
        var x: CGFloat
        var width: CGFloat
        var midX: CGFloat { x + width / 2 }
    }

    /// Every tab's frame for an order. Equal widths when they fit; otherwise compact (icons, the shown tab wide).
    private struct RowLayout: Equatable {
        var order: [UUID]
        var frames: [UUID: Frame]
        var total: CGFloat
        var compact: Bool
    }

    private func layout(_ ids: [UUID], activeID: UUID?, viewport: CGFloat) -> RowLayout {
        let count = CGFloat(ids.count)
        let gaps = spacing * max(0, count - 1)
        let fitted = floor((viewport - 2 * edgePadding - gaps) / max(1, count))
        let compact = fitted < minTabWidth
        var widths: [UUID: CGFloat] = [:]
        if compact {
            let icons = CGFloat(ids.filter { $0 != activeID }.count)
            let available = viewport - 2 * edgePadding - gaps
            // The named tab is as wide as its name needs (within limits), and isn't squeezed to make room: when
            // the icons are at their narrowest, the row scrolls instead.
            let wide = activeID.map { id in compactWidth(for: store.items.first { $0.id == id }?.title ?? "") }
                ?? compactTitleWidth.lowerBound
            // Under `minTabWidth` either way (the row wouldn't be compact otherwise), so never wider than `wide`.
            let icon = icons > 0 ? max(minIconTabWidth, floor((available - wide) / icons)) : minIconTabWidth
            for id in ids { widths[id] = id == activeID ? wide : icon }
        } else {
            for id in ids { widths[id] = fitted }
        }
        var frames: [UUID: Frame] = [:]
        var x = edgePadding
        for id in ids {
            let width = widths[id] ?? fitted
            frames[id] = Frame(x: x, width: width)
            x += width + spacing
        }
        return RowLayout(order: ids, frames: frames, total: ids.isEmpty ? 2 * edgePadding : x - spacing + edgePadding,
                         compact: compact)
    }

    /// A compact row's named tab: its name, the icon beside it, the left slot and its balance, the insets.
    private func compactWidth(for title: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let name = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let chrome: CGFloat = 6 + 16 + 4 + 18 + 4 + 16 + 6 + 8 // insets, slot, icon + gap, balance, a little air
        return min(compactTitleWidth.upperBound, max(compactTitleWidth.lowerBound, name + chrome))
    }

    private var tabRow: some View {
        GeometryReader { geometry in
            // Leading space (inset), spacing before + (8), + (28), trailing margin (8): what's left shows the tabs.
            let viewport = max(0, geometry.size.width - store.leadingInset - 8 - 28 - 8)
            let row = layout(visualIDs(viewport: viewport), activeID: store.strip.activeID, viewport: viewport)
            let maxOffset = max(0, row.total - viewport)
            let offset = min(max(0, store.scrollOffset), maxOffset)
            HStack(spacing: 8) {
                Color.clear.frame(width: store.leadingInset - 8)
                // One view tree whether or not the tabs fit. When they don't, the row scrolls (trackpad, wheel;
                // see TabWindowController) and its cut-off ends fade out (an alpha mask: nothing drawn over the glass).
                Group {
                    if viewport > 0 {
                        strip(row: row, viewport: viewport)
                            .offset(x: -offset)
                            .animation(motion, value: store.strip.activeID)
                    }
                }
                .frame(width: viewport, height: TabWindowController.barHeight, alignment: .leading)
                .clipped()
                .mask { edgeMask(leading: offset > 0.5, trailing: offset < maxOffset - 0.5) }
                PlusButton { store.actions.newTab() }
                    .padding(.trailing, 8)
            }
            .frame(height: TabWindowController.barHeight)
            .onAppear { store.maxScrollOffset = maxOffset }
            .onChange(of: maxOffset) { _, new in
                store.maxScrollOffset = new
                if store.scrollOffset > new { store.scrollOffset = new }
            }
            .onChange(of: store.strip.activeID) { _, _ in revealShownTab(viewport: viewport) }
            .onChange(of: row.order) { _, _ in revealShownTab(viewport: viewport) }
        }
        .onChange(of: store.items.map(\.id)) { _, ids in
            // Added, closed or moved: what was under the pointer may be gone or elsewhere.
            hoveredID = nil
            if let drag, !ids.contains(drag.id) { self.drag = nil }
        }
        .onDisappear {
            settled = nil
            drag = nil
            hoveredID = nil
            store.scrollOffset = 0
        }
    }

    private func edgeMask(leading: Bool, trailing: Bool) -> some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: leading ? edgeFade : 0)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: trailing ? edgeFade : 0)
        }
    }

    /// Scrolls just enough to show the shown tab whole (after this update's layout, so a new tab is there).
    private func revealShownTab(viewport: CGFloat) {
        DispatchQueue.main.async {
            let row = layout(store.items.map(\.id), activeID: store.strip.activeID, viewport: viewport)
            guard drag == nil, let id = store.strip.activeID, let frame = row.frames[id] else { return }
            let maxOffset = max(0, row.total - viewport)
            var offset = min(max(0, store.scrollOffset), maxOffset)
            if frame.x - edgePadding - edgeFade < offset { offset = frame.x - edgePadding - edgeFade }
            if frame.x + frame.width + edgePadding + edgeFade > offset + viewport {
                offset = frame.x + frame.width + edgePadding + edgeFade - viewport
            }
            offset = min(max(0, offset), maxOffset)
            if abs(offset - store.scrollOffset) > 0.5 { withAnimation(motion) { store.scrollOffset = offset } }
        }
    }

    /// The order, shown tab and frames the tabs and the selection capsule last settled on (see `strip`).
    private struct Settled: Equatable {
        var layout: RowLayout
        var activeID: UUID?
    }

    @State private var settled: Settled?
    private let motion = Animation.smooth(duration: 0.22)

    /// The tabs at explicit positions over one persistent selection surface (a single Liquid Glass capsule on
    /// macOS 26+). The capsule is never re-created, so glass never fades in or out and there is never a second one.
    /// - A switch (same tabs, same order): the capsule glides; in a compact row the two tabs resize with it.
    /// - Tabs added, closed or reordered: for one update everything stays where it was (a closed tab is already
    ///   gone; a new one starts hidden at its slot), then tabs and capsule move together in one transaction, on one
    ///   curve. When a new tab is added and shown, the capsule glides there from the previously shown tab.
    /// - Dragging: the dragged tab is a solid capsule above the others; the glass capsule waits under it.
    /// - Resizing the window: nothing animates.
    private func strip(row: RowLayout, viewport: CGFloat) -> some View {
        let activeID = store.strip.activeID
        let items = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
        let holding = settled.map { $0.layout.order != row.order } ?? false // first update of an order change

        /// A tab's frame this update: its old one while holding (if it had one), else its new one.
        func frame(_ id: UUID) -> Frame {
            if holding, let old = settled?.layout.frames[id] { return old }
            return row.frames[id] ?? Frame(x: 0, width: 0)
        }

        let capsule: Frame? = activeID.flatMap { id -> Frame? in
            guard row.frames[id] != nil else { return nil }
            if let drag, drag.id == id { return Frame(x: drag.x, width: drag.width) } // under the solid one
            if holding, let settled, settled.layout.frames[id] == nil,
               let previous = settled.activeID, let from = settled.layout.frames[previous] {
                return from // a new tab: glide from the previously shown one
            }
            return frame(id)
        }
        let capsuleGlides = !holding && drag == nil
        let titleWidth = activeID.flatMap { row.frames[$0]?.width } ?? 0 // a compact row's one named tab
        return ZStack(alignment: .leading) {
            if let capsule {
                SelectionSurface(isKeyWindow: store.isKeyWindow)
                    .frame(width: capsule.width, height: tabHeight)
                    .offset(x: capsule.x)
                    .opacity(drag?.id == activeID && drag != nil ? 0 : 1)
                    .transaction { if !capsuleGlides { $0.animation = nil } }
                    .animation(motion, value: activeID) // a plain switch
                    .allowsHitTesting(false)
            }
            ForEach(Array(row.order.enumerated()), id: \.element) { index, id in
                if let item = items[id] {
                    let dragged = drag?.id == id
                    let place = dragged ? Frame(x: drag!.x, width: drag!.width) : frame(id)
                    let isNewHolding = holding && settled?.layout.frames[id] == nil
                    tab(item, width: place.width, titleWidth: titleWidth, compact: row.compact, dragged: dragged,
                        viewport: viewport,
                        divider: !row.compact && drag == nil && !holding && showsDivider(after: index, in: row.order))
                        .opacity(isNewHolding ? 0 : 1)
                        .position(x: place.x + place.width / 2, y: TabWindowController.barHeight / 2)
                        .zIndex(dragged ? 1 : 0)
                        .transaction { if dragged || holding { $0.animation = nil } } // under the pointer; or holding
                        .transition(.identity)
                }
            }
        }
        .frame(width: row.total, height: TabWindowController.barHeight, alignment: .leading)
        .onAppear { settled = Settled(layout: row, activeID: activeID) }
        .onChange(of: Settled(layout: row, activeID: activeID)) { old, new in
            if old.layout.order != new.layout.order {
                withAnimation(motion) { settled = new } // second update: tabs and capsule move together
            } else {
                settled = new // resizing or a plain switch: no extra animation
            }
        }
    }

    /// The order to draw: while dragging, the dragged tab already sits where it would land, so its neighbours
    /// slide aside as it crosses their middle.
    private func visualIDs(viewport: CGFloat) -> [UUID] {
        var ids = store.items.map(\.id)
        guard let drag, let from = ids.firstIndex(of: drag.id) else { return ids }
        ids.remove(at: from)
        ids.insert(drag.id, at: dropIndex(for: drag, viewport: viewport))
        return ids
    }

    /// Where the dragged tab would land: the slot it's closest to. (Not "after every tab whose middle it has
    /// passed": in a compact row the dragged tab is far wider than the icons, so its middle could never pass the
    /// first ones and they'd stay hidden under it.) With equal widths it's the same: a tab gives way at half-way.
    private func dropIndex(for drag: DragState, viewport: CGFloat) -> Int {
        let others = store.items.map(\.id).filter { $0 != drag.id }
        var best = 0, bestDistance = CGFloat.infinity
        for index in 0...others.count {
            var ids = others
            ids.insert(drag.id, at: index)
            let x = layout(ids, activeID: drag.id, viewport: viewport).frames[drag.id]?.x ?? 0
            if abs(x - drag.x) < bestDistance { (best, bestDistance) = (index, abs(x - drag.x)) }
        }
        return best
    }

    private func showsDivider(after index: Int, in order: [UUID]) -> Bool {
        guard index < order.count - 1 else { return false }
        return ![order[index], order[index + 1]].contains { $0 == store.strip.activeID || $0 == hoveredID }
    }

    private func tab(_ item: TabBarStore.Item, width: CGFloat, titleWidth: CGFloat, compact: Bool, dragged: Bool,
                     viewport: CGFloat, divider: Bool) -> some View {
        let active = item.id == store.strip.activeID
        let hovered = item.id == hoveredID && drag == nil
        return Group {
            if compact {
                // Both always there, cross-fading while the tab resizes: swapping one for the other would insert
                // views, and an inserted view appears at its final place instead of moving with the tab. The name
                // is laid out at the named width throughout (so it never re-truncates) and uncovered as it widens.
                ZStack {
                    iconContent(item, hovered: hovered && !active)
                        .frame(width: width) // not the (wider) name layer's width: the left slot would be cut off
                        .modifier(NameReveal(shown: active ? 1 : 0, isName: false))
                    titleContent(item, active: true, hovered: hovered && active, showsIcon: true)
                        .frame(width: max(titleWidth, width))
                        .modifier(NameReveal(shown: active ? 1 : 0, isName: true))
                        .allowsHitTesting(active)
                }
                .frame(width: width, height: tabHeight)
                .clipped()
            } else {
                titleContent(item, active: active, hovered: hovered, showsIcon: false)
            }
        }
        .frame(width: width, height: tabHeight)
        .background {
            if dragged {
                SolidSurface()
            } else {
                HoverSurface(visible: hovered && !active)
            }
        }
        .overlay(alignment: .trailing) {
            if divider {
                Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 14).offset(x: spacing / 2 + 0.5)
            }
        }
        .contentShape(Capsule())
        .onHover { inside in hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID) }
        .onTapGesture { store.actions.select(item.id) }
        // Measured in window coordinates: the tab itself moves with the drag, so in its own (.local) coordinates
        // every step would shrink the next reading and the tab would trail the pointer at about half speed.
        .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { value in
                // Where the tab sits once it's the shown one (in a compact row it widens to show its name).
                let base = layout(store.items.map(\.id), activeID: item.id, viewport: viewport)
                guard let start = base.frames[item.id] else { return }
                if drag?.id != item.id {
                    // As in Safari, dragging a tab also shows it (a click that moved a little still selects).
                    if store.strip.activeID != item.id { store.actions.select(item.id) }
                    drag = DragState(id: item.id, startX: start.x, width: start.width, translation: 0)
                }
                // Kept within the row, from the first slot to the last (as in Safari).
                let lowest = edgePadding - start.x, highest = base.total - edgePadding - start.width - start.x
                drag?.translation = min(max(value.translation.width, lowest), highest)
            }
            .onEnded { _ in
                guard let finished = drag else { return }
                let target = dropIndex(for: finished, viewport: viewport)
                let from = store.items.firstIndex { $0.id == finished.id }
                // The order and the end of the drag change together: the tab glides from the pointer into its
                // slot, the others are already in place. An ease-out: a spring would overshoot the slot.
                withAnimation(.easeOut(duration: 0.18)) {
                    if target != from { store.actions.move(finished.id, to: target) }
                    drag = nil
                }
            })
        .onChange(of: gestureActive) { _, live in
            // Cancelled (focus lost, a sheet): onEnded never runs. A normal end has already cleared `drag`.
            guard !live else { return }
            DispatchQueue.main.async { if drag != nil { withAnimation(.smooth(duration: 0.22)) { drag = nil } } }
        }
        .contextMenu {
            Button("Close Tab") { store.actions.close(item.id) }
            Button("Close Other Tabs") { store.actions.closeOthers(item.id) }
            Button("Move Tab to New Window") { store.actions.moveToNewWindow(item.id) }
            if let url = item.fileURL {
                Divider()
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
        .help(item.fileURL?.path ?? item.title)
    }

    /// A tab with its name: status slot (unsaved dot, × on hover), name centered, and in a compact row an icon.
    private func titleContent(_ item: TabBarStore.Item, active: Bool, hovered: Bool, showsIcon: Bool) -> some View {
        HStack(spacing: 4) {
            statusSlot(item, hovered: hovered)
            // One weight and one style for every tab, told apart by opacity: changing the weight or switching
            // between .primary and .secondary cross-fades two copies of the label (the new one starting near its
            // destination while the row still moves); opacity interpolates with the movement.
            HStack(spacing: 5) {
                if showsIcon { Image(systemName: "doc.text").font(.system(size: 12)) }
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.primary)
            .opacity(active ? 1 : 0.55)
            .frame(maxWidth: .infinity)
            Color.clear.frame(width: 16, height: 16) // balances the left slot so the title stays centered
        }
        .padding(.horizontal, 6)
    }

    /// A compact tab: the document icon in the middle, and the same slot as a named tab on the left (× under the
    /// pointer, a dot when unsaved), so closing and selecting are never the same spot.
    private func iconContent(_ item: TabBarStore.Item, hovered: Bool) -> some View {
        HStack(spacing: 4) {
            statusSlot(item, hovered: hovered)
            Image(systemName: "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .opacity(0.55)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: 16, height: 16) // balances the left slot so the icon stays centered
        }
        .padding(.horizontal, 6)
    }

    /// Unsaved: a blue dot. Pointer over the tab: × to close.
    @ViewBuilder private func statusSlot(_ item: TabBarStore.Item, hovered: Bool) -> some View {
        ZStack {
            if hovered {
                CloseButton { store.actions.close(item.id) }
            } else if item.edited {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            }
        }
        .frame(width: 16, height: 16)
    }
}

private struct CloseButton: View {
    let action: () -> Void
    @State private var hovered = false

    // A tap, not a Button: a button keeps the mouse until it's released, so a tab grabbed by its × (most of a
    // compact tab, under the pointer) couldn't be dragged. A tap gives way to the tab's drag once the pointer moves.
    var body: some View {
        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(hovered ? 0.1 : 0)))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { hovered = $0 }
            .help("Close Tab")
            .accessibilityElement()
            .accessibilityLabel("Close Tab")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

private struct PlusButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        if #available(macOS 26.0, *) {
            Button(action: action) {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 16, height: 16)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .help("New Tab (⌘T)")
        } else {
            Button(action: action) {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(hovered ? 0.07 : 0)))
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help("New Tab (⌘T)")
        }
    }
}

/// Under the shown tab: one Liquid Glass capsule on macOS 26+ (a single persistent view that moves, so there's
/// nothing to morph between tabs), a raised card on macOS 14–15. The tab's label is drawn above it, crisp.
private struct SelectionSurface: View {
    let isKeyWindow: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: Capsule())
        } else {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            shape.fill(colorScheme == .light ? Color.white.opacity(isKeyWindow ? 1 : 0.7) : Color.white.opacity(isKeyWindow ? 0.14 : 0.09))
                .shadow(color: .black.opacity(colorScheme == .light ? 0.12 : 0), radius: 2, y: 0.5)
                .overlay(shape.strokeBorder(Color.primary.opacity(colorScheme == .light ? 0.08 : 0.1), lineWidth: 0.5))
        }
    }
}

/// A compact tab's icon and name, one after the other rather than over each other: the outgoing one is gone by
/// mid-way, the incoming one appears after. Driven by the tab's own transaction, so it keeps the movement's curve.
private struct NameReveal: ViewModifier, Animatable {
    var shown: CGFloat // 0: the icon, 1: the name
    let isName: Bool
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func body(content: Content) -> some View {
        let opacity = isName ? (shown - 0.45) / 0.55 : (0.45 - shown) / 0.45
        content.opacity(min(1, max(0, opacity)))
    }
}

/// Under a tab being dragged: an opaque capsule (no glass), lifted above the others and covering them.
private struct SolidSurface: View {
    var body: some View {
        Capsule()
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
    }
}

/// The faint highlight under the pointer on a tab that isn't shown.
private struct HoverSurface: View {
    let visible: Bool

    var body: some View {
        if #available(macOS 26.0, *) {
            Capsule().fill(Color.primary.opacity(visible ? 0.06 : 0))
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(visible ? 0.055 : 0))
        }
    }
}

/// Empty title bar space: drag to move the window, double-click to zoom or minimize (as set in System Settings).
struct WindowDragArea: NSViewRepresentable {
    var menu: () -> NSMenu? = { nil }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.menuProvider = menu }

    final class DragView: NSView {
        var menuProvider: () -> NSMenu? = { nil }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                if action == "Minimize" { window.performMiniaturize(nil) } else if action != "None" { window.performZoom(nil) }
                return
            }
            window.performDrag(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? { menuProvider() }
        override var mouseDownCanMoveWindow: Bool { true }
    }
}

final class RevealTarget: NSObject {
    static let shared = RevealTarget()
    @objc func reveal(_ sender: NSMenuItem) {
        (sender.representedObject as? URL).map { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }
}
