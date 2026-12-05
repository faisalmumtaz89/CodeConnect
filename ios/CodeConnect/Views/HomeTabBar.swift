import CodeConnectKit
import SwiftUI

/// The home's bar along the bottom, full width, each tab an icon over its name: Sessions (the home), Search, New
/// Session and Settings. The current tab is white and the rest grey; a tab that can't act yet is dimmed and does
/// nothing. A hairline sits on top, and the list ends above it.
struct HomeTabBar: View {
    enum Tab: CaseIterable {
        case sessions, search, newSession, settings
    }

    let current: Tab
    /// The tabs that can't act yet.
    let dimmed: Set<Tab>
    let choose: (Tab) -> Void

    /// The Sessions mark's box, as large as the Phosphor icons beside it are drawn.
    @ScaledMetric(relativeTo: .caption) private var sessionsMark: CGFloat = 25

    /// 11.5pt, semibold on the current tab and medium on the rest.
    private static func labelStyle(current: Bool) -> CCTextStyle {
        CCTextStyle(
            size: 11.5, lineHeight: 14, weight: current ? .semibold : .medium, tracking: 0, design: .default,
            relativeTo: .caption, documentedColor: nil, maxSize: 17)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { tab in item(tab) }
        }
        .padding(.horizontal, CC.space.xs)
        .padding(.top, 9)
        .frame(maxWidth: .infinity)
        .background(Self.ground.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.1)).frame(height: 0.5)
        }
    }

    /// The bar's own ground, a step off the list's black.
    static let ground = Color(red: 11 / 255, green: 11 / 255, blue: 12 / 255)

    private func item(_ tab: Tab) -> some View {
        let isCurrent = tab == current
        let isDimmed = dimmed.contains(tab)
        let colour = isDimmed ? CC.text.disabled : isCurrent ? CC.text.primary : CC.text.tertiary
        return Button {
            CCHaptic.light.fire()
            choose(tab)
        } label: {
            VStack(spacing: CC.space.xxs) {
                icon(tab)
                // Wraps rather than cuts at the largest sizes: a tab's name is never shortened.
                Text(Self.name(tab))
                    .ccType(Self.labelStyle(current: isCurrent))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(colour)
            .frame(maxWidth: .infinity)
            .ccHitTarget(minWidth: 0)
        }
        .buttonStyle(.plain)
        .disabled(isDimmed)
        .accessibilityLabel(Self.name(tab))
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
        .accessibilityIdentifier(Self.identifier(tab))
    }

    @ViewBuilder private func icon(_ tab: Tab) -> some View {
        switch tab {
        case .sessions:
            // Drawn for the home on the boards, outside Phosphor's set.
            Image("tab-sessions").renderingMode(.template).resizable().scaledToFit()
                .frame(width: min(sessionsMark, 30), height: min(sessionsMark, 30))
        case .search: CCIcon("magnifying-glass", size: 20, weight: .regular, relativeTo: .caption, maxSize: 24)
        case .newSession: CCIcon("plus", size: 20, weight: .regular, relativeTo: .caption, maxSize: 24)
        case .settings: CCIcon("nut", size: 20, weight: .regular, relativeTo: .caption, maxSize: 24)
        }
    }

    static func name(_ tab: Tab) -> String {
        switch tab {
        case .sessions: RunListWords.sessions
        case .search: RunListWords.search
        case .newSession: FleetWords.newSession
        case .settings: FleetWords.settings
        }
    }

    /// Each tab's identifier; New Session keeps the start's own.
    static func identifier(_ tab: Tab) -> String {
        switch tab {
        case .sessions: "tab-sessions"
        case .search: "tab-search"
        case .newSession: "start-entry"
        case .settings: "tab-settings"
        }
    }
}
