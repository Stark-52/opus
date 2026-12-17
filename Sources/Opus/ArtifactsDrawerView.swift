// ArtifactsDrawerView — the files, folders, images and links this session
// produced. Sibling of ReplyDrawerView and the same "dumb view, smart
// container" split: it owns no timer, no disk I/O and no session lookup.
// TerminalContainerView resolves the session, reads off a background queue
// and hands the resulting [Artifact] straight to `artifacts`.
//
// Thumbnails are the one exception to "no I/O": the row asks for a
// workspace icon synchronously (so a row is never blank) and a QuickLook
// thumbnail asynchronously. QuickLook runs out of process and fails
// silently, so the icon is the DEFAULT state that a thumbnail may replace,
// never an error path taken when something goes wrong.

import AppKit
import Quartz
import QuickLookThumbnailing
import OpusArtifactsKit
import OpusSearchKit
import OpusSecretsKit

final class ArtifactsDrawerView: NSView {
    static let width: CGFloat = DrawerGeometry.width(for: .artifacts)
    private static let cellID = NSUserInterfaceItemIdentifier("ArtifactCell")
    private static let headerCellID = NSUserInterfaceItemIdentifier("ArtifactHeader")
    private static let stripCellID = NSUserInterfaceItemIdentifier("ArtifactStrip")

    /// Assigned only through `update(artifacts:hasSession:hasTranscript:)`.
    /// It used to be settable directly with a `didSet` that re-filtered, but
    /// the empty-state message now depends on two flags as well as the list,
    /// and a `didSet` guarded on `artifacts != oldValue` would silently skip
    /// the refresh in the one case that matters: the list stayed empty while
    /// the REASON it is empty changed. One entry point makes that impossible.
    private(set) var artifacts: [Artifact] = []

    /// Whether a Claude session is bound to the pane this drawer belongs to.
    private var hasBoundSession = false
    /// Whether that session has a transcript on disk yet. A pane Opus spawned
    /// and nobody typed in has a session id and no transcript.
    private var hasTranscript = false

    /// The container's single way to hand this view its state. Flags first,
    /// list second, one re-filter at the end, so the message and the rows can
    /// never describe two different moments.
    func update(artifacts newArtifacts: [Artifact], hasSession: Bool, hasTranscript: Bool) {
        hasBoundSession = hasSession
        self.hasTranscript = hasTranscript
        artifacts = newArtifacts
        applyFilter()
    }

    /// What the table actually shows: `artifacts` narrowed by the filter
    /// field. Kept separate so typing in the filter never mutates the
    /// container's data.
    private var visible: [Artifact] = []
    /// What the table was last told to draw. `applyFilter` compares against
    /// this and skips `reloadData()` entirely when nothing changed, because
    /// reloading destroys the selection and with it any open preview.
    private var previouslyRendered: [ArtifactRow] = []
    /// The rows the table draws (see ArtifactRows), rebuilt from `visible`.
    private(set) var displayedRows: [ArtifactRow] = []
    /// `visible` in the order the rows show it, which the arrow keys walk.
    private var displayOrder: [Artifact] = []
    /// The selected artifact. A thumbnail in an image strip is not a table
    /// row of its own, so the table's selection cannot carry it.
    private var selectedKey: String?
    /// Set while `syncSelection` drives the table, so the table's own
    /// selection callback does not read the change back as a click.
    private var syncingSelection = false
    private var lastTableWidth: CGFloat = 0

    /// Whether THIS drawer currently drives the shared QuickLook panel.
    /// Tracked explicitly rather than inferred from the panel's `dataSource`,
    /// because giving ownership up that way meant nil-ing the data source,
    /// and a panel with no data source closes itself.
    private var ownsPreview = false

