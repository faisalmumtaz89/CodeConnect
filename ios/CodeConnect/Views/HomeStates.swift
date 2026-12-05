import CodeConnectKit
import SwiftUI

/// The home's card while no computer can be reached: it says so and how old what is listed is, and a pull retries.
/// Its own view: a link is derived from the clock, so only this card follows it.
struct HomeOfflineCard: View {
    @Environment(AppModel.self) private var model

    @Environment(Machines.self) private var machines
    let onSettings: () -> Void

    var body: some View {
        if Self.shows(model) {
            Group {
                if let recovery {
                    CCBannerSlot([recovery])
                } else {
                    VStack(alignment: .leading, spacing: CC.space.xxs) {
                        Text(FleetWords.cantReachComputers)
                            .ccType(CC.type.body)
                            .foregroundStyle(CC.text.primary)
                        Text(FleetWords.lastKnownState(lastSeen.map { Format.age(since: $0, now: model.now) }))
                            .ccType(CC.type.reading)
                            .foregroundStyle(CC.text.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CC.space.lg)
                    .padding(.vertical, CC.space.sm)
                    .background(CC.color.surfaceOverlay, in: RoundedRectangle(cornerRadius: CC.radius.lg))
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.xs)
            .accessibilityIdentifier("home-offline")
        }
    }

    private var lastSeen: Date? { model.fleetCachedAt ?? model.connection.lastContactAt }

    private var recovery: CCBannerItem? {
        let health = model.linkHealth
        guard let action = health.notice?.action, action != .retry,
            var item = health.ccBannerItem(
                onRetry: { machines.retryNow() }, onSettings: onSettings, onTailscale: { TailscaleAssist.open() })
        else { return nil }
        let stamp = FleetFreshness.stamp(cachedAt: lastSeen, hasLiveFleet: false, now: model.now)
        item.message = FleetFreshness.message(stamp: stamp, linkDetail: item.message)
        return item
    }

    /// Whether the card stands: no computer can be reached.
    @MainActor static func shows(_ model: AppModel) -> Bool { !model.sampleFleetActive && model.linkHealth.level == .offline }
}

/// The home with no session yet: what to do, and one quiet line naming the computers that are ready, so the first
/// run also confirms the setup. New Session is the tab bar's; there is no second button.
struct HomeEmptyState: View {
    @Environment(Machines.self) private var machines

    var body: some View {
        let ready = machines.models.filter { $0.showsFleet && $0.linkHealth.level == .live }.compactMap(\.machineName)
            .map(SessionList.everydayName)
        ZStack {
            // At least the viewport's height, so the instruction sits on its centre.
            Color.clear.containerRelativeFrame(.vertical)
            VStack(spacing: CC.space.lg) {
                CCEmptyState(glyph: "terminal-window", title: FleetWords.noRunsYet, message: FleetWords.startOneAnywhere)
                if !ready.isEmpty {
                    HStack(spacing: CC.space.xs) {
                        Circle().fill(CC.color.success).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(FleetWords.readyOn(ready))
                            .ccType(CC.type.reading)
                            .foregroundStyle(CC.text.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, CC.space.xl)
                }
            }
        }
    }
}

/// The tab bar, dimming New Session while no computer can be reached and Search while there is nothing to search.
/// Its own view, as the offline card is: only it follows the link.
struct HomeTabs: View {
    @Environment(AppModel.self) private var model
    let current: HomeTabBar.Tab
    let nothingToSearch: Bool
    let choose: (HomeTabBar.Tab) -> Void

    var body: some View {
        var dimmed: Set<HomeTabBar.Tab> = []
        if nothingToSearch { dimmed.insert(.search) }
        if HomeOfflineCard.shows(model) { dimmed.insert(.newSession) }
        return HomeTabBar(current: current, dimmed: dimmed, choose: choose)
    }
}
