import SwiftUI
import MapKit

struct RangeMapView: View {
    let center: CLLocationCoordinate2D
    let rangeKm: Double
    let carID: Int

    @AppStorage(Pref.grafana.key) private var grafanaURL = Pref.grafana.value
    @State private var camera: MapCameraPosition
    @State private var chargers: [Supercharger] = []
    // road kilometres spent per kilometre as the crow flies, from own drives;
    // 1.4 until the on-demand answer lands
    @State private var detour: Double? = nil

    init(center: CLLocationCoordinate2D, rangeKm: Double, carID: Int) {
        self.center = center
        self.rangeKm = rangeKm
        self.carID = carID
        _camera = State(initialValue: .region(MKCoordinateRegion(
            center: center,
            latitudinalMeters: rangeKm * 2600,
            longitudinalMeters: rangeKm * 2600
        )))
    }

    private var realistic: Double { rangeKm / max(detour ?? 1.4, 1) }

    var body: some View {
        VStack(spacing: 0) {
            Map(position: $camera) {
                MapCircle(center: center, radius: rangeKm * 1000)
                    .foregroundStyle(.clear)
                    .stroke(.green.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                MapCircle(center: center, radius: realistic * 1000)
                    .foregroundStyle(.green.opacity(0.20))
                    .stroke(.green, lineWidth: 2)
                ForEach(chargers) { charger in
                    // a custom annotation instead of Marker: the balloon cannot be made smaller
                    Annotation(charger.name, coordinate: charger.coordinate) {
                        ZStack {
                            Circle().fill(within(charger) ? .red : .secondary)
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 14, height: 14)
                        .shadow(radius: 1)
                    }
                    .annotationTitles(.hidden)
                }
                Annotation("", coordinate: center) {
                    ZStack {
                        Circle().fill(.white)
                        Circle().fill(.blue).padding(3)
                    }
                    .frame(width: 20, height: 20)
                    .shadow(radius: 2)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    legend(color: .green, filled: true,
                           title: String(localized: "Realistic reach"), value: Fmt.distance(realistic, decimals: 0))
                    legend(color: .green.opacity(0.45), filled: false,
                           title: String(localized: "Straight line"), value: Fmt.distance(rangeKm, decimals: 0))
                }
                if !chargers.isEmpty {
                    Text("\(chargers.filter(within).count) of \(chargers.count) Superchargers are within realistic reach. \(SuperchargeClient.attribution)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // a ratio, so the figure is the same in miles
                let shown = detour ?? 1.4
                Text(verbatim: Units.miles
                    ? String(localized: "Roads are not straight. Your own drives cover \(Fmt.number(shown)) mi of road per mile in a straight line, so the filled circle is the honest one.")
                    : String(localized: "Roads are not straight. Your own drives cover \(Fmt.number(shown)) km of road per kilometre in a straight line, so the filled circle is the honest one."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .navigationTitle("Range")
        .navigationBarTitleDisplayMode(.inline)
        .appBackButton()
        .task {
            // the cache shows at once; the two network lookups are independent, so both
            // start now and each updates its own state as soon as it lands
            let key = ChargerCache.key(center, rangeKm)
            let cached = ChargerCache.load(key)
            if let cached { chargers = cached.chargers }
            async let detourLoad = await loadDetourIfNeeded()
            async let chargersLoad = await loadChargersIfNeeded(cached: cached, key: key)
            _ = await (detourLoad, chargersLoad)
        }
    }

    @discardableResult
    private func loadDetourIfNeeded() async -> Bool {
        guard detour == nil else { return false }
        do {
            let value = try await GrafanaClient(baseURL: grafanaURL).detourFactor(carID: carID)
            guard !Task.isCancelled else { return false }
            guard let value else {
                DiagnosticsStore.shared.record(category: "phase", path: "Range",
                                               note: "Grafana complete detour empty")
                return false
            }
            detour = value
            DiagnosticsStore.shared.record(category: "phase", path: "Range", note: "Grafana complete detour")
            return true
        } catch {
            if !Task.isCancelled {
                DiagnosticsStore.shared.record(category: "phase", path: "Range",
                                               note: "Grafana failed detour: \(error.localizedDescription)",
                                               anchor: true)
            }
            return false
        }
    }

    @discardableResult
    private func loadChargersIfNeeded(cached: (chargers: [Supercharger], stale: Bool)?, key: String) async -> Bool {
        guard cached == nil || cached?.stale == true else { return false }
        do {
            let fresh = try await SuperchargeClient().sites(around: center, radiusKm: rangeKm)
            guard !Task.isCancelled else { return false }
            guard !fresh.isEmpty else {
                DiagnosticsStore.shared.record(category: "phase", path: "Range",
                                               note: "Supercharger complete empty")
                return false
            }
            chargers = fresh
            ChargerCache.save(fresh, key)
            DiagnosticsStore.shared.record(category: "phase", path: "Range",
                                           note: "Supercharger complete count=\(fresh.count)")
            return true
        } catch {
            if !Task.isCancelled {
                DiagnosticsStore.shared.record(category: "phase", path: "Range",
                                               note: "Supercharger failed: \(error.localizedDescription)",
                                               anchor: true)
            }
            return false
        }
    }

    // straight-line distance against the realistic ring
    private func within(_ charger: Supercharger) -> Bool {
        CLLocation(latitude: charger.coordinate.latitude, longitude: charger.coordinate.longitude)
            .distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude)) <= realistic * 1000
    }

    private func legend(color: Color, filled: Bool, title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(filled ? color.opacity(0.25) : .clear)
                .overlay(Circle().stroke(color, style: StrokeStyle(lineWidth: 2, dash: filled ? [] : [3, 2])))
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: value)
                    .font(.callout.weight(.semibold).monospacedDigit())
                Text(verbatim: title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
