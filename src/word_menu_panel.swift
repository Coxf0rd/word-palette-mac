import AppKit
import Foundation

// One invocation edits one Word picture, in a directory owned by the caller.
struct ColorGroup: Decodable {
    let id: String
    let name: String
    let rgb: [Int]
    let pixels: Int
    let percent: Double
    var exact: Bool { id.hasPrefix("exact:") }
}

struct Analysis: Decodable {
    let groups: [ColorGroup]
    let width: Int
    let height: Int
}

struct SampledColor: Decodable {
    let rgb: [Int]
    let pixels: Int
    let percent: Double
}

struct Settings: Encodable {
    var invert = false
    var mode = 0
    var tolerance = 20
    var replacements: [String: [Int]] = [:]
    var exact_replacements: [String: [Int]] = [:]

    subscript(id: String) -> [Int]? {
        get {
            id.hasPrefix("exact:") ? exact_replacements[String(id.dropFirst(6))] : replacements[id]
        }
        set {
            if id.hasPrefix("exact:") {
                exact_replacements[String(id.dropFirst(6))] = newValue
            } else {
                replacements[id] = newValue
            }
        }
    }

    var changed: Bool {
        invert || mode != 0 || !replacements.isEmpty || !exact_replacements.isEmpty
    }
}

struct EditorError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// All processing is serialized. Only cancellation crosses queues.
final class Processor {
    private let session: URL
    private let package = Bundle.main.bundleURL.deletingLastPathComponent()
    private let lock = NSLock()
    private var running: Process?
    private var stopped = false

    init(session: URL) { self.session = session }

    func stop() {
        lock.withLock {
            stopped = true
            if let running, running.isRunning { running.terminate() }
        }
    }

    private func run(_ arguments: [String]) throws -> Data {
        let task = Process()
        let script = package.appendingPathComponent("engine/extract_invert.py")
        let path = package.appendingPathComponent("python-path")
        guard let python = try? String(contentsOf: path, encoding: .utf8),
              python.hasPrefix("/"), !python.contains("\n"),
              FileManager.default.isExecutableFile(atPath: python) else {
            throw EditorError(message: "Python не найден. Повторите установку «Палитры».")
        }
        task.executableURL = URL(fileURLWithPath: python)
        // No PYTHONPATH, user packages, or global site-packages.
        task.arguments = ["-B", "-E", "-s", "-S", script.path,
                          session.appendingPathComponent("source.bin").path] + arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        // A metadata warning from Pillow must not contaminate the JSON channel.
        // Spool stderr in this private session so neither pipe can block the other.
        let log = session.appendingPathComponent("editor-stderr.txt")
        try Data().write(to: log, options: .atomic)
        let diagnostics = try FileHandle(forWritingTo: log)
        defer { try? diagnostics.close(); try? FileManager.default.removeItem(at: log) }
        task.standardError = diagnostics
        task.standardInput = FileHandle.nullDevice
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            do { try task.run() } catch { throw EditorError(message: "Не удалось запустить обработку.") }
            running = task
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        lock.withLock { running = nil }
        guard task.terminationStatus == 0 else {
            let text = (try? String(contentsOf: log, encoding: .utf8))?
                .split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            if !text.isEmpty, text.count <= 200, !text.contains("\n"), !text.contains("/") {
                throw EditorError(message: text)
            }
            throw EditorError(message: "Не удалось обработать рисунок. Проверьте его формат и размер.")
        }
        return data
    }

    private func process(_ settings: Settings, fullSize: Bool) throws -> URL {
        let config = session.appendingPathComponent("settings.json")
        let output = session.appendingPathComponent(fullSize ? "result.png" : "preview.png")
        try JSONEncoder().encode(settings).write(to: config, options: .atomic)
        _ = try run([fullSize ? "render" : "preview", output.path, config.path])
        guard let bytes = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
            throw EditorError(message: "Не удалось сохранить результат.")
        }
        return output
    }

    func preview(_ settings: Settings) throws -> Data {
        // Copy the PNG before the next request reuses the same private path.
        try Data(contentsOf: process(settings, fullSize: false))
    }

    func render(_ settings: Settings) throws {
        _ = try process(settings, fullSize: true)
    }

    func analyze(_ tolerance: Int) throws -> Analysis {
        let data = try run(["palette", String(tolerance)])
        let analysis = try JSONDecoder().decode(Analysis.self, from: data)
        guard analysis.width > 0, analysis.height > 0, analysis.groups.allSatisfy({ $0.rgb.count == 3 }) else {
            throw EditorError(message: "Не удалось прочитать палитру.")
        }
        return analysis
    }

    func pick(x: Int, y: Int) throws -> SampledColor {
        let data = try run(["pick", String(x), String(y)])
        let sample = try JSONDecoder().decode(SampledColor.self, from: data)
        guard sample.rgb.count == 3 else { throw EditorError(message: "Не удалось определить цвет.") }
        return sample
    }
}

