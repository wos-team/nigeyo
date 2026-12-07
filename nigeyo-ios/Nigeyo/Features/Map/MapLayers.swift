import CoreLocation
import ImageIO
import MapKit

/// Hazards the map can show. Each maps to GSI hazard-portal raster layers and to the site designation filter.
enum MapHazard: String, CaseIterable, Identifiable {
    case flood, tsunami, landslide, stormSurge, earthquake
    var id: String { rawValue }

    /// GSI layer ids under https://disaportaldata.gsi.go.jp/raster/ (none for earthquake).
    var sources: [String] {
        switch self {
        case .flood: ["01_flood_l2_shinsuishin_data"]
        case .tsunami: ["04_tsunami_newlegend_data"]
        case .landslide: ["05_dosekiryukeikaikuiki", "05_kyukeishakeikaikuiki", "05_jisuberikeikaikuiki"]
        case .stormSurge: ["03_hightide_l2_shinsuishin_data"]
        case .earthquake: []
        }
    }

    var siteKind: EvacuationSite.HazardKind {
        switch self {
        case .flood: .flood
        case .tsunami: .tsunami
        case .landslide: .landslide
        case .stormSurge: .stormSurge
        case .earthquake: .earthquake
        }
    }

    var symbol: String {
        switch self {
        case .flood: "drop.fill"
        case .tsunami: "water.waves"
        case .landslide: "mountain.2.fill"
        case .stormSurge: "wind"
        case .earthquake: "waveform.path.ecg"
        }
    }
    var labelKey: String { "map.hazard.\(rawValue)" }
}

/// GSI raster tile sources. `base` is the pale GSI base map used when Apple's map cannot load (offline).
enum TileSource {
    static let base = "pale"
    static func url(_ source: String, _ z: Int, _ x: Int, _ y: Int) -> URL {
        source == base
            ? URL(string: "https://cyberjapandata.gsi.go.jp/xyz/pale/\(z)/\(x)/\(y).png")!
            : URL(string: "https://disaportaldata.gsi.go.jp/raster/\(source)/\(z)/\(x)/\(y).png")!
    }
    static func maxZoom(_ source: String) -> Int { source == base ? 18 : 17 }
}

