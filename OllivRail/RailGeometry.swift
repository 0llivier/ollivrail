import Foundation
import CoreLocation

/// Real railway geometry between stations, from OpenStreetMap (Overpass API).
/// Each leg between two consecutive stops is routed on the rail network;
/// a straight line is used only when no rail path can be found.
actor RailGeometry {
    static let shared = RailGeometry()
    private var cache: [String: [CLLocationCoordinate2D]] = [:]
    private(set) var lastStatus = ""
    /// False when at least one leg fell back to a straight line (server error):
    /// the caller retries later instead of keeping the straight line forever.
    private(set) var lastRouteComplete = true
    private static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ]

    func route(through stops: [CLLocationCoordinate2D]) async -> [CLLocationCoordinate2D] {
        guard stops.count > 1 else { return stops }
        var path: [CLLocationCoordinate2D] = []
        lastRouteComplete = true
        for (a, b) in zip(stops, stops.dropFirst()) {
            let leg = await self.leg(from: a, to: b)
            path.append(contentsOf: path.isEmpty ? leg : Array(leg.dropFirst()))
        }
        return path
    }

    private func leg(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) async -> [CLLocationCoordinate2D] {
        let key = String(format: "%.4f,%.4f-%.4f,%.4f", a.latitude, a.longitude, b.latitude, b.longitude)
        if let cached = cache[key] { return cached }
        for endpoint in Self.endpoints {
            do {
                if let result = try await fetchAndRoute(a, b, endpoint: endpoint) {
                    cache[key] = result
                    return result
                }
                if lastStatus.contains("voies") { break } // the server answered: no rail path here
            } catch { lastStatus = "erreur réseau \((error as NSError).code)" }
        }
        lastRouteComplete = false
        return [a, b]
    }

    private struct Response: Decodable {
        struct Element: Decodable { let geometry: [Point]? }
        struct Point: Decodable { let lat: Double; let lon: Double }
        let elements: [Element]
    }

    private func fetchAndRoute(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, endpoint: String) async throws -> [CLLocationCoordinate2D]? {
        let margin = max(0.08, 0.25 * max(abs(a.latitude - b.latitude), abs(a.longitude - b.longitude)))
        let south = min(a.latitude, b.latitude) - margin, north = max(a.latitude, b.latitude) + margin
        let west = min(a.longitude, b.longitude) - margin, east = max(a.longitude, b.longitude) + margin
        let bbox = String(format: "%.4f,%.4f,%.4f,%.4f", south, west, north, east)
        let query = "[out:json][timeout:25];way[\"railway\"=\"rail\"][\"usage\"~\"main|branch\"](\(bbox));out geom;"
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.setValue("OllivRail/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let body = "data=" + (query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        request.httpBody = body.data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { lastStatus = "HTTP \(code)"; return nil }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let path = Self.shortestPath(ways: decoded.elements.compactMap(\.geometry), from: a, to: b)
        lastStatus = "\(decoded.elements.count) voies, \(data.count / 1024) Ko, " + (path == nil ? "pas de chemin" : "ok")
        return path
    }

    /// Dijkstra on the rail graph between the nodes nearest to both stations.
    private static func shortestPath(ways: [[Response.Point]], from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> [CLLocationCoordinate2D]? {
        func id(_ p: Response.Point) -> String { String(format: "%.6f,%.6f", p.lat, p.lon) }
        var coords: [String: CLLocationCoordinate2D] = [:]
        var edges: [String: [(String, Double)]] = [:]
        for way in ways {
            for (p, q) in zip(way, way.dropFirst()) {
                let i = id(p), j = id(q)
                let cp = CLLocationCoordinate2D(latitude: p.lat, longitude: p.lon)
                let cq = CLLocationCoordinate2D(latitude: q.lat, longitude: q.lon)
                coords[i] = cp; coords[j] = cq
                let d = CLLocation(latitude: p.lat, longitude: p.lon).distance(from: CLLocation(latitude: q.lat, longitude: q.lon))
                edges[i, default: []].append((j, d)); edges[j, default: []].append((i, d))
            }
        }
        guard !coords.isEmpty else { return nil }
        func nearest(_ c: CLLocationCoordinate2D) -> (String, Double)? {
            let target = CLLocation(latitude: c.latitude, longitude: c.longitude)
            return coords.map { ($0.key, target.distance(from: CLLocation(latitude: $0.value.latitude, longitude: $0.value.longitude))) }
                .min { $0.1 < $1.1 }
        }
        guard let start = nearest(a), let goal = nearest(b), start.1 < 2_000, goal.1 < 2_000 else { return nil }
        var dist: [String: Double] = [start.0: 0]
        var previous: [String: String] = [:]
        var visited = Set<String>()
        var frontier = MinHeap()
        frontier.push(start.0, 0)
        while let (node, d) = frontier.pop() {
            if visited.contains(node) { continue }
            visited.insert(node)
            if node == goal.0 { break }
            for (next, w) in edges[node] ?? [] where !visited.contains(next) {
                let nd = d + w
                if nd < dist[next] ?? .infinity { dist[next] = nd; previous[next] = node; frontier.push(next, nd) }
            }
        }
        guard dist[goal.0] != nil else { return nil }
        var path: [CLLocationCoordinate2D] = []
        var cursor: String? = goal.0
        while let c = cursor { path.append(coords[c]!); cursor = previous[c] }
        path.reverse()
        // Sanity check: a rail path should not be absurdly longer than the straight line.
        let straight = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        guard (dist[goal.0] ?? .infinity) < straight * 2.5 + 5_000 else { return nil }
        return [a] + path + [b]
    }
}


/// Binary min-heap keyed by distance, for Dijkstra.
private struct MinHeap {
    private var items: [(String, Double)] = []
    mutating func push(_ node: String, _ priority: Double) {
        items.append((node, priority))
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if items[parent].1 <= items[i].1 { break }
            items.swapAt(parent, i); i = parent
        }
    }
    mutating func pop() -> (String, Double)? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1)
        let top = items.removeLast()
        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var smallest = i
            if l < items.count && items[l].1 < items[smallest].1 { smallest = l }
            if r < items.count && items[r].1 < items[smallest].1 { smallest = r }
            if smallest == i { break }
            items.swapAt(i, smallest); i = smallest
        }
        return top
    }
}
