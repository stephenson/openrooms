import Foundation
import Network

struct Room: Identifiable, Hashable {
    enum Address: Hashable {
        case bonjour(name: String, domain: String)
        case manual(URL)
    }

    let name: String
    let busy: Bool
    let address: Address

    var id: String {
        switch address {
        case .bonjour(let name, let domain): "bonjour:\(name).\(domain)"
        case .manual(let url): "manual:\(url.absoluteString)"
        }
    }
}

@MainActor
final class RoomBrowser: ObservableObject {
    static let serviceType = "_phonerooms._tcp"

    private static let manualRoomsKey = "manualRooms"

    @Published private(set) var rooms: [Room] = []
    @Published private(set) var manualRooms: [Room] = []
    @Published private(set) var problem: String?
    private var browser: NWBrowser?

    init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.manualRoomsKey) as? [String: String] ?? [:]
        manualRooms = saved.compactMap { url, name in
            URL(string: url).map { Room(name: name, busy: false, address: .manual($0)) }
        }
        sortManualRooms()
    }

    func addManualRoom(_ input: String) async throws {
        let url = try RoomAddress.manualURL(from: input)
        let status = try await RoomClient(baseURL: url, interactive: true).status()
        manualRooms.removeAll { $0.address == .manual(url) }
        manualRooms.append(Room(name: status.name, busy: status.busy, address: .manual(url)))
        sortManualRooms()
        saveManualRooms()
    }

    func removeManualRoom(_ room: Room) {
        manualRooms.removeAll { $0 == room }
        saveManualRooms()
    }

    func refreshManualRooms() async {
        for room in manualRooms {
            guard case .manual(let url) = room.address,
                  let status = try? await RoomClient(baseURL: url).status(),
                  let index = manualRooms.firstIndex(where: { $0.address == room.address })
            else { continue }
            manualRooms[index] = Room(name: status.name, busy: status.busy, address: room.address)
        }
    }

    private func sortManualRooms() {
        manualRooms.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func saveManualRooms() {
        var saved: [String: String] = [:]
        for room in manualRooms {
            if case .manual(let url) = room.address {
                saved[url.absoluteString] = room.name
            }
        }
        UserDefaults.standard.set(saved, forKey: Self.manualRoomsKey)
    }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."),
            using: NWParameters()
        )
        browser.browseResultsChangedHandler = { results, _ in
            let rooms = Self.rooms(from: results)
            Task { @MainActor in self.rooms = rooms }
        }
        browser.stateUpdateHandler = { state in
            let problem: String? = switch state {
            case .failed(let error), .waiting(let error): "Room discovery is unavailable: \(error.localizedDescription)"
            default: nil
            }
            Task { @MainActor in self.problem = problem }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    nonisolated private static func rooms(from results: Set<NWBrowser.Result>) -> [Room] {
        var rooms: [String: Room] = [:]
        for result in results {
            guard case .service(let name, _, let domain, _) = result.endpoint else { continue }
            var busy = false
            if case .bonjour(let record) = result.metadata {
                busy = record["busy"] == "1"
            }
            let room = Room(name: name, busy: busy, address: .bonjour(name: name, domain: domain))
            rooms[room.id] = Room(name: name, busy: busy || rooms[room.id]?.busy == true, address: room.address)
        }
        return rooms.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

enum RoomAddressError: LocalizedError {
    case unresolved
    case notLocal(String)
    case invalidHost

    var errorDescription: String? {
        switch self {
        case .unresolved: "The room could not be found on the network"
        case .notLocal(let host): "The room advertised \(host), which is not a .local host"
        case .invalidHost: "Enter a hostname such as room-1.office.example"
        }
    }
}

enum RoomAddress {
    static let defaultPort = 8443

    @MainActor
    static func baseURL(for room: Room) async throws -> URL {
        switch room.address {
        case .manual(let url):
            return url
        case .bonjour(let name, let domain):
            let (host, port) = try await ServiceResolver.resolve(name: name, type: RoomBrowser.serviceType, domain: domain)
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            guard trimmed.lowercased().hasSuffix(".local"), let url = url(host: trimmed, port: port) else {
                throw RoomAddressError.notLocal(host)
            }
            return url
        }
    }

    static func manualURL(from input: String) throws -> URL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"),
              let parsed = URLComponents(string: "https://\(trimmed)"),
              let host = parsed.host, !host.isEmpty,
              let url = url(host: host, port: parsed.port ?? defaultPort)
        else { throw RoomAddressError.invalidHost }
        return url
    }

    private static func url(host: String, port: Int) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        return components.url
    }
}

@MainActor
private final class ServiceResolver: NSObject, NetServiceDelegate {
    private let service: NetService
    private var continuation: CheckedContinuation<(String, Int), Error>?
    private static var active: Set<ServiceResolver> = []

    private init(service: NetService) {
        self.service = service
    }

    static func resolve(name: String, type: String, domain: String) async throws -> (String, Int) {
        let resolver = ServiceResolver(service: NetService(domain: domain, type: type, name: name))
        active.insert(resolver)
        defer { active.remove(resolver) }
        return try await withCheckedThrowingContinuation { continuation in
            resolver.continuation = continuation
            resolver.service.delegate = resolver
            resolver.service.schedule(in: .main, forMode: .common)
            resolver.service.resolve(withTimeout: 5)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard let host = sender.hostName, sender.port > 0 else { return }
            finish(.success((host, sender.port)))
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { finish(.failure(RoomAddressError.unresolved)) }
    }

    nonisolated func netServiceDidStop(_ sender: NetService) {
        MainActor.assumeIsolated { finish(.failure(RoomAddressError.unresolved)) }
    }

    private func finish(_ result: Result<(String, Int), Error>) {
        guard let continuation else { return }
        self.continuation = nil
        service.stop()
        continuation.resume(with: result)
    }
}
