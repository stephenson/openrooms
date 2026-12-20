import SwiftUI

@main
struct PhoneRoomsApp: App {
    @StateObject private var browser = RoomBrowser()
    @StateObject private var session = SessionController()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(browser)
                .environmentObject(session)
        } label: {
            Image(systemName: session.phase == .live ? "rectangle.inset.filled.on.rectangle" : "rectangle.on.rectangle")
                .accessibilityLabel("Phone Rooms")
        }
        .menuBarExtraStyle(.window)
    }
}
