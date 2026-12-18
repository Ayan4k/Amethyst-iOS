// Amethyst home screen widget: last selected profile, its playtime, total
// playtime, and a Play button that deep-links into the app's normal Play
// flow (amethyst://play, handled in Natives/AppDelegate.m).
//
// NOT built yet. This source is ready to wire, but the extension is
// deliberately not embedded by the Makefile: the current install paths
// (LiveContainer guest app, free-account sideloading with adhoc ldid
// signing) cannot register a widget extension or provision the app group
// it needs to read shared data. See Widget/README.md for the full
// reasoning and the exact wiring steps.

import SwiftUI
import WidgetKit

// Must match AMWidgetAppGroup / AMWidgetKey* in Natives/AppDelegate.m.
private let appGroup = "group.org.angelauramc.amethyst"

private enum WidgetKey {
    static let lastProfileName = "amethyst.widget.lastProfileName"
    static let recentlyPlayedProfileName = "amethyst.widget.recentlyPlayedProfileName"
    static let lastProfilePlaytimeSeconds = "amethyst.widget.lastProfilePlaytimeSeconds"
    static let totalPlaytimeSeconds = "amethyst.widget.totalPlaytimeSeconds"
    static let playtimeEnabled = "amethyst.widget.playtimeEnabled"
    static let updatedAt = "amethyst.widget.updatedAt"
}

struct AmethystWidgetEntry: TimelineEntry {
    let date: Date
    let profileName: String?
    let profilePlaytimeSeconds: TimeInterval
    let totalPlaytimeSeconds: TimeInterval
    let playtimeEnabled: Bool

    var playURL: URL {
        guard let profileName,
              let encoded = profileName.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) else {
            return URL(string: "amethyst://play")!
        }
        return URL(string: "amethyst://play?profile=\(encoded)")!
    }
}

struct AmethystWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> AmethystWidgetEntry {
        AmethystWidgetEntry(date: Date(), profileName: "Amethyst",
                            profilePlaytimeSeconds: 0, totalPlaytimeSeconds: 0,
                            playtimeEnabled: true)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (AmethystWidgetEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<AmethystWidgetEntry>) -> Void) {
        // The app also nudges WidgetCenter to reload whenever it mirrors
        // new data, so this half-hour refresh is only a backstop.
        let next = Date().addingTimeInterval(30 * 60)
        completion(Timeline(entries: [loadEntry()], policy: .after(next)))
    }

    private func loadEntry() -> AmethystWidgetEntry {
        let defaults = UserDefaults(suiteName: appGroup)
        return AmethystWidgetEntry(
            date: Date(),
            profileName: defaults?.string(forKey: WidgetKey.lastProfileName),
            profilePlaytimeSeconds: defaults?.double(
                forKey: WidgetKey.lastProfilePlaytimeSeconds) ?? 0,
            totalPlaytimeSeconds: defaults?.double(
                forKey: WidgetKey.totalPlaytimeSeconds) ?? 0,
            playtimeEnabled: defaults?.bool(forKey: WidgetKey.playtimeEnabled) ?? true)
    }
}

private func formattedPlaytime(_ seconds: TimeInterval) -> String {
    let total = Int(seconds)
    let days = total / 86400
    let hours = (total % 86400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(minutes)m"
}

struct AmethystWidgetView: View {
    var entry: AmethystWidgetEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.profileName ?? "Amethyst")
                .font(.headline)
                .lineLimit(1)
            if entry.playtimeEnabled {
                Text(formattedPlaytime(entry.profilePlaytimeSeconds))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                if family == .systemMedium {
                    Text("Total \(formattedPlaytime(entry.totalPlaytimeSeconds))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            // Whole-widget tap also opens this URL via .widgetURL below,
            // which is the only tap target the small family gets.
            Link(destination: entry.playURL) {
                Label("Play", systemImage: "play.fill")
                    .font(.body.bold())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetURL(entry.playURL)
        .modifier(WidgetBackgroundModifier())
    }
}

private struct WidgetBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(.fill.tertiary, for: .widget)
        } else {
            content.padding().background(Color(UIColor.systemBackground))
        }
    }
}

struct AmethystWidget: Widget {
    let kind = "AmethystWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AmethystWidgetProvider()) { entry in
            AmethystWidgetView(entry: entry)
        }
        .configurationDisplayName("Amethyst")
        .description("Last profile, playtime, and a Play button.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct AmethystWidgetBundle: WidgetBundle {
    var body: some Widget {
        AmethystWidget()
    }
}
