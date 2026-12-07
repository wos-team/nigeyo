import MapKit
import PhotosUI
import SwiftUI

/// Damage report categories (aws/community.mjs REPORT_TYPES).
enum ReportType: String, CaseIterable, Identifiable {
    case flooding, fallenTree, roadBlocked, stepGap, powerOutage, buildingDamage, feltShaking
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .flooding: "water.waves"
        case .fallenTree: "tree.fill"
        case .roadBlocked: "xmark.octagon.fill"
        case .stepGap: "figure.fall"
        case .powerOutage: "bolt.slash.fill"
        case .buildingDamage: "building.2.fill"
        case .feltShaking: "waveform.path.ecg"
        }
    }
    var labelKey: String { "report.type.\(rawValue)" }
    static let intensities = ["1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"]
}

extension DamageReport {
    var kind: ReportType? { ReportType(rawValue: type) }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var tint: Color {
        switch status {
        case "confirmed": .green
        case "resolved": .muted
        default: .orange
        }
    }
    func title(_ t: Strings) -> String {
        let base = kind.map { t[$0.labelKey] } ?? type
        return intensity.map { "\(base) · \(t("report.intensityValue", ["value": $0]))" } ?? base
    }
}

// MARK: Nearby reports

struct ReportsView: View {
    @Environment(AppModel.self) private var model
    @State private var filter: ReportType?
    @State private var selected: String?
    @State private var position: MapCameraPosition = .automatic
    @State private var loading = true

    var body: some View {
        let t = model.strings
        let community = model.community
        let shown = community.reports.filter { filter == nil || $0.type == filter?.rawValue }
        Screen(navTitle: t["report.nav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["report.eyebrow"])
            ScreenTitle(t["report.title"])
            BodyText(t["report.body"])
            Map(position: $position, selection: $selected) {
                UserAnnotation()
                ForEach(shown) { report in
                    Marker(report.title(t), systemImage: report.kind?.symbol ?? "mappin", coordinate: report.coordinate)
                        .tint(report.tint)
                        .tag(report.id)
                }
            }
            .frame(height: 280)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Chip(title: t["report.all"], selected: filter == nil) { filter = nil }
                    ForEach(ReportType.allCases) { type in
                        Chip(title: t[type.labelKey], icon: type.symbol, selected: filter == type) { filter = filter == type ? nil : type }
                    }
                }
            }
            CommunityErrorCard(strings: t, key: community.errorKey)
            if loading {
                ProgressView().frame(maxWidth: .infinity).padding(16)
            } else if shown.isEmpty {
                BodyText(t["report.empty"])
            }
            ForEach(shown) { report in
                ReportCard(report: report, strings: t, highlighted: selected == report.id)
                    .onTapGesture { selected = report.id; position = .region(.init(center: report.coordinate, latitudinalMeters: 600, longitudinalMeters: 600)) }
            }
        } actions: {
            NButton(t["report.new"]) { model.homePath.append(.newReport) }
            Footnote(t["report.footnote"])
        }
        .task {
            community.errorKey = nil
            let c = await currentCoordinate(model)
            // .automatic would frame only the user dot (zooms out to the whole region) when there are no reports.
            position = .region(.init(center: .init(latitude: c.latitude, longitude: c.longitude), latitudinalMeters: 5_000, longitudinalMeters: 5_000))
            await community.loadReports(near: c)
            loading = false
        }
        .refreshable { await community.loadReports(near: await currentCoordinate(model)) }
    }
}

/// Current position, else the last fix, else Tokyo Station (so the screen still works without permission).
@MainActor
func currentCoordinate(_ model: AppModel) async -> Coordinate {
    if let fix = try? await model.location.currentLocation() {
        model.lastFix = fix
        return Coordinate(latitude: fix.latitude, longitude: fix.longitude, accuracy: fix.horizontalAccuracy)
    }
    if let fix = model.lastFix { return Coordinate(latitude: fix.latitude, longitude: fix.longitude) }
    return Coordinate(latitude: 35.681, longitude: 139.767)
}

struct ReportCard: View {
    @Environment(AppModel.self) private var model
    var report: DamageReport
    var strings: Strings
    var highlighted = false
    @State private var photo: UIImage?
    @State private var loadingPhoto = false

