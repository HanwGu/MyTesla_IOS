import Foundation

struct TrackPoint {
    let date: Date
    let lat: Double
    let lon: Double
}

// the positions table is not reachable through teslamateapi — Grafana's datasource API (anonymous viewer) fills the gap
struct GrafanaClient {
    let baseURL: String
    var demo: Bool = Demo.isActive
    private static let decoder = JSONDecoder()

    var root: String {
        baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
    }

    // the server is part of every key so a changed Grafana address never reads the
    // answers cached for another one; the prefix keeps API and Grafana keys apart
    func cacheKey(_ kind: String, carID: Int, since: Date? = nil) -> String {
        let bound = since.map { String(Int($0.timeIntervalSince1970)) } ?? "all"
        return "grafana:\(root)|\(kind)|\(carID)|\(bound)"
    }

    private func endpoint(_ path: String) throws -> URL {
        if root.isEmpty { throw APIError.noGrafana }
        guard let url = URL(string: root + path) else { throw APIError.badURL }
        return url
    }

    // the one request shape every query shares - answers arrive as columns
    private func query(_ sql: String) async throws -> (data: Data, status: Int?) {
        let url = try endpoint("/api/ds/query")
        guard await ServerCheck.shared.reachable(root) else { throw APIError.unreachable }
        let uid = try await datasourceUID()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Net.timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "queries": [["refId": "A", "datasource": ["uid": uid], "rawSql": sql, "format": "table"]],
        ])
        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Net.serverSession.data(for: request)
        } catch {
            DiagnosticsStore.shared.recordNetwork(path: url.path, started: started, status: nil,
                                                  error: error, note: "grafana query")
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode
        DiagnosticsStore.shared.recordNetwork(path: url.path, started: started, status: status,
                                              note: "grafana query")
        try Self.checkStatus(response)
        return (data, status)
    }

    // TeslaMate ships Grafana with anonymous access off, and then every request gets a 401
    private static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        if http.statusCode == 401 || http.statusCode == 403 { throw APIError.grafanaRefused(http.statusCode) }
        throw APIError.http(http.statusCode)
    }

    // takes the same path as every query, so a pass means the views will get their data
    func test() async throws {
        _ = try await scalarText("select count(*)::text from cars")
    }

    // Settings' Test connection and URL edits should not wait for the cached UID to age out
    static func invalidateDatasourceCache(for baseURL: String) async {
        let root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        await DatasourceCache.shared.invalidate(root)
    }

    // a pull to refresh should see fresh answers rather than the session's copies
    static func invalidateResponseCache() async {
        await ResponseCache.shared.invalidate()
    }

    func positions(carID: Int, condition: String, sampleSeconds: Int) async throws -> [TrackPoint] {
        // every demo period holds the same three weeks, so the condition carries nothing
        if demo { return Demo.trackPoints() }
        let sql = """
        select extract(epoch from date) as t, latitude, longitude from positions \
        where car_id = \(carID) and \(condition) \
        and mod(floor(extract(epoch from date))::bigint, \(sampleSeconds)) = 0 order by date
        """
        let (data, status) = try await query(sql)
        let decoded: DSResponse
        do {
            decoded = try Self.decoder.decode(DSResponse.self, from: data)
        } catch {
            DiagnosticsStore.shared.recordDecode(path: "/api/ds/query", error: error, status: status)
            throw error
        }
        guard let values = decoded.results["A"]?.frames.first?.data.values, values.count >= 3 else { return [] }

        let count = values.map(\.count).min() ?? 0
        var points: [TrackPoint] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            guard let t = values[0][i], let lat = values[1][i], let lon = values[2][i] else { continue }
            points.append(TrackPoint(date: Date(timeIntervalSince1970: t), lat: lat, lon: lon))
        }
        return points
    }

    // marketing_name is only in the database, not in teslamateapi
    func marketingName(carID: Int) async throws -> String? {
        if demo { return Demo.marketingName }
        return try await scalarText("select marketing_name from cars where id = \(carID)")
    }

    // column-wise text answer - callers cast to text in the SQL
    func textColumns(_ sql: String) async throws -> [[String?]] {
        let (data, status) = try await query(sql)
        let decoded: DSTextResponse
        do {
            decoded = try Self.decoder.decode(DSTextResponse.self, from: data)
        } catch {
            DiagnosticsStore.shared.recordDecode(path: "/api/ds/query", error: error, status: status)
            throw error
        }
        return decoded.results["A"]?.frames.first?.data.values ?? []
    }

    func scalarText(_ sql: String) async throws -> String? {
        let value = try await textColumns(sql).first?.first ?? nil
        return value?.isEmpty == false ? value : nil
    }

    private func datasourceUID() async throws -> String {
        let url = try endpoint("/api/datasources")
        return try await DatasourceCache.shared.uid(for: root) {
            let started = Date()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await Net.serverSession.data(for: Net.request(url))
            } catch {
                DiagnosticsStore.shared.recordNetwork(path: url.path, started: started, status: nil,
                                                      error: error, note: "grafana datasource")
                throw error
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            DiagnosticsStore.shared.recordNetwork(path: url.path, started: started, status: status,
                                                  note: "grafana datasource")
            try Self.checkStatus(response)
            let sources: [Datasource]
            do {
                sources = try JSONDecoder().decode([Datasource].self, from: data)
            } catch {
                DiagnosticsStore.shared.recordDecode(path: url.path, error: error, status: status)
                throw error
            }
            guard let uid = sources.first(where: { $0.type.contains("postgres") })?.uid else {
                DiagnosticsStore.shared.record(category: "phase", path: url.path, status: status,
                                               note: "no postgres datasource", anchor: true)
                throw APIError.http(404)
            }
            return uid
        }
    }
}