    private let header = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "No artifacts in this session")
    /// Claude looking around the empty drawer, above `emptyLabel`.
    var isCodex = false
    private let emptyAvatar = ClaudeAvatarView()
    private let filterField = NSTextField(frame: .zero)
    private let tableView = ArtifactTableView(frame: .zero)
    private let scrollView = NSScrollView(frame: .zero)

    /// Per-kind lens, composed with the text filter by AND. Lives in memory
    /// only: it is a per-moment choice, not a preference, so it resets
    /// whenever the drawer itself is rebuilt rather than persisting anywhere.
    private var kindFilter: ArtifactKindFilter = .all
    private let chipRow = NSView()
    /// Index-parallel with `ArtifactKindFilter.allCases`, built once in
    /// `buildChipRow()`. `sender.tag` is the index back into both arrays.
    private var chipButtons: [NSButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = OpusTheme.panelBackground.cgColor
        // Rounded on the left edge only, same reasoning as ReplyDrawerView:
        // the right edge sits flush against the container's trailing edge.
        layer?.cornerRadius = OpusTheme.radiusControl
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        layer?.masksToBounds = true

        header.font = .systemFont(ofSize: 12, weight: .medium)
        header.textColor = OpusTheme.cream(0.95)
        header.translatesAutoresizingMaskIntoConstraints = false

        chipRow.translatesAutoresizingMaskIntoConstraints = false
        buildChipRow()

        filterField.font = .systemFont(ofSize: 12)
        filterField.textColor = OpusTheme.cream(0.95)
        filterField.backgroundColor = OpusTheme.fieldBackground
        filterField.drawsBackground = true
        filterField.isBordered = false
        filterField.focusRingType = .none
        filterField.placeholderString = "Filter"
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.delegate = self
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.wantsLayer = true
        filterField.layer?.cornerRadius = OpusTheme.radiusControl

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = OpusTheme.cream(0.45)
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("artifact"))
        // Starting width only. The drawer's edge is draggable now, so the
        // column has to follow the table rather than a constant: a fixed
        // column in a resized drawer leaves a dead gutter on one side or
        // truncates every row on the other.
        column.width = Self.width - 2 * OpusTheme.controlGap
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowSizeStyle = .custom
        tableView.onVerticalArrow = { [weak self] step in
            self?.moveSelection(step: step, previewableOnly: false) ?? false
        }
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        // Every row here is actionable, so selection
        // has to be visible.
        tableView.selectionHighlightStyle = .regular
        tableView.style = .plain
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openSelected)
        // Allow dragging a row out to an external destination (Finder, Mail,
        // Slack). Returning a pasteboard writer alone is not enough — without
        // this mask the table's default external operation is "none" and the
        // drag silently refuses to drop anywhere outside the app.
        tableView.setDraggingSourceOperationMask([.copy], forLocal: false)
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true

        addSubview(header)
        addSubview(chipRow)
        addSubview(filterField)
        addSubview(scrollView)
        addSubview(emptyLabel)
        emptyAvatar.color = OpusTheme.cream(0.35)
        emptyAvatar.pose = { ClaudeAvatar.lookingAround(time: $0) }
        emptyAvatar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyAvatar)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: OpusTheme.insetPanel),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OpusTheme.insetPanel),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OpusTheme.insetPanel),

            chipRow.topAnchor.constraint(equalTo: header.bottomAnchor, constant: OpusTheme.controlGap),
            chipRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OpusTheme.insetPanel),
            chipRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OpusTheme.insetPanel),
            chipRow.heightAnchor.constraint(equalToConstant: 20),

            filterField.topAnchor.constraint(equalTo: chipRow.bottomAnchor, constant: OpusTheme.controlGap),
            filterField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OpusTheme.insetPanel),
            filterField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OpusTheme.insetPanel),
            filterField.heightAnchor.constraint(equalToConstant: 22),

            scrollView.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: OpusTheme.controlGap),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -OpusTheme.controlGap),

            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyAvatar.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyAvatar.bottomAnchor.constraint(equalTo: emptyLabel.topAnchor, constant: -10),
            emptyAvatar.widthAnchor.constraint(equalToConstant: 48),
            emptyAvatar.heightAnchor.constraint(equalToConstant: 48),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: OpusTheme.insetPanel),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -OpusTheme.insetPanel),
        ])

        header.stringValue = Self.headerText(artifacts: [])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// "Artifacts N", N being what the "All" chip shows: code files have
    /// their own chip and stay out of the count.
    static func headerText(artifacts: [Artifact]) -> String {
        "Artifacts \(ArtifactKindFilter.apply(.all, to: artifacts).count)"
    }

    /// The artifact a single-artifact row shows; nil for headers and strips.
    func artifact(at row: Int) -> Artifact? {
        guard displayedRows.indices.contains(row), case .item(let artifact) = displayedRows[row] else { return nil }
        return artifact
    }

    var selectedArtifact: Artifact? {
        selectedKey.flatMap { key in displayOrder.first { $0.key == key } }
    }

    /// The row that shows `key`, whether as a row of its own or in a strip.
    private func row(showing key: String) -> Int? {
        displayedRows.firstIndex { row in
            switch row {
            case .header: return false
            case .images(let images): return images.contains { $0.key == key }
            case .item(let artifact): return artifact.key == key
            }
        }
    }

    func select(key: String?) {
        selectedKey = key
        syncSelection()
        if let key, let row = row(showing: key) { tableView.scrollRowToVisible(row) }
        reloadPreviewIfOpen()
    }

    /// Shows `selectedKey`: the table selects an item's row, and deselects
    /// for a thumbnail, which its strip outlines itself.
    private func syncSelection() {
        syncingSelection = true
        defer { syncingSelection = false }
        if let key = selectedKey, let row = row(showing: key), artifact(at: row) != nil {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        for row in displayedRows.indices {
            (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArtifactImageStripView)?
                .selectedKey = selectedKey
        }
    }

    /// One step through `displayOrder`, clamped at both ends like the Finder.
    /// From an open preview only artifacts with a file behind them count:
    /// a selected link means zero preview items, and a panel with zero items
    /// closes itself, so arrowing past a link would dismiss it mid-browse.
    @discardableResult
    private func moveSelection(step: Int, previewableOnly: Bool) -> Bool {
        let candidates = displayOrder.filter { !previewableOnly || $0.resolvedPath != nil }
        guard !candidates.isEmpty else { return true }
        let target: Artifact
        if let index = candidates.firstIndex(where: { $0.key == selectedKey }) {
            target = candidates[min(max(index + step, 0), candidates.count - 1)]
        } else {
            target = step > 0 ? candidates[0] : candidates[candidates.count - 1]
        }
        select(key: target.key)
        return true
    }

    override func layout() {
        super.layout()
        // Strips are as tall as their square tiles are wide.
        guard tableView.bounds.width != lastTableWidth else { return }
        lastTableWidth = tableView.bounds.width
        let strips = displayedRows.indices.filter { if case .images = displayedRows[$0] { return true } else { return false } }
        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(strips))
    }

    // MARK: Kind filter chips

    /// One borderless NSButton per `ArtifactKindFilter` case, chained
    /// left to right inside `chipRow`. `sender.tag` (set to the case's
    /// index in `allCases`) is how `chipTapped` recovers which case fired,
    /// so this array and `ArtifactKindFilter.allCases` must stay parallel.
    private func buildChipRow() {
        var previous: NSView?
        for (index, filter) in ArtifactKindFilter.allCases.enumerated() {
            let button = NSButton(title: filter.title, target: self, action: #selector(chipTapped(_:)))
            button.tag = index
            button.isBordered = false
            button.refusesFirstResponder = true
            button.font = .systemFont(ofSize: 10)
            button.translatesAutoresizingMaskIntoConstraints = false
            chipRow.addSubview(button)
            NSLayoutConstraint.activate([
                button.centerYAnchor.constraint(equalTo: chipRow.centerYAnchor),
                button.leadingAnchor.constraint(
                    equalTo: previous?.trailingAnchor ?? chipRow.leadingAnchor,
                    constant: previous == nil ? 0 : OpusTheme.controlGap)
            ])
            chipButtons.append(button)
            previous = button
        }
        // `lessThanOrEqualTo` rather than `equalTo`: this only guarantees the
        // row never overflows chipRow's bounds. That nothing clips is
        // DrawerGeometry.minimumWidth's job, held to `chipRowWidth()` by a
        // test.
        if let last = previous {
            last.trailingAnchor.constraint(lessThanOrEqualTo: chipRow.trailingAnchor).isActive = true
        }
        restyleChips()
    }

    /// The chip row's natural width: every title at the chips' font, with
    /// the gaps between them.
    static func chipRowWidth() -> CGFloat {
        let widths = ArtifactKindFilter.allCases.map { filter -> CGFloat in
            let button = NSButton(title: filter.title, target: nil, action: nil)
            button.isBordered = false
            button.font = .systemFont(ofSize: 10)
            return button.fittingSize.width
        }
        return widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * OpusTheme.controlGap
    }

    @objc private func chipTapped(_ sender: NSButton) {
        guard ArtifactKindFilter.allCases.indices.contains(sender.tag) else { return }
        select(kindFilter: ArtifactKindFilter.allCases[sender.tag])
    }

    /// The single seam every chip change goes through: the mouse, the arrow
    /// keys in the drawer, and the arrow keys inside an open preview. Guarded
    /// on an actual change so re-picking the current chip costs nothing.
    func select(kindFilter next: ArtifactKindFilter) {
        guard next != kindFilter else { return }
        kindFilter = next
        restyleChips()
        applyFilter()
    }

    /// Left and right step through the chips, the way up and down step
    /// through the rows. Routed from the hosts' key monitors rather than from
    /// the table's own `keyDown`, for the same reason Space and Return are:
    /// the monitor sees the key first and unconditionally.
    ///
    /// Consumes the key whenever the table holds focus, even when the chip
    /// does not move (one kind of artifact, nowhere to step to). Letting it
    /// fall through in that case would send an arrow to the terminal from a
    /// keystroke the user aimed at the drawer.
    func handleHorizontalArrow(direction: Int) -> Bool {
        guard window?.firstResponder === tableView else { return false }
        select(kindFilter: ArtifactKindFilter.step(from: kindFilter,
                                                   direction: direction,
                                                   keeping: textFiltered))
        return true
    }

    /// One color, one meaning: cyan already means "nominal, active control"
    /// elsewhere in this theme, so the selected chip reuses it rather than
    /// inventing a second color for the same idea.
    private func restyleChips() {
        for (index, button) in chipButtons.enumerated() {
            let filter = ArtifactKindFilter.allCases[index]
            button.contentTintColor = filter == kindFilter ? OpusTheme.cyan : OpusTheme.cream(0.45)
        }
    }

    // MARK: Filter

    @objc private func filterChanged() { applyFilter() }

    /// `artifacts` narrowed by the text field alone. Split out of
    /// `applyFilter` because it is also what the arrow keys measure each chip
    /// against: stepping onto a chip that the TEXT filter has already emptied
    /// would land on a blank list just as surely as stepping onto a kind the
    /// session never produced.
    private var textFiltered: [Artifact] {
        let query = SearchQuery(filterField.stringValue)
        guard !query.isEmpty else { return artifacts }
        return artifacts.filter { query.matches($0.displayName, $0.displayDetail) }
    }

    private func applyFilter() {
        // Chip and text field compose by AND, in either order: a chip that
        // excludes everything stays empty no matter what the text field says.
        visible = ArtifactKindFilter.apply(kindFilter, to: textFiltered)
        header.stringValue = Self.headerText(artifacts: artifacts) + (isCodex ? " · Codex" : "")
        // Four distinct reasons the list can be empty, four distinct
        // messages. The first version of this shipped with one sentence for
        // all of them and said "No artifacts in this session" for a pane whose
        // session had never been used, which is true and useless.
        // Recomputed on every call so the text always reflects the CURRENT
        // state, never whichever one was true when the view was built.
        if let reason = ArtifactsEmptyReason.resolve(
            hasSession: hasBoundSession,
            hasTranscript: hasTranscript,
            artifactCount: artifacts.count,
            visibleCount: visible.count
        ) {
            emptyLabel.stringValue = reason.message
        }
        emptyLabel.isHidden = !visible.isEmpty
        emptyAvatar.isHidden = isCodex || emptyLabel.isHidden
        scrollView.isHidden = visible.isEmpty

        // Reload ONLY when the rows actually changed. `reloadData()` throws
        // away the selection and the first responder, and this used to run on
        // every refresh whether anything had changed or not. That is what
        // killed the QuickLook preview: the panel previews the SELECTED row,
        // the refresh wiped the selection out from under it, and the preview
        // closed on its own. The tell was that the preview survived for varying
        // lengths of time depending on where in the refresh cycle it was
        // opened.
        let rows = ArtifactRows.make(ArtifactSections.build(visible, now: Date(), calendar: .current),
                                     calendar: .current)
        guard rows != previouslyRendered else { return }
        previouslyRendered = rows
        displayedRows = rows
        displayOrder = ArtifactRows.displayOrder(rows)
        if let key = selectedKey, !displayOrder.contains(where: { $0.key == key }) { selectedKey = nil }

        // Even a real change must not silently move the selection: it is
        // held by key, not by row, since a new artifact arriving at the top
        // shifts every row below it.
        tableView.reloadData()
        syncSelection()
        // A refresh can drop the artifact an open preview is showing (the
        // session moved on, or the filter now excludes it) even when the
        // selected INDEX doesn't change, which reloadData's own
        // selection-adjustment wouldn't catch.
        reloadPreviewIfOpen()
    }

    /// Whether the keyboard is inside this drawer: the table itself, or the
    /// field editor the filter field borrows while it is being typed into
    /// (an NSTextField never becomes first responder in its own right).
    ///
    /// Final-review Important 3: the hosts used to run their Escape branch
    /// on `artifactsDrawerIsOpen` alone. With the drawer open and the
    /// TERMINAL focused, Escape closed the drawer and returned nil, so it
    /// never reached SwiftTerm and Claude could not be interrupted. Before
    /// this branch no keyCode 53 binding existed anywhere in Sources/Opus,
    /// so that was a regression on a core gesture of a daily driver. Escape
    /// now only belongs to the drawer while the drawer holds the keyboard;
    /// Cmd+Shift+A remains the close gesture from anywhere.
    var hasFocus: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === tableView { return true }
        if let editor = filterField.currentEditor(), responder === editor { return true }
        return false
    }

    /// Cmd+F, routed from the container. The field is always visible (see
    /// the finding this replaced: a hidden field with active constraints
    /// still reserves its 34pt band, so hiding it bought nothing but a
    /// state machine), so focusing is the whole job.
    /// Build the shared QuickLook panel ahead of time, without showing it.
    /// `QLPreviewPanel.shared()` is what creates it, and creating it is the
    /// slow part: doing that on the keypress made the preview feel sluggish,
    /// and doing it in the same turn as showing it was what made the first
    /// press fail outright. Called when the drawer opens, so the cost lands
    /// somewhere nobody is waiting.
    func warmPreviewPanel() {
        _ = QLPreviewPanel.shared()
    }

    func focusFilter() {
        window?.makeFirstResponder(filterField)
    }

    /// Escape, progressive: clear a non-empty filter, else hand focus back
    /// to the table, else let the caller close the drawer. Returns true when
    /// it consumed the key.
    func handleEscape() -> Bool {
        if !filterField.stringValue.isEmpty {
            filterField.stringValue = ""
            applyFilter()
            return true
        }
        if window?.firstResponder === filterField.currentEditor() {
            window?.makeFirstResponder(tableView)
            return true
        }
        return false
    }

    @objc func openSelected() {
        guard let artifact = selectedArtifact else { return }
        ArtifactActions.open(artifact)
    }

    /// Return opens the selection, which spec 8.1 lists on the same row as
    /// the double click ("Retour, double clic | Ouvre") and which the plan
    /// then dropped. Same entry point as `doubleAction`, so the two gestures
    /// cannot drift.
    ///
    /// Routed from the hosts' key monitors rather than from an
    /// `insertNewline(_:)` on this view, for the same reason Space is: the
    /// table is the first responder, and whether NSTableView forwards that
    /// command up the responder chain or consumes it to begin editing the
    /// selected row is an AppKit detail this feature should not be betting
    /// on. The monitor sees the key first, unconditionally. Guarded on the
    /// table holding focus so Return inside the filter field stays a
    /// no-op, exactly as `handleSpace` guards the space bar.
    func handleReturn() -> Bool {
        guard window?.firstResponder === tableView, selectedArtifact != nil else { return false }
        openSelected()
        return true
    }
}

