import MapKit
import Network
import SwiftUI

// MARK: MKMapView wrapper (SwiftUI Map has no tile overlays)

/// A request to move the camera; `token` makes repeated moves to the same place distinct.
struct MapFocus: Equatable {
    var center: CLLocationCoordinate2D
    var meters: Double
    var token = UUID()
    static func == (a: MapFocus, b: MapFocus) -> Bool { a.token == b.token }
}

final class SiteAnnotation: MKPointAnnotation {
    var siteId = ""
}

struct HazardMapView: UIViewRepresentable {
    var sources: [String]
    var showBase: Bool
    var sites: [EvacuationSite]
    var selectedSite: String?
    var routes: [[CLLocationCoordinate2D]]
    var selectedRoute: Int
    var focus: MapFocus?
    var onRegion: (CLLocationCoordinate2D, Double) -> Void
    var onSelectSite: (String?) -> Void

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.pointOfInterestFilter = .excludingAll
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "site")
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self

        // Tile overlays: base first (replaces Apple's map), then hazard layers above roads.
        let wanted = (showBase ? [TileSource.base] : []) + sources
        for overlay in map.overlays.compactMap({ $0 as? CachedTileOverlay }) where !wanted.contains(overlay.source) {
            map.removeOverlay(overlay)
        }
        let present = Set(map.overlays.compactMap { ($0 as? CachedTileOverlay)?.source })
        for source in wanted where !present.contains(source) {
            let overlay = CachedTileOverlay(source: source)
            if source == TileSource.base { map.insertOverlay(overlay, at: 0, level: .aboveRoads) } else { map.addOverlay(overlay, level: .aboveRoads) }
        }

        // Routes are redrawn when they or the selection change.
        let fingerprint = routes.map { "\($0.count):\($0.first?.latitude ?? 0):\($0.last?.longitude ?? 0)" }.joined(separator: "|")
        if c.drawnRoutes != fingerprint || c.drawnSelection != selectedRoute {
            map.removeOverlays(map.overlays.filter { $0 is MKPolyline })
            for (i, path) in routes.enumerated() where i != selectedRoute {
                let line = MKPolyline(coordinates: path, count: path.count)
                line.title = String(i)
                map.addOverlay(line, level: .aboveLabels)
            }
            if routes.indices.contains(selectedRoute) {
                let line = MKPolyline(coordinates: routes[selectedRoute], count: routes[selectedRoute].count)
                line.title = String(selectedRoute)
                map.addOverlay(line, level: .aboveLabels)
            }
            c.drawnRoutes = fingerprint
            c.drawnSelection = selectedRoute
        }

        // Site pins, diffed by id.
        let existing = map.annotations.compactMap { $0 as? SiteAnnotation }
        let ids = Set(sites.map(\.id))
        map.removeAnnotations(existing.filter { !ids.contains($0.siteId) && $0.siteId != selectedSite })
        let shown = Set(existing.map(\.siteId))
        for site in sites where !shown.contains(site.id) {
            let a = SiteAnnotation()
            a.siteId = site.id
            a.coordinate = site.coordinate
            a.title = site.name
            map.addAnnotation(a)
        }
        if let selectedSite, let a = map.annotations.compactMap({ $0 as? SiteAnnotation }).first(where: { $0.siteId == selectedSite }),
           !map.selectedAnnotations.contains(where: { $0 === a }) {
            map.selectAnnotation(a, animated: true)
        } else if selectedSite == nil, !map.selectedAnnotations.isEmpty {
            map.selectedAnnotations.forEach { map.deselectAnnotation($0, animated: true) }
        }

        if let focus, focus != c.appliedFocus {
            c.appliedFocus = focus
            map.setRegion(MKCoordinateRegion(center: focus.center, latitudinalMeters: focus.meters, longitudinalMeters: focus.meters), animated: c.didInitialFocus)
            c.didInitialFocus = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: HazardMapView
        var drawnRoutes = ""
        var drawnSelection = -1
        var appliedFocus: MapFocus?
        var didInitialFocus = false

        init(_ parent: HazardMapView) { self.parent = parent }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let tiles = overlay as? CachedTileOverlay {
                let r = MKTileOverlayRenderer(tileOverlay: tiles)
                r.alpha = tiles.source == TileSource.base ? 1 : 0.7
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                let selected = Int(line.title ?? "") == parent.selectedRoute
                r.strokeColor = UIColor(selected ? Color.ink : Color.muted).withAlphaComponent(selected ? 1 : 0.6)
                r.lineWidth = selected ? 6 : 4
                r.lineCap = .round
                if !selected { r.lineDashPattern = [6, 6] }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let site = annotation as? SiteAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "site", for: site) as! MKMarkerAnnotationView
            view.glyphImage = UIImage(systemName: "figure.walk")
            view.markerTintColor = UIColor(Color.green)
            view.displayPriority = .defaultHigh
            view.canShowCallout = false
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
            if let site = annotation as? SiteAnnotation, site.siteId != parent.selectedSite { parent.onSelectSite(site.siteId) }
        }

        func mapView(_ mapView: MKMapView, didDeselect annotation: MKAnnotation) {
            if let site = annotation as? SiteAnnotation, site.siteId == parent.selectedSite {
                DispatchQueue.main.async { [parent] in
                    // Selecting another pin deselects this one first; only clear when nothing else got selected.
                    if mapView.selectedAnnotations.isEmpty { parent.onSelectSite(nil) }
                }
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let r = mapView.region
            // setRegion inside updateUIView lands here synchronously; SwiftUI drops state set during an update.
            DispatchQueue.main.async { [parent] in parent.onRegion(r.center, r.span.latitudeDelta * 111_000) }
        }
    }
}

