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

func scannedLabel(_ date: Date) -> String {
    Calendar.current.isDateInToday(date)
        ? "Last scanned \(date.formatted(date: .omitted, time: .standard))"
        : "Last scanned \(date.formatted(date: .abbreviated, time: .shortened))"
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
