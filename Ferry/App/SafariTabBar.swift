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
    var actions = Actions()

    func update(strip: TabStripModel, items: [Item]) {
        if self.strip != strip { self.strip = strip }
        if self.items != items { self.items = items }
    }
}

/// The 38 pt bar at the top of a document window, in the style of Safari's compact tabs.
/// One document: just its name, centered (no tabs, no +). Two or more: equal-width tabs and a + button.
struct SafariTabBar: View {
    @ObservedObject var store: TabBarStore
    @State private var hoveredID: UUID?

    /// A tab being dragged: where it started and how far the pointer has moved.
    private struct DragState: Equatable {
        let id: UUID
        let startIndex: Int
        var translation: CGFloat
    }

    @State private var drag: DragState?
    /// True while a drag gesture is live; turns false on its own when the gesture is cancelled (focus lost).
    @GestureState private var gestureActive = false

    /// Capsules 28 pt tall: the title bar's control height, centered on the window buttons.
    private let tabHeight: CGFloat = 28
    private let spacing: CGFloat = 3
    private let minTabWidth: CGFloat = 100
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

    private var tabRow: some View {
        GeometryReader { geometry in
            // Leading space (inset), spacing before + (8), + (28), trailing margin (8): what's left shows the tabs.
            let viewport = max(0, geometry.size.width - store.leadingInset - 8 - 28 - 8)
            let count = CGFloat(store.items.count)
            let fitted = floor((viewport - 2 * edgePadding - spacing * (count - 1)) / count)
            let width = max(minTabWidth, fitted)
            HStack(spacing: 8) {
                Color.clear.frame(width: store.leadingInset - 8)
                // One view tree whether or not the tabs fit. When they don't, the row is shifted just enough to
                // keep the shown tab in view (no scroll view: its layout fought the explicitly placed tabs).
                Group {
                    if viewport > 0 {
                        strip(width: width)
                            .offset(x: -scrollOffset(width: width, viewport: viewport))
                            .animation(motion, value: store.strip.activeID)
                            .animation(motion, value: settled)
                    }
                }
                .frame(width: viewport, height: TabWindowController.barHeight, alignment: .leading)
                .clipped()
                PlusButton { store.actions.newTab() }
                    .padding(.trailing, 8)
            }
            .frame(height: TabWindowController.barHeight)
            .onChange(of: scrollOffset(width: width, viewport: viewport)) { _, offset in scrolled = offset }
        }
        .onChange(of: store.items.map(\.id)) { _, ids in
            // Added, closed or moved: what was under the pointer may be gone or elsewhere.
            hoveredID = nil
            if let drag, !ids.contains(drag.id) { self.drag = nil }
        }
        .onDisappear {
            settled = nil
            scrolled = 0
            drag = nil
            hoveredID = nil
        }
    }

    /// How far the row is shifted: the last shift, moved only as much as it takes to show the shown tab whole,
    /// and never past either end.
    private func scrollOffset(width: CGFloat, viewport: CGFloat) -> CGFloat {
        let order = visualOrder(width: width)
        let ids = order.map(\.id)
        let count = ids.count
        let total = 2 * edgePadding + CGFloat(count) * width + CGFloat(max(0, count - 1)) * spacing
        let maxOffset = max(0, total - viewport)
        guard maxOffset > 0 else { return 0 }
        var offset = min(scrolled, maxOffset)
        if let settled, settled.order != ids { return offset } // wait for the second update before scrolling to a new tab
        if let id = store.strip.activeID, let index = order.firstIndex(where: { $0.id == id }) {
            let start = CGFloat(index) * (width + spacing) // includes the leading edge padding's room
            let end = start + width + 2 * edgePadding
            if start < offset { offset = start }
            if end > offset + viewport { offset = end - viewport }
        }
        return min(max(0, offset), maxOffset)
    }

    /// The order, active tab, and width the tabs and the selection capsule last settled on (see `strip`).
    private struct Settled: Equatable {
        var order: [UUID]
        var activeID: UUID?
        var width: CGFloat
    }

    @State private var settled: Settled?
    /// The row's last shift when the tabs don't all fit (see `scrollOffset`).
    @State private var scrolled: CGFloat = 0
    private let motion = Animation.smooth(duration: 0.22)

