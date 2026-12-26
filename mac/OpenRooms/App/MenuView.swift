import SwiftUI

struct MenuView: View {
    @EnvironmentObject private var browser: RoomBrowser
    @EnvironmentObject private var session: SessionController
    @State private var selectedRoomID: Room.ID?
    @State private var code = ""
    @State private var mode = SessionMode.screen
    @State private var hostname = ""
    @State private var addingHost = false
    @State private var hostProblem: String?
    @State private var showNetworkHint = false
    @FocusState private var enteringCode: Bool

    private var allRooms: [Room] { browser.rooms + browser.manualRooms }
    private var selectedRoom: Room? { allRooms.first { $0.id == selectedRoomID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 34, height: 34)
                Text("OpenRooms").font(.headline)
                Spacer()
                if (selectedRoom ?? session.room) != nil && session.phase != .live {
                    Button("Change room") {
                        selectedRoomID = nil
                        code = ""
                        Task { await session.stop() }
                    }
                    .buttonStyle(.link)
                    .disabled(session.phase == .connecting || session.phase == .picking)
                }
            }
            if session.phase == .live, let room = session.room {
                live(room)
            } else if let room = selectedRoom ?? session.room {
                pairing(room)
            } else {
                roomList
            }
            if let message = session.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(session.updateAvailable ? "Update Available…" : "Check for Updates…") { session.checkForUpdates() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(session.updateAvailable ? Color.accentColor : Color.primary)
                    .disabled(session.phase != .idle || !session.canCheckForUpdates)
                Spacer()
                Button("Quit") {
                    Task {
                        await session.stop()
                        NSApp.terminate(nil)
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(16)
        .frame(width: 354)
        .onAppear { browser.start() }
        .onChange(of: session.phase) { _, phase in
            if phase == .live || phase == .needsCode { code = "" }
            if phase == .needsCode { enteringCode = true }
            if phase == .live { selectedRoomID = nil }
        }
        .onChange(of: selectedRoom?.id) { _, id in
            if id == nil && session.phase == .idle { selectedRoomID = nil; code = "" }
        }
        .task { await browser.refreshManualRooms() }
    }

    private func live(_ room: Room) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.green)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(room.name).font(.title3.bold())
                    Text(session.mode.sharesScreen ? "Sharing your screen or window" : "Connected · Screen private")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if session.mode.usesRoomDevices {
                Label("Room camera and microphone active", systemImage: "video.fill")
                    .font(.callout)
            }
            Button(role: .destructive) {
                Task { await session.stop() }
            } label: {
                Text(session.mode.sharesScreen ? "Stop sharing" : "Disconnect").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    private var roomList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Choose a room").font(.title3.bold())
            if allRooms.isEmpty {
                HStack(spacing: 8) {
                    if browser.problem == nil && !showNetworkHint { ProgressView().controlSize(.small) }
                    Text(browser.problem ?? (showNetworkHint ? "No rooms found. Check that your Mac is on the same network as the room, or add it by hostname." : "Looking for rooms on this network…"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                .task {
                    showNetworkHint = false
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { showNetworkHint = true }
                }
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(allRooms) { room in roomRow(room) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Add by hostname", isExpanded: $addingHost) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("room.local", text: $hostname)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addHost)
                        Button("Add", action: addHost)
                            .disabled(hostname.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let hostProblem {
                        Text(hostProblem)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
            }
            .font(.callout)
        }
    }

    private func roomRow(_ room: Room) -> some View {
        Button {
            selectedRoomID = room.id
            code = ""
            session.message = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "tv")
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(room.name)
                    if case .manual(let url) = room.address, let host = url.host() {
                        Text(url.port == RoomAddress.defaultPort ? host : "\(host):\(url.port ?? RoomAddress.defaultPort)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if room.busy {
                    Text("In use")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(room.busy ? "\(room.name), in use" : room.name)
        .disabled(room.busy || session.phase == .picking || session.phase == .connecting)
        .contextMenu {
            if case .manual = room.address {
                Button("Remove") { browser.removeManualRoom(room) }
            }
        }
    }

    private func pairing(_ room: Room) -> some View {
        let busy = session.phase == .picking || session.phase == .connecting
        let retry = session.phase == .needsCode && session.room?.id == room.id && session.mode == mode
        return VStack(alignment: .leading, spacing: 10) {
            Text(room.name).font(.title3.bold())
            Text(room.busy ? "This room is in use." : "Enter the six digits on the room display.")
                .foregroundStyle(.secondary)
            TextField("Room code", text: $code, prompt: Text("000 000"))
                .font(.system(size: 22, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
                .focused($enteringCode)
                .onAppear { enteringCode = true }
                .onChange(of: code) { _, newValue in
                    let digits = String(newValue.filter { $0.isASCII && $0.isNumber }.prefix(6))
                    if digits != newValue { code = digits }
                }
                .disabled(busy)
            Picker("Mode", selection: $mode) {
                ForEach(SessionMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(busy)
            Text(mode.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    Task { await session.connect(room: room, code: code, mode: mode) }
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        Text(buttonTitle(retry: retry))
                    }
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(code.count != 6 || busy || room.busy)
            }
        }
    }

    private func buttonTitle(retry: Bool) -> String {
        switch session.phase {
        case .picking: "Choose a screen or window…"
        case .connecting: "Connecting…"
        default: retry ? "Try again" : mode.sharesScreen ? "Choose what to share…" : "Connect"
        }
    }

    private func addHost() {
        let input = hostname
        hostProblem = nil
        Task {
            do {
                try await browser.addManualRoom(input)
                hostname = ""
                addingHost = false
            } catch {
                hostProblem = error.localizedDescription
            }
        }
    }
}
