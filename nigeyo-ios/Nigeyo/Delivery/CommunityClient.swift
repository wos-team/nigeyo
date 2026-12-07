import Foundation
import Observation
import UIKit

/// Family / SOS / report API (aws/community.mjs). Authenticated with the same per-device installation
/// credential as regional alerts: one device = one person, no accounts.
@MainActor
enum CommunityClient {
    enum Failure: Error, Equatable {
        case notConfigured, unauthorized, notFound(String?), conflict(String?), invalid, server, offline
    }

    /// DEBUG builds can point at `npm run community:dev` with `-NigeyoCommunityURL http://localhost:8787`.
    static var baseURL: URL? {
        #if DEBUG
        if let text = UserDefaults.standard.string(forKey: "NigeyoCommunityURL"), let url = URL(string: text) { return url }
        #endif
        return LiveNotificationRegistration.endpoint?.deletingLastPathComponent().deletingLastPathComponent()
    }

    static func request(_ method: String, _ path: String, json: Encodable? = nil,
                        query: [URLQueryItem] = [], accept expected: Set<Int> = [200, 204]) async throws -> Data {
        guard let base = baseURL else { throw Failure.notConfigured }
        let credentialEndpoint = base.appending(path: "v2/family")
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        let body = try json.map { try JSONEncoder().encode($0) }
        for attempt in 0..<2 {
            let credential: String
            do { credential = try await LiveNotificationRegistration.installationCredential(at: credentialEndpoint, renew: attempt > 0) }
            catch { throw (error as? URLError) != nil ? Failure.offline : Failure.server }
            var request = URLRequest(url: components.url!, timeoutInterval: 20)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            request.httpBody = body
            let data: Data, response: URLResponse
            do { (data, response) = try await URLSession.shared.data(for: request) }
            catch { throw Failure.offline }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if expected.contains(status) { return data }
            let code = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            switch status {
            case 403 where attempt == 0: continue // credential unknown to this server: enroll again once
            case 403: throw Failure.unauthorized
            case 404: throw Failure.notFound(code)
            case 409: throw Failure.conflict(code)
            case 400: throw Failure.invalid
            default: throw Failure.server
            }
        }
        throw Failure.unauthorized
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw Failure.server }
    }

    static func messageKey(_ error: Error) -> String {
        switch error as? Failure {
        case .notConfigured: "community.error.notConfigured"
        case .offline: "community.error.offline"
        case .notFound("unknown_code"): "family.error.unknownCode"
        case .conflict("already_member"): "family.error.alreadyMember"
        case .conflict("group_full"): "family.error.groupFull"
        case .conflict("too_many_groups"): "family.error.tooManyGroups"
        case .invalid: "community.error.invalid"
        default: "community.error.server"
        }
    }
}

// MARK: - Wire models (epoch milliseconds)

struct Coordinate: Codable, Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var accuracy: Double?
    var at: Double?
}

struct FamilySnapshot: Decodable, Equatable {
    struct Stamp: Decodable, Equatable { var value: String; var at: Double }
    struct Battery: Codable, Equatable { var level: Double; var charging: Bool; var at: Double? }
    struct Me: Decodable, Equatable {
        var ref: String, code: String, name: String
        var status: Stamp?
        var shareLocation: Bool
        var location: Coordinate?
        var battery: Battery?
    }
    struct Member: Decodable, Equatable, Identifiable {
        var ref: String, name: String
        var status: Stamp?
        var battery: Battery?
        var updatedAt: Double
        var isMe: Bool
        var location: Coordinate?
        var id: String { ref }
    }
    struct Meeting: Codable, Equatable { var name: String; var latitude: Double; var longitude: Double }
    struct Pending: Decodable, Equatable, Identifiable { var ref: String; var name: String; var id: String { ref } }
    struct Group: Decodable, Equatable, Identifiable {
        var id: String, name: String
        var meeting: Meeting?
        var members: [Member]
        var pending: [Pending]
    }
    struct Invite: Decodable, Equatable, Identifiable {
        var group: String, groupName: String, fromName: String, at: Double
        var id: String { group }
    }
    struct Alert: Decodable, Equatable, Identifiable {
        var id: String, fromRef: String, name: String
        var needs: [String], note: String
        var location: Coordinate?
        var status: String, createdAt: Double, seen: Bool
        func displayName(_ t: Strings) -> String { name.isEmpty ? t["family.unnamed"] : name }
    }
    struct Step: Decodable, Equatable { var status: String; var at: Double }
    struct MySOS: Decodable, Equatable {
        var id: String, needs: [String], note: String, status: String
        var history: [Step]
        var seenCount: Int, recipients: Int, createdAt: Double
    }

    var me: Me
    var invites: [Invite]
    var groups: [Group]
    var alerts: [Alert]
    var mySos: MySOS?
}

struct DamageReport: Decodable, Equatable, Identifiable {
    var id: String, type: String
    var intensity: String?
    var latitude: Double, longitude: Double
    var note: String, hasPhoto: Bool, status: String
    var confirmations: Int, createdAt: Double
    var mine: Bool, confirmedByMe: Bool, flaggedByMe: Bool
}

extension Date {
    init(epochMilliseconds ms: Double) { self.init(timeIntervalSince1970: ms / 1000) }
}