// MARK: Hazard map (#1)

struct RouteOption: Identifiable {
    var id: Int
    var path: [CLLocationCoordinate2D]
    var meters: Double
    var seconds: Double
    var exposure: Double?
    var complete = true
}

/// Watches connectivity so the saved GSI base map can take over when Apple's map tiles cannot load.
@MainActor
@Observable
final class ConnectivityWatcher {
    private(set) var online = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.online = ok }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
}

struct DisasterMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var hazard: MapHazard = .flood
    @State private var sites: [EvacuationSite] = []
    @State private var selected: EvacuationSite?
    @State private var focus: MapFocus?
    @State private var here: CLLocationCoordinate2D?
    @State private var regionCenter: CLLocationCoordinate2D?
    @State private var regionMeters: Double = 0
    @State private var reload: Task<Void, Never>?
    @State private var routes: [RouteOption] = []
    @State private var selectedRoute = 0
    @State private var routing = false
    @State private var routeFailed = false
    @State private var useSavedMap = false
    @State private var search = PlaceSearchModel()
    @State private var hazardHere: Bool?
    @State private var connectivity = ConnectivityWatcher()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let t = model.strings
        let showBase = useSavedMap || !connectivity.online
        VStack(spacing: 0) {
            NavHeader(navTitle: t["map.nav"], onBack: { model.homePath.removeLast() })
            VStack(spacing: 8) {
                searchField(t)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(MapHazard.allCases) { h in
                            Chip(title: t[h.labelKey], icon: h.symbol, selected: hazard == h) { hazard = h }
                        }
                        Chip(title: t["map.savedMap"], icon: "arrow.down.circle", selected: showBase) { useSavedMap.toggle() }
                            .disabled(!connectivity.online)
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 8)
            ZStack(alignment: .top) {
                HazardMapView(sources: hazard.sources, showBase: showBase, sites: sites, selectedSite: selected?.id,
                              routes: routes.map(\.path), selectedRoute: selectedRoute, focus: focus,
                              onRegion: regionChanged, onSelectSite: selectSite)
                if !search.suggestions.isEmpty { suggestions(t) }
            }
            panel(t)
        }
        .background(Color.paper.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            let c = await currentCoordinate(model)
            let point = CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude)
            here = point
            if focus == nil { focus = MapFocus(center: point, meters: 2_000) }
        }
        .onChange(of: hazard) {
            clearRoutes()
            if let selected, !selected.supports(hazard.siteKind) { self.selected = nil }
            scheduleSites()
            Task { await checkHere() }
        }
        .task(id: here.map { "\($0.latitude),\($0.longitude)" }) { await checkHere() }
    }

    // MARK: Pieces

    private func searchField(_ t: Strings) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
            TextField(t["map.searchPlaceholder"], text: $search.query)
                .focused($searchFocused)
                .nFont(15).foregroundStyle(Color.ink).submitLabel(.search)
            if !search.query.isEmpty {
                Button { search.clear() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.muted) }
                    .accessibilityLabel(t["common.clear"])
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Color.white, in: RoundedRectangle(cornerRadius: Radius.button))
        .overlay { RoundedRectangle(cornerRadius: Radius.button).strokeBorder(Color.line, lineWidth: 1) }
        .padding(.horizontal, 16)
    }

    private func suggestions(_ t: Strings) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(search.suggestions, id: \.self) { s in
                Button {
                    searchFocused = false
                    Task {
                        if let c = await search.resolve(s) { focus = MapFocus(center: c, meters: 1_500) }
                        search.clear()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).nFont(14, .bold).foregroundStyle(Color.ink)
                        if !s.subtitle.isEmpty { Text(s.subtitle).nFont(11).foregroundStyle(Color.muted) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: Radius.button))
        .padding(.horizontal, 16)
        .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
    }

    @ViewBuilder private func panel(_ t: Strings) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let site = selected {
                    siteCard(site, t)
                } else {
                    if let hazardHere, !hazard.sources.isEmpty {
                        NoteCard(title: hazardHere ? t["map.hereInside"] : t["map.hereOutside"],
                                 message: t("map.hereBody", ["hazard": t[hazard.labelKey]]),
                                 tint: hazardHere ? .danger : .green, background: hazardHere ? .orangeSoft : .greenSoft)
                    }
                    BodyText(regionMeters > 12_000 ? t["map.zoomIn"] : t("map.sitesShown", ["count": String(sites.count), "hazard": t[hazard.labelKey]]), size: 13)
                    if !hazard.sources.isEmpty { Footnote(t["map.legend"]) }
                }
                Footnote(t["map.attribution"])
                if !connectivity.online { Footnote(t["map.offlineNote"]) }
            }
            .padding(16)
        }
        .frame(maxHeight: selected == nil ? 170 : 330)
        .background(Color.paper)
    }

    private func siteCard(_ site: EvacuationSite, _ t: Strings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(site.name).nFont(18, .bold).foregroundStyle(Color.ink)
                    Text(site.address).nFont(12).foregroundStyle(Color.muted)
                }
                Spacer()
                Button { selectSite(nil) } label: { Image(systemName: "xmark").foregroundStyle(Color.muted).frame(width: 44, height: 44) }
                    .accessibilityLabel(t["common.close"])
            }
            if let here {
                Text(t("distance.straight", ["distance": t.distance(Geo.haversine(here.latitude, here.longitude, site.latitude, site.longitude))]))
                    .nFont(13).foregroundStyle(Color.ink)
            }
            FlowChips(items: site.hazardKinds.map { t["map.kind.\($0)"] })
            if routes.isEmpty {
                HStack(spacing: 12) {
                    NButton(routing ? t["map.routing"] : t["map.compareRoutes"], kind: routing ? .disabled : .primary) { Task { await compareRoutes(to: site) } }
                    NButton(t["map.openMaps"], kind: .secondary) { openURL(AppleMaps.directionsURL(latitude: site.latitude, longitude: site.longitude)) }
                }
                if routeFailed { Footnote(t["map.routeFailed"]) }
            } else {
                ForEach(routes) { r in routeRow(r, t) }
                Footnote(hazard.sources.isEmpty ? t["map.routeNoLayer"] : t["map.routeNote"])
                NButton(t["map.openMaps"], kind: .secondary) { openURL(AppleMaps.directionsURL(latitude: site.latitude, longitude: site.longitude)) }
            }
        }
    }

    private func routeRow(_ r: RouteOption, _ t: Strings) -> some View {
        let best = routes.compactMap(\.exposure).min()
        let label = t("map.routeName", ["n": String(r.id + 1)])
        let minutes = String(Int((r.seconds / 60).rounded(.up)))
        let exposureText: String = {
            guard !hazard.sources.isEmpty else { return "" }
            guard let e = r.exposure else { return t["map.exposureChecking"] }
            let base = e < 1 ? t["map.exposureNone"] : t("map.exposure", ["distance": t.distance(e)])
            return r.complete ? base : base + " " + t["map.exposurePartial"]
        }()
        return RowCard(icon: "point.topleft.down.to.point.bottomright.curvepath.fill",
                       title: "\(label) · \(t.distance(r.meters)) · \(t("map.minutes", ["minutes": minutes]))",
                       subtitle: exposureText.isEmpty ? nil : exposureText,
                       accessory: .radio(selectedRoute == r.id),
                       background: r.exposure != nil && r.exposure == best && routes.count > 1 && !hazard.sources.isEmpty ? .greenSoft : .white) {
            selectedRoute = r.id
        }
    }

    // MARK: Actions

    private func regionChanged(_ center: CLLocationCoordinate2D, _ meters: Double) {
        regionCenter = center
        regionMeters = meters
        scheduleSites()
    }

    private func scheduleSites() {
        reload?.cancel()
        guard let center = regionCenter else { return }
        let meters = regionMeters
        let kind = hazard.siteKind
        reload = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            guard meters <= 12_000 else { sites = []; return }
            let found = (try? await model.services.evacuation.nearest(latitude: center.latitude, longitude: center.longitude,
                                                                      radius: max(500, meters * 0.75), limit: 80) { $0.supports(kind) }) ?? []
            guard !Task.isCancelled else { return }
            sites = found.map(\.site)
        }
    }

    private func selectSite(_ id: String?) {
        clearRoutes()
        selected = id.flatMap { id in sites.first { $0.id == id } }
    }

    private func clearRoutes() {
        routes = []
        selectedRoute = 0
        routeFailed = false
    }

    private func checkHere() async {
        guard let here, !hazard.sources.isEmpty else { hazardHere = nil; return }
        hazardHere = await HazardSampler.shared.isHazard(here, sources: hazard.sources)
    }

    private func compareRoutes(to site: EvacuationSite) async {
        routing = true
        routeFailed = false
        defer { routing = false }
        let c = await currentCoordinate(model)
        let origin = CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude)
        here = origin
        let request = MKDirections.Request()
        request.source = MKMapItem(location: CLLocation(latitude: origin.latitude, longitude: origin.longitude), address: nil)
        request.destination = MKMapItem(location: CLLocation(latitude: site.latitude, longitude: site.longitude), address: nil)
        request.transportType = .walking
        request.requestsAlternateRoutes = true
        guard let found = try? await MKDirections(request: request).calculate().routes, !found.isEmpty, selected?.id == site.id else {
            routeFailed = selected?.id == site.id
            return
        }
        routes = found.prefix(3).enumerated().map { i, route in
            let line = route.polyline
            let path = (0..<line.pointCount).map { line.points()[$0].coordinate }
            return RouteOption(id: i, path: path, meters: route.distance, seconds: route.expectedTravelTime)
        }
        selectedRoute = 0
        fit(routes.flatMap(\.path) + [origin])
        let sources = hazard.sources
        for i in routes.indices {
            let result = await HazardSampler.shared.exposure(routes[i].path, sources: sources)
            guard routes.indices.contains(i), selected?.id == site.id else { return }
            routes[i].exposure = result.meters
            routes[i].complete = result.complete
        }
        // Pre-select the route with the least hazard exposure.
        if let best = routes.min(by: { ($0.exposure ?? .infinity) < ($1.exposure ?? .infinity) }) { selectedRoute = best.id }
    }
}