extension ArtifactsDrawerView: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { applyFilter() }
}

// MARK: - NSTableViewDataSource / Delegate

extension ArtifactsDrawerView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { displayedRows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ArtifactRowBackground()
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard displayedRows.indices.contains(row) else { return 48 }
        switch displayedRows[row] {
        case .header: return 26
        case .images: return ArtifactImageStripView.height(forWidth: tableView.bounds.width > 100 ? tableView.bounds.width : bounds.width)
        case .item: return 48
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        artifact(at: row) != nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedRows.indices.contains(row) else { return nil }
        switch displayedRows[row] {
        case .header(let title):
            let cell = reuse(Self.headerCellID) { ArtifactHeaderView() }
            cell.title = title
            return cell
        case .images(let images):
            let cell = reuse(Self.stripCellID) { ArtifactImageStripView() }
            cell.onSelect = { [weak self] artifact in
                guard let self else { return }
                self.window?.makeFirstResponder(self.tableView)
                self.select(key: artifact.key)
            }
            cell.onOpen = { ArtifactActions.open($0) }
            cell.configure(images: images, selectedKey: selectedKey)
            return cell
        case .item(let artifact):
            let cell = reuse(Self.cellID) { ArtifactCellView() }
            cell.configure(artifact: artifact)
            return cell
        }
    }

