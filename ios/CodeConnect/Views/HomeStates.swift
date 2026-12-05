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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(FleetWords.cantReachComputers)
                            .ccType(CC.type.body)
                            .foregroundStyle(CC.text.primary)
                        Text(FleetWords.lastKnownState(lastSeen.map { Format.age(since: $0, now: model.now) }))
                            .ccType(CC.type.reading)
                            .foregroundStyle(CC.text.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(minHeight: 59)
                    .background(CC.color.surfaceOverlay, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.top, 2)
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
        VStack(spacing: 0) {
            Color.clear.containerRelativeFrame(.vertical) { height, _ in height * 0.27 }
                .accessibilityHidden(true)
            HomeIntroduction(glyph: "home-terminal", title: FleetWords.noRunsYet, message: FleetWords.startOneAnywhere)
            if !ready.isEmpty {
                HStack(spacing: 7) {
                    Circle().fill(CC.color.success).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(FleetWords.readyOn(ready))
                        .ccType(CC.type.reading)
                        .foregroundStyle(CC.text.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, CC.space.lg)
                .padding(.top, 22)
            }
        }
    }
}

/// The illustration and instructions shared by the two empty home screens.
struct HomeIntroduction: View {
    let glyph: String
    let title: String
    let message: String

    @ScaledMetric(relativeTo: .largeTitle) private var glyphSize: CGFloat = 40

    var body: some View {
        VStack(spacing: 0) {
            Image(glyph).renderingMode(.template).resizable()
                .frame(width: glyphSize, height: glyphSize)
                .foregroundStyle(CC.text.tertiary)
                .accessibilityHidden(true)
            Text(title).ccType(CC.type.title)
                .foregroundStyle(CC.text.primary)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 18)
            Text(message).ccType(CC.type.body)
                .foregroundStyle(CC.text.secondary)
                .padding(.vertical, 2)
                .padding(.top, CC.space.xs)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity)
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
