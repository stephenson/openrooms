import AppKit
import CryptoKit
import Security

private final class RoomTrust: NSObject, URLSessionTaskDelegate {
    let endpoint: URL
    let interactive: Bool

    init(endpoint: URL, interactive: Bool) {
        self.endpoint = endpoint
        self.interactive = interactive
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == endpoint.host()?.lowercased(), space.port == endpoint.port,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first
        else { return (.cancelAuthenticationChallenge, nil) }
        let key = "roomCertificate:\(space.host.lowercased()):\(space.port)"
        let digest = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        let saved = UserDefaults.standard.data(forKey: key)
        if SecTrustEvaluateWithError(trust, nil), saved == nil {
            return (.performDefaultHandling, nil)
        }
        guard chain.count == 1, SecCertificateCopyNormalizedIssuerSequence(leaf) == SecCertificateCopyNormalizedSubjectSequence(leaf),
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        if saved != digest {
            guard interactive, task.originalRequest?.url?.path == "/status",
                  await Self.confirm(digest, changed: saved != nil) else { return (.cancelAuthenticationChallenge, nil) }
            UserDefaults.standard.set(digest, forKey: key)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    @MainActor static func confirm(_ digest: Data, changed: Bool) -> Bool {
        let groups = stride(from: 0, to: 10, by: 2).map { String(format: "%02X%02X", digest[$0], digest[$0 + 1]) }
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: changed ? "exclamationmark.shield" : "checkmark.shield", accessibilityDescription: nil)
        alert.messageText = changed ? "The room ID has changed" : "Check the room ID"
        alert.informativeText = "Compare all five groups with the room ID below the six digits on the TV. Cancel if any group differs or the ID is missing."
        let label = NSTextField(labelWithString: groups.joined(separator: " "))
        label.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        label.sizeToFit()
        alert.accessoryView = label
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "IDs match")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct RoomStatus: Decodable {
    let name: String
    let busy: Bool
    let share4K: Bool?
    let hevc: Bool?
}

struct RoomSession: Decodable {
    let token: String
    let sdp: String
}

enum RoomClientError: LocalizedError, Equatable {
    case wrongCode
    case busy
    case rateLimited
    case sessionEnded
    case unexpectedStatus(Int)

    var errorDescription: String? {
        switch self {
        case .wrongCode: "That code is not right. Check the code on the room screen."
        case .busy: "Someone else is sharing in this room."
        case .rateLimited: "Too many attempts. Wait a minute and try again."
        case .sessionEnded: "The room ended the session."
        case .unexpectedStatus(let status): "The room answered with an unexpected status (\(status))."
        }
    }
}

final class RoomClient: Sendable {
    let baseURL: URL
    private let session: URLSession

    init(baseURL: URL, interactive: Bool = false) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: RoomTrust(endpoint: baseURL, interactive: interactive), delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func status() async throws -> RoomStatus {
        let (data, response) = try await session.data(from: baseURL.appending(path: "status"))
        try check(response, expected: 200)
        return try JSONDecoder().decode(RoomStatus.self, from: data)
    }

    func startSession(code: String, conference: Bool, offer: String) async throws -> RoomSession {
        struct Body: Encodable {
            let code: String
            let conference: Bool
            let sdp: String
        }
        var request = URLRequest(url: baseURL.appending(path: "session"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(code: code, conference: conference, sdp: offer))
        let (data, response) = try await session.data(for: request)
        try check(response, expected: 200)
        return try JSONDecoder().decode(RoomSession.self, from: data)
    }

    func heartbeat(token: String) async throws -> Int32? {
        var request = authorized("heartbeat", token: token)
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        let (_, response) = try await session.data(for: request)
        try check(response, expected: 204)
        return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Room-Video-Level").flatMap(Int32.init)
    }

    func endSession(token: String) async {
        var request = authorized("session", token: token)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 3
        _ = try? await session.data(for: request)
    }

    private func authorized(_ path: String, token: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func check(_ response: URLResponse, expected: Int) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case expected: return
        case 403: throw expected == 200 ? RoomClientError.wrongCode : RoomClientError.sessionEnded
        case 409: throw RoomClientError.busy
        case 429: throw RoomClientError.rateLimited
        default: throw RoomClientError.unexpectedStatus(status)
        }
    }
}
