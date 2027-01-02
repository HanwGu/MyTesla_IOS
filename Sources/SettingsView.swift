import SwiftUI
import UIKit

struct SettingsView: View {
    @AppStorage(Pref.server.key) private var serverURL = Pref.server.value
    @AppStorage(Pref.grafana.key) private var grafanaURL = Pref.grafana.value
    @AppStorage(Pref.teslamate.key) private var teslamateURL = Pref.teslamate.value
    @AppStorage(Pref.carID.key) private var carID = Pref.carID.value
    @AppStorage(Pref.tessieToken.key) private var tessieToken = Pref.tessieToken.value
    @AppStorage(Pref.tessieTokenVerified.key) private var tessieTokenVerified = Pref.tessieTokenVerified.value
    @AppStorage(Pref.distanceUnit.key) private var distanceUnit = Pref.distanceUnit.value
    @AppStorage(Pref.temperatureUnit.key) private var temperatureUnit = Pref.temperatureUnit.value
    @AppStorage(Pref.currency.key) private var currency = Pref.currency.value
    @AppStorage(Pref.demoMode.key) private var demoMode = Pref.demoMode.value
    @AppStorage(Pref.requestTimeout.key) private var requestTimeout = Pref.requestTimeout.value

    @FocusState private var editing: Bool

    @State private var cars: [Car] = []
    @State private var testResult: String?
    @State private var grafanaResult: String?
    @State private var tessieResult: String?
    @State private var replacingToken = false
    @State private var diagnosticsEnabled = DiagnosticsStore.shared.isEnabled
    @State private var shareText = ""
    @State private var showingShare = false

