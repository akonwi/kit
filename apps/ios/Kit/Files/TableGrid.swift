import KitClient
import SwiftUI
import UIKit

/// What a table's grid and the screen around it tell each other: the row
/// at the top, for find to search from, and a cell to bring into view.
@MainActor @Observable final class TableGridLink {
    struct Reveal: Equatable {
        let id = UUID()
        /// The display position, or -1 for the header.
        var position: Int
        var column: Int?
        var center: Bool
    }

    /// The display position of the top row that shows.
    @ObservationIgnored var topPosition = 0
    private(set) var reveal: Reveal?

    /// Brings a cell into view, or a row when `column` is nil.
    func show(position: Int, column: Int?, center: Bool) {
        reveal = Reveal(position: position, column: column, center: center)
    }
}

/// What find shows in a table, as a value that changes when its marks do.
struct TableGridFind: Equatable {
    var searches = 0
    var current: Int?
    var open = false
    var kept: FindMatch?
}

/// A CSV or TSV file's table, as the design's "CSV and TSV previews"
/// draw it: a header row and row numbers that stay in view while the
/// values scroll both ways, and the columns the person froze. A tap on a
/// title sorts the column, sizes it or freezes the columns up to it; a
/// press on a value copies it or its row, or comments on the row. A tap on
/// a row number chooses its row for a comment, and the handle under the
/// chosen rows drags down over more, as in the line view.
struct TableGrid: UIViewRepresentable {
    let model: DelimitedTableModel
    /// Change when the table, its order or its frozen columns do.
    let tableID: Int
    let version: Int
    let frozen: Int
    var find = TableGridFind()
    /// Find's marks in a piece of the table's find index.
    var marks: (Int) -> [FindMark] = { _ in [] }
    /// 1-based source lines that have comments.
    var notes: [ClosedRange<Int>] = []
    /// Begins a comment on 1-based source lines; nil when the file takes none.
    var comment: ((ClosedRange<Int>) -> Void)?
    /// The 1-based source lines the comment being written is on.
    var selected: ClosedRange<Int>?
    let link: TableGridLink

    func makeCoordinator() -> TableGridController { TableGridController() }
    func makeUIView(context: Context) -> UICollectionView { context.coordinator.collection }
    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.update(self) }
}

/// Lays out a table's cells from `TableGridGeometry`, only those that
/// show, and again as it scrolls, so what stays in view stays put.
final class TableGridLayout: UICollectionViewLayout {
    var geometry = TableGridGeometry(widths: [], gutter: 0, rows: 0)
    /// The columns the person froze, before the view's width has its say.
    var chosenFrozen = 0

    /// The top-left of what shows, in the grid's content.
    var visible: CGPoint {
        guard let view = collectionView else { return .zero }
        return CGPoint(x: view.contentOffset.x + view.adjustedContentInset.left,
                       y: view.contentOffset.y + view.adjustedContentInset.top)
    }

    /// The width cells show in.
    var viewWidth: CGFloat {
        guard let view = collectionView else { return 0 }
        return view.bounds.width - view.adjustedContentInset.left - view.adjustedContentInset.right
    }

    var frozen: Int { geometry.frozen(chosenFrozen, viewWidth: viewWidth) }
    /// Called when the width changes how many columns stay frozen.
    var frozenChanged: (() -> Void)?
    private var preparedFrozen = -1

    override func prepare() {
        super.prepare()
        let frozen = frozen
        if frozen != preparedFrozen {
            preparedFrozen = frozen
            frozenChanged?()
        }
    }

    override var collectionViewContentSize: CGSize { geometry.contentSize }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let frozen = frozen
        return geometry.items(in: rect, frozen: frozen).map { attributes($0, frozen: frozen) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item <= geometry.widths.count, indexPath.section <= geometry.rows else { return nil }
        return attributes(indexPath, frozen: frozen)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }

    private func attributes(_ item: IndexPath, frozen: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: item)
        attributes.frame = geometry.frame(item, visible: visible, frozen: frozen)
        attributes.zIndex = geometry.zIndex(item, frozen: frozen)
        return attributes
    }
}

/// The table's scroll view, which says when the size it shows changes.
private final class TableCollectionView: UICollectionView {
    var widened: () -> Void = {}
    var resized: () -> Void = {}
    private var shownWidth: CGFloat = 0
    private var shownHeight: CGFloat = 0

