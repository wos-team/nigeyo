import MapKit
import SwiftUI

/// Safety status a person sets for their groups (aws/community.mjs STATUSES).
enum FamilyStatus: String, CaseIterable, Identifiable {
    case safe, evacuating, needHelp
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .safe: "checkmark.shield.fill"
        case .evacuating: "figure.walk"
        case .needHelp: "exclamationmark.triangle.fill"
        }
    }
    var color: Color {
        switch self {
        case .safe: .green
        case .evacuating: .orange
        case .needHelp: .danger
        }
    }
    var labelKey: String { "family.status.\(rawValue)" }
}

/// Refreshes on appear, sends battery/location, then refreshes every 15 s while the screen is shown.
struct FamilyPolling: ViewModifier {
    @Environment(AppModel.self) private var model
    var presence = true

    func body(content: Content) -> some View {
        content.task {
            let community = model.community
            do { try await community.refresh() } catch { community.errorKey = CommunityClient.messageKey(error) }
            if presence { await community.pushPresence(location: model.location) }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { break }
                try? await community.refresh()
            }
        }
    }
}

extension View {
    func familyPolling(presence: Bool = true) -> some View { modifier(FamilyPolling(presence: presence)) }
}

/// Error banner shared by the family, SOS and report screens.
struct CommunityErrorCard: View {
    var strings: Strings
    var key: String?
    var body: some View {
        if let key {
            NoteCard(title: strings["community.error.title"], message: strings[key], tint: .danger, background: .orangeSoft)
        }
    }
}

// MARK: Family home

