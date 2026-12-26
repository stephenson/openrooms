import SwiftUI

@main
struct OpenRoomsApp: App {
    init() {
        guard CommandLine.arguments.contains("--check-media") else {
            Diagnostics.start()
            return
        }
        Task.detached {
            do {
                try RoomPeer.initialize()
                for hevc in [false, true] {
                    let peer = try RoomPeer(mode: RoomRTCModeConference, width: hevc ? 3840 : 1920,
                                            height: hevc ? 2160 : 1080, hevc: hevc, onEvent: { _ in })
                    defer { peer.close() }
                    let offer = try await peer.makeOffer().uppercased()
                    let codec = hevc ? "H265/90000" : "H264/90000"
                    guard offer.contains(codec), offer.contains("OPUS/48000"), offer.contains("A=CANDIDATE:") else {
                        throw RoomPeerError.media("Incomplete WebRTC offer for \(codec)")
                    }
                    print("Verified \(codec) and Opus with ICE candidates")
                }
                exit(0)
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
        }
        dispatchMain()
    }

    @StateObject private var browser = RoomBrowser()
    @StateObject private var session = SessionController()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(browser)
                .environmentObject(session)
        } label: {
            Image(systemName: session.phase == .live ? "rectangle.inset.filled.on.rectangle" : "rectangle.on.rectangle")
                .accessibilityLabel("OpenRooms")
        }
        .menuBarExtraStyle(.window)
    }
}