    override func layoutSubviews() {
        let width = bounds.width - adjustedContentInset.left - adjustedContentInset.right
        if width != shownWidth {
            shownWidth = width
            widened()
        }
        super.layoutSubviews()
        let height = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        guard height != shownHeight else { return }
        shownHeight = height
        resized()
    }
}

/// Runs a table's grid: its cells, menus, find marks and scrolling.
@MainActor final class TableGridController: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
    static let minimumWidth: CGFloat = 56
    static let sampledWidth: CGFloat = 240
    static let widestWidth: CGFloat = 640
    /// What a cell draws of a long value; the rest is a copy away.
    static let shownUnits = 512
    static let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static let headerFont = UIFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    static let padding: CGFloat = 8
    /// A row number's room before and after it, in the gutter.
    static let numberLeading: CGFloat = 16
    static let numberTrailing: CGFloat = 12

    let layout = TableGridLayout()
    let collection: UICollectionView
    private(set) var input: TableGrid?
    private var shownTableID = -1
    private var shownVersion = -1
    private var shownFrozen = -1
    private var shownFind = TableGridFind()
    private var shownNotes: [ClosedRange<Int>] = []
    private var shownReveal: UUID?
    /// The comment's lines, and the arrangement its rows were found in.
    private var shownSelected: [Int]?
    private var scrolledSideways = false
    /// The display positions chosen for the comment, and those the handle
    /// covers while it's dragged.
    private var chosen: ClosedRange<Int>?
    private var dragged: ClosedRange<Int>?
    let handle = TableSelectionHandle()
    /// File-order rows with comments.
    private(set) var noteRows: Set<Int> = []
    /// Each column's own width; a table narrower than the view shows them wider.
    private(set) var widths: [CGFloat] = []
    /// The columns the person sized.
    private var sized: Set<Int> = []

    private var model: DelimitedTableModel? { input?.model }
    private var table: DelimitedTable? { input?.model.table }

    override init() {
        let collection = TableCollectionView(frame: .zero, collectionViewLayout: layout)
        self.collection = collection
        super.init()
        collection.widened = { [weak self] in self?.relayout() }
        collection.resized = { [weak self] in self?.showChosen() }
        collection.backgroundColor = UIColor(Theme.surface)
        collection.register(TableGridCell.self, forCellWithReuseIdentifier: TableGridCell.identifier)
        collection.dataSource = self
        collection.delegate = self
        collection.isDirectionalLockEnabled = true
        collection.alwaysBounceVertical = true
        collection.accessibilityIdentifier = "file-table"
        // Rotating can change which column's edge shows; cells redraw
        // after the layout pass that found it.
        layout.frozenChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.reconfigureVisible()
                self?.placeIndicators()
            }
        }
        handle.isHidden = true
        handle.layer.zPosition = 100
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragHandle(_:)))
        handle.addGestureRecognizer(pan)
        // A drag that starts on the handle moves it, not the grid.
        collection.panGestureRecognizer.require(toFail: pan)
        handle.adjust = { [weak self] by in self?.adjustSelection(by: by) }
        collection.addSubview(handle)
    }

    func update(_ input: TableGrid) {
        self.input = input
        layout.chosenFrozen = input.frozen
        if input.tableID != shownTableID {
            shownTableID = input.tableID
            shownVersion = input.version
            measure()
            collection.reloadData()
        } else if input.version != shownVersion {
            shownVersion = input.version
            relayout()
            collection.reloadData()
        }
        if input.frozen != shownFrozen {
            shownFrozen = input.frozen
            layout.invalidateLayout()
            reconfigureVisible()
            placeIndicators()
        }
        if input.notes != shownNotes {
            shownNotes = input.notes
            noteRows = Set(input.notes.flatMap { lines in
                (table?.records(intersecting: lines) ?? 0..<0).compactMap { $0 > 0 ? $0 - 1 : nil }
            })
            reconfigureVisible()
        }
        if input.find != shownFind {
            shownFind = input.find
            reconfigureVisible()
        }
        let selected = input.selected.map { [$0.lowerBound, $0.upperBound, input.tableID, input.version] }
        if selected != shownSelected {
            shownSelected = selected
            chosen = input.selected.flatMap { TableRowSelection.run(model?.positions(showing: $0) ?? []) }
            reconfigureVisible()
        }
        if let reveal = input.link.reveal, reveal.id != shownReveal {
            shownReveal = reveal.id
            // After a reload lays out, so the content is its new size.
            collection.layoutIfNeeded()
            show(position: reveal.position, column: reveal.column, center: reveal.center, animated: true)
        }
    }

    // MARK: Geometry

    /// Sizes each column from its title and the first rows' widest value.
    private func measure() {
        sized = []
        guard let table, let model else { widths = []; relayout(); return }
        let character = ("0" as NSString).size(withAttributes: [.font: Self.font]).width
        widths = (0..<table.columnCount).map { column in
            let hint = model.hints.indices.contains(column) ? model.hints[column].characters : 8
            let title = titleWidth(column)
            return min(Self.sampledWidth, max(Self.minimumWidth, CGFloat(hint) * character + Self.padding * 2, title))
        }
        relayout()
    }

    private func titleWidth(_ column: Int) -> CGFloat {
        // Measured as the cell draws it, with whichever mark is widest.
        let label = UILabel()
        let marks: [DelimitedTable.Direction?] = [nil, .ascending, .descending]
        return marks.map { sort in
            label.attributedText = Self.headerText(title(column), sort: sort)
            return ceil(label.intrinsicContentSize.width)
        }.max()! + Self.padding * 2
    }

    /// A column's title and its menu's mark: a chevron, or the sort's arrow
    /// in the accent. The mark is a symbol on the title's baseline, as a
    /// text chevron sits below it.
    static func headerText(_ title: String, sort: DelimitedTable.Direction?) -> NSAttributedString {
        let color = UIColor(sort == nil ? Theme.text : Theme.accent)
        let text = NSMutableAttributedString(string: title + " ", attributes: [.font: headerFont, .foregroundColor: color])
        let name = switch sort {
        case .ascending: "arrow.up"
        case .descending: "arrow.down"
        case nil: "chevron.down"
        }
        let configuration = UIImage.SymbolConfiguration(font: headerFont, scale: .small)
        if let symbol = UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(attachment: NSTextAttachment(image: symbol)))
        }
        return text
    }

    private func relayout() {
        let rows = model?.order.count ?? 0
        let character = ("0" as NSString).size(withAttributes: [.font: Self.font]).width
        let gutter = ceil(CGFloat(String(max(1, rows)).count) * character) + Self.numberLeading + Self.numberTrailing
        let filled = TableGridGeometry.filling(layout.viewWidth - gutter, widths: widths, sized: sized)
        layout.geometry = TableGridGeometry(widths: filled, gutter: gutter, rows: rows)
        layout.invalidateLayout()
        placeIndicators()
    }

    /// Keeps the scroll indicators beside what scrolls: the vertical one
    /// below the titles, the horizontal one past the row numbers and
    /// frozen columns.
    func placeIndicators() {
        let geometry = layout.geometry
        let left = geometry.lefts.indices.contains(layout.frozen) ? geometry.lefts[layout.frozen] : geometry.gutter
        collection.verticalScrollIndicatorInsets = UIEdgeInsets(top: TableGridGeometry.headerHeight, left: 0, bottom: 0, right: 0)
        collection.horizontalScrollIndicatorInsets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: 0)
    }

    /// Sets a column's width, within bounds.
    func setWidth(_ width: CGFloat, column: Int) {
        guard widths.indices.contains(column) else { return }
        widths[column] = min(Self.widestWidth, max(Self.minimumWidth, width))
        sized.insert(column)
        relayout()
        reconfigureVisible()
    }

    /// Fits a column to the widest of its title and the values that show.
    func fit(_ column: Int) {
        guard let table, let model, widths.indices.contains(column) else { return }
        var width = titleWidth(column)
        for position in layout.geometry.rows(crossing: layout.visible.y, layout.visible.y + collection.bounds.height) {
            guard let row = model.row(at: position) else { continue }
            let text = oneLine(table.cell(column, in: table.record(row)))
            width = max(width, ceil((text as NSString).size(withAttributes: [.font: Self.font]).width) + Self.padding * 2)
        }
        setWidth(width, column: column)
    }

    /// Brings a cell, or a row when `column` is nil, into view.
    func show(position: Int, column: Int?, center: Bool, animated: Bool) {
        let inset = collection.adjustedContentInset
        let size = CGSize(width: collection.bounds.width - inset.left - inset.right,
                          height: collection.bounds.height - inset.top - inset.bottom)
        let target = layout.geometry.scroll(toShow: position, column: column, from: layout.visible, size: size,
                                            frozen: layout.frozen, center: center)
        collection.setContentOffset(CGPoint(x: target.x - inset.left, y: target.y - inset.top), animated: animated)
    }

    /// Keeps the last row being commented on, and the one after it, which
    /// the handle hangs over, in view as the keyboard, or a
    /// comment taking another line, leaves the table less room.
    private func showChosen() {
        guard dragged == nil, let last = chosen?.upperBound else { return }
        show(position: min(last + 1, layout.geometry.rows - 1), column: nil, center: false, animated: collection.window != nil)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        placeHandle()
        let top = layout.visible.y + TableGridGeometry.headerHeight
        input?.link.topPosition = layout.geometry.rows(crossing: top, top).lowerBound
        // The frozen columns' edge shows only while the rest scrolls under it.
        let sideways = layout.visible.x > 0
        if sideways != scrolledSideways {
            scrolledSideways = sideways
            if layout.frozen > 0 { reconfigureVisible() }
        }
    }

    // MARK: Data

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        table == nil ? 0 : layout.geometry.rows + 1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        layout.geometry.widths.count + 1
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TableGridCell.identifier, for: indexPath)
        if let cell = cell as? TableGridCell { configure(cell, at: indexPath) }
        return cell
    }

    private func reconfigureVisible() {
        for indexPath in collection.indexPathsForVisibleItems {
            if let cell = collection.cellForItem(at: indexPath) as? TableGridCell { configure(cell, at: indexPath) }
        }
        placeHandle()
    }

    // MARK: Choosing rows

    /// A tap on a row number chooses its row for a comment.
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard indexPath.item == 0, indexPath.section > 0 else { return }
        choose(indexPath.section - 1...indexPath.section - 1)
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        indexPath.item == 0 && indexPath.section > 0 && input?.comment != nil
    }

    /// Opens the comment on the rows at `positions`, when they run on in the file.
    private func choose(_ positions: ClosedRange<Int>) {
        guard let comment = input?.comment, let lines = lines(positions),
              lines.count <= AnnotationSelection.maximumLines else { return }
        comment(lines)
    }

    private func lines(_ positions: ClosedRange<Int>) -> ClosedRange<Int>? {
        guard let table, let model else { return nil }
        return TableRowSelection.lines(positions, row: model.row(at:), lines: { table.record($0).lines })
    }

    /// The positions from the chosen rows' first down toward `target`.
    private func extended(toward target: Int) -> ClosedRange<Int>? {
        guard let start = chosen?.lowerBound, let table, let model else { return nil }
        return TableRowSelection.extend(from: start, toward: target, row: model.row(at:),
                                        lines: { table.record($0).lines },
                                        maximumLines: AnnotationSelection.maximumLines)
    }

    @objc private func dragHandle(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began, .changed:
            let y = pan.location(in: collection).y - TableGridGeometry.headerHeight
            let target = Int(floor(y / TableGridGeometry.rowHeight))
            let next = extended(toward: target)
            if next != dragged {
                dragged = next
                reconfigureVisible()
            }
        case .ended:
            if let dragged, dragged != chosen { choose(dragged) }
            dragged = nil
            reconfigureVisible()
        default:
            dragged = nil
            reconfigureVisible()
        }
    }

    /// VoiceOver's swipe up and down on the handle: one row more or fewer.
    private func adjustSelection(by rows: Int) {
        guard let chosen, let next = extended(toward: max(chosen.lowerBound, chosen.upperBound + rows)),
              next != chosen else { return }
        choose(next)
    }

    /// Hangs the handle under the chosen rows, at the row numbers' edge,
    /// while the comment is open and the rows show below the titles.
    private func placeHandle() {
        guard let rows = dragged ?? chosen, input?.comment != nil else {
            handle.isHidden = true
            return
        }
        let geometry = layout.geometry, visible = layout.visible
        let center = CGPoint(x: visible.x + geometry.gutter,
                             y: TableGridGeometry.headerHeight + CGFloat(rows.upperBound + 1) * TableGridGeometry.rowHeight)
        handle.center = center
        handle.isHidden = center.y < visible.y + TableGridGeometry.headerHeight
        handle.accessibilityValue = rows.count == 1 ? "1 row" : "\(rows.count) rows"
    }

    /// The number a row shows: its place among the file's rows, from 1.
    func number(at position: Int) -> Int? { model?.row(at: position).map { $0 + 1 } }

    /// A column's title, on one line.
    func title(_ column: Int) -> String {
        guard let table, let header = table.header else { return "" }
        return oneLine(table.cell(column, in: header))
    }

    private func oneLine(_ value: String) -> String { DelimitedTable.oneLine(value, limit: Self.shownUnits) }

    private func alignsRight(_ column: Int) -> Bool {
        model?.hints.indices.contains(column) == true && model?.hints[column].numeric == true
    }

    /// A value as its cell shows it, with find's marks.
    func text(position: Int, column: Int) -> NSAttributedString {
        guard let table, let model else { return NSAttributedString() }
        let value: String
        if position < 0 {
            value = title(column)
        } else {
            guard let row = model.row(at: position) else { return NSAttributedString() }
            value = oneLine(table.cell(column, in: table.record(row)))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignsRight(column) ? .right : .left
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: value, attributes: [
            .font: position < 0 ? Self.headerFont : Self.font, .foregroundColor: UIColor(Theme.text),
            .paragraphStyle: paragraph])
        if let piece = model.findIndex?.piece(position: position, column: column), let marks = input?.marks(piece) {
            let length = text.length
            for mark in marks.filter({ !$0.current }) + marks.filter(\.current) where mark.range.lowerBound < length {
                let range = NSRange(location: mark.range.lowerBound, length: min(mark.range.upperBound, length) - mark.range.lowerBound)
                text.addAttribute(.backgroundColor, value: UIColor(mark.current ? Theme.accent : Theme.findMatch), range: range)
                if mark.current { text.addAttribute(.foregroundColor, value: UIColor.white, range: range) }
            }
        }
        return text
    }

    private func configure(_ cell: TableGridCell, at indexPath: IndexPath) {
        let position = indexPath.section - 1, column = indexPath.item - 1
        let frozen = layout.frozen
        // The frozen columns' right edge shows once the rest scrolls under it.
        let edge = column == frozen - 1 && layout.visible.x > 0
        if indexPath.item == 0 {
            let label = position < 0 ? "" : number(at: position).map(String.init) ?? ""
            let noted = position >= 0 && model?.row(at: position).map(noteRows.contains) == true
            let isChosen = (dragged ?? chosen)?.contains(position) == true
            cell.configureNumber(label, noted: noted, chosen: isChosen, choosable: input?.comment != nil, header: position < 0)
            cell.accessibilityLabel = position < 0 ? nil : "Row \(label)"
        } else if position < 0 {
            let sort = model?.sort.flatMap { $0.column == column ? $0.direction : nil }
            cell.configureHeader(title(column), sort: sort, right: alignsRight(column), edge: edge, menu: headerMenu(column))
        } else {
            cell.configureValue(text(position: position, column: column), edge: edge)
            cell.accessibilityLabel = "\(title(column)), \(cell.valueText)"
            cell.accessibilityHint = number(at: position).map { "Row \($0)" }
            cell.accessibilityCustomActions = actions(position: position, column: column).map { action in
                UIAccessibilityCustomAction(name: action.title) { _ in action.run(); return true }
            }
        }
    }

    // MARK: Menus

    /// A column title's menu: sort, size, and freeze.
    private func headerMenu(_ column: Int) -> UIMenu {
        UIMenu(title: title(column), children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.headerItems(column) ?? [])
        }])
    }

    func headerItems(_ column: Int) -> [UIMenuElement] {
        guard let model else { return [] }
        let sort = model.sort.flatMap { $0.column == column ? $0.direction : nil }
        func choice(_ title: String, _ state: Bool, _ target: DelimitedTable.Direction?) -> UIAction {
            UIAction(title: title, state: state ? .on : .off) { [weak self] _ in self?.sort(column, target) }
        }
        let sorting = UIMenu(options: .displayInline, children: [
            choice("Sort Ascending", sort == .ascending, .ascending),
            choice("Sort Descending", sort == .descending, .descending),
            choice("File Order", model.sort == nil, nil),
        ])
        let sizing = UIMenu(options: .displayInline, children: [
            UIAction(title: "Column Width…") { [weak self] _ in self?.askWidth(column) },
            UIAction(title: "Fit Width") { [weak self] _ in self?.fit(column) },
        ])
        var freezing: [UIMenuElement] = []
        let frozen = model.frozenColumns
        if column < (table?.columnCount ?? 0) - 1, frozen != column + 1 {
            freezing.append(UIAction(title: "Freeze Through \(title(column).prefix(40))") { [weak self] _ in
                self?.model?.freezeColumns(column + 1)
            })
        }
        if frozen > 0 {
            freezing.append(UIAction(title: frozen == 1 ? "Unfreeze Column" : "Unfreeze Columns") { [weak self] _ in
                self?.model?.freezeColumns(0)
            })
        }
        return [sorting, sizing] + (freezing.isEmpty ? [] : [UIMenu(options: .displayInline, children: freezing)])
    }

    /// Sorts by `column` in `direction`, or back to file order for nil.
    func sort(_ column: Int, _ direction: DelimitedTable.Direction?) {
        guard let model else { return }
        let wanted = direction.map { DelimitedTableModel.Sort(column: column, direction: $0) }
        // The model cycles ascending, descending, file order.
        for _ in 0..<3 where model.sort != wanted { model.cycleSort(wanted?.column ?? model.sort?.column ?? column) }
    }

    private func askWidth(_ column: Int) {
        guard widths.indices.contains(column), let presenter = collection.presentingController else { return }
        let alert = UIAlertController(title: "Column Width", message: "\(Int(Self.minimumWidth))–\(Int(Self.widestWidth)) points",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.keyboardType = .numberPad
            field.text = String(Int(self.layout.geometry.widths[column]))
            field.accessibilityIdentifier = "column-width"
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Set", style: .default) { [weak self, weak alert] _ in
            guard let text = alert?.textFields?.first?.text, let width = Double(text) else { return }
            self?.setWidth(CGFloat(width), column: column)
        })
        presenter.present(alert, animated: true)
    }

    /// What a press on a value, or a row number when `column` is nil, offers.
    struct Action {
        let title: String
        let image: String
        let run: () -> Void
    }

    func actions(position: Int, column: Int?) -> [Action] {
        guard let table, let row = model?.row(at: position) else { return [] }
        var actions: [Action] = []
        if let column {
            let value = table.cell(column, in: table.record(row))
            actions.append(Action(title: "Copy Cell", image: "doc.on.doc") { UIPasteboard.general.string = value })
        }
        actions.append(Action(title: "Copy Row as TSV", image: "tablecells") {
            Task {
                guard let text = try? await table.copyRow(row) else { return }
                UIPasteboard.general.string = text
            }
        })
        let lines = table.record(row).lines
        if let comment = input?.comment, lines.count <= AnnotationSelection.maximumLines {
            actions.append(Action(title: "Comment on Row", image: "text.bubble") { comment(lines) })
        }
        return actions
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let item = indexPaths.first, item.section > 0 else { return nil }
        let actions = actions(position: item.section - 1, column: item.item > 0 ? item.item - 1 : nil)
        guard !actions.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: actions.map { action in
                UIAction(title: action.title, image: UIImage(systemName: action.image)) { _ in action.run() }
            })
        })
    }
}