    /// The tabs at explicit positions over one persistent selection surface (a single Liquid Glass capsule on
    /// macOS 26+). The capsule is never re-created, so glass never fades in or out and there is never a second one.
    /// - A switch (same tabs, same order): only the capsule moves, gliding from tab to tab.
    /// - Tabs added, closed or reordered: for one update everything stays where it was (a closed tab is already
    ///   gone; a new one starts hidden at its slot), then tabs and capsule move together in one transaction, on one
    ///   curve, so they can't drift apart. When a brand-new tab is added and shown, the capsule glides from the
    ///   previously active tab while staying opaque.
    /// - Resizing the window: nothing animates.
    private func strip(width: CGFloat) -> some View {
        let order = visualOrder(width: width)
        let ids = order.map(\.id)
        let step = width + spacing
        let total = 2 * edgePadding + CGFloat(order.count) * width + CGFloat(max(0, order.count - 1)) * spacing
        let activeID = store.strip.activeID
        let holding = settled.map { $0.order != ids } ?? false // first update of an order change

        /// A tab's place this update: its old slot while holding (if it had one), else its new slot.
        func slot(_ id: UUID, _ index: Int) -> (x: CGFloat, width: CGFloat) {
            if holding, let settled, let old = settled.order.firstIndex(of: id) {
                return (edgePadding + CGFloat(old) * (settled.width + spacing), settled.width)
            }
            return (edgePadding + CGFloat(index) * step, width)
        }
        func dragX(_ drag: DragState) -> CGFloat { edgePadding + CGFloat(drag.startIndex) * step + drag.translation }

        let activeIndex = activeID.flatMap { ids.firstIndex(of: $0) }
        let capsule: (x: CGFloat, width: CGFloat)? = activeIndex.map { index in
            if let drag, drag.id == activeID { return (dragX(drag), width) } // under the pointer
            if holding, let settled, let activeID, !settled.order.contains(activeID),
               let prevID = settled.activeID, let prevOld = settled.order.firstIndex(of: prevID) {
                return (edgePadding + CGFloat(prevOld) * (settled.width + spacing), settled.width)
            }
            return slot(ids[index], index)
        }
        let capsuleGlides = !holding && drag?.id != activeID
        return ZStack(alignment: .leading) {
            if let capsule {
                SelectionSurface(isKeyWindow: store.isKeyWindow)
                    .frame(width: capsule.width, height: tabHeight)
                    .offset(x: capsule.x)
                    .transaction { if !capsuleGlides { $0.animation = nil } }
                    .animation(motion, value: activeID) // a plain switch
                    .allowsHitTesting(false)
            }
            ForEach(Array(order.enumerated()), id: \.element.id) { index, item in
                let dragged = drag?.id == item.id
                let place = slot(item.id, index)
                let x = dragged ? dragX(drag!) : place.x
                let isNewHolding = holding && !(settled?.order.contains(item.id) ?? true)
                tab(item, index: index, width: place.width, divider: drag == nil && !holding && showsDivider(after: index, in: order))
                    .opacity(isNewHolding ? 0 : 1)
                    .position(x: x + place.width / 2, y: TabWindowController.barHeight / 2)
                    .zIndex(dragged ? 1 : 0)
                    .transaction { if dragged || holding { $0.animation = nil } } // under the pointer; or holding still
                    .transition(.identity)
            }
        }
        .frame(width: total, height: TabWindowController.barHeight, alignment: .leading)
        .onAppear { settled = Settled(order: ids, activeID: activeID, width: width) }
        .onChange(of: Settled(order: ids, activeID: activeID, width: width)) { old, new in
            if old.order != new.order {
                withAnimation(motion) { settled = new } // second update: tabs and capsule move together
            } else {
                settled = new // resizing or plain switch: no extra order animation
            }
        }
    }

    /// The order to draw: while dragging, the dragged tab already sits where it would land, so its neighbours
    /// slide aside as it crosses their middle.
    private func visualOrder(width: CGFloat) -> [TabBarStore.Item] {
        var items = store.items
        guard let drag, items.indices.contains(drag.startIndex), items[drag.startIndex].id == drag.id else { return items }
        let target = dropIndex(for: drag, width: width)
        let item = items.remove(at: drag.startIndex)
        items.insert(item, at: target)
        return items
    }

    private func dropIndex(for drag: DragState, width: CGFloat) -> Int {
        let steps = Int((drag.translation / (width + spacing)).rounded())
        return max(0, min(store.items.count - 1, drag.startIndex + steps))
    }

    private func showsDivider(after index: Int, in order: [TabBarStore.Item]) -> Bool {
        guard index < order.count - 1 else { return false }
        return ![order[index].id, order[index + 1].id].contains { $0 == store.strip.activeID || $0 == hoveredID }
    }

    private func tab(_ item: TabBarStore.Item, index: Int, width: CGFloat, divider: Bool) -> some View {
        let active = item.id == store.strip.activeID
        let hovered = item.id == hoveredID && drag == nil
        return HStack(spacing: 4) {
            statusSlot(item, hovered: hovered)
            // One weight and one style for every tab, told apart by opacity: changing the weight or switching
            // between .primary and .secondary cross-fades two copies of the label (the new one starting near its
            // destination while the row still moves); opacity interpolates with the movement.
            Text(item.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .opacity(active ? 1 : 0.55)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: 16, height: 16) // balances the left slot so the title stays centered
        }
        .padding(.horizontal, 6)
        .frame(width: width, height: tabHeight)
        .background { HoverSurface(visible: hovered && !active) }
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
                if drag?.id != item.id {
                    // As in Safari, dragging a tab also shows it (a click that moved a little still selects).
                    if store.strip.activeID != item.id { store.actions.select(item.id) }
                    guard let start = store.items.firstIndex(where: { $0.id == item.id }) else { return }
                    drag = DragState(id: item.id, startIndex: start, translation: 0)
                }
                // Kept within the row, from the first slot to the last (as in Safari): past the ends the capsule would
                // be cut off by the row's edge and then have to travel back on release.
                guard let start = drag?.startIndex else { return }
                let step = width + spacing
                let lowest = -CGFloat(start) * step, highest = CGFloat(store.items.count - 1 - start) * step
                drag?.translation = min(max(value.translation.width, lowest), highest)
            }
            .onEnded { _ in
                guard let finished = drag else { return }
                let target = dropIndex(for: finished, width: width)
                // The order and the end of the drag change together: the tab glides from the pointer into its
                // slot, the others are already in place. No jump back first.
                // An ease-out, not a spring: a spring keeps the pointer's last velocity and overshoots the slot.
                withAnimation(.easeOut(duration: 0.18)) {
                    if target != finished.startIndex { store.actions.move(finished.id, to: target) }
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

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(hovered ? 0.1 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Close Tab")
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