struct FamilyView: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var newGroup = ""
    @State private var leaving: FamilySnapshot.Group?

    var body: some View {
        let t = model.strings
        let community = model.community
        Screen(navTitle: t["family.nav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["family.eyebrow"])
            ScreenTitle(t["family.title"])
            BodyText(t["family.body"])
            CommunityErrorCard(strings: t, key: community.errorKey)
            if let snap = community.snapshot {
                content(snap, t)
            } else if community.errorKey == nil {
                ProgressView().frame(maxWidth: .infinity).padding(24)
            }
        } actions: {
            Footnote(t["family.footnote"])
        }
        .familyPolling()
        .onChange(of: community.snapshot?.me.name, initial: true) { _, value in if let value, name.isEmpty { name = value } }
        .confirmationDialog(t("family.leaveConfirm", ["group": leaving?.name ?? ""]),
                            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), titleVisibility: .visible) {
            if let group = leaving {
                Button(t["family.leave"], role: .destructive) { Task { await community.post("v2/family/groups/\(group.id)/leave") } }
            }
            Button(t["common.cancel"], role: .cancel) {}
        }
    }

    @ViewBuilder private func content(_ snap: FamilySnapshot, _ t: Strings) -> some View {
        let community = model.community
        let current = snap.me.status.flatMap { FamilyStatus(rawValue: $0.value) }

        Eyebrow(t["family.myStatus"]).padding(.top, 8)
        HStack(spacing: 8) {
            ForEach(FamilyStatus.allCases) { status in
                Tile(title: t[status.labelKey], symbol: status.symbol, selected: current == status) {
                    Task { await community.update(["status": AnyEncodable(status.rawValue)]) }
                }
            }
        }
        if let stamp = snap.me.status {
            Footnote(t("family.statusSent", ["time": t.ago(stamp.at)]))
        }

        Eyebrow(t["family.me"]).padding(.top, 8)
        Card {
            Text(t["family.nameLabel"]).nFont(12, .bold).foregroundStyle(Color.muted)
            HStack(spacing: 8) {
                NTextField(placeholder: t["family.namePlaceholder"], text: $name)
                    .submitLabel(.done)
                    .onSubmit(saveName)
                if name.trimmingCharacters(in: .whitespaces) != snap.me.name {
                    Button(t["common.save"], action: saveName).nFont(15, .bold).foregroundStyle(Color.ink).frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        RowCard(icon: "location.fill", title: t["family.shareLocation"], subtitle: t["family.shareLocationBody"],
                accessory: .radio(snap.me.shareLocation), background: snap.me.shareLocation ? .greenSoft : .white) {
            Task {
                if await community.update(["shareLocation": AnyEncodable(!snap.me.shareLocation)]), !snap.me.shareLocation {
                    await community.pushPresence(location: model.location)
                }
            }
        }
        RowCard(icon: "number", title: t["family.myCode"], subtitle: t("family.myCodeBody", ["code": snap.me.code])) {
            model.homePath.append(.familyCode)
        }

        ForEach(snap.invites) { invite in
            Card(background: .orangeSoft) {
                Text(t("family.inviteTitle", ["group": invite.groupName])).nFont(17, .bold).foregroundStyle(Color.ink)
                Text(t("family.inviteBody", ["name": invite.fromName.isEmpty ? t["family.unnamed"] : invite.fromName]))
                    .nFont(13).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    NButton(t["family.decline"], kind: .secondary) { Task { await community.post("v2/family/groups/\(invite.group)/decline") } }
                    NButton(t["family.accept"]) { Task { await community.post("v2/family/groups/\(invite.group)/accept") } }
                }
                .padding(.top, 8)
            }
        }

        Eyebrow(t["family.groups"]).padding(.top, 8)
        if snap.groups.isEmpty {
            BodyText(t["family.noGroups"])
        }
        ForEach(snap.groups) { group in groupCard(group, t) }
        if snap.groups.contains(where: { $0.members.contains { $0.location != nil } || $0.meeting != nil }) {
            RowCard(icon: "map.fill", title: t["family.map"], subtitle: t["family.mapBody"]) { model.homePath.append(.familyMap) }
        }

        Card {
            Text(t["family.newGroup"]).nFont(15, .bold).foregroundStyle(Color.ink)
            NTextField(placeholder: t["family.newGroupPlaceholder"], text: $newGroup)
            NButton(t["family.create"], kind: newGroup.trimmingCharacters(in: .whitespaces).isEmpty || community.busy ? .disabled : .primary) {
                let name = newGroup.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                Task { if await community.post("v2/family/groups", ["name": AnyEncodable(name)]) { newGroup = "" } }
            }
            .padding(.top, 4)
        }
    }

    private func groupCard(_ group: FamilySnapshot.Group, _ t: Strings) -> some View {
        Card {
            HStack {
                Text(group.name).nFont(20, .bold).foregroundStyle(Color.ink)
                Spacer()
                Badge(text: t("family.memberCount", ["count": String(group.members.count)]), kind: .green)
            }
            ForEach(group.members) { member in
                MemberRow(member: member, strings: t).padding(.top, 8)
            }
            ForEach(group.pending) { pending in
                HStack(spacing: 10) {
                    Image(systemName: "hourglass").foregroundStyle(Color.muted).frame(width: 28)
                    Text(t("family.pending", ["name": pending.name.isEmpty ? t["family.unnamed"] : pending.name]))
                        .nFont(13).foregroundStyle(Color.muted)
                }
                .padding(.top, 6)
            }
            if let meeting = group.meeting {
                Label(t("family.meetingAt", ["place": meeting.name]), systemImage: "flag.fill")
                    .nFont(13, .bold).foregroundStyle(Color.green).padding(.top, 8)
            }
            HStack(spacing: 8) {
                Chip(title: t["family.invite"], icon: "person.badge.plus", selected: false) { model.homePath.append(.familyInvite(group.id)) }
                Chip(title: t["family.meeting"], icon: "flag", selected: false) { model.homePath.append(.familyMeeting(group.id)) }
                Spacer(minLength: 0)
                Button(t["family.leave"]) { leaving = group }
                    .nFont(13).foregroundStyle(Color.danger).frame(minHeight: 44)
            }
            .padding(.top, 10)
        }
    }

    private func saveName() {
        let value = name.trimmingCharacters(in: .whitespaces)
        guard value != model.community.snapshot?.me.name else { return }
        Task { await model.community.update(["name": AnyEncodable(value)]) }
    }
}

struct MemberRow: View {
    var member: FamilySnapshot.Member
    var strings: Strings

    var body: some View {
        let t = strings
        let status = member.status.flatMap { FamilyStatus(rawValue: $0.value) }
        HStack(spacing: 10) {
            Image(systemName: status?.symbol ?? "questionmark.circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(status?.color ?? Color.muted)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.isMe ? t("family.meSuffix", ["name": displayName]) : displayName)
                    .nFont(15, .bold).foregroundStyle(Color.ink)
                Text(statusLine).nFont(12).foregroundStyle(status?.color ?? Color.muted)
            }
            Spacer(minLength: 0)
            if let battery = member.battery {
                Label("\(Int((battery.level * 100).rounded()))%", systemImage: batterySymbol(battery))
                    .nFont(12, .bold).foregroundStyle(battery.level <= 0.2 && !battery.charging ? Color.danger : Color.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var displayName: String { member.name.isEmpty ? strings["family.unnamed"] : member.name }

    private var statusLine: String {
        guard let stamp = member.status, let status = FamilyStatus(rawValue: stamp.value) else { return strings["family.status.unknown"] }
        return "\(strings[status.labelKey]) · \(strings.ago(stamp.at))"
    }

    private func batterySymbol(_ b: FamilySnapshot.Battery) -> String {
        if b.charging { return "battery.100percent.bolt" }
        switch b.level {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

// MARK: My code

struct FamilyCodeView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRotate = false

    var body: some View {
        let t = model.strings
        let code = model.community.snapshot?.me.code ?? ""
        Screen(navTitle: t["family.myCode"], onBack: { model.homePath.removeLast() }) {
            BodyText(t["family.codeExplain"])
            Card {
                Text(formatted(code))
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .textSelection(.enabled)
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
            }
            CommunityErrorCard(strings: t, key: model.community.errorKey)
        } actions: {
            ShareLink(item: t("family.shareText", ["code": code])) {
                Label(t["family.shareCode"], systemImage: "square.and.arrow.up")
            }
            .buttonStyle(NButtonStyle(kind: code.isEmpty ? .disabled : .primary))
            .disabled(code.isEmpty)
            NButton(t["family.newCode"], kind: .secondary) { confirmRotate = true }
            Footnote(t["family.codeFootnote"])
        }
        .confirmationDialog(t["family.newCodeConfirm"], isPresented: $confirmRotate, titleVisibility: .visible) {
            Button(t["family.newCode"], role: .destructive) { Task { await model.community.post("v2/family/code") } }
            Button(t["common.cancel"], role: .cancel) {}
        }
    }

    private func formatted(_ code: String) -> String {
        code.count == 8 ? "\(code.prefix(4)) \(code.suffix(4))" : code
    }
}

// MARK: Invite

struct FamilyInviteView: View {
    @Environment(AppModel.self) private var model
    var groupId: String
    @State private var code = ""
    @State private var sent = false

    var body: some View {
        let t = model.strings
        let community = model.community
        let group = community.snapshot?.groups.first { $0.id == groupId }
        let cleaned = code.uppercased().filter { $0.isLetter || $0.isNumber }
        Screen(navTitle: t["family.invite"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(group?.name ?? "")
            ScreenTitle(t["family.inviteHeading"])
            BodyText(t["family.inviteExplain"])
            NTextField(placeholder: "ABCD 2345", text: $code)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            CommunityErrorCard(strings: t, key: community.errorKey)
            if sent {
                NoteCard(title: t["family.inviteSent"], message: t["family.inviteSentBody"])
            }
        } actions: {
            NButton(t["family.sendInvite"], kind: cleaned.count == 8 && !community.busy ? .primary : .disabled) {
                guard cleaned.count == 8 else { return }
                Task {
                    sent = await community.post("v2/family/groups/\(groupId)/invite", ["code": AnyEncodable(cleaned)])
                    if sent { code = "" }
                }
            }
        }
        .onAppear { community.errorKey = nil }
    }
}

// MARK: Meeting place

struct FamilyMeetingView: View {
    @Environment(AppModel.self) private var model
    var groupId: String
    @State private var name = ""
    @State private var pin: CLLocationCoordinate2D?
    @State private var center = CLLocationCoordinate2D(latitude: 35.681, longitude: 139.767)
    @State private var nearby: [SiteDistance] = []
    @State private var loaded = false

    var body: some View {
        let t = model.strings
        let community = model.community
        let group = community.snapshot?.groups.first { $0.id == groupId }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        Screen(navTitle: t["family.meeting"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(group?.name ?? "")
            ScreenTitle(t["family.meetingHeading"])
            BodyText(t["family.meetingExplain"])
            if loaded {
                PinMap(center: center, meters: 1_500, pinTitle: trimmed.isEmpty ? t["family.meeting"] : trimmed, pin: $pin)
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.card))
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 260)
            }
            NTextField(placeholder: t["family.meetingName"], text: $name)
            if !nearby.isEmpty {
                Eyebrow(t["family.meetingNearby"]).padding(.top, 4)
                ForEach(nearby) { hit in
                    RowCard(icon: "building.2.fill", title: hit.site.name, subtitle: t.distance(hit.meters),
                            accessory: .radio(pin.map { $0.latitude == hit.site.latitude && $0.longitude == hit.site.longitude } ?? false)) {
                        pin = hit.site.coordinate
                        name = hit.site.name
                    }
                }
            }
            CommunityErrorCard(strings: t, key: community.errorKey)
        } actions: {
            NButton(t["common.save"], kind: pin != nil && !trimmed.isEmpty && !community.busy ? .primary : .disabled) {
                guard let pin, !trimmed.isEmpty else { return }
                let meeting = FamilySnapshot.Meeting(name: trimmed, latitude: pin.latitude, longitude: pin.longitude)
                Task { if await community.put("v2/family/groups/\(groupId)/meeting", ["meeting": AnyEncodable(meeting)]) { model.homePath.removeLast() } }
            }
            if group?.meeting != nil {
                NButton(t["family.meetingClear"], kind: .secondary) {
                    Task { if await community.put("v2/family/groups/\(groupId)/meeting", ["meeting": .null]) { model.homePath.removeLast() } }
                }
            }
        }
        .task {
            community.errorKey = nil
            if let meeting = group?.meeting {
                name = meeting.name
                let c = CLLocationCoordinate2D(latitude: meeting.latitude, longitude: meeting.longitude)
                pin = c
                center = c
            } else if let fix = try? await model.location.currentLocation() {
                center = .init(latitude: fix.latitude, longitude: fix.longitude)
            }
            loaded = true
            nearby = (try? await model.services.evacuation.nearest(latitude: center.latitude, longitude: center.longitude,
                                                                   radius: 3_000, limit: 4) { _ in true }) ?? []
        }
    }
}

// MARK: Map

struct FamilyMapView: View {
    @Environment(AppModel.self) private var model
    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        let t = model.strings
        let groups = model.community.snapshot?.groups ?? []
        let members = Self.located(groups)
        VStack(spacing: 0) {
            NavHeader(navTitle: t["family.map"], onBack: { model.homePath.removeLast() })
            Map(position: $position) {
                UserAnnotation()
                ForEach(members) { member in
                    if let c = member.location {
                        let status = member.status.flatMap { FamilyStatus(rawValue: $0.value) }
                        Annotation(member.name.isEmpty ? t["family.unnamed"] : member.name,
                                   coordinate: .init(latitude: c.latitude, longitude: c.longitude)) {
                            Image(systemName: status?.symbol ?? "person.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color.white)
                                .frame(width: 32, height: 32)
                                .background(status?.color ?? Color.ink, in: Circle())
                                .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                        }
                    }
                }
                ForEach(groups) { group in
                    if let m = group.meeting {
                        Marker("\(group.name): \(m.name)", systemImage: "flag.fill", coordinate: .init(latitude: m.latitude, longitude: m.longitude))
                            .tint(Color.green)
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            .mapControls { MapUserLocationButton() }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(members) { member in MemberRow(member: member, strings: t) }
                    Footnote(t["family.mapFootnote"])
                }
                .padding(16)
            }
            .frame(maxHeight: 220)
        }
        .background(Color.paper.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .familyPolling(presence: false)
    }

    /// Members with a shared location, each person once even if they share several groups.
    static func located(_ groups: [FamilySnapshot.Group]) -> [FamilySnapshot.Member] {
        var seen = Set<String>()
        return groups.flatMap(\.members).filter { $0.location != nil && seen.insert($0.ref).inserted }
    }
}

// MARK: Incoming SOS

struct FamilyAlertView: View {
    @Environment(AppModel.self) private var model
    var alertId: String

    var body: some View {
        let t = model.strings
        let alert = model.community.snapshot?.alerts.first { $0.id == alertId }
        Screen(background: .orangeSoft, navTitle: t["sos.alertNav"], onBack: { model.homePath.removeLast() }) {
            if let alert {
                Eyebrow(t["sos.alertEyebrow"], color: .danger)
                ScreenTitle(t("sos.alertTitle", ["name": alert.displayName(t)]))
                Footnote(t("sos.alertSent", ["time": t.ago(alert.createdAt), "status": t["sos.state.\(alert.status)"]]))
                ForEach(alert.needs.compactMap(HelpNeed.init), id: \.self) { need in
                    RowCard(icon: need.symbol, title: t[need.labelKey], subtitle: t[need.sentenceKey], accessory: .none) {}
                }
                if !alert.note.isEmpty {
                    Card { Text(alert.note).nFont(15).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true) }
                }
                if let c = alert.location {
                    MapPreview(coordinate: .init(latitude: c.latitude, longitude: c.longitude), caption: "", pinLabel: alert.displayName(t))
                    Footnote(t("sos.locationAt", ["time": t.ago(c.at ?? alert.createdAt)]))
                } else {
                    BodyText(t["sos.noLocation"])
                }
            } else {
                BodyText(t["sos.alertGone"])
            }
        } actions: {
            EmergencyCallButtons(strings: t)
            Footnote(t["sos.alertFootnote"])
        }
        .familyPolling(presence: false)
        .task(id: alert?.seen) {
            if let alert, !alert.seen { await model.community.post("v2/family/sos/\(alert.id)/seen") }
        }
    }
}

// MARK: One-tap SOS

struct SOSView: View {
    @Environment(AppModel.self) private var model
    @State private var needs: Set<HelpNeed> = []
    @State private var note = ""
    @State private var attachLocation = true
    @State private var confirming = false
    @State private var sending = false
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        let t = model.strings
        let community = model.community
        let active = community.snapshot?.mySos.flatMap { $0.status == "resolved" ? nil : $0 }
        Screen(navTitle: t["sos.nav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["sos.callFirst"], color: .danger)
            EmergencyCallButtons(strings: t)
            CommunityErrorCard(strings: t, key: community.errorKey)
            if let active {
                statusCard(active, t)
            } else {
                Eyebrow(t["sos.eyebrow"]).padding(.top, 8)
                ScreenTitle(t["sos.title"])
                BodyText(recipientsText(t))
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(HelpNeed.allCases) { need in
                        Tile(title: t[need.labelKey], symbol: need.symbol, selected: needs.contains(need)) {
                            if needs.contains(need) { needs.remove(need) } else { needs.insert(need) }
                        }
                    }
                }
                NTextField(placeholder: t["sos.notePlaceholder"], text: $note, axis: .vertical)
                RowCard(icon: "location.fill", title: t["sos.attachLocation"], subtitle: t["sos.attachLocationBody"],
                        accessory: .radio(attachLocation), background: attachLocation ? .orangeSoft : .white) { attachLocation.toggle() }
            }
        } actions: {
            if let active {
                NButton(t["sos.resolve"]) { Task { await community.post("v2/family/sos/\(active.id)/resolve") } }
            } else {
                NButton(sending ? t["sos.sending"] : t["sos.send"], kind: sending || community.snapshot == nil ? .disabled : .danger) { confirming = true }
            }
            Footnote(t["sos.footnote"])
        }
        .familyPolling(presence: false)
        .onAppear { needs = Set(model.settings.helpNeeds) }
        .confirmationDialog(t["sos.confirm"], isPresented: $confirming, titleVisibility: .visible) {
            Button(t["sos.send"], role: .destructive) { Task { await send() } }
            Button(t["common.cancel"], role: .cancel) {}
        }
    }

    private func recipientsText(_ t: Strings) -> String {
        let groups = model.community.snapshot?.groups ?? []
        let people = Set(groups.flatMap(\.members).filter { !$0.isMe }.map(\.ref)).count
        return people == 0 ? t["sos.toDeskOnly"] : t("sos.toFamily", ["count": String(people)])
    }

    private func statusCard(_ sos: FamilySnapshot.MySOS, _ t: Strings) -> some View {
        let order = ["sent", "received", "responding", "resolved"]
        let reached = Set(sos.history.map(\.status))
        return Card(background: .orangeSoft) {
            Text(t["sos.activeTitle"]).nFont(20, .bold).foregroundStyle(Color.danger)
            Text(t("sos.activeSent", ["time": t.ago(sos.createdAt)])).nFont(13).foregroundStyle(Color.ink)
            ForEach(order.dropLast(), id: \.self) { state in
                let done = reached.contains(state)
                let at = sos.history.last { $0.status == state }?.at
                HStack(spacing: 10) {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(done ? Color.green : Color.muted).frame(width: 24)
                    Text(t["sos.state.\(state)"]).nFont(15, done ? .bold : .regular).foregroundStyle(done ? Color.ink : Color.muted)
                    Spacer()
                    if let at { Text(t.ago(at)).nFont(12).foregroundStyle(Color.muted) }
                }
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
            }
            if sos.recipients > 0 {
                Label(t("sos.seen", ["seen": String(sos.seenCount), "total": String(sos.recipients)]), systemImage: "eye.fill")
                    .nFont(13, .bold).foregroundStyle(Color.ink).padding(.top, 10)
            }
            if !sos.needs.isEmpty {
                Text(sos.needs.compactMap(HelpNeed.init).map { t[$0.labelKey] }.joined(separator: " · "))
                    .nFont(12).foregroundStyle(Color.muted).padding(.top, 6)
            }
        }
    }

    private func send() async {
        sending = true
        defer { sending = false }
        var body: [String: AnyEncodable] = [
            "needs": AnyEncodable(HelpNeed.allCases.filter(needs.contains).map(\.rawValue)),
            "note": AnyEncodable(note.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if attachLocation, let fix = try? await model.location.currentLocation() {
            body["location"] = AnyEncodable(Coordinate(latitude: fix.latitude, longitude: fix.longitude, accuracy: fix.horizontalAccuracy))
        }
        if await model.community.post("v2/family/sos", body) {
            model.settings.helpNeeds = HelpNeed.allCases.filter(needs.contains)
            note = ""
        }
    }
}
