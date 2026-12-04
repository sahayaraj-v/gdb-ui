import SwiftUI
import AppKit
import DebuggerCore

/// AppKit-backed OllyDbg/x64dbg-style Disassembly canvas with sticky resizable column headers,
/// Bezier jump arrows, taken/not-taken badges, instruction documentation, and token highlighting.
public struct DisassemblyCanvasView: NSViewRepresentable {
    public let items: [DisassemblyItem]
    public let branchArrows: [BranchArrow]
    public let activePC: Address?
    public let selectedAddress: Address?
    public let highlightedSourceLine: Int?
    public let highlightedToken: String?
    public let breakpointAddresses: Set<Address>
    public let registers: [RegisterValue]
    public let visibleColumns: Set<DisassemblyColumn>
    public let architecture: TargetArchitecture
    public let disassemblySyntax: DisassemblySyntax
    public let addressWidth: Int

    public let onSelectInstruction: (DisassemblyInstruction) -> Void
    public let onToggleBreakpoint: (Address) -> Void
    public let onHighlightToken: (String?) -> Void
    public let onFollowAddress: (Address) -> Void
    public let onRunToAddress: ((Address) -> Void)?
    public let onSetProgramCounter: ((Address) -> Void)?
    public let onFollowInHex: ((Address) -> Void)?
    public let onToggleColumn: (DisassemblyColumn) -> Void
    public let onResetColumns: () -> Void

    public init(
        items: [DisassemblyItem],
        branchArrows: [BranchArrow],
        activePC: Address?,
        selectedAddress: Address?,
        highlightedSourceLine: Int?,
        highlightedToken: String?,
        breakpointAddresses: Set<Address>,
        registers: [RegisterValue] = [],
        visibleColumns: Set<DisassemblyColumn> = DisassemblyColumn.defaultVisible,
        architecture: TargetArchitecture = .aarch64,
        disassemblySyntax: DisassemblySyntax = .intel,
        addressWidth: Int = 16,
        onSelectInstruction: @escaping (DisassemblyInstruction) -> Void,
        onToggleBreakpoint: @escaping (Address) -> Void,
        onHighlightToken: @escaping (String?) -> Void,
        onFollowAddress: @escaping (Address) -> Void,
        onRunToAddress: ((Address) -> Void)? = nil,
        onSetProgramCounter: ((Address) -> Void)? = nil,
        onFollowInHex: ((Address) -> Void)? = nil,
        onToggleColumn: @escaping (DisassemblyColumn) -> Void = { _ in },
        onResetColumns: @escaping () -> Void = {}
    ) {
        self.items = items
        self.branchArrows = branchArrows
        self.activePC = activePC
        self.selectedAddress = selectedAddress
        self.highlightedSourceLine = highlightedSourceLine
        self.highlightedToken = highlightedToken
        self.breakpointAddresses = breakpointAddresses
        self.registers = registers
        self.visibleColumns = visibleColumns
        self.architecture = architecture
        self.disassemblySyntax = disassemblySyntax
        self.addressWidth = addressWidth
        self.onSelectInstruction = onSelectInstruction
        self.onToggleBreakpoint = onToggleBreakpoint
        self.onHighlightToken = onHighlightToken
        self.onFollowAddress = onFollowAddress
        self.onRunToAddress = onRunToAddress
        self.onSetProgramCounter = onSetProgramCounter
        self.onFollowInHex = onFollowInHex
        self.onToggleColumn = onToggleColumn
        self.onResetColumns = onResetColumns
    }

    public func makeNSView(context: Context) -> DisassemblyContainerView {
        DisassemblyContainerView()
    }

    public func updateNSView(_ container: DisassemblyContainerView, context: Context) {
        container.update(
            items: items,
            branchArrows: branchArrows,
            activePC: activePC,
            selectedAddress: selectedAddress,
            highlightedSourceLine: highlightedSourceLine,
            highlightedToken: highlightedToken,
            breakpointAddresses: breakpointAddresses,
            registers: registers,
            visibleColumns: visibleColumns,
            architecture: architecture,
            disassemblySyntax: disassemblySyntax,
            addressWidth: addressWidth,
            onSelectInstruction: onSelectInstruction,
            onToggleBreakpoint: onToggleBreakpoint,
            onHighlightToken: onHighlightToken,
            onFollowAddress: onFollowAddress,
            onRunToAddress: onRunToAddress,
            onSetProgramCounter: onSetProgramCounter,
            onFollowInHex: onFollowInHex,
            onToggleColumn: onToggleColumn,
            onResetColumns: onResetColumns
        )
    }
}

// MARK: - Shared Column Layout Model

extension DisassemblyColumn {
    var minWidth: CGFloat {
        switch self {
        case .flow: return 48
        case .address: return 64
        case .opcodes: return 56
        case .mnemonic: return 52
        case .operands: return 90
        case .documentation: return 140
        case .comments: return 90
        }
    }

    var maxWidth: CGFloat {
        switch self {
        case .flow: return 240
        case .address: return 320
        case .opcodes: return 420
        case .mnemonic: return 260
        case .operands: return 900
        case .documentation: return 1100
        case .comments: return 900
        }
    }
}

struct ColumnFrame {
    let column: DisassemblyColumn
    let minX: CGFloat
    let width: CGFloat
    var maxX: CGFloat { minX + width }
}

final class DisassemblyColumnLayout {
    private var autoWidths: [DisassemblyColumn: CGFloat] = [
        .flow: 78,
        .address: 146,
        .opcodes: 130,
        .mnemonic: 88,
        .operands: 280,
        .documentation: 360,
        .comments: 240
    ]
    private var customWidths: [DisassemblyColumn: CGFloat] = [:]

    var activeResizeColumn: DisassemblyColumn?

    func visibleColumns(from selected: Set<DisassemblyColumn>) -> [DisassemblyColumn] {
        DisassemblyColumn.orderedVisible(from: selected)
    }

    func width(for column: DisassemblyColumn) -> CGFloat {
        customWidths[column] ?? autoWidths[column] ?? column.minWidth
    }

    func setCustomWidth(_ proposed: CGFloat, for column: DisassemblyColumn) {
        let clamped = min(column.maxWidth, max(column.minWidth, round(proposed)))
        customWidths[column] = clamped
    }

    func resetWidth(for column: DisassemblyColumn) {
        customWidths.removeValue(forKey: column)
    }

    func resetAllWidths() {
        customWidths.removeAll()
    }