    private func reuse<Cell: NSView>(_ id: NSUserInterfaceItemIdentifier, make: () -> Cell) -> Cell {
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? Cell { return reused }
        let cell = make()
        cell.identifier = id
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let artifact = artifact(at: row) else { return nil }
        if let path = artifact.resolvedPath { return URL(fileURLWithPath: path) as NSURL }
        if let raw = artifact.urlString, let url = URL(string: raw) { return url as NSURL }
        return nil
    }

    /// A row accepts the first mouse click even while its window isn't key
    /// (standard NSTableView behavior, the same thing that lets you click a
    /// Finder/Mail/Xcode list without activating it first) — so clicking a
    /// different row while an open preview panel floats non-key over the
    /// drawer DOES change `selectedArtifact` without any of that requiring
    /// keyboard focus. Left unhandled, the panel would keep showing the
    /// previous file while the table shows a different row selected: the
    /// drawer's whole promise is showing the right file, so this is the
    /// gesture that most needs the panel told to catch up.
    /// The table's own selection moved (a click, the keyboard): a row's
    /// artifact becomes the selection, and a click in the empty space below
    /// the list clears it, as the highlight already shows.
    func tableSelectionChanged(toRow row: Int) {
        if let artifact = artifact(at: row) {
            selectedKey = artifact.key
        } else if row < 0 {
            selectedKey = nil
        }
        syncSelection()
        reloadPreviewIfOpen()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection else { return }
        tableSelectionChanged(toRow: tableView.selectedRow)
    }
}

