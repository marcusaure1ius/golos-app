import SwiftUI
import WorkspaceKit

struct PlayerView: View {
    let player: MeetingPlayer

    var body: some View {
        WorkspacePlayerBar(player: player)
    }
}