    func updateAutoWidths(
        items: [DisassemblyItem],
        documentationByAddress: [Address: InstructionDocumentation],
        addressWidth: Int,
        monoFont: NSFont,
        boldMonoFont: NSFont,
        smallMonoFont: NSFont,
        docSummaryFont: NSFont
    ) {
        let addrSample = String(repeating: "0", count: max(addressWidth, 8)) as NSString
        autoWidths[.address] = ceil(addrSample.size(withAttributes: [.font: monoFont]).width) + 28

        var maxOpcodeW: CGFloat = 84
        var maxMnemonicW: CGFloat = 56
        var maxOperandsW: CGFloat = 200
        var maxDocW: CGFloat = 240
        let smallAttrs: [NSAttributedString.Key: Any] = [.font: smallMonoFont]
        let boldAttrs: [NSAttributedString.Key: Any] = [.font: boldMonoFont]
        let monoAttrs: [NSAttributedString.Key: Any] = [.font: monoFont]
        let summaryAttrs: [NSAttributedString.Key: Any] = [.font: docSummaryFont]
        let sepWidth = ("  —  " as NSString).size(withAttributes: summaryAttrs).width

        for item in items {
            if case .instruction(let ins) = item.kind {
                if !ins.opcodes.isEmpty {
                    let w = (ins.opcodes as NSString).size(withAttributes: smallAttrs).width
                    if w > maxOpcodeW { maxOpcodeW = w }
                }
                if !ins.mnemonic.isEmpty {
                    let w = (ins.mnemonic as NSString).size(withAttributes: boldAttrs).width
                    if w > maxMnemonicW { maxMnemonicW = w }
                }
                if !ins.operands.isEmpty {
                    let w = (ins.operands as NSString).size(withAttributes: monoAttrs).width
                    if w > maxOperandsW { maxOperandsW = w }
                }
                if let doc = documentationByAddress[ins.address] {
                    let synW = (doc.syntax as NSString).size(withAttributes: smallAttrs).width
                    let sumW = (doc.summary as NSString).size(withAttributes: summaryAttrs).width
                    let totalW = synW + sepWidth + sumW
                    if totalW > maxDocW { maxDocW = totalW }
                }
            }
        }

        autoWidths[.opcodes] = min(220, max(96, ceil(maxOpcodeW) + 20))
        autoWidths[.mnemonic] = min(124, max(76, ceil(maxMnemonicW) + 18))
        autoWidths[.operands] = min(380, max(220, ceil(maxOperandsW) + 24))
        autoWidths[.documentation] = min(520, max(260, ceil(maxDocW) + 22))
    }

    func columnFrames(visibleColumns selected: Set<DisassemblyColumn>) -> [ColumnFrame] {
        var x: CGFloat = 0
        var frames: [ColumnFrame] = []
        for col in visibleColumns(from: selected) {
            let w = width(for: col)
            frames.append(ColumnFrame(column: col, minX: x, width: w))
            x += w
        }
        return frames
    }

    func frame(for column: DisassemblyColumn, visibleColumns selected: Set<DisassemblyColumn>) -> ColumnFrame? {
        columnFrames(visibleColumns: selected).first { $0.column == column }
    }

    func totalWidth(visibleColumns selected: Set<DisassemblyColumn>) -> CGFloat {
        visibleColumns(from: selected).reduce(0) { $0 + width(for: $1) }
    }
}

// MARK: - Container View (Pinned Header + Scrollable Canvas)

public final class DisassemblyContainerView: NSView {
    private let headerHeight: CGFloat = 26.0
    private let columnLayout = DisassemblyColumnLayout()
    private let headerView: DisassemblyHeaderNSView
    private let scrollView: NSScrollView
    private let canvas: DisassemblyNSView

    private var cachedDocArch: TargetArchitecture?
    private var cachedDocSyntax: DisassemblySyntax?
    private var cachedDocItems: [DisassemblyItem] = []

    override public var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        self.headerView = DisassemblyHeaderNSView(columnLayout: columnLayout)
        self.scrollView = NSScrollView()
        self.canvas = DisassemblyNSView(columnLayout: columnLayout)
        super.init(frame: frameRect)

        headerView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0)
        scrollView.documentView = canvas
        scrollView.contentView.postsBoundsChangedNotifications = true

        headerView.onColumnsChanged = { [weak self] in
            self?.updateCanvasGeometry()
        }

        addSubview(headerView)
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: headerHeight),

            scrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func clipBoundsDidChange(_ notification: Notification) {
        headerView.horizontalScrollOffset = scrollView.contentView.bounds.origin.x
        headerView.needsDisplay = true
    }

    public override func layout() {
        super.layout()
        headerView.horizontalScrollOffset = scrollView.contentView.bounds.origin.x
        updateCanvasGeometry()
    }

    func update(
        items: [DisassemblyItem],
        branchArrows: [BranchArrow],
        activePC: Address?,
        selectedAddress: Address?,
        highlightedSourceLine: Int?,
        highlightedToken: String?,
        breakpointAddresses: Set<Address>,
        registers: [RegisterValue],
        visibleColumns: Set<DisassemblyColumn>,
        architecture: TargetArchitecture,
        disassemblySyntax: DisassemblySyntax,
        addressWidth: Int,
        onSelectInstruction: @escaping (DisassemblyInstruction) -> Void,
        onToggleBreakpoint: @escaping (Address) -> Void,
        onHighlightToken: @escaping (String?) -> Void,
        onFollowAddress: @escaping (Address) -> Void,
        onRunToAddress: ((Address) -> Void)?,
        onSetProgramCounter: ((Address) -> Void)?,
        onFollowInHex: ((Address) -> Void)?,
        onToggleColumn: @escaping (DisassemblyColumn) -> Void,
        onResetColumns: @escaping () -> Void
    ) {
        let pcChanged = canvas.activePC != activePC

        if cachedDocArch != architecture || cachedDocSyntax != disassemblySyntax || cachedDocItems != items {
            var docMap: [Address: InstructionDocumentation] = [:]
            docMap.reserveCapacity(items.count)
            for item in items {
                if case .instruction(let ins) = item.kind,
                   let doc = InstructionDocumentationProvider.lookup(
                       instruction: ins,
                       architecture: architecture,
                       syntax: disassemblySyntax
                   ) {
                    docMap[ins.address] = doc
                }
            }
            canvas.documentationByAddress = docMap
            cachedDocArch = architecture
            cachedDocSyntax = disassemblySyntax
            cachedDocItems = items
        }

        canvas.items = items
        canvas.branchArrows = branchArrows
        canvas.activePC = activePC
        canvas.selectedAddress = selectedAddress
        canvas.highlightedSourceLine = highlightedSourceLine
        canvas.highlightedToken = highlightedToken
        canvas.breakpointAddresses = breakpointAddresses
        canvas.updateRegisters(registers, pointerWidthBytes: architecture.pointerWidthBytes)
        canvas.visibleColumns = visibleColumns
        canvas.addressWidth = addressWidth
        canvas.onSelectInstruction = onSelectInstruction
        canvas.onToggleBreakpoint = onToggleBreakpoint
        canvas.onHighlightToken = onHighlightToken
        canvas.onFollowAddress = onFollowAddress
        canvas.onRunToAddress = onRunToAddress
        canvas.onSetProgramCounter = onSetProgramCounter
        canvas.onFollowInHex = onFollowInHex

        headerView.visibleColumns = visibleColumns
        headerView.onToggleColumn = onToggleColumn
        headerView.onResetColumns = onResetColumns

        columnLayout.updateAutoWidths(
            items: items,
            documentationByAddress: canvas.documentationByAddress,
            addressWidth: addressWidth,
            monoFont: canvas.monoFont,
            boldMonoFont: canvas.boldMonoFont,
            smallMonoFont: canvas.smallMonoFont,
            docSummaryFont: canvas.docSummaryFont
        )

        updateCanvasGeometry()

        if pcChanged, let pc = activePC,
           let row = items.firstIndex(where: {
               if case .instruction(let ins) = $0.kind { return ins.address == pc }
               return false
           }) {
            let targetY = CGFloat(row) * canvas.rowHeight
            let visible = scrollView.documentVisibleRect
            if targetY < visible.minY + 40 || targetY > visible.maxY - 60 {
                canvas.scrollToVisible(NSRect(x: 0, y: max(0, targetY - 100), width: 10, height: 220))
            }
        }
    }

    private func updateCanvasGeometry() {
        let minWidth = max(scrollView.contentSize.width, columnLayout.totalWidth(visibleColumns: canvas.visibleColumns) + 24)
        let height = max(scrollView.contentSize.height, CGFloat(max(canvas.items.count, 1)) * canvas.rowHeight + 24)
        if canvas.frame.width != minWidth || canvas.frame.height != height {
            canvas.frame = NSRect(x: 0, y: 0, width: minWidth, height: height)
        }
        headerView.horizontalScrollOffset = scrollView.contentView.bounds.origin.x
        headerView.needsDisplay = true
        canvas.needsDisplay = true
    }
}