/// One cell of the grid: a value, a title with its menu, or a row number.
final class TableGridCell: UICollectionViewCell {
    static let identifier = "table-cell"
    private let label = UILabel()
    private let bar = UIView()
    private let edge = UIView()
    private let rule = UIView()
    private var button: UIButton?

    var valueText: String { label.attributedText?.string ?? "" }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        contentView.addSubview(label)
        for view in [bar, edge, rule] { contentView.addSubview(view) }
        bar.backgroundColor = UIColor(Theme.accent)
        edge.backgroundColor = UIColor(Theme.border)
        rule.backgroundColor = UIColor(Theme.border)
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The label's room before and after it.
    private var inset = (leading: TableGridController.padding, trailing: TableGridController.padding)

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        label.frame = CGRect(x: inset.leading, y: 0,
                             width: max(0, bounds.width - inset.leading - inset.trailing), height: bounds.height)
        bar.frame = CGRect(x: 3, y: 10, width: 2, height: max(0, bounds.height - 20))
        edge.frame = CGRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height)
        rule.frame = CGRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1)
        button?.frame = bounds
    }

    private func reset(background: Color) {
        contentView.backgroundColor = UIColor(background)
        bar.isHidden = true
        edge.isHidden = true
        rule.isHidden = true
        button?.removeFromSuperview()
        button = nil
        accessibilityCustomActions = nil
        accessibilityHint = nil
        accessibilityTraits = .staticText
    }

    func configureNumber(_ number: String, noted: Bool, chosen: Bool, choosable: Bool, header: Bool) {
        reset(background: header ? Theme.raised : chosen ? Theme.accent : Theme.surface)
        inset = (TableGridController.numberLeading, TableGridController.numberTrailing)
        label.attributedText = NSAttributedString(string: number, attributes: [
            .font: TableGridController.font, .foregroundColor: chosen ? UIColor.white : UIColor(Theme.text)])
        accessibilityTraits = (choosable ? UIAccessibilityTraits.button : .staticText).union(chosen ? .selected : [])
        bar.isHidden = !noted || chosen
        // A line under every row, as under the titles.
        rule.isHidden = false
        label.textAlignment = .natural
        isAccessibilityElement = !header
        setNeedsLayout()
    }

    /// `right` puts the title over values that align right.
    func configureHeader(_ title: String, sort: DelimitedTable.Direction?, right: Bool, edge pinned: Bool, menu: UIMenu) {
        reset(background: Theme.raised)
        inset = (TableGridController.padding, TableGridController.padding)
        label.attributedText = TableGridController.headerText(title, sort: sort)
        label.textAlignment = right ? .right : .natural
        rule.isHidden = false
        edge.isHidden = !pinned
        let button = UIButton(type: .system)
        button.menu = menu
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = title
        button.accessibilityValue = switch sort {
        case .ascending: "Sorted ascending"
        case .descending: "Sorted descending"
        case nil: nil
        }
        contentView.addSubview(button)
        self.button = button
        isAccessibilityElement = false
        setNeedsLayout()
    }

    func configureValue(_ text: NSAttributedString, edge pinned: Bool) {
        reset(background: Theme.surface)
        inset = (TableGridController.padding, TableGridController.padding)
        label.attributedText = text
        edge.isHidden = !pinned
        rule.isHidden = false
        isAccessibilityElement = true
        setNeedsLayout()
    }
}