func hex(_ rgb: [Int]) -> String {
    String(format: "#%02X%02X%02X", rgb[0], rgb[1], rgb[2])
}

func parseHex(_ input: String) -> [Int]? {
    let text = input.hasPrefix("#") ? String(input.dropFirst()) : input
    guard text.count == 6, text.allSatisfy(\.isHexDigit), let value = Int(text, radix: 16) else { return nil }
    return [value >> 16, (value >> 8) & 255, value & 255]
}

func rgbColor(_ rgb: [Int]) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255,
            blue: CGFloat(rgb[2]) / 255, alpha: 1)
}

func label(_ title: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor) -> NSTextField {
    let view = NSTextField(labelWithString: title)
    view.font = .systemFont(ofSize: size, weight: weight)
    view.textColor = color
    return view
}

func stack(_ views: [NSView], vertical: Bool = false, space: CGFloat = 8) -> NSStackView {
    let view = NSStackView(views: views)
    view.orientation = vertical ? .vertical : .horizontal
    view.spacing = space
    view.alignment = vertical ? .leading : .centerY
    view.distribution = .fill
    view.translatesAutoresizingMaskIntoConstraints = false
    if vertical {
        for child in views { child.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true }
    }
    return view
}

func symbol(_ name: String, _ description: String) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
}

func separator() -> NSBox {
    let line = NSBox()
    line.boxType = .separator
    line.heightAnchor.constraint(equalToConstant: 1).isActive = true
    return line
}

// Never sample a displayed, color-managed or scaled pixel. Convert only the
// pointer position, relative to the drawn image and not its letterbox.
final class ImagePreview: NSView {
    var image: NSImage? {
        didSet { needsDisplay = true; window?.invalidateCursorRects(for: self) }
    }
    var onPick: ((CGFloat, CGFloat) -> Void)?
    override var isFlipped: Bool { true }