// the datasource uid is the same for every query; caching it (and coalescing the
// first lookup) avoids one extra round trip per Grafana query on a slow server
private actor DatasourceCache {
    private struct Entry {
        let uid: String
        let expires: Date
    }
    private struct Running {
        let token: Int
        let task: Task<String, Error>
    }

    static let shared = DatasourceCache()
    // datasource UIDs are stable, but a TTL bounds the stale window if Grafana is
    // reprovisioned while the app stays running
    private let ttl: TimeInterval = 300
    private var cached: [String: Entry] = [:]
    private var running: [String: Running] = [:]
    private var nextToken = 0
    private var epoch = 0

    func uid(for root: String, fetch: @escaping @Sendable () async throws -> String) async throws -> String {
        let key = root.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        if let entry = cached[key], entry.expires > Date() {
            DiagnosticsStore.shared.record(category: "cache", path: "DatasourceCache", note: "hit")
            return entry.uid
        }
        if cached[key] != nil { cached[key] = nil }
        let startEpoch = epoch
        if let entry = running[key] {
            DiagnosticsStore.shared.record(category: "cache", path: "DatasourceCache", note: "coalesced")
            return try await entry.task.value
        }
        nextToken += 1
        let token = nextToken
        let task = Task { try await fetch() }
        running[key] = Running(token: token, task: task)
        do {
            let uid = try await task.value
            if running[key]?.token == token { running[key] = nil }
            if epoch == startEpoch {
                cached[key] = Entry(uid: uid, expires: Date().addingTimeInterval(ttl))
            }
            return uid
        } catch {
            if running[key]?.token == token { running[key] = nil }
            throw error
        }
    }

    func invalidate(_ root: String) {
        let key = root.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        epoch += 1
        cached[key] = nil
        running[key] = nil
        DiagnosticsStore.shared.record(category: "cache", path: "DatasourceCache", note: "invalidate")
    }
}

private struct Datasource: Decodable {
    let uid: String
    let type: String
}

private struct DSTextResponse: Decodable {
    let results: [String: DSTextResult]
}

private struct DSTextResult: Decodable {
    let frames: [DSTextFrame]
}

private struct DSTextFrame: Decodable {
    let data: DSTextData
}

private struct DSTextData: Decodable {
    let values: [[String?]]
}

private struct DSResponse: Decodable {
    let results: [String: DSResult]
}

private struct DSResult: Decodable {
    let frames: [DSFrame]
}

private struct DSFrame: Decodable {
    let data: DSData
}

private struct DSData: Decodable {
    let values: [[Double?]]
}