// MARK: - Context menu

extension ArtifactsDrawerView: NSMenuDelegate, ArtifactMenuTarget {
    /// Right-click acts on the row under the cursor, which is not
    /// necessarily the selected row. Resolving it at menu-open time and
    /// selecting it keeps the two in agreement.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let artifact = artifactUnderClick() else { return }
        select(key: artifact.key)
        for item in ArtifactActions.menu(for: artifact, target: self).items {
            menu.addItem(item.copy() as! NSMenuItem)
        }
        for item in menu.items { item.target = self }
    }

    /// The artifact a right click landed on: a row's, or the thumbnail under
    /// the pointer in a strip.
    private func artifactUnderClick() -> Artifact? {
        let row = tableView.clickedRow
        if let artifact = artifact(at: row) { return artifact }
        guard let strip = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArtifactImageStripView,
              let window
        else { return nil }
        return strip.artifact(at: strip.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    func menuOpen() { if let a = selectedArtifact { ArtifactActions.open(a) } }
    func menuReveal() { if let a = selectedArtifact { ArtifactActions.revealInFinder(a) } }
    func menuRevealParent() { if let a = selectedArtifact { ArtifactActions.revealParent(a) } }
    func menuCopyPath() { if let a = selectedArtifact { ArtifactActions.copyPath(a) } }
    func menuCopyLink() { if let a = selectedArtifact { ArtifactActions.copyLink(a) } }
}

// MARK: - QuickLook

// Quick Look drops a directly assigned data source without a controller.
// The focused table puts this drawer ahead of the attachment shelf's
// controller in the responder chain.
extension ArtifactsDrawerView {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        return true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        ownsPreview = true
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // Give up ownership WITHOUT clearing the panel's data source. Clearing
        // it leaves the panel with nothing to show, which closes it, and this
        // method is also called when the panel merely takes key status away
        // from the drawer's own window. Tearing down here is how a preview
        // could kill itself the instant it opened.
        ownsPreview = false
    }
}