    private var imageRect: NSRect {
        guard let size = image?.size, size.width > 0, size.height > 0 else { return .zero }
        let scale = min((bounds.width - 16) / size.width, (bounds.height - 16) / size.height)
        let w = size.width * scale, h = size.height * scale
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func resetCursorRects() {
        if onPick != nil, image != nil { addCursorRect(imageRect, cursor: .crosshair) }
    }

    override func mouseDown(with event: NSEvent) {
        let position = convert(event.locationInWindow, from: nil)
        let r = imageRect
        guard r.contains(position) else { return }
        onPick?((position.x - r.minX) / r.width, (position.y - r.minY) / r.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let frame = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        NSColor.controlBackgroundColor.setFill()
        frame.fill()
        NSColor.separatorColor.setStroke()
        frame.stroke()
        guard let image else { return }
        let rect = imageRect
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        NSColor.lightGray.withAlphaComponent(0.18).setFill()
        for y in stride(from: 0, to: Int(rect.height) + 1, by: 9) {
            for x in stride(from: (y / 9 % 2) * 9, to: Int(rect.width) + 1, by: 18) {
                NSRect(x: rect.minX + CGFloat(x), y: rect.minY + CGFloat(y), width: 9, height: 9).fill()
            }
        }
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
    }
}

// Accessory applications have no Edit menu to route the standard shortcuts.
final class EditorPanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53, attachedSheet == nil { performClose(nil); return true }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            let key = event.charactersIgnoringModifiers
            if key == "w" { performClose(nil); return true }
            if let field = firstResponder as? NSTextView {
                switch key {
                case "a": field.selectAll(nil)
                case "x": field.cut(nil)
                case "c": field.copy(nil)
                case "v": field.pasteAsPlainText(nil)
                case "z": field.undoManager?.undo()
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// Reuse visible rows rather than instantiating hundreds of color pickers on a photo.
final class PaletteRow: NSTableCellView, NSTextFieldDelegate {
    private let swatch = NSView()
    private let source = label("", weight: .medium)
    private let details = label("", size: 11, color: .secondaryLabelColor)
    private let well = NSColorWell()
    let field = NSTextField()
    private let undo = NSButton(image: symbol("arrow.uturn.backward", "Сбросить замену"), target: nil, action: nil)
    private var group: ColorGroup!
    private var enabled = true
    var onEdit: ((String, [Int]?, String?) -> Void)?
    var onReset: ((String) -> Void)?

    init() {
        super.init(frame: .zero)
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 6
        swatch.layer?.borderWidth = 0.8
        swatch.layer?.borderColor = NSColor.gray.withAlphaComponent(0.35).cgColor
        source.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        let info = stack([source, details], vertical: true, space: 1)
        let arrow = NSImageView(image: symbol("arrow.right", "Заменить на"))
        arrow.contentTintColor = .secondaryLabelColor
        well.colorWellStyle = .minimal
        well.target = self
        well.action = #selector(changed)
        field.delegate = self
        field.placeholderString = "Авто"
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.alignment = .center
        field.bezelStyle = .roundedBezel
        field.toolTip = "Цвет замены в формате #RRGGBB. Оставьте поле пустым для автоматической обработки."
        undo.target = self
        undo.action = #selector(reset)
        undo.isBordered = false
        let content = stack([swatch, info, arrow, well, field, undo], space: 8)
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 26), swatch.heightAnchor.constraint(equalToConstant: 26),
            arrow.widthAnchor.constraint(equalToConstant: 16),
            well.widthAnchor.constraint(equalToConstant: 27), well.heightAnchor.constraint(equalToConstant: 27),
            field.widthAnchor.constraint(equalToConstant: 86), field.heightAnchor.constraint(equalToConstant: 25),
            undo.widthAnchor.constraint(equalToConstant: 23)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func display(_ item: ColorGroup, color: [Int]?, draft: String?, editable: Bool) {
        group = item
        enabled = editable
        source.stringValue = hex(item.rgb)
        source.textColor = item.exact ? .controlAccentColor : .labelColor
        let value = item.percent < 0.01 ? "<0,01" : String(format: "%.2f", item.percent)
            .replacingOccurrences(of: ".", with: ",")
        let prefix = item.exact ? "Точно · " : item.name.hasPrefix("≈") ? "≈ " : ""
        details.stringValue = prefix + value + " %"
        swatch.layer?.backgroundColor = rgbColor(item.rgb).cgColor
        let description = item.exact ? "Точный цвет: " + hex(item.rgb) : item.name
        toolTip = description + " · " + details.stringValue
        well.toolTip = "Выбрать цвет замены: " + description
        well.setAccessibilityLabel(well.toolTip)
        field.setAccessibilityLabel("HEX замены: " + description)
        undo.toolTip = item.exact ? "Удалить цвет пипетки" : "Сбросить замену группы"
        undo.setAccessibilityLabel(undo.toolTip)
        well.deactivate()
        well.isEnabled = editable
        field.isEnabled = editable
        field.stringValue = draft ?? color.map(hex) ?? ""
        update(color, invalid: draft != nil)
    }

    private func update(_ rgb: [Int]?, invalid: Bool) {
        well.color = rgbColor(rgb ?? group.rgb)
        field.textColor = invalid ? .systemRed : .labelColor
        undo.isEnabled = enabled && (group.exact || rgb != nil || invalid)
    }

    @objc private func reset() { onReset?(group.id) }

    @objc private func changed() {
        guard let color = well.color.usingColorSpace(.sRGB) else { return }
        let rgb = [color.redComponent, color.greenComponent, color.blueComponent]
            .map { min(255, max(0, Int(($0 * 255).rounded()))) }
        field.stringValue = hex(rgb)
        update(rgb, invalid: false)
        onEdit?(group.id, rgb, nil)
    }

    func controlTextDidChange(_ notification: Notification) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rgb = parseHex(text)
        let invalid = !text.isEmpty && rgb == nil
        update(rgb, invalid: invalid)
        onEdit?(group.id, rgb, invalid ? text : nil)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rgb = parseHex(text) { field.stringValue = hex(rgb) }
        else if text.isEmpty { field.stringValue = "" }
    }
}

final class WordImageMenu: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let processor: Processor
    private let worker = DispatchQueue(label: "WordPalette.image", qos: .userInitiated)
    private var revision = 0
    private var pending: DispatchWorkItem?
    private var settings = Settings(invert: true)
    private var palette: Analysis?
    private var paletteTolerance = -1
    private var exact: [ColorGroup] = []
    private var rows: [ColorGroup] = []
    private var drafts: [String: String] = [:]
    private var locked = true
    private var previewReady = false
    private var finished = false
    private var panel: EditorPanel!
    private let original = ImagePreview()
    private let result = ImagePreview()
    private let dimensions = label("", size: 12, color: .secondaryLabelColor)
    private let mode = NSSegmentedControl(labels: ["Цвет", "Оттенки серого", "Чёрно-белый"],
                                          trackingMode: .selectOne, target: nil, action: nil)
    private let invert = NSButton(checkboxWithTitle: "Инвертировать цвета", target: nil, action: nil)
    private let tolerance = NSSlider(value: 20, minValue: 1, maxValue: 100, target: nil, action: nil)
    private let levelLabel = label("20")
    private let paletteCount = label("", size: 12, color: .secondaryLabelColor)
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyPalette = label("", size: 12, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let reset = NSButton(title: "Сбросить", target: nil, action: nil)
    private let cancel = NSButton(title: "Отмена", target: nil, action: nil)
    private let apply = NSButton(title: "Применить", target: nil, action: nil)

    init(session: URL) {
        processor = Processor(session: session)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        requestPreview(delay: 0)
    }

    private func buildPanel() {
        let available = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? NSSize(width: 940, height: 650)
        let size = NSSize(width: min(870, available.width - 40), height: min(578, available.height - 70))
        panel = EditorPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        panel.delegate = self
        panel.title = "Цвета рисунка"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.contentMinSize = NSSize(width: 728, height: 440)
        let view = panel.contentView!

        let pipette = NSImageView(image: symbol("eyedropper", "Пипетка"))
        pipette.contentTintColor = .secondaryLabelColor
        let originalHeader = stack([label("Оригинал", weight: .semibold), NSView(), pipette,
            label("Нажмите на нужный цвет", size: 12, color: .secondaryLabelColor)], space: 5)
        let resultHeader = stack([label("Результат", weight: .semibold), NSView(), dimensions])
        original.toolTip = "Нажмите на рисунок, чтобы добавить точный цвет в начало списка."
        original.setAccessibilityLabel("Оригинал. Нажмите на цвет для точной замены.")
        result.setAccessibilityLabel("Результат обработки")
        original.onPick = { [weak self] x, y in self?.pick(x, y) }
        let images = stack([originalHeader, original, resultHeader, result], vertical: true, space: 8)
        images.setCustomSpacing(16, after: original)
        original.heightAnchor.constraint(equalTo: result.heightAnchor).isActive = true

        mode.selectedSegment = settings.mode
        mode.segmentDistribution = .fillProportionally
        mode.setToolTip("Только чёрный и белый, без полутонов", forSegment: 2)
        mode.setAccessibilityLabel("Цветовой режим")
        mode.target = self
        mode.action = #selector(modeChanged)
        invert.state = .on
        invert.target = self
        invert.action = #selector(modeChanged)
        let header = stack([label("Замена цветов", weight: .semibold), NSView(), paletteCount])
        tolerance.isContinuous = false
        tolerance.target = self
        tolerance.action = #selector(toleranceChanged)
        tolerance.toolTip = "Чем выше допуск, тем больше близких оттенков в одной группе."
        tolerance.setAccessibilityLabel("Допуск близких оттенков")
        levelLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        levelLabel.alignment = .right
        levelLabel.widthAnchor.constraint(equalToConstant: 28).isActive = true
        let slider = stack([label("Допуск"), tolerance, levelLabel])
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("colors"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .inset
        table.headerView = nil
        table.rowHeight = 46
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Палитра и замены цветов")
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.documentView = table
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.masksToBounds = true
        scroll.layer?.borderWidth = 0.7
        scroll.layer?.borderColor = NSColor.gray.withAlphaComponent(0.32).cgColor
        emptyPalette.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(emptyPalette)
        emptyPalette.centerXAnchor.constraint(equalTo: scroll.centerXAnchor).isActive = true
        emptyPalette.centerYAnchor.constraint(equalTo: scroll.centerYAnchor).isActive = true
        let controls = stack([label("Режим", weight: .semibold), mode, invert, separator(), header, slider, scroll],
                             vertical: true, space: 10)
        controls.setCustomSpacing(14, after: invert)
        controls.setCustomSpacing(14, after: controls.arrangedSubviews[3])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: 12)
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        reset.target = self
        reset.action = #selector(resetAll)
        reset.toolTip = "Вернуться к исходному рисунку без обработки"
        cancel.target = self
        cancel.action = #selector(cancelEditor)
        cancel.keyEquivalent = "\u{1b}"
        apply.target = self
        apply.action = #selector(applySettings)
        apply.keyEquivalent = "\r"
        let footer = stack([reset, spinner, status, cancel, apply], space: 10)
        let line = separator()
        line.translatesAutoresizingMaskIntoConstraints = false
        for child in [images, controls, line, footer] { view.addSubview(child) }
        NSLayoutConstraint.activate([
            images.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            images.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            images.bottomAnchor.constraint(equalTo: line.topAnchor, constant: -18),
            controls.topAnchor.constraint(equalTo: images.topAnchor),
            controls.bottomAnchor.constraint(equalTo: images.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: images.trailingAnchor, constant: 22),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            controls.widthAnchor.constraint(equalToConstant: 360),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.leadingAnchor.constraint(equalTo: images.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            footer.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 10),
            footer.heightAnchor.constraint(equalToConstant: 34),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),
            reset.widthAnchor.constraint(equalToConstant: 90),
            apply.widthAnchor.constraint(equalToConstant: 112),
            cancel.widthAnchor.constraint(equalToConstant: 88)
        ])
        panel.center()
        view.layoutSubtreeIfNeeded()
        table.sizeLastColumnToFit()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("color")
        let view = tableView.makeView(withIdentifier: id, owner: self) as? PaletteRow ?? PaletteRow()
        view.identifier = id
        let group = rows[row]
        view.display(group, color: settings[group.id], draft: drafts[group.id], editable: !locked)
        view.onEdit = { [weak self] id, color, draft in
            guard let self, !self.locked else { return }
            self.drafts[id] = draft
            guard draft == nil else { self.updateStatus(); return }
            self.settings[id] = color
            self.requestPreview()
        }
        view.onReset = { [weak self] id in
            guard let self, !self.locked else { return }
            self.panel.makeFirstResponder(nil)
            self.settings[id] = nil
            self.drafts[id] = nil
            self.exact.removeAll { $0.id == id }
            self.refreshPalette()
            self.requestPreview()
        }
        return view
    }

    private func refreshPalette() {
        let groups = palette?.groups ?? []
        let total = groups.reduce(0) { $0 + $1.pixels }
        let visible = groups.filter { total > 0 && Double($0.pixels) / Double(total) > 0.001 }
        rows = exact + visible
        table.reloadData()
        updatePaletteStripes()
        emptyPalette.stringValue = rows.isEmpty ? "Нет оттенков с долей больше 0,1 %" : ""
        paletteCount.stringValue = "Группы: \(visible.count) из \(groups.count)"
        paletteCount.toolTip = "Показаны группы с долей больше 0,1 %. Точные цвета пипетки идут первыми."
    }

    private func updatePaletteStripes() {
        // The inset table pads both ends. Don't stripe empty space below the last color.
        let inset = rows.isEmpty ? 0 : table.rect(ofRow: 0).minY
        let occupied = CGFloat(rows.count) * table.rowHeight + 2 * inset
        table.usesAlternatingRowBackgroundColors = !rows.isEmpty && occupied >= scroll.contentSize.height
    }

    func windowDidResize(_ notification: Notification) {
        updatePaletteStripes()
    }

    private func lockControls(_ value: Bool) {
        if value { panel.makeFirstResponder(nil) }
        mode.isEnabled = !value
        invert.isEnabled = !value
        tolerance.isEnabled = !value
        if locked != value {
            locked = value
            table.reloadData()
        }
    }

    private func updateStatus(_ message: String? = nil, error: Bool = false, busy: Bool = false) {
        let invalid = !drafts.isEmpty
        let hint: String
        if !settings.exact_replacements.isEmpty {
            hint = "Точная замена важнее группы и режима."
        } else if !settings.replacements.isEmpty {
            hint = "Режим и инверсия не меняют заданные цвета."
        } else {
            hint = settings.changed ? "Выберите цвет замены справа или введите HEX." : "Рисунок без изменений."
        }
        let badInput = invalid && !locked
        status.stringValue = badInput ? "Введите шесть символов HEX, например #2266CC." : message ?? hint
        status.textColor = (error || badInput) ? .systemRed : .secondaryLabelColor
        status.toolTip = status.stringValue
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        apply.isEnabled = !locked && previewReady && !invalid && settings.changed
        reset.isEnabled = !locked && (settings.changed || invalid || !exact.isEmpty || settings.tolerance != 20)
    }

    private func message(_ error: Error) -> String {
        (error as? EditorError)?.message ?? "Не удалось выполнить обработку рисунка."
    }

    private func requestPreview(delay: TimeInterval = 0.14) {
        guard !finished else { return }
        pending?.cancel()
        revision += 1
        let token = revision
        let current = settings
        let first = original.image == nil
        let analyze = paletteTolerance != current.tolerance
        previewReady = false
        if analyze { lockControls(true) }
        updateStatus(first ? "Получение рисунка…" : analyze ? "Группировка оттенков…" : "Обновление результата…", busy: true)
        let work = DispatchWorkItem { [processor] in
            do {
                let source = first ? try processor.preview(Settings()) : nil
                let colors = analyze ? try processor.analyze(current.tolerance) : nil
                let preview = current.changed ? try processor.preview(current) : nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished, token == self.revision else { return }
                    if let source { self.original.image = NSImage(data: source) }
                    if let colors {
                        self.palette = colors
                        self.paletteTolerance = current.tolerance
                        self.dimensions.stringValue = "\(colors.width) × \(colors.height) пикс."
                        self.refreshPalette()
                    }
                    self.result.image = current.changed ? preview.flatMap(NSImage.init(data:)) : self.original.image
                    guard self.original.image != nil, self.result.image != nil else {
                        self.finish("ERROR: Не удалось открыть предпросмотр.")
                        return
                    }
                    self.previewReady = true
                    self.lockControls(false)
                    self.updateStatus()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished, token == self.revision else { return }
                    if first {
                        self.finish("ERROR: " + self.message(error))
                    } else {
                        // Don't expose the previous group's keys under a new tolerance.
                        if analyze {
                            self.settings.tolerance = self.paletteTolerance
                            self.tolerance.doubleValue = Double(self.paletteTolerance)
                            self.levelLabel.stringValue = "\(self.paletteTolerance)"
                        }
                        self.result.image = nil
                        self.lockControls(false)
                        self.updateStatus(self.message(error), error: true)
                    }
                }
            }
        }
        pending = work
        worker.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func modeChanged() {
        settings.mode = mode.selectedSegment
        settings.invert = invert.state == .on
        requestPreview()
    }

    @objc private func toleranceChanged() {
        let newLevel = Int(tolerance.doubleValue.rounded())
        guard newLevel != settings.tolerance else { return }
        let change = {
            self.settings.tolerance = newLevel
            self.levelLabel.stringValue = "\(newLevel)"
            self.settings.replacements.removeAll()
            self.drafts = self.drafts.filter { $0.key.hasPrefix("exact:") }
            self.requestPreview(delay: 0)
        }
        guard !settings.replacements.isEmpty || drafts.keys.contains(where: { !$0.hasPrefix("exact:") }) else {
            change()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Изменить допуск?"
        alert.informativeText = "Группы оттенков изменятся. Их замены сбросятся, а точные цвета пипетки сохранятся."
        alert.addButton(withTitle: "Изменить")
        alert.addButton(withTitle: "Отмена")
        alert.beginSheetModal(for: panel) { response in
            if response == .alertFirstButtonReturn { change() }
            else { self.tolerance.doubleValue = Double(self.settings.tolerance) }
        }
    }

    private func pick(_ x: CGFloat, _ y: CGFloat) {
        guard !locked, let palette else { return }
        let px = min(palette.width - 1, max(0, Int(x * CGFloat(palette.width))))
        let py = min(palette.height - 1, max(0, Int(y * CGFloat(palette.height))))
        let refreshAfter = !previewReady
        pending?.cancel()
        revision += 1
        lockControls(true)
        updateStatus("Выбор точного цвета…", busy: true)
        worker.async { [processor] in
            let sample = Result { try processor.pick(x: px, y: py) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished else { return }
                self.lockControls(false)
                switch sample {
                case .success(let value):
                    let key = "exact:" + value.rgb.map(String.init).joined(separator: ",")
                    let group = ColorGroup(id: key, name: "Пипетка", rgb: value.rgb, pixels: value.pixels,
                                           percent: value.percent)
                    self.exact.removeAll { $0.id == key }
                    self.exact.insert(group, at: 0)
                    self.refreshPalette()
                    self.table.scrollRowToVisible(0)
                    let row = self.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? PaletteRow
                    row?.field.selectText(nil)
                    self.updateStatus("Выбран \(hex(value.rgb)). Укажите цвет замены.")
                case .failure(let error):
                    self.updateStatus(self.message(error), error: true)
                }
                if refreshAfter { self.requestPreview(delay: 0) }
            }
        }
    }

    @objc private func resetAll() {
        panel.makeFirstResponder(nil)
        settings = Settings()
        mode.selectedSegment = settings.mode
        invert.state = .off
        tolerance.doubleValue = Double(settings.tolerance)
        levelLabel.stringValue = "\(settings.tolerance)"
        exact.removeAll()
        drafts.removeAll()
        refreshPalette()
        requestPreview(delay: 0)
    }

    @objc private func applySettings() {
        guard apply.isEnabled, !finished else { return }
        let current = settings
        lockControls(true)
        updateStatus("Обработка в исходном разрешении…", busy: true)
        worker.async { [processor] in
            do {
                try processor.render(current)
                DispatchQueue.main.async { [weak self] in self?.finish("OK") }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    self.lockControls(false)
                    self.updateStatus(self.message(error), error: true)
                }
            }
        }
    }

    @objc private func cancelEditor() { finish("CANCEL") }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelEditor()
        return false
    }

    private func finish(_ response: String) {
        guard !finished else { return }
        finished = true
        pending?.cancel()
        panel.orderOut(nil)
        processor.stop()
        // The Word bridge may remove its private directory as soon as we exit.
        worker.async {
            DispatchQueue.main.async {
                FileHandle.standardOutput.write(Data(response.utf8))
                NSApp.terminate(nil)
            }
        }
    }
}

// Exercise the installed executable and the same subprocess as the UI,
// including paths with spaces, without launching Word or opening a window.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--self-test" {
    do {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Palette Check " + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4n2L8HwAGkgKWJ2K/oQAAAABJRU5ErkJggg==")!
        try pixel.write(to: temp.appendingPathComponent("source.bin"))
        let engine = Processor(session: temp)
        let info = try engine.analyze(20)
        let original = try engine.pick(x: 0, y: 0)
        var settings = Settings()
        settings.invert = true
        try engine.render(settings)
        let result = try Data(contentsOf: temp.appendingPathComponent("result.png"))
        try result.write(to: temp.appendingPathComponent("source.bin"))
        let changed = try engine.pick(x: 0, y: 0)
        guard info.width == 1, info.height == 1, original.rgb == [255, 100, 51],
              changed.rgb == [0, 155, 204] else {
            throw EditorError(message: "Неверный результат пробной инверсии.")
        }
        print("Word Palette: проверка обработки пройдена.")
    } catch {
        print("Word Palette: " + error.localizedDescription)
        exit(1)
    }
    exit(0)
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("/") else {
    print("ERROR: Запустите редактор из Microsoft Word.")
    exit(1)
}
let session = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
guard FileManager.default.isReadableFile(atPath: session.appendingPathComponent("source.bin").path) else {
    print("ERROR: Выберите один рисунок в Microsoft Word.")
    exit(1)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = WordImageMenu(session: session)
app.delegate = delegate
app.run()
