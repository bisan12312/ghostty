#if os(macOS)
import AppKit
import Foundation
import UniformTypeIdentifiers

/// The accessory the Command+D box puts inside its alert: the request field,
/// the images attached to the request, and the switch that defers the work to
/// tonight instead of running it now.
final class QuickFixRequestView: NSView {
    static let width: CGFloat = 620

    let requestField: NSTextField = {
        let field = NSTextField()
        field.placeholderString = "What should be fixed or added in this terminal?"
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }()

    let attachmentsView = QuickFixAttachmentsView()

    private let tonightCheckbox: NSButton = {
        let checkbox = NSButton(
            checkboxWithTitle: "Apply tonight at 2:00 AM instead of now",
            target: nil,
            action: nil)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        return checkbox
    }()

    /// What the user typed, trimmed the same way the launcher trims it.
    var request: String {
        requestField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The images to hand the agent, in the order they were attached.
    var imageURLs: [URL] { attachmentsView.imageURLs }

    /// Whether this request waits for tonight. Off every time the box opens:
    /// running now is the normal behaviour, and a sticky switch would silently
    /// defer a request typed in a hurry.
    var runsTonight: Bool { tonightCheckbox.state == .on }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 160))

        addSubview(requestField)
        addSubview(attachmentsView)
        addSubview(tonightCheckbox)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),

            requestField.topAnchor.constraint(equalTo: topAnchor),
            requestField.leadingAnchor.constraint(equalTo: leadingAnchor),
            requestField.trailingAnchor.constraint(equalTo: trailingAnchor),

            attachmentsView.topAnchor.constraint(equalTo: requestField.bottomAnchor, constant: 10),
            attachmentsView.leadingAnchor.constraint(equalTo: leadingAnchor),
            attachmentsView.trailingAnchor.constraint(equalTo: trailingAnchor),

            tonightCheckbox.topAnchor.constraint(equalTo: attachmentsView.bottomAnchor, constant: 10),
            tonightCheckbox.leadingAnchor.constraint(equalTo: leadingAnchor),
            tonightCheckbox.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        layoutSubtreeIfNeeded()
        frame = NSRect(origin: .zero, size: fittingSize)
    }

    required init?(coder: NSCoder) {
        fatalError("QuickFixRequestView is built in code, never from a nib")
    }

    /// Sends ⌘V to the attachments when the clipboard holds an image.
    ///
    /// The request field owns ⌘V for text, so this only claims the shortcut
    /// when there is actually an image to take; everything else falls through
    /// to the field and pastes as text.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == .command, event.charactersIgnoringModifiers == "v" else {
            return super.performKeyEquivalent(with: event)
        }
        guard QuickFixAttachmentsView.holdsImages(NSPasteboard.general) else {
            return super.performKeyEquivalent(with: event)
        }

        attachmentsView.attach(from: NSPasteboard.general)
        return true
    }
}

/// The drop target, thumbnail strip and file picker behind the Command+D box's
/// image attachments.
///
/// Attachments are handed to the agent as files on disk, which is how Claude
/// Code reads images, so everything here ends up as a URL: dropped and picked
/// files are used where they are, and a pasted image is written out as a PNG
/// first.
final class QuickFixAttachmentsView: NSView {
    private(set) var imageURLs: [URL] = []

    private let thumbnails: NSStackView = {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()

    private let statusLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private lazy var attachButton: NSButton = {
        let button = NSButton(
            title: "Attach Images…",
            target: self,
            action: #selector(chooseImages(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    private var isDropTarget = false {
        didSet { needsDisplay = true }
    }

    /// Where a pasted image is written before being handed on. Kept out of the
    /// workspace: the launcher copies attachments into the request's own
    /// directory, so this is only ever the hand-off.
    private static let pasteDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("local-terminal-quickfix-paste", isDirectory: true)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: QuickFixRequestView.width, height: 64))
        translatesAutoresizingMaskIntoConstraints = false

        addSubview(thumbnails)
        addSubview(statusLabel)
        addSubview(attachButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 64),

            thumbnails.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            thumbnails.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            thumbnails.heightAnchor.constraint(equalToConstant: 30),

            attachButton.centerYAnchor.constraint(equalTo: thumbnails.centerYAnchor),
            attachButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            attachButton.leadingAnchor.constraint(
                greaterThanOrEqualTo: thumbnails.trailingAnchor, constant: 10),

