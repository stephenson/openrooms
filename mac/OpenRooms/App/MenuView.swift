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
    @AppStorage("ShareErrorReports") private var shareErrorReports = false

    private var allRooms: [Room] { browser.rooms + browser.manualRooms }
    private var selectedRoom: Room? { allRooms.first { $0.id == selectedRoomID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("OpenRooms")
                .font(.headline)
            if session.phase == .live, let room = session.room {
                live(room)
            } else {
                roomList
                if let room = selectedRoom {
                    Divider()
                    pairing(room)
                }
            }
            if let message = session.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Help improve OpenRooms by sharing error reports", isOn: $shareErrorReports)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(Diagnostics.dsn.isEmpty)
                    .onChange(of: shareErrorReports) { Diagnostics.start() }
                Text(Diagnostics.dsn.isEmpty ? "No Sentry project configured." : "Sentry receives crash and error details, never meeting audio, video or screen content.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Quit OpenRooms") {
                    Task {
                        await session.stop()
                        NSApp.terminate(nil)
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { browser.start() }
        .onChange(of: session.phase) { _, phase in
            if phase == .live { code = "" }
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
                    Text(session.mode.sharesScreen ? "Sharing to \(room.name)" : "Connected to \(room.name)")
                    Text(session.mode.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
            Text("Rooms nearby")
                .font(.caption)
                .foregroundStyle(.secondary)
            if allRooms.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(browser.problem ?? "Looking for rooms…")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            ForEach(allRooms) { room in
                roomRow(room)
            }
            DisclosureGroup("Connect by hostname", isExpanded: $addingHost) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("room-1.office.example", text: $hostname)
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
        let selected = room.id == selectedRoomID
        return Button {
            selectedRoomID = selected ? nil : room.id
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
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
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
            Text("Enter the code shown on the \(room.name) screen")
                .font(.callout)
            TextField("000000", text: $code)
                .font(.system(size: 22, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
                .onChange(of: code) { _, newValue in
                    let digits = String(newValue.filter(\.isNumber).prefix(6))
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
                if session.phase == .needsCode {
                    Button("Cancel") { Task { await session.stop() } }
                        .controlSize(.large)
                }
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
                .disabled(code.count != 6 || busy)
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
