import Foundation

enum APIError: LocalizedError {
    case noServer
    case noGrafana
    case badURL
    case unreachable
    case http(Int)
    case grafanaRefused(Int)

    var errorDescription: String? {
        switch self {
        case .noServer: return String(localized: "No server yet. Add your TeslaMate API address under Settings.")
        case .noGrafana: return String(localized: "No Grafana address yet. Add it under Settings to see this.")
        case .badURL: return String(localized: "Invalid server URL. Check the settings.")
        case .unreachable: return String(localized: "The server can't be reached from here. Connect to its network or your VPN, then try again.")
        case .http(let code): return String(localized: "The server returned an error (HTTP \(code)).")
        case .grafanaRefused(let code):
            return String(localized: "Grafana refused access (HTTP \(code)). Turn on anonymous access with GF_AUTH_ANONYMOUS_ENABLED=true.")
        }
    }
}

// TeslaMate API, Grafana, Tessie, Superchargers and the reachability probe. Every
// request carries the timeout chosen in Settings, so the session keeps a generous
// ceiling that matches the largest choice there.
enum Net {
    static let serverSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = TimeInterval(Pref.requestTimeoutChoices.max() ?? 600)
        return URLSession(configuration: config)
    }()

    // stored in Settings; 60 seconds until the user changes it
    static var timeout: TimeInterval {
        let seconds = UserDefaults.standard.integer(forKey: Pref.requestTimeout.key)
        return TimeInterval(seconds > 0 ? seconds : Pref.requestTimeout.value)
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        return request
    }
}

// answers that several screens ask for in the same session: one cached copy per
// key, with parallel lookups coalesced onto the first request. the TTL bounds how
// long a slow or emulated server's answer can be reused before asking again.
actor ResponseCache {
    static let shared = ResponseCache()
    private struct Box: @unchecked Sendable {
        let value: Any
    }
    private struct Entry {
        let value: Any
        let expires: Date
    }

    private var cached: [String: Entry] = [:]
    private var running: [String: Task<Box, Error>] = [:]

    func value<T>(for key: String, ttl: TimeInterval = 120,
                  fetch: @escaping @Sendable () async throws -> T) async throws -> T {
        if let entry = cached[key], entry.expires > Date(), let value = entry.value as? T {
            return value
        }
        if let task = running[key] {
            let box = try await task.value
            if let value = box.value as? T { return value }
        }
        let task = Task<Box, Error> { Box(value: try await fetch()) }
        running[key] = task
        do {
            let box = try await task.value
            guard let value = box.value as? T else { throw CancellationError() }
            cached[key] = Entry(value: value, expires: Date().addingTimeInterval(ttl))
            running[key] = nil
            return value
        } catch {
            running[key] = nil
            throw error
        }
    }

    func invalidate() {
        cached = [:]
    }
}

// away from the network the server lives on, every request waits out its timeout
// on its own. one quick look per server answers for all of them, until the app
// leaves the foreground or someone asks again
@MainActor
final class ServerCheck {
    static let shared = ServerCheck()
    private var answers: [String: Task<Bool, Never>] = [:]

    func reachable(_ root: String) async -> Bool {
        if let answer = answers[root] { return await answer.value }
        let answer = Task { await Self.ping(root) }
        answers[root] = answer
        let ok = await answer.value
        // a failed probe is often just a slow server; let the next request try again
        if !ok { answers[root] = nil }
        return ok
    }

    func forget() {
        answers = [:]
    }

    // any answer at all means the server is there - Grafana has no /api/ping and says 404
    private nonisolated static func ping(_ root: String) async -> Bool {
        guard let url = URL(string: root + "/api/ping") else { return true }
        let request = Net.request(url)
        do {
            _ = try await Net.serverSession.data(for: request)
            return true
        } catch {
            return false
        }
    }
}

struct APIClient {
    let baseURL: String
    var demo: Bool = Demo.isActive

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func get<T: Decodable>(_ path: String) async throws -> T {
        if demo {
            return try Self.decoder.decode(Envelope<T>.self, from: Demo.payload(for: path)).data
        }
        let root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        if root.isEmpty { throw APIError.noServer }
        guard let url = URL(string: root + path) else { throw APIError.badURL }
        guard await ServerCheck.shared.reachable(root) else { throw APIError.unreachable }
        let (data, response) = try await Net.serverSession.data(for: Net.request(url))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        return try Self.decoder.decode(Envelope<T>.self, from: data).data
    }