    var body: some View {
        let t = strings
        Card(border: highlighted ? .orange : nil) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: report.kind?.symbol ?? "mappin")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(Color.white)
                    .frame(width: 36, height: 36).background(report.tint, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.title(t)).nFont(16, .bold).foregroundStyle(Color.ink)
                    Text(t("report.meta", ["time": t.ago(report.createdAt), "count": String(report.confirmations)]))
                        .nFont(12).foregroundStyle(Color.muted)
                }
                Spacer(minLength: 0)
                Badge(text: t["report.status.\(report.status)"], kind: report.status == "confirmed" ? .green : .drill)
            }
            if !report.note.isEmpty {
                Text(report.note).nFont(14).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
            if let photo {
                Image(uiImage: photo).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: Radius.button)).padding(.top, 6)
                    .accessibilityLabel(t["report.photoA11y"])
            }
            HStack(spacing: 8) {
                if report.hasPhoto && photo == nil {
                    Chip(title: loadingPhoto ? t["report.loadingPhoto"] : t["report.showPhoto"], icon: "photo", selected: false) {
                        guard !loadingPhoto else { return }
                        loadingPhoto = true
                        Task { photo = await model.community.photo(for: report); loadingPhoto = false }
                    }
                }
                if report.mine {
                    Badge(text: t["report.mine"], kind: .dark)
                } else {
                    Chip(title: t["report.confirm"], icon: "hand.thumbsup", selected: report.confirmedByMe) {
                        guard !report.confirmedByMe else { return }
                        Task { await model.community.reportAction(report, "confirm") }
                    }
                    Chip(title: t["report.flag"], icon: "flag", selected: report.flaggedByMe) {
                        guard !report.flaggedByMe else { return }
                        Task { await model.community.reportAction(report, "flag") }
                    }
                }
            }
            .padding(.top, 8)
        }
    }
}

// MARK: New report

struct NewReportView: View {
    @Environment(AppModel.self) private var model
    @State private var type: ReportType?
    @State private var intensity: String?
    @State private var note = ""
    @State private var pin: CLLocationCoordinate2D?
    @State private var center: CLLocationCoordinate2D?
    @State private var pickerItem: PhotosPickerItem?
    @State private var photo: UIImage?
    @State private var jpeg: Data?
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        let t = model.strings
        let community = model.community
        let ready = type != nil && pin != nil && (type != .feltShaking || intensity != nil) && !community.busy
        let photoTitle = photo == nil ? t["report.addPhoto"] : t["report.changePhoto"]
        Screen(navTitle: t["report.newNav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["report.whatEyebrow"])
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(ReportType.allCases) { kind in
                    Tile(title: t[kind.labelKey], symbol: kind.symbol, selected: type == kind) { type = kind }
                }
            }
            if type == .feltShaking {
                Eyebrow(t["report.intensity"]).padding(.top, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ReportType.intensities, id: \.self) { value in
                            Chip(title: value, selected: intensity == value) { intensity = value }
                        }
                    }
                }
            }
            Eyebrow(t["report.whereEyebrow"]).padding(.top, 4)
            if let center {
                PinMap(center: center, meters: 800, pinTitle: t["report.pin"], pin: $pin)
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.card))
                Footnote(t["report.pinHint"])
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            }
            Eyebrow(t["report.detailsEyebrow"]).padding(.top, 4)
            NTextField(placeholder: t["report.notePlaceholder"], text: $note, axis: .vertical)
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label(photoTitle, systemImage: "photo.badge.plus")
            }
            .buttonStyle(NButtonStyle(kind: .secondary))
            if let photo {
                Image(uiImage: photo).resizable().scaledToFit().frame(maxHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.button))
                    .accessibilityLabel(t["report.photoA11y"])
                Button(t["report.removePhoto"]) { self.photo = nil; jpeg = nil; pickerItem = nil }
                    .nFont(13).foregroundStyle(Color.danger).frame(minHeight: 44)
            }
            CommunityErrorCard(strings: t, key: community.errorKey)
        } actions: {
            NButton(community.busy ? t["report.sending"] : t["report.send"], kind: ready ? .primary : .disabled) {
                guard ready else { return }
                Task { await submit() }
            }
            Footnote(t["report.privacy"])
        }
        .task {
            community.errorKey = nil
            let c = await currentCoordinate(model)
            let here = CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude)
            center = here
            if pin == nil { pin = here }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                let (small, bytes) = Self.compress(image)
                photo = small
                jpeg = bytes
            }
        }
    }

    private func submit() async {
        guard let type, let pin else { return }
        var body: [String: AnyEncodable] = [
            "type": AnyEncodable(type.rawValue),
            "latitude": AnyEncodable(pin.latitude),
            "longitude": AnyEncodable(pin.longitude),
            "note": AnyEncodable(note.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if type == .feltShaking, let intensity { body["intensity"] = AnyEncodable(intensity) }
        if let jpeg { body["photo"] = AnyEncodable(jpeg.base64EncodedString()) }
        if await model.community.submitReport(body) != nil { model.homePath.removeLast() }
    }

    /// Re-encodes to JPEG (drops EXIF location), at most 1280 px and under the server's 1.2 MB limit.
    static func compress(_ image: UIImage) -> (UIImage, Data?) {
        let side = max(image.size.width, image.size.height)
        let scale = min(1, 1280 / max(side, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        for quality in [0.7, 0.5, 0.3] {
            if let data = resized.jpegData(compressionQuality: quality), data.count <= 1_150_000 { return (resized, data) }
        }
        return (resized, nil)
    }
}