extension DisasterMapView {
    /// Moves the camera so every point is visible, with a margin.
    fileprivate func fit(_ points: [CLLocationCoordinate2D]) {
        guard let first = points.first else { return }
        var (minLat, maxLat, minLon, maxLon) = (first.latitude, first.latitude, first.longitude, first.longitude)
        for p in points {
            minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
            minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
        }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let meters = max((maxLat - minLat) * 111_000, (maxLon - minLon) * 111_000 * cos(center.latitude * .pi / 180))
        focus = MapFocus(center: center, meters: max(600, meters * 1.7))
    }
}

/// Wrapping row of small badges (site designations).
struct FlowChips: View {
    var items: [String]
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { ForEach(items, id: \.self) { Badge(text: $0, kind: .green) } }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: 0, to: items.count, by: 3)), id: \.self) { i in
                    HStack(spacing: 6) { ForEach(items[i..<min(i + 3, items.count)], id: \.self) { Badge(text: $0, kind: .green) } }
                }
            }
        }
    }
}

// MARK: Offline maps (#11)

struct OfflineMapsView: View {
    @Environment(AppModel.self) private var model
    @State private var packs = OfflinePack.saved
    @State private var progress: (done: Int, total: Int)?
    @State private var download: Task<Void, Never>?
    @State private var bytes: Int64 = 0
    @State private var failedTiles = 0
    @State private var confirmDelete = false