// MARK: - Sticky Resizable Column Header View

final class DisassemblyHeaderNSView: NSView {
    let columnLayout: DisassemblyColumnLayout
    var visibleColumns: Set<DisassemblyColumn> = DisassemblyColumn.defaultVisible
    var horizontalScrollOffset: CGFloat = 0
    var onColumnsChanged: (() -> Void)?
    var onToggleColumn: ((DisassemblyColumn) -> Void)?
    var onResetColumns: (() -> Void)?

    private var hoveredDivider: DisassemblyColumn?
    private var resizingColumn: DisassemblyColumn?
    private var dragStartWindowX: CGFloat = 0
    private var dragStartWidth: CGFloat = 0
    private var cursorPushed = false
    private var trackingArea: NSTrackingArea?

    private let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private let hitTolerance: CGFloat = 5.0
    private let truncatingStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    override var isFlipped: Bool { true }

    init(columnLayout: DisassemblyColumnLayout) {
        self.columnLayout = columnLayout
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Disassembly Columns")
        menu.autoenablesItems = false

        let activeCount = DisassemblyColumn.orderedVisible(from: visibleColumns).count
        for col in DisassemblyColumn.allCases {
            let item = NSMenuItem(
                title: col.title,
                action: #selector(handleToggleColumnMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = col.rawValue
            let isVisible = visibleColumns.contains(col)
            item.state = isVisible ? .on : .off
            item.isEnabled = !(isVisible && activeCount <= 1)
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let resetWidthsItem = NSMenuItem(
            title: "Reset Column Widths",
            action: #selector(handleResetWidthsMenuItem(_:)),
            keyEquivalent: ""
        )
        resetWidthsItem.target = self
        menu.addItem(resetWidthsItem)

        let resetColumnsItem = NSMenuItem(
            title: "Reset Default Columns",
            action: #selector(handleResetColumnsMenuItem(_:)),
            keyEquivalent: ""
        )
        resetColumnsItem.target = self
        menu.addItem(resetColumnsItem)

        return menu
    }

    @objc private func handleToggleColumnMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let col = DisassemblyColumn(rawValue: raw) else { return }
        onToggleColumn?(col)
    }

    @objc private func handleResetWidthsMenuItem(_ sender: NSMenuItem) {
        columnLayout.resetAllWidths()
        onColumnsChanged?()
    }

    @objc private func handleResetColumnsMenuItem(_ sender: NSMenuItem) {
        onResetColumns?()
    }

    private func dividerColumn(at viewX: CGFloat) -> DisassemblyColumn? {
        let contentX = viewX + horizontalScrollOffset
        let frames = columnLayout.columnFrames(visibleColumns: visibleColumns)
        var best: (column: DisassemblyColumn, distance: CGFloat)?
        for frame in frames {
            let dist = abs(contentX - frame.maxX)
            if dist <= hitTolerance {
                if best == nil || dist < best!.distance {
                    best = (frame.column, dist)
                }
            }
        }
        return best?.column
    }

    override func mouseMoved(with event: NSEvent) {
        guard resizingColumn == nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let hit = dividerColumn(at: pt.x)
        if hit != hoveredDivider {
            hoveredDivider = hit
            needsDisplay = true
        }
        if hit != nil {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard resizingColumn == nil else { return }
        if hoveredDivider != nil {
            hoveredDivider = nil
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let col = dividerColumn(at: pt.x) else { return }

        // Double-click a column divider to reset that column back to auto-fit width
        if event.clickCount == 2 {
            columnLayout.resetWidth(for: col)
            onColumnsChanged?()
            return
        }

        resizingColumn = col
        columnLayout.activeResizeColumn = col
        dragStartWindowX = event.locationInWindow.x
        dragStartWidth = columnLayout.width(for: col)
        if !cursorPushed {
            NSCursor.resizeLeftRight.push()
            cursorPushed = true
        }
        onColumnsChanged?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let col = resizingColumn else { return }
        let delta = event.locationInWindow.x - dragStartWindowX
        columnLayout.setCustomWidth(dragStartWidth + delta, for: col)
        onColumnsChanged?()
    }

    override func mouseUp(with event: NSEvent) {
        guard resizingColumn != nil else { return }
        resizingColumn = nil
        columnLayout.activeResizeColumn = nil
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        let pt = convert(event.locationInWindow, from: nil)
        hoveredDivider = bounds.contains(pt) ? dividerColumn(at: pt.x) : nil
        if hoveredDivider != nil {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.arrow.set()
        }
        onColumnsChanged?()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.19, alpha: 1.0).setFill()
        dirtyRect.fill()

        let frames = columnLayout.columnFrames(visibleColumns: visibleColumns)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: headerFont,
            .foregroundColor: NSColor(white: 0.84, alpha: 1.0),
            .paragraphStyle: truncatingStyle
        ]

        for frame in frames {
            let drawX = frame.minX - horizontalScrollOffset
            let rightEdge = frame.maxX - horizontalScrollOffset

            if rightEdge < dirtyRect.minX - 2 || drawX > dirtyRect.maxX + 2 {
                continue
            }

            let leftInset: CGFloat = (frame.column == .address) ? 14 : 8
            let textWidth = max(0, frame.width - leftInset - 8)
            if textWidth > 4 {
                let textRect = NSRect(x: drawX + leftInset, y: 5, width: textWidth, height: bounds.height - 8)
                (frame.column.title as NSString).draw(
                    with: textRect,
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: titleAttrs
                )
            }

            let isActive = (resizingColumn == frame.column || hoveredDivider == frame.column)
            let sepColor = isActive
                ? NSColor.controlAccentColor
                : NSColor(white: 1.0, alpha: 0.18)
            sepColor.setStroke()

            let sep = NSBezierPath()
            sep.lineWidth = isActive ? 1.5 : 1.0
            let lineX = floor(rightEdge) + 0.5
            sep.move(to: NSPoint(x: lineX, y: 4))
            sep.line(to: NSPoint(x: lineX, y: bounds.height - 4))
            sep.stroke()
        }

        // Bottom hairline separating header from disassembly rows
        NSColor(white: 1.0, alpha: 0.18).setStroke()
        let bottom = NSBezierPath()
        bottom.lineWidth = 1.0
        bottom.move(to: NSPoint(x: dirtyRect.minX, y: bounds.height - 0.5))
        bottom.line(to: NSPoint(x: dirtyRect.maxX, y: bounds.height - 0.5))
        bottom.stroke()
    }
}

// MARK: - Virtualized Disassembly Canvas

final class DisassemblyNSView: NSView {
    let rowHeight: CGFloat = 20.0
    let bpGutterWidth: CGFloat = 22.0
    let columnLayout: DisassemblyColumnLayout