/// Disk tile cache in Application Support (kept for offline use, excluded from backup).
/// An empty file records "GSI has no tile here" (404), which for hazard layers means no hazard.
enum TileStore {
    static let root: URL = {
        var url = URL.applicationSupportDirectory.appending(path: "tiles", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    static func file(_ source: String, _ z: Int, _ x: Int, _ y: Int) -> URL {
        root.appending(path: "\(source)/\(z)/\(x)/\(y).png")
    }

    /// Cached bytes (empty = known empty tile), else fetched and cached. nil = unavailable (offline, server error).
    static func data(_ source: String, _ z: Int, _ x: Int, _ y: Int) async -> Data? {
        let file = file(source, z, x, y)
        if let cached = try? Data(contentsOf: file) { return cached }
        guard let (data, response) = try? await URLSession.shared.data(from: TileSource.url(source, z, x, y)),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        let body: Data
        switch status {
        case 200: body = data
        case 404: body = Data()
        default: return nil
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? body.write(to: file, options: .atomic)
        return body
    }

    static func sizeOnDisk() -> Int64 {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
}

/// Web-Mercator tile math.
enum TileMath {
    struct Point { var x: Int; var y: Int; var px: Int; var py: Int }

    static func point(_ c: CLLocationCoordinate2D, z: Int) -> Point {
        let n = Double(1 << z)
        let xf = (c.longitude + 180) / 360 * n
        let lat = c.latitude * .pi / 180
        let yf = (1 - asinh(tan(lat)) / .pi) / 2 * n
        let x = Int(xf.rounded(.down)), y = Int(yf.rounded(.down))
        return Point(x: x, y: y, px: min(255, Int((xf - Double(x)) * 256)), py: min(255, Int((yf - Double(y)) * 256)))
    }

    /// Tiles covering a square of `radius` metres around `center` for each zoom level.
    static func tiles(around center: CLLocationCoordinate2D, radius: Double, zooms: ClosedRange<Int>) -> [(z: Int, x: Int, y: Int)] {
        let dLat = radius / 111_000
        let dLon = radius / max(1, 111_000 * cos(center.latitude * .pi / 180))
        var result: [(z: Int, x: Int, y: Int)] = []
        for z in zooms {
            let a = point(.init(latitude: center.latitude + dLat, longitude: center.longitude - dLon), z: z)
            let b = point(.init(latitude: center.latitude - dLat, longitude: center.longitude + dLon), z: z)
            for x in a.x...b.x { for y in a.y...b.y { result.append((z, x, y)) } }
        }
        return result
    }
}

/// MKTileOverlay that reads through `TileStore`, so every tile seen once also works offline.
final class CachedTileOverlay: MKTileOverlay {
    let source: String

    init(source: String) {
        self.source = source
        super.init(urlTemplate: nil)
        canReplaceMapContent = source == TileSource.base
        minimumZ = 2
        maximumZ = TileSource.maxZoom(source)
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        let source = source
        nonisolated(unsafe) let result = result
        Task.detached(priority: .utility) {
            switch await TileStore.data(source, path.z, path.x, path.y) {
            case .some(let d) where !d.isEmpty: result(d, nil)
            case .some: result(nil, nil)
            case .none: result(nil, URLError(.notConnectedToInternet))
            }
        }
    }
}

/// Answers "is this point inside a coloured hazard area?" by reading the alpha of GSI raster tiles at z16.
actor HazardSampler {
    static let shared = HazardSampler()
    static let zoom = 16
    private var alpha: [String: [UInt8]] = [:] // "source/z/x/y" -> 256*256 alpha, [] = empty tile

    /// true / false, or nil when a needed tile could not be loaded.
    func isHazard(_ c: CLLocationCoordinate2D, sources: [String]) async -> Bool? {
        var unknown = false
        let p = TileMath.point(c, z: Self.zoom)
        for source in sources {
            guard let tile = await tileAlpha(source, p.x, p.y) else { unknown = true; continue }
            if !tile.isEmpty, tile[p.py * 256 + p.px] > 40 { return true }
        }
        return unknown ? nil : false
    }

    /// Metres of `path` inside hazard areas, sampled every ~20 m; `complete` is false when tiles were missing.
    func exposure(_ path: [CLLocationCoordinate2D], sources: [String]) async -> (meters: Double, complete: Bool) {
        guard !sources.isEmpty, path.count > 1 else { return (0, true) }
        var meters = 0.0, complete = true
        for (a, b) in zip(path, path.dropFirst()) {
            let d = Geo.haversine(a.latitude, a.longitude, b.latitude, b.longitude)
            let steps = max(1, Int(d / 20))
            for i in 0..<steps {
                let f = (Double(i) + 0.5) / Double(steps)
                let c = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * f,
                                               longitude: a.longitude + (b.longitude - a.longitude) * f)
                switch await isHazard(c, sources: sources) {
                case true?: meters += d / Double(steps)
                case nil: complete = false
                case false?: break
                }
            }
        }
        return (meters, complete)
    }

    private func tileAlpha(_ source: String, _ x: Int, _ y: Int) async -> [UInt8]? {
        let key = "\(source)/\(Self.zoom)/\(x)/\(y)"
        if let cached = alpha[key] { return cached }
        guard let data = await TileStore.data(source, Self.zoom, x, y) else { return nil }
        let decoded = data.isEmpty ? [] : Self.decodeAlpha(data)
        alpha[key] = decoded
        return decoded
    }

    static func decodeAlpha(_ png: Data) -> [UInt8] {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        var rgba = [UInt8](repeating: 0, count: 256 * 256 * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256 * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Bitmap memory row 0 is the image's top row, matching TileMath's py.
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 256))
            return true
        }
        guard drawn else { return [] }
        return stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }
    }
}

/// A saved offline area: GSI base map + every hazard layer for z12–16 around a point.
struct OfflinePack: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Label key + site name, so the title follows the current language (name is the fallback for older packs).
    var key: String?
    var site: String?
    var latitude: Double
    var longitude: Double
    var radius: Double
    var tiles: Int
    var savedAt: Date
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    func title(_ t: Strings) -> String { key.map { t($0, ["site": site ?? ""]) } ?? name }

    static let zooms = 12...16
    static let sources = [TileSource.base] + MapHazard.allCases.flatMap(\.sources)

    static var saved: [OfflinePack] {
        get { UserDefaults.standard.data(forKey: "nigeyo.offlinePacks").flatMap { try? JSONDecoder().decode([OfflinePack].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "nigeyo.offlinePacks") }
    }

    /// Fetches every tile of the area, six at a time so GSI is not hammered. Returns (total, failed).
    static func download(center: CLLocationCoordinate2D, radius: Double,
                         progress: @MainActor @escaping (Int, Int) -> Void) async -> (total: Int, failed: Int) {
        let jobs = TileMath.tiles(around: center, radius: radius, zooms: zooms)
            .flatMap { t in sources.map { (source: $0, z: t.z, x: t.x, y: t.y) } }
        var done = 0, failed = 0
        await progress(0, jobs.count)
        for start in stride(from: 0, to: jobs.count, by: 6) {
            if Task.isCancelled { break }
            let chunk = jobs[start..<min(start + 6, jobs.count)]
            await withTaskGroup(of: Bool.self) { group in
                for job in chunk { group.addTask { await TileStore.data(job.source, job.z, job.x, job.y) != nil } }
                for await ok in group { done += 1; if !ok { failed += 1 } }
            }
            await progress(done, jobs.count)
        }
        return (jobs.count, failed)
    }
}