    func cars() async throws -> [Car] {
        let payload: CarsPayload = try await get("/api/v1/cars")
        return payload.cars
    }

    func status(carID: Int) async throws -> CarStatus {
        let payload: StatusPayload = try await get("/api/v1/cars/\(carID)/status")
        return payload.status.metric(payload.units)
    }

    func updates(carID: Int) async throws -> [SoftwareUpdate] {
        let payload: UpdatesPayload = try await get("/api/v1/cars/\(carID)/updates")
        return payload.updates
    }

    // everything since a date, or everything there is when no date is given
    func drives(carID: Int, since: Date? = nil) async throws -> [Drive] {
        let key = cacheKey("drives", carID: carID, since: since)
        return try await ResponseCache.shared.value(for: key) {
            try await self.pages(since: since, start: \.startDate) { page in
                let payload: DrivesPayload = try await self.get("/api/v1/cars/\(carID)/drives?show=\(APIClient.pageSize)&page=\(page)" + APIClient.bound(since))
                return payload.drives.map { $0.metric(payload.units) }
            }
        }
    }

    // Stats, a country's timeline and an all-time timeline ask for the same history;
    // the cache keeps one copy per server, car and lower bound so they share it
    private func cacheKey(_ kind: String, carID: Int, since: Date?) -> String {
        let bound = since.map { String(Int($0.timeIntervalSince1970)) } ?? "all"
        return "\(baseURL)|\(carID)|\(demo)|\(kind)|\(bound)"
    }

    private static let pageSize = 500

    // teslamateapi serves newest first. from v1.24 it also bounds the list with
    // startDate; older servers ignore the parameter and send the same pages as ever,
    // so the bound is applied here too and paging stops where a page reaches past it.
    // drives can fail on old rows holding nulls (scan error) — broken pages are skipped,
    // but a server that stops answering is not a run of broken pages
    private func pages<T>(since: Date?, start: KeyPath<T, Date>,
                          fetch: (Int) async throws -> [T]) async throws -> [T] {
        var all: [T] = []
        var lastError: Error?
        var failures = 0
        var page = 1
        while page <= 40 {
            do {
                let batch = try await fetch(page)
                all += batch
                failures = 0
                if batch.count < Self.pageSize { break }
                if let since, let oldest = batch.last?[keyPath: start], oldest < since { break }
            } catch {
                lastError = error
                failures += 1
                // a slow host drops pages to timeouts and resets; those are worth
                // another try, while a cancelled or otherwise failed URL stops the run
                let transient: Bool
                if let urlError = error as? URLError {
                    transient = [URLError.Code.timedOut, .cannotConnectToHost,
                                 .networkConnectionLost, .notConnectedToInternet].contains(urlError.code)
                } else {
                    transient = false
                }
                if failures >= 3 || (error is URLError && !transient) { break }
            }
            page += 1
        }
        if all.isEmpty, let lastError { throw lastError }
        guard let since else { return all }
        return all.filter { $0[keyPath: start] >= since }
    }

    private static func bound(_ since: Date?) -> String {
        guard let since else { return "" }
        return "&startDate=" + since.formatted(.iso8601)
    }

    func drive(carID: Int, driveID: Int) async throws -> Drive {
        let payload: DrivePayload = try await get("/api/v1/cars/\(carID)/drives/\(driveID)")
        return payload.drive.metric(payload.units)
    }

    // plug-ins that never delivered anything have nothing to show and inflate the
    // charge count. TeslaMate's own dashboards drop them the same way
    func charges(carID: Int, since: Date? = nil) async throws -> [Charge] {
        let key = cacheKey("charges", carID: carID, since: since)
        return try await ResponseCache.shared.value(for: key) {
            let all: [Charge] = try await self.pages(since: since, start: \.startDate) { page in
                let payload: ChargesPayload = try await self.get("/api/v1/cars/\(carID)/charges?show=\(APIClient.pageSize)&page=\(page)" + APIClient.bound(since))
                return payload.charges.map { $0.metric(payload.units) }
            }
            return all.filter { ($0.chargeEnergyAdded ?? 0) > 0 }
        }
    }

    func charge(carID: Int, chargeID: Int) async throws -> Charge {
        let payload: ChargePayload = try await get("/api/v1/cars/\(carID)/charges/\(chargeID)")
        return payload.charge.metric(payload.units)
    }
}