    var items: [DisassemblyItem] = []
    var branchArrows: [BranchArrow] = []
    var activePC: Address?
    var selectedAddress: Address?
    var highlightedSourceLine: Int?
    var highlightedToken: String?
    var breakpointAddresses: Set<Address> = []
    var visibleColumns: Set<DisassemblyColumn> = DisassemblyColumn.defaultVisible
    var documentationByAddress: [Address: InstructionDocumentation] = [:]
    var addressWidth: Int = 16

    var onSelectInstruction: ((DisassemblyInstruction) -> Void)?
    var onToggleBreakpoint: ((Address) -> Void)?
    var onHighlightToken: ((String?) -> Void)?
    var onFollowAddress: ((Address) -> Void)?
    var onRunToAddress: ((Address) -> Void)?
    var onSetProgramCounter: ((Address) -> Void)?
    var onFollowInHex: ((Address) -> Void)?

    let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let boldMonoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
    let smallMonoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let docSummaryFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)

    private var hoverTrackingArea: NSTrackingArea?
    private var lastTooltipKey: String?
    private var hoveredRow: Int?
    private var hoveredBPGutterRow: Int?
    private var registersByLowerName: [String: RegisterValue] = [:]
    private var pointerWidthBytes: Int = 8
    private var contextMenuInstruction: DisassemblyInstruction?
    private var contextMenuBranchTarget: Address?

    override var isFlipped: Bool { true }

    func updateRegisters(_ registers: [RegisterValue], pointerWidthBytes: Int) {
        self.pointerWidthBytes = pointerWidthBytes
        var map: [String: RegisterValue] = [:]
        map.reserveCapacity(registers.count)
        for reg in registers {
            map[reg.name.lowercased()] = reg
        }
        self.registersByLowerName = map
    }

    init(columnLayout: DisassemblyColumnLayout) {
        self.columnLayout = columnLayout
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let row = Int(pt.y / rowHeight)
        let frames = columnLayout.columnFrames(visibleColumns: visibleColumns)
        let flowFrame = frames.first { $0.column == .flow }

        let validRow = (row >= 0 && row < items.count) ? row : nil
        let newBPRow: Int? = {
            guard let r = validRow, let ff = flowFrame,
                  pt.x >= ff.minX && pt.x < ff.minX + bpGutterWidth
            else { return nil }
            return r
        }()

        if hoveredRow != validRow || hoveredBPGutterRow != newBPRow {
            hoveredRow = validRow
            hoveredBPGutterRow = newBPRow
            needsDisplay = true
        }

        guard let row = validRow, case .instruction(let ins) = items[row].kind else {
            clearTooltipIfNeeded()
            return
        }

        // 1. Live register value tooltip when hovering a register token in the Operands column
        if let operandsFrame = frames.first(where: { $0.column == .operands }),
           pt.x >= operandsFrame.minX && pt.x < operandsFrame.maxX {
            if let token = operandToken(in: ins.operandTokens, atX: pt.x, originX: operandsFrame.minX + 8),
               let reg = lookupRegister(forToken: token) {
                let key = "reg:\(row):\(token.lowercased()):\(reg.rawHex)"
                guard key != lastTooltipKey else { return }
                lastTooltipKey = key
                let formatted = reg.formattedValue(pointerWidthBytes: pointerWidthBytes)
                var lines = ["\(token) (\(reg.name)) = \(formatted)"]
                if let val = reg.numericValue {
                    lines.append("dec: \(val)  (signed: \(Int64(bitPattern: val)))")
                }
                if let note = reg.annotation, !note.isEmpty {
                    lines.append(note)
                }
                self.toolTip = lines.joined(separator: "\n")
                return
            }
        }

        // 2. Instruction documentation tooltip when hovering Mnemonic or Documentation column
        guard let doc = documentationByAddress[ins.address] else {
            clearTooltipIfNeeded()
            return
        }

        let inDoc = frames.first { $0.column == .documentation }.map { pt.x >= $0.minX && pt.x < $0.maxX } ?? false
        let inMnemonic = frames.first { $0.column == .mnemonic }.map { pt.x >= $0.minX && pt.x < $0.maxX } ?? false

        guard inDoc || inMnemonic else {
            clearTooltipIfNeeded()
            return
        }

        let key = "\(ins.address.rawValue):\(doc.mnemonic)"
        guard key != lastTooltipKey else { return }
        lastTooltipKey = key

        var lines: [String] = [
            "\(doc.mnemonic) — \(doc.summary)",
            "Syntax: \(doc.syntax)"
        ]
        if let details = doc.details, !details.isEmpty {
            lines.append(details)
        }
        self.toolTip = lines.joined(separator: "\n")
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredRow != nil || hoveredBPGutterRow != nil {
            hoveredRow = nil
            hoveredBPGutterRow = nil
            needsDisplay = true
        }
        clearTooltipIfNeeded()
    }

