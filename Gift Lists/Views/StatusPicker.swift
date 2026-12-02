import SwiftUI

/// The gift status picker `GiftView` and `NewGiftView` share.
struct StatusPicker: View {

    @Binding var status: Status

    var body: some View {
        Picker("Status", selection: $status) {
            ForEach(Status.allCases) { status in
                Label {
                    Text(status.localizedTitle)
                } icon: {
                    status.icon
                }
                .tag(status)
            }
        }
    }
}
