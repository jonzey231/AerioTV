//
//  SettingsSearchViews.swift
//  Aerio
//
//  Settings search UI. iPhone and iPad: an inline field at the top of the
//  Settings root (and of the iPad sidebar); while it has text the root's
//  sections give way to the results. Apple TV: a "Search Settings" rail
//  pane with the app's own text field. Matching and ranking are pure
//  (SettingsSearchIndex.swift); selecting a result opens its page through
//  the Settings root's existing navigation.
//

import SwiftUI

extension SettingsSearchIndex {
    /// The page's root-row icon, so a result carries the icon of where it goes.
    static func pageIcon(_ d: SettingsDestination) -> String {
        switch d {
        case .playlists: return "rectangle.stack.fill"
        case .liveTV: return "tv.fill"
        case .player: return "play.rectangle.fill"
        case .moviesTV: return "film.fill"
        case .dvr: return "record.circle"
        case .appearance: return "paintbrush.fill"
        case .general: return "switch.2"
        case .recommended: return "wand.and.stars"
        case .remoteControl: return "av.remote"
        case .sync, .syncCategories: return "icloud.fill"
        case .developer: return "ladybug.fill"
        case .about: return "info.circle.fill"
        case .manageProfiles: return "person.2.badge.gearshape"
        case .search: return "magnifyingglass"
        }
    }

    /// "Player" for a row, "Settings" for a page itself.
    static func resultSubtitle(_ entry: SettingsSearchEntry) -> String {
        entry.isPage ? "Settings" : entry.pageName
    }

    static let placeholder = "Search Settings"
    static func noResults(_ query: String) -> String {
        "No settings match \u{201C}\(query.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}."
    }
}

#if os(iOS)
/// The inline search field at the top of the Settings root and the iPad
/// sidebar. Inline rather than `.searchable` so it behaves the same in the
/// phone list, the narrow iPad list, and the iPad sidebar (which is not a
/// navigation root), and never fights the root's large-title trimming.
struct SettingsSearchField: View {
    @Binding var text: String
    @ObservedObject private var theme = ThemeManager.shared
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .scaledFont(.system(size: 15, weight: .medium))
                .foregroundColor(Color.contrastText(.textTertiary))
            TextField(SettingsSearchIndex.placeholder, text: $text)
                .textFieldStyle(.plain)
                .scaledFont(.bodyMedium)
                .foregroundColor(.textPrimary)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .focused($focused)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .scaledFont(.system(size: 15))
                        .foregroundColor(Color.contrastText(.textTertiary))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.elevatedBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(theme.accent.opacity(focused ? 0.45 : 0), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }
}

/// One result: the page's icon tile, the row's title, and where it lives.
struct SettingsSearchResultRow: View {
    let entry: SettingsSearchEntry
    var subtitleLineLimit: Int? = nil

    var body: some View {
        SettingsRow(icon: SettingsSearchIndex.pageIcon(entry.page),
                    iconColor: entry.page == .dvr ? .red : .accentPrimary,
                    title: entry.title,
                    subtitle: SettingsSearchIndex.resultSubtitle(entry),
                    subtitleLineLimit: subtitleLineLimit)
    }
}
#endif

#if os(tvOS)
/// Apple TV: the Search Settings rail pane. The field opens the system
/// keyboard; results update as the query changes and each one opens its
/// page in the rail.
struct TVSettingsSearchPane: View {
    @Binding var query: String
    let isPageVisible: (SettingsDestination) -> Bool
    let onSelect: (SettingsSearchEntry) -> Void

    private var results: [SettingsSearchEntry] {
        SettingsSearchIndex.search(query, isPageVisible: isPageVisible)
    }

    var body: some View {
        TVSettingsPane(spacing: 24) {
            TVSettingsTextField(placeholder: SettingsSearchIndex.placeholder, text: $query)

            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                Text("Type the name of a setting, like Buffer Size or Time Format.")
                    .settingsFooterStyle()
                    .padding(.horizontal, 20)
            } else if results.isEmpty {
                TVSettingsReadOnlyCard {
                    Text(SettingsSearchIndex.noResults(query))
                        .scaledFont(.bodyMedium)
                        .foregroundColor(Color.contrastText(.textSecondary))
                }
            } else {
                SettingsSection("Results", style: .plain) {
                    ForEach(results) { entry in
                        TVSettingsTileActionRow(
                            icon: SettingsSearchIndex.pageIcon(entry.page),
                            iconColor: entry.page == .dvr ? .red : .accentPrimary,
                            title: entry.title,
                            subtitle: SettingsSearchIndex.resultSubtitle(entry)
                        ) {
                            onSelect(entry)
                        }
                    }
                }
            }
        }
    }
}
#endif