    private func clearTooltipIfNeeded() {
        if lastTooltipKey != nil || self.toolTip != nil {
            lastTooltipKey = nil
            self.toolTip = nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let row = Int(pt.y / rowHeight)
        guard row >= 0, row < items.count else { return }

        guard case .instruction(let ins) = items[row].kind else { return }

        let flowFrame = columnLayout.frame(for: .flow, visibleColumns: visibleColumns)
        if let flowFrame, pt.x >= flowFrame.minX && pt.x < flowFrame.minX + bpGutterWidth {
            onToggleBreakpoint?(ins.address)
            return
        }

        onSelectInstruction?(ins)

        // Double-click or Cmd-click follows a branch/call target address
        if event.clickCount == 2 || event.modifierFlags.contains(.command) {
            if let arrow = branchArrows.first(where: { $0.sourceAddress == ins.address }) {
                onFollowAddress?(arrow.targetAddress)
                return
            }
        }

        // Exact token click hit-testing in Operands column
        if let operandsFrame = columnLayout.frame(for: .operands, visibleColumns: visibleColumns),
           pt.x >= operandsFrame.minX && pt.x < operandsFrame.maxX {
            if let clicked = operandToken(in: ins.operandTokens, atX: pt.x, originX: operandsFrame.minX + 8) {
                let isPunct = clicked.count == 1 && !clicked.first!.isLetter && !clicked.first!.isNumber
                if !isPunct {
                    onHighlightToken?(highlightedToken?.lowercased() == clicked.lowercased() ? nil : clicked)
                }
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let row = Int(pt.y / rowHeight)
        guard row >= 0, row < items.count,
              case .instruction(let ins) = items[row].kind
        else { return nil }

        onSelectInstruction?(ins)
        contextMenuInstruction = ins
        contextMenuBranchTarget = branchArrows.first(where: { $0.sourceAddress == ins.address })?.targetAddress

        let menu = NSMenu(title: "Disassembly")
        let hasBP = breakpointAddresses.contains(ins.address)
        let bpItem = NSMenuItem(
            title: hasBP ? "Remove Breakpoint (\(ins.address.shortHex))" : "Add Breakpoint (\(ins.address.shortHex))",
            action: #selector(contextToggleBreakpoint),
            keyEquivalent: ""
        )
        bpItem.target = self
        menu.addItem(bpItem)

        if onRunToAddress != nil {
            let runItem = NSMenuItem(title: "Run to Cursor", action: #selector(contextRunToCursor), keyEquivalent: "")
            runItem.target = self
            menu.addItem(runItem)
        }

        if onSetProgramCounter != nil {
            let pcItem = NSMenuItem(title: "Set Program Counter Here", action: #selector(contextSetPC), keyEquivalent: "")
            pcItem.target = self
            menu.addItem(pcItem)
        }

        menu.addItem(.separator())

        if let target = contextMenuBranchTarget {
            let followItem = NSMenuItem(
                title: "Follow Target (\(target.shortHex))",
                action: #selector(contextFollowTarget),
                keyEquivalent: ""
            )
            followItem.target = self
            menu.addItem(followItem)
        }

        if onFollowInHex != nil && ins.location.isVirtualAddress {
            let hexItem = NSMenuItem(
                title: "Inspect in Hex Dump (\(ins.address.shortHex))",
                action: #selector(contextInspectHex),
                keyEquivalent: ""
            )
            hexItem.target = self
            menu.addItem(hexItem)
        }

        menu.addItem(.separator())

        let copyAddr = NSMenuItem(title: "Copy Address", action: #selector(contextCopyAddress), keyEquivalent: "")
        copyAddr.target = self
        menu.addItem(copyAddr)

        let copyIns = NSMenuItem(title: "Copy Instruction", action: #selector(contextCopyInstruction), keyEquivalent: "")
        copyIns.target = self
        menu.addItem(copyIns)

        return menu
    }

    @objc private func contextToggleBreakpoint() {
        if let ins = contextMenuInstruction { onToggleBreakpoint?(ins.address) }
    }

    @objc private func contextRunToCursor() {
        if let ins = contextMenuInstruction { onRunToAddress?(ins.address) }
    }

    @objc private func contextSetPC() {
        if let ins = contextMenuInstruction { onSetProgramCounter?(ins.address) }
    }

    @objc private func contextFollowTarget() {
        if let target = contextMenuBranchTarget { onFollowAddress?(target) }
    }

    @objc private func contextInspectHex() {
        if let ins = contextMenuInstruction { onFollowInHex?(ins.address) }
    }

    @objc private func contextCopyAddress() {
        guard let ins = contextMenuInstruction else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ins.address.shortHex, forType: .string)
    }

    @objc private func contextCopyInstruction() {
        guard let ins = contextMenuInstruction else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(ins.address.shortHex)  \(ins.fullText)", forType: .string)
    }

    private func operandToken(in tokens: [String], atX xPos: CGFloat, originX: CGFloat) -> String? {
        var x = originX
        for token in tokens {
            let w = (token as NSString).size(withAttributes: [.font: monoFont]).width
            if xPos >= x && xPos < x + w {
                return token
            }
            x += w
        }
        return nil
    }

    private func lookupRegister(forToken token: String) -> RegisterValue? {
        var key = token.lowercased()
        if key.hasPrefix("%") || key.hasPrefix("$") {
            key.removeFirst()
        }
        if let direct = registersByLowerName[key] { return direct }
        // AArch64 32-bit wN -> xN and fp/lr aliases
        if key == "fp", let r = registersByLowerName["x29"] { return r }
        if key == "lr", let r = registersByLowerName["x30"] { return r }
        if key.hasPrefix("w"), let idx = Int(key.dropFirst()), idx >= 0, idx <= 30,
           let r = registersByLowerName["x\(idx)"] {
            return r
        }
        // x86 32-bit sub-registers -> 64-bit parents
        let x86Aliases: [String: String] = [
            "eax": "rax", "ebx": "rbx", "ecx": "rcx", "edx": "rdx",
            "esi": "rsi", "edi": "rdi", "ebp": "rbp", "esp": "rsp"
        ]
        if let parent = x86Aliases[key], let r = registersByLowerName[parent] {
            return r
        }
        return nil
    }

    private var truncatingStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).setFill()
        dirtyRect.fill()

        let frames = columnLayout.columnFrames(visibleColumns: visibleColumns)
        let flowFrame = frames.first { $0.column == .flow }
        let gutterTotal = flowFrame?.width ?? 0

        if let flowFrame {
            NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0).setFill()
            NSRect(x: flowFrame.minX, y: dirtyRect.minY, width: flowFrame.width, height: dirtyRect.height).fill()
        }

        // Column guide dividers
        for frame in frames {
            let isResizing = (columnLayout.activeResizeColumn == frame.column)
            let strokeColor: NSColor
            if isResizing {
                strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.55)
            } else if frame.column == .flow {
                strokeColor = NSColor(white: 1.0, alpha: 0.09)
            } else {
                strokeColor = NSColor(white: 1.0, alpha: 0.045)
            }
            strokeColor.setStroke()
            let divider = NSBezierPath()
            divider.lineWidth = isResizing ? 1.5 : 1.0
            let x = floor(frame.maxX) + 0.5
            divider.move(to: NSPoint(x: x, y: dirtyRect.minY))
            divider.line(to: NSPoint(x: x, y: dirtyRect.maxY))
            divider.stroke()
        }

        guard !items.isEmpty else {
            let msg = "No disassembly at current location (continue to a breakpoint or select a frame/source line)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor(white: 0.50, alpha: 1.0)
            ]
            let size = msg.size(withAttributes: attrs)
            let drawX = max(gutterTotal + 16, (bounds.width - size.width) / 2)
            let drawY = max(24, min(bounds.height / 2 - size.height / 2, 120))
            msg.draw(at: NSPoint(x: drawX, y: drawY), withAttributes: attrs)
            return
        }
        let startRow = max(0, Int(floor(dirtyRect.minY / rowHeight)))
        let endRow = min(items.count - 1, Int(ceil(dirtyRect.maxY / rowHeight)))

        let addrFrame = frames.first { $0.column == .address }
        let opcodesFrame = frames.first { $0.column == .opcodes }
        let mnFrame = frames.first { $0.column == .mnemonic }
        let operandsFrame = frames.first { $0.column == .operands }
        let docFrame = frames.first { $0.column == .documentation }
        let commentsFrame = frames.first { $0.column == .comments }

        // 1. Draw rows
        if startRow <= endRow {
            for row in startRow...endRow {
                let y = CGFloat(row) * rowHeight
                let rowRect = NSRect(x: gutterTotal, y: y, width: max(0, bounds.width - gutterTotal), height: rowHeight)

                switch items[row].kind {
                case .sourceHeader(let file, let line, let text):
                    NSColor(calibratedRed: 0.15, green: 0.17, blue: 0.21, alpha: 0.9).setFill()
                    rowRect.fill()
                    let label = "  \((file as NSString).lastPathComponent):\(line)  \(text?.trimmingCharacters(in: .whitespaces) ?? "")"
                    (label as NSString).draw(at: NSPoint(x: gutterTotal + 4, y: y + 3), withAttributes: [
                        .font: smallMonoFont,
                        .foregroundColor: NSColor(calibratedRed: 0.65, green: 0.82, blue: 0.96, alpha: 0.9)
                    ])

                case .instruction(let ins):
                    let isPC = (ins.address == activePC)
                    let isSelected = (ins.address == selectedAddress)
                    let matchesSource = (highlightedSourceLine != nil && ins.sourceLine == highlightedSourceLine)

                    if isPC {
                        NSColor(calibratedRed: 0.16, green: 0.34, blue: 0.56, alpha: 0.52).setFill()
                        rowRect.fill()
                    } else if isSelected {
                        NSColor(calibratedRed: 0.24, green: 0.28, blue: 0.36, alpha: 0.55).setFill()
                        rowRect.fill()
                    } else if matchesSource {
                        NSColor(calibratedRed: 0.90, green: 0.72, blue: 0.25, alpha: 0.12).setFill()
                        rowRect.fill()
                    } else if hoveredRow == row {
                        NSColor(white: 1.0, alpha: 0.035).setFill()
                        rowRect.fill()
                    }

                    // Subtle divider when crossing into a different function symbol
                    if row > 0, let fn = ins.functionName, !fn.isEmpty {
                        var prevFn: String? = nil
                        for back in stride(from: row - 1, through: max(0, row - 3), by: -1) {
                            if case .instruction(let prevIns) = items[back].kind {
                                prevFn = prevIns.functionName
                                break
                            }
                        }
                        if let prevFn, prevFn != fn {
                            let sep = NSBezierPath()
                            sep.move(to: NSPoint(x: gutterTotal, y: floor(y) + 0.5))
                            sep.line(to: NSPoint(x: bounds.width, y: floor(y) + 0.5))
                            sep.lineWidth = 1.0
                            NSColor(calibratedRed: 0.48, green: 0.72, blue: 0.96, alpha: 0.32).setStroke()
                            sep.stroke()
                        }
                    }

                    // Breakpoint indicator (or faint ghost dot when hovering BP gutter)
                    if breakpointAddresses.contains(ins.address) {
                        NSColor.systemRed.setFill()
                        if let flowFrame {
                            NSBezierPath(ovalIn: NSRect(x: flowFrame.minX + 6, y: y + 5, width: 10, height: 10)).fill()
                        } else {
                            NSRect(x: 0, y: y + 2, width: 3, height: rowHeight - 4).fill()
                        }
                    } else if hoveredBPGutterRow == row, let flowFrame {
                        NSColor.systemRed.withAlphaComponent(0.32).setFill()
                        NSBezierPath(ovalIn: NSRect(x: flowFrame.minX + 6, y: y + 5, width: 10, height: 10)).fill()
                    }

                    // PC edge accent when Address column is hidden
                    if isPC && addrFrame == nil {
                        NSColor.systemYellow.setFill()
                        NSRect(x: gutterTotal, y: y + 1, width: 3, height: rowHeight - 2).fill()
                    }

                    // Address column
                    if let addrFrame {
                        if isPC {
                            let chevron = NSBezierPath()
                            chevron.move(to: NSPoint(x: addrFrame.minX + 3, y: y + 5))
                            chevron.line(to: NSPoint(x: addrFrame.minX + 10, y: y + rowHeight / 2))
                            chevron.line(to: NSPoint(x: addrFrame.minX + 3, y: y + rowHeight - 5))
                            chevron.close()
                            NSColor.systemYellow.setFill()
                            chevron.fill()
                        }

                        let addrText = ins.address.formattedHex(width: addressWidth, prefix: false) as NSString
                        let addrRect = NSRect(x: addrFrame.minX + 14, y: y + 2, width: max(4, addrFrame.width - 20), height: rowHeight - 2)
                        addrText.draw(
                            with: addrRect,
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                            attributes: [
                                .font: monoFont,
                                .foregroundColor: isPC ? NSColor.systemYellow : NSColor(white: 0.56, alpha: 1.0),
                                .paragraphStyle: truncatingStyle
                            ]
                        )
                    }

                    // Bytes / Opcodes column
                    if let opcodesFrame {
                        let opcodeRect = NSRect(x: opcodesFrame.minX + 8, y: y + 2, width: max(4, opcodesFrame.width - 14), height: rowHeight - 2)
                        (ins.opcodes as NSString).draw(
                            with: opcodeRect,
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                            attributes: [
                                .font: smallMonoFont,
                                .foregroundColor: NSColor(white: 0.42, alpha: 1.0),
                                .paragraphStyle: truncatingStyle
                            ]
                        )
                    }

                    // Mnemonic column
                    if let mnFrame {
                        let mnColor = mnemonicColor(ins.mnemonic)
                        let mnRect = NSRect(x: mnFrame.minX + 8, y: y + 2, width: max(4, mnFrame.width - 14), height: rowHeight - 2)
                        (ins.mnemonic as NSString).draw(
                            with: mnRect,
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                            attributes: [
                                .font: boldMonoFont,
                                .foregroundColor: mnColor,
                                .paragraphStyle: truncatingStyle
                            ]
                        )
                    }

                    // Operands column (clipped to column width so resizing never bleeds into neighbors)
                    if let operandsFrame {
                        let clipRect = NSRect(x: operandsFrame.minX + 8, y: y, width: max(4, operandsFrame.width - 14), height: rowHeight)
                        NSGraphicsContext.saveGraphicsState()
                        clipRect.clip()
                        _ = drawOperands(ins.operandTokens, at: NSPoint(x: operandsFrame.minX + 8, y: y + 2))
                        NSGraphicsContext.restoreGraphicsState()
                    }

                    // Documentation column (syntax + concise summary)
                    if let docFrame, let doc = documentationByAddress[ins.address] {
                        let docRect = NSRect(x: docFrame.minX + 8, y: y + 2, width: max(4, docFrame.width - 14), height: rowHeight - 2)
                        let attributed = NSMutableAttributedString()
                        attributed.append(NSAttributedString(
                            string: doc.syntax,
                            attributes: [
                                .font: smallMonoFont,
                                .foregroundColor: NSColor(calibratedRed: 0.56, green: 0.80, blue: 0.88, alpha: 0.95)
                            ]
                        ))
                        attributed.append(NSAttributedString(
                            string: "  —  ",
                            attributes: [
                                .font: docSummaryFont,
                                .foregroundColor: NSColor(white: 0.44, alpha: 1.0)
                            ]
                        ))
                        attributed.append(NSAttributedString(
                            string: doc.summary,
                            attributes: [
                                .font: docSummaryFont,
                                .foregroundColor: NSColor(white: 0.78, alpha: 1.0)
                            ]
                        ))
                        attributed.addAttribute(
                            .paragraphStyle,
                            value: truncatingStyle,
                            range: NSRange(location: 0, length: attributed.length)
                        )
                        attributed.draw(
                            with: docRect,
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                        )
                    }

                    // Comments / Branch Evaluation column
                    if let commentsFrame {
                        let clipRect = NSRect(x: commentsFrame.minX + 8, y: y, width: max(4, commentsFrame.width - 12), height: rowHeight)
                        NSGraphicsContext.saveGraphicsState()
                        clipRect.clip()

                        var infoX = commentsFrame.minX + 8
                        if let arrow = branchArrows.first(where: { $0.sourceAddress == ins.address && $0.kind != .call && $0.evaluation != .unknown }) {
                            let isTaken = arrow.evaluation == .taken
                            let badge = isTaken ? "✓ TAKEN" : "✗ NOT TAKEN"
                            let bg = isTaken ? NSColor.systemGreen.withAlphaComponent(0.22) : NSColor.systemGray.withAlphaComponent(0.22)
                            let fg = isTaken ? NSColor.systemGreen : NSColor(white: 0.65, alpha: 1.0)
                            let size = (badge as NSString).size(withAttributes: [.font: smallMonoFont])
                            let pill = NSRect(x: infoX, y: y + 2, width: size.width + 10, height: rowHeight - 4)
                            bg.setFill()
                            NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
                            (badge as NSString).draw(at: NSPoint(x: pill.minX + 5, y: y + 3), withAttributes: [
                                .font: smallMonoFont,
                                .foregroundColor: fg
                            ])
                            infoX += pill.width + 8
                        }

                        if let comment = ins.comment, !comment.isEmpty {
                            let remainingW = max(4, commentsFrame.maxX - infoX - 6)
                            let commentRect = NSRect(x: infoX, y: y + 2, width: remainingW, height: rowHeight - 2)
                            ("; " + comment as NSString).draw(
                                with: commentRect,
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [
                                    .font: smallMonoFont,
                                    .foregroundColor: NSColor(calibratedRed: 0.48, green: 0.68, blue: 0.56, alpha: 0.9),
                                    .paragraphStyle: truncatingStyle
                                ]
                            )
                        } else if let fn = ins.functionName, !fn.isEmpty {
                            let symText: String
                            if let off = ins.functionOffset {
                                symText = off == 0 ? "<\(fn)>" : "<\(fn)+0x\(String(off, radix: 16))>"
                            } else {
                                symText = "<\(fn)>"
                            }
                            let remainingW = max(4, commentsFrame.maxX - infoX - 6)
                            let symRect = NSRect(x: infoX, y: y + 2, width: remainingW, height: rowHeight - 2)
                            (symText as NSString).draw(
                                with: symRect,
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [
                                    .font: smallMonoFont,
                                    .foregroundColor: NSColor(white: 0.46, alpha: 0.9),
                                    .paragraphStyle: truncatingStyle
                                ]
                            )
                        }

                        NSGraphicsContext.restoreGraphicsState()
                    }
                }
            }
        }

        // 2. Draw OllyDbg/x64dbg Jump Arrows in the Flow gutter
        if let flowFrame {
            drawJumpArrows(in: dirtyRect, flowFrame: flowFrame)
        }
    }

    private func drawJumpArrows(in dirtyRect: NSRect, flowFrame: ColumnFrame) {
        let bpRight = flowFrame.minX + bpGutterWidth
        let rightEdge = flowFrame.maxX - 5
        guard rightEdge > bpRight + 4 else { return }
        let laneSpacing: CGFloat = 9.0

        NSGraphicsContext.saveGraphicsState()
        NSRect(x: bpRight, y: dirtyRect.minY, width: max(0, flowFrame.maxX - bpRight), height: dirtyRect.height).clip()

        for arrow in branchArrows {
            let isActive = (arrow.sourceAddress == activePC || arrow.sourceAddress == selectedAddress)
            let y1 = CGFloat(arrow.sourceRow) * rowHeight + rowHeight * 0.5
            let laneX = max(bpRight + 5, rightEdge - CGFloat(arrow.lane + 1) * laneSpacing)

            // Calls whose target is outside the loaded window: draw a short stub that leaves the
            // source row and points toward the callee (up = lower address, down = higher address).
            if arrow.kind == .call && arrow.targetRow == nil {
                if y1 < dirtyRect.minY - rowHeight || y1 > dirtyRect.maxY + rowHeight { continue }
                let color = isActive
                    ? NSColor.systemPurple
                    : NSColor(calibratedRed: 0.72, green: 0.55, blue: 0.95, alpha: 0.65)
                let dir: CGFloat = arrow.isBackward ? -1 : 1
                let tipY = y1 + dir * rowHeight * 0.45

                let stub = NSBezierPath()
                stub.lineWidth = isActive ? 2.0 : 1.15
                stub.lineJoinStyle = .round
                stub.move(to: NSPoint(x: rightEdge, y: y1))
                stub.line(to: NSPoint(x: laneX, y: y1))
                stub.line(to: NSPoint(x: laneX, y: tipY))
                color.setStroke()
                stub.stroke()

                let head = NSBezierPath()
                head.move(to: NSPoint(x: laneX, y: tipY + dir * 3.5))
                head.line(to: NSPoint(x: laneX - 3, y: tipY - dir * 1.0))
                head.line(to: NSPoint(x: laneX + 3, y: tipY - dir * 1.0))
                head.close()
                color.setFill()
                head.fill()
                continue
            }

            let targetRow = arrow.targetRow ?? (arrow.isBackward ? 0 : max(0, items.count - 1))
            let y2 = CGFloat(targetRow) * rowHeight + rowHeight * 0.5

            let minY = min(y1, y2)
            let maxY = max(y1, y2)
            if maxY < dirtyRect.minY - 20 || minY > dirtyRect.maxY + 20 { continue }

            let path = NSBezierPath()
            path.lineWidth = isActive ? 2.0 : 1.15
            path.lineJoinStyle = .round

            path.move(to: NSPoint(x: rightEdge, y: y1))
            path.line(to: NSPoint(x: laneX, y: y1))
            path.line(to: NSPoint(x: laneX, y: y2))
            path.line(to: NSPoint(x: rightEdge - 2, y: y2))

            if !isActive && arrow.kind == .conditional {
                let pattern: [CGFloat] = [3, 2]
                path.setLineDash(pattern, count: 2, phase: 0)
            }

            let color: NSColor
            if arrow.kind == .call {
                color = isActive
                    ? NSColor.systemPurple
                    : NSColor(calibratedRed: 0.72, green: 0.55, blue: 0.95, alpha: 0.65)
            } else if isActive {
                color = arrow.evaluation == .notTaken ? NSColor.systemGray : (arrow.isBackward ? NSColor.systemOrange : NSColor.systemGreen)
            } else {
                color = arrow.isBackward
                    ? NSColor(calibratedRed: 0.92, green: 0.55, blue: 0.25, alpha: 0.55)
                    : NSColor(calibratedRed: 0.45, green: 0.72, blue: 0.96, alpha: 0.50)
            }

            color.setStroke()
            path.stroke()

            // Arrowhead at target row
            if arrow.targetRow != nil {
                let head = NSBezierPath()
                head.move(to: NSPoint(x: rightEdge, y: y2))
                head.line(to: NSPoint(x: rightEdge - 5, y: y2 - 3.2))
                head.line(to: NSPoint(x: rightEdge - 5, y: y2 + 3.2))
                head.close()
                color.setFill()
                head.fill()
            }
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawOperands(_ tokens: [String], at origin: NSPoint) -> CGFloat {
        var x = origin.x
        let hlLower = highlightedToken?.lowercased()
        for token in tokens {
            let lower = token.lowercased()
            let color: NSColor
            if lower.hasPrefix("0x") || lower.hasPrefix("#") || lower.hasPrefix("$") {
                color = NSColor(calibratedRed: 0.62, green: 0.85, blue: 0.60, alpha: 1.0)
            } else if token.count == 1 && !token.first!.isLetter && !token.first!.isNumber {
                color = NSColor(white: 0.60, alpha: 1.0)
            } else {
                color = NSColor(calibratedRed: 0.76, green: 0.84, blue: 0.98, alpha: 1.0)
            }

            let attrs: [NSAttributedString.Key: Any] = [.font: monoFont, .foregroundColor: color]
            let size = (token as NSString).size(withAttributes: attrs)

            if let hlLower, lower == hlLower {
                NSColor.systemYellow.withAlphaComponent(0.28).setFill()
                NSBezierPath(roundedRect: NSRect(x: x - 1, y: origin.y, width: size.width + 2, height: rowHeight - 4), xRadius: 3, yRadius: 3).fill()
            }

            (token as NSString).draw(at: NSPoint(x: x, y: origin.y), withAttributes: attrs)
            x += size.width
        }
        return x
    }

    private func mnemonicColor(_ mnemonic: String) -> NSColor {
        let m = mnemonic.lowercased()
        if m == "ret" || m == "eret" || m == "iretq" {
            return NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.48, alpha: 1.0)
        }
        if m == "call" || m == "bl" || m == "blr" {
            return NSColor(calibratedRed: 0.40, green: 0.84, blue: 0.96, alpha: 1.0)
        }
        if m.hasPrefix("j") || m == "b" || m.hasPrefix("b.") || m.hasPrefix("cb") || m.hasPrefix("tb") {
            return NSColor(calibratedRed: 0.98, green: 0.70, blue: 0.32, alpha: 1.0)
        }
        if m.hasPrefix("cmp") || m.hasPrefix("tst") || m.hasPrefix("test") {
            return NSColor(calibratedRed: 0.84, green: 0.60, blue: 0.98, alpha: 1.0)
        }
        if m == "dsb" || m == "isb" || m == "tlbi" || m == "msr" || m == "mrs" {
            return NSColor(calibratedRed: 0.98, green: 0.50, blue: 0.78, alpha: 1.0)
        }
        return NSColor(calibratedRed: 0.56, green: 0.78, blue: 0.98, alpha: 1.0)
    }
}