    var body: some View {
        let t = model.strings
        Screen(navTitle: t["offline.nav"], onBack: { download?.cancel(); model.homePath.removeLast() }) {
            Eyebrow(t["offline.eyebrow"])
            ScreenTitle(t["offline.title"])
            BodyText(t["offline.body"])
            NoteCard(title: t["offline.alwaysTitle"], message: t["offline.alwaysBody"])
            Eyebrow(t["offline.saveEyebrow"]).padding(.top, 8)
            ForEach(candidates(t), id: \.name) { c in
                RowCard(icon: "arrow.down.circle.fill", title: c.name, subtitle: t("offline.areaBody", ["distance": t.distance(Self.radius)])) {
                    start(c)
                }
                .disabled(progress != nil)
            }
            if let progress {
                Card {
                    Text(t("offline.progress", ["done": String(progress.done), "total": String(progress.total)])).nFont(14, .bold).foregroundStyle(Color.ink)
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))).tint(Color.orange)
                }
            } else if failedTiles > 0 {
                NoteCard(title: t["offline.partialTitle"], message: t("offline.partialBody", ["count": String(failedTiles)]), tint: .danger, background: .orangeSoft)
            }
            if !packs.isEmpty {
                Eyebrow(t["offline.savedEyebrow"]).padding(.top, 8)
                ForEach(packs) { pack in
                    RowCard(icon: "checkmark.circle.fill", title: pack.title(t),
                            subtitle: t("offline.savedBody", ["date": pack.savedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(t.locale)), "tiles": String(pack.tiles)]),
                            accessory: .none) {}
                }
                Footnote(t("offline.size", ["size": ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)]))
            }
        } actions: {
            if progress != nil {
                NButton(t["common.cancel"], kind: .secondary) { download?.cancel() }
            } else if !packs.isEmpty {
                NButton(t["offline.deleteAll"], kind: .secondary) { confirmDelete = true }
            }
            Footnote(t["map.attribution"])
        }
        .task { bytes = TileStore.sizeOnDisk() }
        .confirmationDialog(t["offline.deleteConfirm"], isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(t["offline.deleteAll"], role: .destructive) {
                TileStore.removeAll()
                OfflinePack.saved = []
                packs = []
                bytes = 0
            }
            Button(t["common.cancel"], role: .cancel) {}
        }
    }

    static let radius = 2_000.0

    private struct Candidate { var name: String; var key: String; var site: String?; var center: CLLocationCoordinate2D? }

    /// Current location plus the sites saved for home / university (the places people actually need offline).
    private func candidates(_ t: Strings) -> [Candidate] {
        var list = [Candidate(name: t["offline.here"], key: "offline.here", center: nil)]
        for place in [PlaceContext.home, .university] {
            if let site = model.savedDestination(place: place, hazard: .earthquake)?.site {
                let key = place == .home ? "offline.aroundHome" : "offline.aroundUniversity"
                list.append(Candidate(name: t(key, ["site": site.name]), key: key, site: site.name, center: site.coordinate))
            }
        }
        return list
    }

    private func start(_ c: Candidate) {
        failedTiles = 0
        download = Task {
            let point: CLLocationCoordinate2D
            if let center = c.center { point = center } else {
                let c = await currentCoordinate(model)
                point = .init(latitude: c.latitude, longitude: c.longitude)
            }
            let result = await OfflinePack.download(center: point, radius: Self.radius) { done, total in progress = (done, total) }
            progress = nil
            bytes = TileStore.sizeOnDisk()
            guard !Task.isCancelled else { return }
            failedTiles = result.failed
            var all = OfflinePack.saved.filter { $0.name != c.name && !($0.key == c.key && $0.site == c.site) }
            all.insert(OfflinePack(id: UUID().uuidString, name: c.name, key: c.key, site: c.site, latitude: point.latitude, longitude: point.longitude,
                                   radius: Self.radius, tiles: result.total - result.failed, savedAt: Date()), at: 0)
            OfflinePack.saved = all
            packs = all
        }
    }
}