            statusLabel.topAnchor.constraint(equalTo: thumbnails.bottomAnchor, constant: 6),
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            statusLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])

        registerForDraggedTypes([.fileURL, .png, .tiff])
        describeAttachments()
    }

    required init?(coder: NSCoder) {
        fatalError("QuickFixAttachmentsView is built in code, never from a nib")
    }

    override func draw(_ dirtyRect: NSRect) {
        let border = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1),
            xRadius: 6,
            yRadius: 6)
        border.lineWidth = 1
        border.setLineDash([4, 3], count: 2, phase: 0)
        (isDropTarget ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        border.stroke()
    }

    // MARK: Attaching

    /// Whether a pasteboard carries something this view can attach.
    static func holdsImages(_ pasteboard: NSPasteboard) -> Bool {
        if let urls = fileURLs(on: pasteboard), urls.contains(where: { NSImage(contentsOf: $0) != nil }) {
            return true
        }
        return NSImage(pasteboard: pasteboard) != nil
    }

    /// Takes every image a pasteboard offers. Anything it offers that is not an
    /// image is reported in the view rather than dropped quietly.
    func attach(from pasteboard: NSPasteboard) {
        if let urls = Self.fileURLs(on: pasteboard) {
            let images = urls.filter { NSImage(contentsOf: $0) != nil }
            let rejected = urls.count - images.count
            guard !images.isEmpty else {
                report("Not an image: \(urls.map(\.lastPathComponent).joined(separator: ", "))")
                return
            }

            add(images)
            if rejected > 0 {
                report("Attached \(images.count); skipped \(rejected) file(s) that are not images.")
            }
            return
        }

        guard let image = NSImage(pasteboard: pasteboard) else {
            report("The clipboard holds no image.")
            return
        }

        do {
            add([try write(image)])
        } catch {
            report("The pasted image could not be saved: \(error.localizedDescription)")
        }
    }

    @objc private func chooseImages(_ sender: Any?) {
        guard let window else {
            report("The attachment picker needs a window and this box has none.")
            return
        }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.prompt = "Attach"
        panel.message = "Pick the images the agent should look at."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.add(panel.urls)
        }
    }

    @objc private func removeAttachment(_ sender: NSButton) {
        let index = sender.tag
        guard imageURLs.indices.contains(index) else {
            report("That attachment is already gone.")
            return
        }

        let removed = imageURLs.remove(at: index)
        describeAttachments()
        report("Removed \(removed.lastPathComponent).")
    }

    private func add(_ urls: [URL]) {
        // A file attached twice would be read twice and pad the prompt with a
        // duplicate the agent has to reconcile.
        let fresh = urls.filter { url in !imageURLs.contains { $0.path == url.path } }
        imageURLs.append(contentsOf: fresh)
        describeAttachments()

        if fresh.count < urls.count {
            report("\(urls.count - fresh.count) image(s) were already attached.")
        }
    }

    /// Writes a pasted image out as a PNG so it can be handed over as a path.
    private func write(_ image: NSImage) throws -> URL {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else {
            throw QuickFixError.pastedImageIsUnreadable
        }

        try FileManager.default.createDirectory(
            at: Self.pasteDirectory,
            withIntermediateDirectories: true)
        let url = Self.pasteDirectory
            .appendingPathComponent("paste-\(UUID().uuidString.prefix(8)).png")
        try png.write(to: url)
        return url
    }

    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL]? {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let urls, !urls.isEmpty else { return nil }
        return urls
    }

    // MARK: Display

    private func describeAttachments() {
        thumbnails.arrangedSubviews.forEach { view in
            thumbnails.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        for (index, url) in imageURLs.enumerated() {
            guard let image = NSImage(contentsOf: url) else {
                // add() only ever stores URLs that already loaded as images, so
                // this means the file changed underneath the box.
                report("\(url.lastPathComponent) is no longer readable as an image.")
                continue
            }

            let button = NSButton(image: image, target: self, action: #selector(removeAttachment(_:)))
            button.imageScaling = .scaleProportionallyDown
            button.bezelStyle = .shadowlessSquare
            button.isBordered = true
            button.tag = index
            button.toolTip = "Click to remove \(url.lastPathComponent)"
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            thumbnails.addArrangedSubview(button)
        }

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = imageURLs.isEmpty
            ? "No images. Drag them here, paste with ⌘V, or use the button."
            : "\(imageURLs.count) image(s) attached — click one to remove it."
    }

    private func report(_ message: String) {
        statusLabel.textColor = .systemRed
        statusLabel.stringValue = message
    }

    // MARK: Dragging

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDropTarget = Self.holdsImages(sender.draggingPasteboard)
        return isDropTarget ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropTarget = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isDropTarget = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropTarget = false
        attach(from: sender.draggingPasteboard)
        return true
    }
}
#endif