extension UIView {
    /// The view controller that can present over this view.
    var presentingController: UIViewController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let controller = next as? UIViewController {
                var top = controller
                while let presented = top.presentedViewController { top = presented }
                return top
            }
            responder = next
        }
        return nil
    }
}

/// The handle under a table's chosen rows: the line view's, dragged down
/// over more rows, or adjusted a row at a time with VoiceOver.
final class TableSelectionHandle: UIView {
    var adjust: ((Int) -> Void)?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        let dot = UIView(frame: CGRect(x: 22 - SelectionHandle.size / 2, y: 22 - SelectionHandle.size / 2,
                                       width: SelectionHandle.size, height: SelectionHandle.size))
        dot.backgroundColor = UIColor(Theme.accent)
        dot.layer.cornerRadius = SelectionHandle.size / 2
        dot.layer.borderWidth = 2
        dot.isUserInteractionEnabled = false
        addSubview(dot)
        isAccessibilityElement = true
        accessibilityLabel = "Selection handle"
        accessibilityTraits = .adjustable
        accessibilityIdentifier = "table-selection-handle"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (handle: TableSelectionHandle, _) in
            handle.ring()
        }
        ring()
    }

    /// The dot's ring, in the surface's color for the appearance.
    private func ring() {
        subviews.first?.layer.borderColor = UIColor(Theme.surface).resolvedColor(with: traitCollection).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func accessibilityIncrement() { adjust?(1) }
    override func accessibilityDecrement() { adjust?(-1) }
}
