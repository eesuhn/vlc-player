import AppKit

/// Large translucent badge in the middle of the video that confirms an action
/// (play/pause, skip, volume, subtitles) and then fades away.
final class FeedbackView: NSVisualEffectView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var generation = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 22
        layer?.masksToBounds = true
        alphaValue = 0
        isHidden = true

        icon.symbolConfiguration = .init(pointSize: 38, weight: .semibold)
        icon.contentTintColor = .white
        addSubview(icon)
        label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Purely visual: let clicks fall through to the video.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows `symbol` (and optional `text`) centred in `container`, then fades out.
    func show(symbol: String, text: String?, in container: NSRect) {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
        label.stringValue = text ?? ""
        label.isHidden = text == nil
        let w: CGFloat = text == nil ? 110 : min(max(150, label.intrinsicContentSize.width + 36), container.width - 40)
        let h: CGFloat = 110
        frame = NSRect(x: container.midX - w / 2, y: container.midY - h / 2, width: w, height: h)
        icon.frame = text == nil ? bounds : NSRect(x: 0, y: 36, width: w, height: 62)
        label.frame = NSRect(x: 12, y: 16, width: w - 24, height: 20)

        generation += 1
        let gen = generation
        isHidden = false
        alphaValue = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.generation == gen else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.generation == gen else { return }
                self.isHidden = true
            })
        }
    }
}
