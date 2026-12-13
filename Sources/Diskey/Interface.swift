import AppKit
import SwiftUI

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
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 300)
        .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
    }
}