    // the server field edits a draft: a write-through per keystroke would flip
    // Demo.isActive mid-word and RootView's id would throw the keyboard out
    @State private var serverDraft = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // reads the ACTIVE state: on a first launch with no server the
                    // mode is on by itself, and stays until an address arrives below
                    Toggle("Demo mode", isOn: Binding(
                        get: { Demo.isActive },
                        set: { demoMode = $0 }
                    ))
                    .disabled(serverURL.isEmpty)
                } footer: {
                    Text("Built-in example data instead of a server. The app starts here until a TeslaMate API address is in place.")
                }

                Section {
                    TextField("http://server:8080" as String, text: $serverDraft)
                        .keyboardType(.URL)
                        .focused($editing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { commitServer() }
                    Button("Test connection") {
                        ServerCheck.shared.forget()
                        Task { await testConnection() }
                    }
                    if let testResult {
                        Text(verbatim: testResult)
                            .font(.footnote)
                            .foregroundStyle(testResult.hasPrefix("✓") ? .green : .red)
                    }
                } header: {
                    Text(verbatim: "TeslaMate API")
                } footer: {
                    Text("The teslamateapi container. Drives, charges and vehicle status all come from here.")
                }

                Section {
                    TextField("http://server:3000" as String, text: $grafanaURL)
                        .keyboardType(.URL)
                        .focused($editing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: grafanaURL) { grafanaResult = nil }
                    if !grafanaURL.isEmpty {
                        Button("Test connection") {
                            ServerCheck.shared.forget()
                            Task { await testGrafana() }
                        }
                    }
                    if let grafanaResult {
                        Text(verbatim: grafanaResult)
                            .font(.footnote)
                            .foregroundStyle(grafanaResult.hasPrefix("✓") ? .green : .red)
                    }
                } header: {
                    Text(verbatim: "Grafana")
                } footer: {
                    Text("Fills in what the TeslaMate API lacks: the model name, battery health, countries, the visited places map, tyre pressure history, peak charging power and parts of Statistics and the timeline. Grafana has to allow anonymous access (GF_AUTH_ANONYMOUS_ENABLED=true).")
                }

                Section {
                    TextField("http://server:4000" as String, text: $teslamateURL)
                        .keyboardType(.URL)
                        .focused($editing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text(verbatim: "TeslaMate")
                } footer: {
                    Text("Used for editing charge costs.")
                }

                Section {
                    Picker("Request timeout", selection: $requestTimeout) {
                        ForEach(Pref.requestTimeoutChoices, id: \.self) { seconds in
                            Text(verbatim: "\(seconds) s").tag(seconds)
                        }
                    }
                } header: {
                    Text(verbatim: "Connection")
                } footer: {
                    Text("How long to wait for TeslaMate API, Grafana and the other online lookups. Raise this on a slow or emulated server; 60 seconds is the default.")
                }

                if cars.count > 1 {
                    Section("Car") {
                        Picker("Car", selection: $carID) {
                            ForEach(cars) { car in
                                Text(car.name).tag(car.carId)
                            }
                        }
                    }
                }

                Section {
                    // a key that has passed a test is shown as dots, so the raw
                    // value stays out of screenshots; editing resets the proof
                    if tessieTokenVerified && !replacingToken && !tessieToken.isEmpty {
                        HStack {
                            Text(verbatim: String(repeating: "•", count: 24))
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Replace") { replacingToken = true }
                        }
                    } else {
                        TextField(String(localized: "API key"), text: $tessieToken)
                            .focused($editing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .font(.footnote.monospaced())
                            .onChange(of: tessieToken) {
                                tessieTokenVerified = false
                                tessieResult = nil
                            }
                        if !tessieToken.isEmpty {
                            Button("Test connection") {
                                Task { await testTessie() }
                            }
                        }
                    }
                    if let tessieResult {
                        Text(verbatim: tessieResult)
                            .font(.footnote)
                            .foregroundStyle(tessieResult.hasPrefix("✓") ? .green : .red)
                    }
                } header: {
                    Text(verbatim: "Tessie")
                } footer: {
                    Text("Optional. Fills in charging costs that TeslaMate lacks, for example Superchargers, and the battery temperature. The key is stored on this device only.")
                }

                Section {
                    Picker("Distance", selection: $distanceUnit) {
                        Text("Kilometres").tag("km")
                        Text("Miles").tag("mi")
                    }
                    Picker("Temperature", selection: $temperatureUnit) {
                        Text("Celsius").tag("C")
                        Text("Fahrenheit").tag("F")
                    }
                    // a hundred and sixty currencies are a list to push, not a menu to unfold
                    Picker("Currency", selection: $currency) {
                        ForEach(Currency.choices, id: \.code) { choice in
                            Text(verbatim: "\(choice.name) (\(choice.code))").tag(choice.code)
                        }
                    }
                    .pickerStyle(.navigationLink)
                } footer: {
                    Text("The region sets the defaults. TeslaMate's data is metric and its costs carry no currency; this only changes what is shown.")
                }

                Section {
                    Toggle("Diagnostic logging", isOn: Binding(
                        get: { diagnosticsEnabled },
                        set: { enabled in
                            diagnosticsEnabled = enabled
                            DiagnosticsStore.shared.setEnabled(enabled)
                        }
                    ))
                    Button("Export diagnostics") {
                        shareText = DiagnosticsStore.shared.exportText()
                        showingShare = true
                    }
                } header: {
                    Text("Diagnostics")
                } footer: {
                    Text("Off by default. Keeps the last 500 events and 50 errors in memory only; nothing is written to disk, and tokens or query values are never recorded.")
                }

                Section {
                    NavigationLink("About EVLog") { AboutView() }
                }

                Section {
                    Text(verbatim: AppInfo.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowBackground(Color.clear)
                }
            }
            .sheet(isPresented: $showingShare) {
                ShareSheet(items: [shareText])
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { editing = false }
                }
            }
            .task { await loadCars() }
            .onAppear { serverDraft = serverURL }
            .onDisappear { commitServer() }
            .onChange(of: editing) { _, focused in
                if !focused { commitServer() }
            }
        }
    }

    private func commitServer() {
        if serverURL != serverDraft { serverURL = serverDraft }
    }

    private func testConnection() async {
        do {
            // the test is about the address on screen, never the demo data
            let cars = try await APIClient(baseURL: serverDraft, demo: false).cars()
            self.cars = cars
            let names = cars.map(\.name).joined(separator: ", ")
            testResult = String(localized: "✓ Connected – found \(names)")
            DiagnosticsStore.shared.record(category: "phase", path: "Settings",
                                           note: "API complete cars=\(cars.count)")
            // a proven address counts as configured - on a first run this alone
            // lifts the app out of the demo. the pause lets the green line land
            try? await Task.sleep(for: .seconds(1))
            commitServer()
        } catch {
            testResult = "✗ \(error.localizedDescription)"
            DiagnosticsStore.shared.record(category: "phase", path: "Settings",
                                           note: "API failed: \(error.localizedDescription)", anchor: true)
        }
    }

    private func testGrafana() async {
        do {
            await GrafanaClient.invalidateDatasourceCache(for: grafanaURL)
            await GrafanaClient.invalidateResponseCache()
            try await GrafanaClient(baseURL: grafanaURL, demo: false).test()
            grafanaResult = String(localized: "✓ Connected – Grafana can read the TeslaMate database")
            DiagnosticsStore.shared.record(category: "phase", path: "Settings", note: "Grafana complete")
        } catch {
            grafanaResult = "✗ \(error.localizedDescription)"
            DiagnosticsStore.shared.record(category: "phase", path: "Settings",
                                           note: "Grafana failed: \(error.localizedDescription)", anchor: true)
        }
    }

    private func loadCars() async {
        cars = (try? await APIClient(baseURL: serverURL, demo: false).cars()) ?? []
        // a lone car with an id other than the saved one would otherwise leave the app on a 404 with no picker
        if !cars.isEmpty, !cars.contains(where: { $0.carId == carID }) {
            carID = cars[0].carId
        }
    }

    private func testTessie() async {
        do {
            let vehicles = try await TessieClient(token: tessieToken).vehicles()
            let names = vehicles.compactMap { $0.lastState?.displayName ?? $0.vin }.joined(separator: ", ")
            tessieResult = String(localized: "✓ Connected – found \(names)")
            tessieTokenVerified = true
            replacingToken = false
            DiagnosticsStore.shared.record(category: "phase", path: "Settings",
                                           note: "Tessie complete vehicles=\(vehicles.count)")
        } catch {
            tessieResult = "✗ \(error.localizedDescription)"
            tessieTokenVerified = false
            DiagnosticsStore.shared.record(category: "phase", path: "Settings",
                                           note: "Tessie failed: \(error.localizedDescription)", anchor: true)
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
