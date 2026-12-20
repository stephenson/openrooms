import Foundation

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

struct RoomClient: Sendable {
    let baseURL: URL
    private let session: URLSession

    init(baseURL: URL) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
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
