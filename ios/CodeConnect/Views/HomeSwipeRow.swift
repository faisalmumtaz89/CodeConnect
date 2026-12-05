import SwiftUI

/// A home row inside its swipe. What the swipe offers can depend on whether the row's second line shows the whole of
/// itself (`CCLineCut`, which the row reports), since an approval is answered from the list only while its whole ask is
/// on that line.
struct HomeSwipeRow<Content: View>: View {
    let rowID: String
    let coordinator: CCSwipeCloseCoordinator?
    /// What the swipe offers, given whether the second line was cut.
    let actions: (_ lineCut: Bool) -> [CCSwipeAction]
    @ViewBuilder let content: ([CCSwipeAction]) -> Content

    @State private var lineCut = true

    var body: some View {
        let available = actions(lineCut)
        CCSwipeActions(actions: available, rowID: rowID, coordinator: coordinator) {
            content(available).onPreferenceChange(CCLineCut.self) { lineCut = $0 ?? true }
        }
    }
}