extension Strings {
    /// "3 min ago" style relative time in the app language.
    func ago(_ ms: Double) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = locale
        f.unitsStyle = .short
        f.dateTimeStyle = .named
        // Server clocks can be slightly ahead; never say "in 2 sec".
        let now = Date()
        return f.localizedString(for: min(Date(epochMilliseconds: ms), now), relativeTo: now)
    }
}

// MARK: - Model

@MainActor
@Observable
final class CommunityModel {
    private(set) var snapshot: FamilySnapshot?
    private(set) var reports: [DamageReport] = []
    var errorKey: String?
    var busy = false

    var isConfigured: Bool { CommunityClient.baseURL != nil }

    private var used: Bool {
        get { UserDefaults.standard.bool(forKey: "nigeyo.familyUsed") }
        set { UserDefaults.standard.set(newValue, forKey: "nigeyo.familyUsed") }
    }

    /// Home calls this: only devices that opened Family before talk to the server on their own.
    func refreshIfConfigured() async {
        guard isConfigured, used else { return }
        try? await refresh()
    }

    func refresh() async throws {
        used = true
        let data = try await CommunityClient.request("GET", "v2/family")
        snapshot = try CommunityClient.decode(FamilySnapshot.self, data)
    }

    /// Runs `body`, keeps the returned snapshot, and turns errors into a message key for the screen.
    @discardableResult
    func perform(_ body: () async throws -> Data) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            snapshot = try CommunityClient.decode(FamilySnapshot.self, try await body())
            errorKey = nil
            return true
        } catch {
            errorKey = CommunityClient.messageKey(error)
            return false
        }
    }

    /// Sends battery always and location only when sharing is on. Called while Family/SOS are on screen.
    func pushPresence(location: LocationService) async {
        guard let me = snapshot?.me else { return }
        struct Presence: Encodable { var battery: FamilySnapshot.Battery?; var location: Coordinate? }
        var presence = Presence(battery: Self.battery())
        if me.shareLocation, let fix = try? await location.currentLocation() {
            presence.location = Coordinate(latitude: fix.latitude, longitude: fix.longitude, accuracy: fix.horizontalAccuracy)
        }
        guard presence.battery != nil || presence.location != nil else { return }
        await perform { try await CommunityClient.request("PUT", "v2/family/me", json: presence) }
    }

    static func battery() -> FamilySnapshot.Battery? {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil } // simulator / unknown
        return .init(level: Double(level), charging: [.charging, .full].contains(UIDevice.current.batteryState))
    }

    @discardableResult
    func update(_ fields: [String: AnyEncodable]) async -> Bool {
        await perform { try await CommunityClient.request("PUT", "v2/family/me", json: fields) }
    }

    @discardableResult
    func post(_ path: String, _ body: [String: AnyEncodable] = [:]) async -> Bool {
        await perform { try await CommunityClient.request("POST", path, json: body) }
    }

    @discardableResult
    func put(_ path: String, _ body: [String: AnyEncodable]) async -> Bool {
        await perform { try await CommunityClient.request("PUT", path, json: body) }
    }

    // MARK: Reports

    func loadReports(near c: Coordinate) async {
        do {
            let data = try await CommunityClient.request("GET", "v2/reports", query: [
                URLQueryItem(name: "lat", value: String(c.latitude)), URLQueryItem(name: "lon", value: String(c.longitude)),
            ])
            struct Page: Decodable { var reports: [DamageReport] }
            reports = try CommunityClient.decode(Page.self, data).reports
            errorKey = nil
        } catch {
            errorKey = CommunityClient.messageKey(error)
        }
    }

    func reportAction(_ report: DamageReport, _ action: String) async {
        do {
            let updated = try CommunityClient.decode(DamageReport.self, try await CommunityClient.request("POST", "v2/reports/\(report.id)/\(action)"))
            if let i = reports.firstIndex(where: { $0.id == report.id }) { reports[i] = updated }
        } catch {
            errorKey = CommunityClient.messageKey(error)
        }
    }

    func submitReport(_ fields: [String: AnyEncodable]) async -> DamageReport? {
        busy = true
        defer { busy = false }
        do {
            let report = try CommunityClient.decode(DamageReport.self, try await CommunityClient.request("POST", "v2/reports", json: fields))
            reports.insert(report, at: 0)
            errorKey = nil
            return report
        } catch {
            errorKey = CommunityClient.messageKey(error)
            return nil
        }
    }

    func photo(for report: DamageReport) async -> UIImage? {
        guard report.hasPhoto, let data = try? await CommunityClient.request("GET", "v2/reports/\(report.id)/photo") else { return nil }
        return UIImage(data: data)
    }
}

/// Lets screens send small heterogeneous JSON bodies without a struct per call.
struct AnyEncodable: Encodable {
    private let encodeValue: (Encoder) throws -> Void
    init(_ value: some Encodable) { encodeValue = value.encode }
    private init(encodeNil: Void) { encodeValue = { var c = $0.singleValueContainer(); try c.encodeNil() } }
    func encode(to encoder: Encoder) throws { try encodeValue(encoder) }
    static var null: AnyEncodable { AnyEncodable(encodeNil: ()) }
}
