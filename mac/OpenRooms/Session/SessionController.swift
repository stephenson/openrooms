import AppKit
import Foundation

enum SessionMode: String, CaseIterable, Identifiable {
    case screen
    case conference
    case devices

    var id: Self { self }
    var sharesScreen: Bool { self != .devices }
    var usesRoomDevices: Bool { self != .screen }

    var title: String {
        switch self {
        case .screen: "Screen only"
        case .conference: "Conference"
        case .devices: "Devices only"
        }
    }

    var detail: String {
        switch self {
        case .screen: "Shows your screen or a window on the room display."
        case .conference: "Shows your screen and lets your video call app use the room camera, microphone and speakers."
        case .devices: "Lets your video call app use the room camera, microphone and speakers without sharing your screen."
        }
    }

    var rtcMode: RoomRTCMode {
        switch self {
        case .screen: RoomRTCModeScreen
        case .conference: RoomRTCModeConference
        case .devices: RoomRTCModeDevices
        }
    }
}

@MainActor
final class SessionController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case picking
        case connecting
        case needsCode
        case live
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var room: Room?
    @Published private(set) var mode = SessionMode.screen
    @Published var message: String?

    private let picker = ContentPicker()
    private let audio = RoomAudio()
    private let camera = RoomCamera()
    private var client: RoomClient?
    private var capture: ScreenCapture?
    private var peer: RoomPeer?
    private var offer: String?
    private var token: String?
    private var mediaStarted = false
    private var generation = 0
    private var heartbeat: Task<Void, Never>?
    private var reconnectDeadline: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init() {
        camera.activate()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            observe(workspace, name)
        }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))
    }

    func connect(room: Room, code: String, mode: SessionMode) async {
        message = nil
        if phase == .needsCode, self.room?.id == room.id, self.mode == mode, offer != nil {
            await submit(code: code)
            return
        }
        await teardown()
        let generation = self.generation
        self.room = room
        self.mode = mode
        do {
            try RoomPeer.initialize()
            let baseURL = try await RoomAddress.baseURL(for: room)
            try ensureCurrent(generation)
            let client = RoomClient(baseURL: baseURL, interactive: true)
            phase = .connecting
            let status = try await client.status()
            try ensureCurrent(generation)
            var capture: ScreenCapture?
            var hevc = false
            if mode.sharesScreen {
                phase = .picking
                let filter = try await picker.pick()
                try ensureCurrent(generation)
                guard let filter else {
                    await teardown()
                    return
                }
                hevc = status.hevc == true
                capture = ScreenCapture(filter: filter, share4K: status.share4K ?? UserDefaults.standard.bool(forKey: "Share4K"))
            }
            self.capture = capture
            phase = .connecting
            self.client = client
            let peer = try RoomPeer(
                mode: mode.rtcMode,
                width: capture?.width ?? 0,
                height: capture?.height ?? 0,
                hevc: hevc,
                onEvent: { [weak self] event in Task { @MainActor in self?.handle(event) } },
                onVideo: { [camera] in camera.send($0) },
                onAudio: { [audio] in audio.receive($0) }
            )
            self.peer = peer
            try await capture?.start(
                onFrame: { [peer] in peer.send($0) },
                onStop: { [weak self] _ in Task { @MainActor in self?.end(because: "Screen sharing stopped.") } }
            )
            try ensureCurrent(generation)
            let offer = try await peer.makeOffer()
            try ensureCurrent(generation)
            self.offer = offer
            await submit(code: code)
        } catch is CancellationError {
            if generation == self.generation {
                await teardown()
            }
        } catch where generation == self.generation {
            Diagnostics.report("Prepare room connection", error)
            await teardown()
            message = error.localizedDescription
        } catch {}
    }

    func stop() async {
        message = nil
        await teardown()
    }

    private func submit(code: String) async {
        guard let client, let peer, let offer else { return }
        let generation = self.generation
        phase = .connecting
        do {
            let session = try await client.startSession(code: code, conference: mode.usesRoomDevices, offer: offer)
            guard generation == self.generation else {
                await client.endSession(token: session.token)
                return
            }
            token = session.token
            try peer.setAnswer(session.sdp)
            if mode.usesRoomDevices {
                mediaStarted = true
                try audio.start(onPlayback: { [peer] in peer.send(audio: $0) })
                try camera.start()
            }
            phase = .live
            heartbeat = Task { [weak self] in await self?.sendHeartbeats(client: client, token: session.token) }
        } catch RoomClientError.wrongCode where generation == self.generation {
            message = RoomClientError.wrongCode.localizedDescription
            phase = .needsCode
        } catch where generation == self.generation {
            Diagnostics.report("Start room session", error)
            await teardown()
            message = error.localizedDescription
        } catch {}
    }

    private func ensureCurrent(_ generation: Int) throws {
        guard generation == self.generation else { throw CancellationError() }
    }

    private func sendHeartbeats(client: RoomClient, token: String) async {
        let clock = ContinuousClock()
        var next = clock.now
        var failures = 0
        while !Task.isCancelled {
            next += .seconds(2)
            try? await Task.sleep(until: next, clock: clock)
            guard !Task.isCancelled else { return }
            do {
                let level = try await client.heartbeat(token: token)
                guard self.token == token else { return }
                if let level { peer?.setVideoLevel(level) }
                failures = 0
            } catch RoomClientError.sessionEnded {
                end(because: RoomClientError.sessionEnded.localizedDescription)
                return
            } catch {
                failures += 1
                if failures >= 3 {
                    Diagnostics.report("Room heartbeat", error)
                    end(because: "Lost the connection to the room.")
                    return
                }
            }
        }
    }

    private func handle(_ event: RoomPeer.Event) {
        guard phase == .live || phase == .connecting else { return }
        switch event {
        case .connected:
            reconnectDeadline?.cancel()
            reconnectDeadline = nil
        case .disconnected:
            guard reconnectDeadline == nil else { return }
            reconnectDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                Diagnostics.report("Room reconnect timeout")
                self?.end(because: "Lost the connection to the room.")
            }
        case .failed(let reason):
            Diagnostics.report("Media pipeline failed")
            end(because: reason)
        }
    }

    private func end(because reason: String) {
        guard phase != .idle else { return }
        Task {
            await teardown()
            message = reason
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.end(because: "Sharing stopped because the Mac locked or went to sleep.") }
        }
        observers.append((center, token))
    }

    private func teardown() async {
        generation += 1
        heartbeat?.cancel()
        heartbeat = nil
        reconnectDeadline?.cancel()
        reconnectDeadline = nil
        let capture = self.capture, peer = self.peer, client = self.client, token = self.token
        let mediaStarted = self.mediaStarted
        self.capture = nil
        self.peer = nil
        self.client = nil
        self.token = nil
        self.offer = nil
        self.mediaStarted = false
        room = nil
        phase = .idle
        picker.finish()

        if mediaStarted {
            audio.stop()
            camera.stop()
        }
        await capture?.stop()
        peer?.close()
        if let client, let token {
            await client.endSession(token: token)
        }
    }
}
