import SwiftUI

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// An agent's mark at `size` points, in the foreground style around it: the agent's icon from `AgentIcons.xcassets`
/// drawn as a template (`Resources/AgentIcons.md`), or, for an agent without one, its SF Symbol (`AgentKind.mark`),
/// bold, scaled from the size it takes in the 18 pt circle.
public struct AgentIcon: View {
    let agent: AgentKind
    let size: CGFloat

    public init(_ agent: AgentKind, size: CGFloat) {
        self.agent = agent
        self.size = size
    }

    public var body: some View {
        let mark = agent.mark
        if let icon = mark.icon {
            Image(icon, bundle: .module).renderingMode(.template).resizable().scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: mark.symbol).font(.system(size: mark.size * size / Self.markSize, weight: .bold))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    /// The icon's size inside the 18 pt circle, which the symbols' own sizes are drawn for.
    public static let markSize: CGFloat = 12

    /// `agent-<wire id>` where the catalog has that image.
    static func catalogName(_ wireID: String) -> String? {
        let name = "agent-\(wireID)"
        #if canImport(UIKit)
        return UIImage(named: name, in: .module, with: nil) == nil ? nil : name
        #else
        return Bundle.module.image(forResource: name) == nil ? nil : name
        #endif
    }
}