extension ArtifactsDrawerView: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    /// Space previews the selected row, exactly like the Finder. Only when
    /// the TABLE has focus: with the filter field focused, space is a space.
    func handleSpace() -> Bool {
        guard window?.firstResponder === tableView,
              let artifact = selectedArtifact,
              artifact.resolvedPath != nil
        else { return false }
        guard let panel = QLPreviewPanel.shared() else { return false }
        // Only order it front. The data source and delegate are set from
        // `beginPreviewPanelControl` below, not here: the panel walks the
        // responder chain for a controller when it opens, and if it does not
        // find one it clears whatever was assigned and closes itself again.
        // Assigning directly and skipping the protocol is what made the
        // preview flash open and vanish.
        // Both halves are needed, and each was established by removing it and
        // watching what broke.
        //
        // The one-turn deferral is what makes a SINGLE press work. Ordering
        // the panel front from inside the key-handling turn does not survive;
        // one turn later, once the key-window transition has settled, it does.
        // Removing it brought the two-press behaviour straight back even with
        // the panel already built, which disproved the first explanation that
        // this was only about the panel being created too late.
        //
        // `warmPreviewPanel()`, called when the drawer opens, is what makes it
        // FAST. Building the shared panel is the expensive part, and doing it
        // on the keypress is what made the preview feel sluggish.
        // Scheduled in the COMMON run loop modes, not through
        // DispatchQueue.main. Both hand the work to the main thread, but a
        // main-queue block only runs in the run loop's DEFAULT mode: while
        // AppKit is inside an event-tracking mode, which it can be during key
        // handling, that block waits for the mode to end. That wait is the
        // lag, and it is why one press felt slower than two presses of the
        // very same code path a tenth of a second apart. Common modes include
        // tracking, so this runs at the next turn whatever mode we are in.
        RunLoop.main.perform(inModes: [.common]) { panel.makeKeyAndOrderFront(nil) }
        return true
    }

    /// Exactly one item: whatever the drawer has selected. The panel briefly
    /// held the WHOLE previewable list instead, to make the arrow keys work
    /// at all, and that is what has to be given up to get the mapping this
    /// drawer wants. A panel holding several items keeps left and right
    /// for its own navigation and only forwards the keys it has no use for,
    /// so left and right could never mean anything else. With a single item
    /// there is nothing for it to navigate, every arrow arrives in
    /// `previewPanel(_:handle:)` below, and the drawer decides what each one
    /// means.
    ///
    /// Navigation therefore moves the SELECTION and the panel follows, which
    /// is also why the highlighted row now tracks the preview instead of
    /// staying behind: the selection is the state, not a copy of it.
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        selectedArtifact?.resolvedPath == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard let path = selectedArtifact?.resolvedPath, ArtifactClassifier.allowsPreview(path) else { return nil }
        return URL(fileURLWithPath: path) as NSURL
    }

    /// Every key the panel does not consume itself lands here. Up and down
    /// walk the rows, left and right walk the chips, which is the same
    /// mapping the drawer has when the panel is closed: one gesture, one
    /// meaning, whether or not a preview happens to be open.
    ///
    /// Anything else is handed back untouched, so Escape still closes the
    /// panel, Space still toggles it and Cmd+W still belongs to the app.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event?.type == .keyDown else { return false }
        switch event.keyCode {
        case 125: return moveSelection(step: 1, previewableOnly: true)      // Down
        case 126: return moveSelection(step: -1, previewableOnly: true)     // Up
        case 124: return stepPreviewKindFilter(direction: 1)   // Right
        case 123: return stepPreviewKindFilter(direction: -1)  // Left
        default: return false
        }
    }

    /// Steps the chips from inside an open preview, counting only artifacts
    /// QuickLook can show. Links are a real category in the drawer and a dead
    /// end in the panel, so the chip row is walked differently depending on
    /// which one is asking.
    private func stepPreviewKindFilter(direction: Int) -> Bool {
        let previewable = textFiltered.filter { $0.resolvedPath != nil }
        select(kindFilter: ArtifactKindFilter.step(from: kindFilter,
                                                   direction: direction,
                                                   keeping: previewable))
        // `applyFilter` restores the selection by identity, so a file present
        // in both chips stays on screen and the preview does not flicker.
        // When it is gone, start at the top of the new chip rather than
        // leaving the panel with nothing.
        if selectedArtifact?.resolvedPath == nil { moveSelection(step: 1, previewableOnly: true) }
        return true
    }

    /// Where the panel grows FROM. Only the source rect, deliberately not the
    /// transition image: supplying an image made the open drag, because it
    /// forced an icon fetch and an extra composite before anything could
    /// move. The rect alone costs nothing and is what makes the entrance read
    /// as coming out of the row rather than appearing from nowhere.
    ///
    /// Resolved from the item the panel hands in rather than from
    /// `selectedArtifact`, so the rect describes what is actually being shown
    /// even if the selection moved between the panel asking and the frame
    /// being needed.
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let url = item as? URL ?? (item as? NSURL) as URL?,
              let artifact = displayOrder.first(where: { $0.resolvedPath == url.path }),
              let row = row(showing: artifact.key),
              let window = tableView.window
        else { return .zero }
        let strip = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArtifactImageStripView
        if let strip, let tile = strip.tileFrame(for: artifact.key) {
            return window.convertToScreen(strip.convert(tile, to: nil))
        }
        return window.convertToScreen(tableView.convert(tableView.rect(ofRow: row), to: nil))
    }

    /// The shared panel is process-wide, but this app runs TWO independent
    /// `TerminalContainerView`s at once (main window + Quick Terminal panel),
    /// each with its own `ArtifactsDrawerView`. Ownership must be checked
    /// before acting: without this, one window's drawer closing or
    /// refreshing could reload or order out a preview that a DIFFERENT
    /// window's drawer currently owns. Whoever last pressed Space in
    /// `handleSpace()` set `panel.dataSource = self`, so `dataSource` is the
    /// ownership record — checked here, not re-decided.
    private func ownsPreviewPanel() -> Bool { ownsPreview }

    /// Re-queries the panel's data source (`numberOfPreviewItems`,
    /// `previewItemAt:`, both of which read `selectedArtifact` live) so an
    /// already-open panel catches up with whatever is selected NOW. A no-op
    /// whenever no panel has ever been created or the existing one isn't
    /// showing, so this is safe to call from every refresh and every
    /// selection change, not just the ones that happen to matter.
    func reloadPreviewIfOpen() {
        // `sharedPreviewPanelExists()` first: it's the only one of these
        // three checks that can be answered WITHOUT instantiating a panel.
        // `.isVisible` and `.dataSource` both call `QLPreviewPanel.shared()`,
        // which lazily creates the singleton on first touch — reordering
        // either ahead of the exists check would create a panel just to
        // learn that none exists.
        guard QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible else { return }
        guard ownsPreviewPanel() else { return }
        QLPreviewPanel.shared().reloadData()
    }

    /// Closes an open preview so it doesn't outlive the drawer it belongs
    /// to. Called from the dock's occupant-change seam (TerminalContainerView),
    /// not from `toggleArtifactsDrawer` directly, because that seam fires for
    /// every route that stops showing the artifacts drawer — the hotkey, the
    /// reply drawer taking the dock instead, anything else DrawerDock ever
    /// grows — while `toggleArtifactsDrawer` only covers its own call site.
    func closePreviewIfOpen() {
        // Same three-check order as reloadPreviewIfOpen, same reason: exists
        // first so a nonexistent panel is never instantiated just to be
        // inspected, then visible, then ownership last since it's the check
        // that matters only once the first two already hold.
        guard QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible else { return }
        guard ownsPreviewPanel() else { return }
        QLPreviewPanel.shared().orderOut(nil)
    }
}

