import AppKit
import DiskeyCore
import SwiftUI

extension EngineCandidate {
    var headline: String {
        let short = explanation.prefix { $0 != "." && $0 != "," }
        return short.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : String(short)
    }

    var remainder: String? {
        let rest = explanation.dropFirst(headline.count).drop { ".,".contains($0) || $0.isWhitespace }
        guard let first = rest.first else { return nil }
        return first.uppercased() + rest.dropFirst()
    }
}

struct ShareBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(Color.accentColor.opacity(0.75))
                    .frame(width: proxy.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

extension View {
    func card(radius: CGFloat = 12) -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    /// A list drawn as one rounded panel instead of a square-edged table.
    func cardList() -> some View {
        listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

struct StatusRow: View {
    let text: String
    var cancelTitle = "Cancel"
    var cancel: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).monospacedDigit()
            Spacer(minLength: 8)
            if let cancel { Button(cancelTitle, action: cancel) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .card(radius: 10)
    }
}

struct Notice: View {
    let text: String
    var symbol = "info.circle"
    var tint: Color = .secondary

    var body: some View {
        Label {
            Text(text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct RevealButton: View {
    let url: URL

    var body: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
            Image(systemName: "arrow.up.forward.square")
        }
        .buttonStyle(.borderless).help("Show in Finder")
        .accessibilityLabel("Show \(url.lastPathComponent) in Finder")
    }
}

struct PageHeading<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            actions.padding(.top, 6)
        }
    }
}

struct QuietState: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold))
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 370)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FileIcon: View {
    let url: URL
    var size: CGFloat = 32

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

func formattedBytes(_ count: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
}

func totalBytes<S: Sequence>(_ values: S) -> UInt64 where S.Element == UInt64 {
    values.reduce(0) { total, value in
        let (sum, overflow) = total.addingReportingOverflow(value)
        return overflow ? .max : sum
    }
}

/// Shows a path relative to the home folder, e.g. `~/Library/Caches`.
func abbreviatedPath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path == home { return "~" }
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

func plural(_ count: Int, _ singular: String, _ pluralForm: String? = nil) -> String {
    "\(count.formatted()) \(count == 1 ? singular : pluralForm ?? singular + "s")"
}

/// "Last scanned 3 minutes ago", kept current while the page is open.
struct LastScanned: View {
    let date: Date
    var note: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let age = context.date.timeIntervalSince(date) < 60 ? "just now"
                : date.formatted(.relative(presentation: .named, unitsStyle: .wide))
            Text("Last scanned \(age)\(note.map { " · \($0)" } ?? "")")
                .font(.caption).foregroundStyle(.secondary)
                .help(date.formatted(date: .abbreviated, time: .standard))
        }
    }
}

struct InterfaceSettings: View {
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(SavedResults.key) private var keepResults = true

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }.pickerStyle(.segmented)
            }
            Section("Cleanup") {
                LabeledContent("Selection", value: "Always reviewed by you")
                LabeledContent("Cache removal", value: "Move to Recovery first")
                Text("Recovery keeps caches on this disk until you move them to Trash. You can restore them if needed.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Scan Results") {
                Toggle("Keep scan results between launches", isOn: $keepResults)
                    .onChange(of: keepResults) { keep in if !keep { SavedResults.clear() } }
                Button("Clear Saved Results") { SavedResults.clear() }
                Text("Diskey reopens with your last results and updates them in the background. Saved results list file names and sizes, stay on this Mac, and are never used to remove anything.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 440)
        .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
    }
}

/// Covers the split view's hard black divider so the sidebar meets the content without a line.
struct SoftSplitDivider: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Cover: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class Probe: NSView {
        private let cover = Cover()
        private var observers: [NSObjectProtocol] = []

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            cover.removeFromSuperview()
            var ancestor = superview
            while let view = ancestor, !(view is NSSplitView) { ancestor = view.superview }
            guard window != nil, let split = ancestor as? NSSplitView, let host = split.superview, let sidebar = split.arrangedSubviews.first, let detail = split.arrangedSubviews.last, detail !== sidebar else { return }
            cover.wantsLayer = true
            host.addSubview(cover, positioned: .above, relativeTo: split)
            let place = { [weak self, weak split, weak sidebar, weak detail, weak host] in
                guard let self, let split, let sidebar, let detail, let host else { return }
                // Whole points, and one point into the content, so a sidebar resized to a fractional width leaves no seam.
                let start = sidebar.frame.maxX.rounded(.down)
                let line = NSRect(x: start, y: 0, width: detail.frame.minX.rounded(.up) + 1 - start, height: split.bounds.height)
                self.cover.frame = host.convert(line, from: split)
                self.cover.isHidden = sidebar.isHidden || sidebar.frame.width < 1
            }
            for view in [split, sidebar, detail] {
                view.postsFrameChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { _ in place() })
            }
            place()
        }
    }
}