/// One row: thumbnail, name, parent directory.
///
/// Spec 8 also lists a "badge de genre" on each row, and there is none.
/// That is a decision, not an oversight: the thumbnail ALREADY differs per
/// kind — a folder icon for `.folder`, a real QuickLook thumbnail for
/// `.image`, the generic link icon for `.url`, the document icon for
/// `.file` — so kind is already carried visually, in the one element of
/// the row that is always present and always 40pt tall. A badge would
/// restate it in a drawer 300pt wide whose two text lines are already
/// truncating, and the thing a reader needs from a row is WHICH file, not
/// which category. Recorded here so the gap is on the record.
final class ArtifactCellView: NSTableCellView {
    private let thumb = NSImageView(frame: .zero)
    let nameLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    /// Shown while the pointer is over a row with a file or folder behind it:
    /// a magnifying glass, as in Safari's downloads, beside the text rather
    /// than over it, so the name and the path stop short of it.
    let revealButton = HoverIconButton(frame: .zero)
    private var textToEdge: NSLayoutConstraint!
    private var textToButton: NSLayoutConstraint!
    private var artifact: Artifact?
    /// Bumped on every configure so a thumbnail that arrives after the cell
    /// was recycled for a different artifact is dropped instead of drawn on
    /// top of the wrong row.
    private var generation = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = OpusTheme.cream(0.95)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.isSelectable = false
        nameLabel.refusesFirstResponder = true
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = .systemFont(ofSize: 10)
        detailLabel.textColor = OpusTheme.cream(0.45)
        // Head truncation: the tail of a path is what identifies it. A
        // middle-truncated /Users/a/…/GitHub/opus/Sources says less than
        // …/opus/Sources does.
        detailLabel.lineBreakMode = .byTruncatingHead
        detailLabel.maximumNumberOfLines = 1
        detailLabel.isSelectable = false
        detailLabel.refusesFirstResponder = true
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        revealButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Afficher dans le Finder")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        revealButton.toolTip = "Afficher dans le Finder"
        revealButton.setAccessibilityLabel("Afficher dans le Finder")
        revealButton.target = self
        revealButton.action = #selector(revealTapped)
        revealButton.isHidden = true

        addSubview(thumb)
        addSubview(nameLabel)
        addSubview(detailLabel)
        addSubview(revealButton)
        NSLayoutConstraint.activate([
            revealButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OpusTheme.insetPanel),
            revealButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            revealButton.widthAnchor.constraint(equalToConstant: 20),
            revealButton.heightAnchor.constraint(equalToConstant: 20),
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OpusTheme.insetPanel),
            thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 40),
            thumb.heightAnchor.constraint(equalToConstant: 40),

            nameLabel.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: OpusTheme.controlGap),
            nameLabel.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),

            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
        ])
        textToEdge = nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OpusTheme.controlGap)
        textToButton = nameLabel.trailingAnchor.constraint(equalTo: revealButton.leadingAnchor, constant: -OpusTheme.controlGap)
        textToEdge.isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // Shown with Opus in the background too: its click is taken then
        // (see HoverIconButton.mouseDown), so it has to be there to aim at.
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        showReveal(artifact?.resolvedPath != nil)
    }

    override func mouseExited(with event: NSEvent) {
        showReveal(false)
    }

    private func showReveal(_ shown: Bool) {
        revealButton.isHidden = !shown
        // Deactivate before activating: both pin the same edge.
        (shown ? textToEdge : textToButton).isActive = false
        (shown ? textToButton : textToEdge).isActive = true
    }

    @objc private func revealTapped() {
        if let artifact { ArtifactActions.revealInFinder(artifact) }
    }

    func configure(artifact: Artifact) {
        self.artifact = artifact
        showReveal(false)
        generation += 1
        let token = generation

        nameLabel.stringValue = artifact.displayName
        // A URL harvested from a conversation can carry a token in its query
        // string. Display is redacted; ArtifactActions uses the real value.
        detailLabel.stringValue = artifact.kind == .url
            ? SecretRedactor.redactCredentialPatterns(artifact.displayDetail)
            : artifact.displayDetail

        thumb.contentTintColor = nil
        guard let path = artifact.resolvedPath else {
            thumb.image = NSWorkspace.shared.icon(for: .url)
            return
        }
        guard ArtifactClassifier.allowsPreview(path) else { thumb.image = nil; return }
        thumb.image = NSWorkspace.shared.icon(forFile: path)
        guard artifact.kind == .image || artifact.kind == .file else { return }

        requestThumbnail(path: path, side: 80, scale: window?.backingScaleFactor ?? 2) { [weak self] image in
            guard let self, self.generation == token else { return }
            self.thumb.contentTintColor = image.isTemplate ? OpusTheme.cream(0.6) : nil
            self.thumb.image = image
        }
    }
}

/// Selected-row background for the artifacts drawer. Mirrors
/// `ScriptRowBackground` in ScriptsPanel so the two lists highlight
/// identically, rather than one inheriting AppKit's light default and
/// rendering cream text on top of it.
private final class ArtifactRowBackground: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let body = bounds.insetBy(dx: 2, dy: 0)
        OpusTheme.cream(0.09).setFill()
        NSBezierPath(roundedRect: body,
                     xRadius: OpusTheme.radiusControl, yRadius: OpusTheme.radiusControl).fill()

        let accent = NSRect(x: body.minX, y: body.minY + 3, width: 2.5, height: body.height - 6)
        OpusTheme.cyan.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: accent, xRadius: 1.25, yRadius: 1.25).fill()
    }
}

/// Hands the up and down arrows to the drawer, which walks thumbnails as well
/// as rows; everything else is the table's.
private final class ArtifactTableView: NSTableView {
    var onVerticalArrow: ((Int) -> Bool)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125 where onVerticalArrow?(1) == true: return     // Down
        case 126 where onVerticalArrow?(-1) == true: return    // Up
        default: super.keyDown(with: event)
        }
    }
}

/// A moment's title ("Dernière heure", "Hier"…), quiet small capitals.
private final class ArtifactHeaderView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    var title: String = "" {
        didSet {
            label.attributedStringValue = NSAttributedString(string: title.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: OpusTheme.cream(0.45),
                .kern: 0.4,
            ])
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OpusTheme.insetPanel),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}

/// Up to three images side by side, square, filling the row's width.
private final class ArtifactImageStripView: NSTableCellView {
    static let gap: CGFloat = OpusTheme.controlGap

    static func tileSide(forWidth width: CGFloat) -> CGFloat {
        let columns = CGFloat(ArtifactRows.imagesPerRow)
        return max(40, floor((width - 2 * OpusTheme.insetPanel - (columns - 1) * gap) / columns))
    }

    static func height(forWidth width: CGFloat) -> CGFloat { tileSide(forWidth: width) + gap }

    var onSelect: ((Artifact) -> Void)?
    var onOpen: ((Artifact) -> Void)?
    var selectedKey: String? {
        didSet { tiles.forEach { $0.isSelected = $0.artifact != nil && $0.artifact?.key == selectedKey } }
    }
    private let tiles = (0..<ArtifactRows.imagesPerRow).map { _ in
        ArtifactTileView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for tile in tiles {
            tile.onSelect = { [weak self] in self?.onSelect?($0) }
            tile.onOpen = { [weak self] in self?.onOpen?($0) }
            addSubview(tile)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func configure(images: [Artifact], selectedKey: String?) {
        for (index, tile) in tiles.enumerated() {
            tile.artifact = images.indices.contains(index) ? images[index] : nil
            tile.isHidden = tile.artifact == nil
        }
        self.selectedKey = selectedKey
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let side = Self.tileSide(forWidth: bounds.width)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: OpusTheme.insetPanel + CGFloat(index) * (side + Self.gap),
                                y: (bounds.height - side) / 2, width: side, height: side)
        }
    }

    func artifact(at point: NSPoint) -> Artifact? {
        tiles.first { !$0.isHidden && $0.frame.contains(point) }?.artifact
    }

    func tileFrame(for key: String) -> NSRect? {
        tiles.first { $0.artifact?.key == key }?.frame
    }
}

/// One image of a strip: the thumbnail cropped to a square, its name over the
/// bottom edge. A click selects, a double click opens, a drag carries the file.
private final class ArtifactTileView: NSView, NSDraggingSource {
    var onSelect: ((Artifact) -> Void)?
    var onOpen: ((Artifact) -> Void)?
    var isSelected = false { didSet { layer?.borderWidth = isSelected ? 2 : 0 } }
    var artifact: Artifact? { didSet { if artifact != oldValue { reload() } } }

    private let nameLabel = NSTextField(labelWithString: "")
    private var generation = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.backgroundColor = OpusTheme.cream(0.06).cgColor
        layer?.borderColor = OpusTheme.cyan.cgColor

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.8)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        nameLabel.font = .systemFont(ofSize: 9.5, weight: .medium)
        nameLabel.textColor = .white
        nameLabel.shadow = shadow
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)
        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -5),
            nameLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func reload() {
        generation += 1
        let token = generation
        nameLabel.stringValue = artifact?.displayName ?? ""
        layer?.contents = nil
        guard let path = artifact?.resolvedPath, ArtifactClassifier.allowsPreview(path) else { return }
        layer?.contents = NSWorkspace.shared.icon(forFile: path)
        requestThumbnail(path: path, side: 240, scale: window?.backingScaleFactor ?? 2) { [weak self] image in
            guard let self, self.generation == token else { return }
            self.layer?.contents = image
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let artifact else { return }
        if event.clickCount >= 2 { onOpen?(artifact) } else { onSelect?(artifact) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let path = artifact?.resolvedPath else { return }
        let item = NSDraggingItem(pasteboardWriter: URL(fileURLWithPath: path) as NSURL)
        item.setDraggingFrame(bounds, contents: layer?.contents)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

/// Asks QuickLook for a thumbnail and hands it back on the main queue.
/// QuickLook runs out of process and fails silently, so the caller keeps the
/// workspace icon it already shows and this only ever upgrades it.
private func requestThumbnail(path: String, side: CGFloat, scale: CGFloat,
                              _ done: @escaping (NSImage) -> Void) {
    let request = QLThumbnailGenerator.Request(
        fileAt: URL(fileURLWithPath: path),
        size: CGSize(width: side, height: side),
        scale: scale,
        representationTypes: .thumbnail)
    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
        if let rep {
            DispatchQueue.main.async { done(rep.nsImage) }
        } else if ArtifactClassifier.defaultIsImage(path) {
            DispatchQueue.global(qos: .utility).async {
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                      let image = try? Attachment.scaled(source, limit: Int(side * scale)) else { return }
                DispatchQueue.main.async { done(NSImage(cgImage: image, size: .zero)) }
            }
        } else {
            Task.detached(priority: .utility) {
                guard let file = ReplyMedia(path: path, cwd: "/") else { return }
                let thumbnail = file.kind == .document ? nil : await ReplyThumbnail.load(file)
                await MainActor.run {
                    if let image = thumbnail?.image {
                        done(NSImage(cgImage: image, size: .zero))
                    } else if let icon = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) {
                        done(icon)
                    }
                }
            }
        }
    }
}
