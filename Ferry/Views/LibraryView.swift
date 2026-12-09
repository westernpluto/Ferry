import SwiftUI

/// The app list. Uses a split view, so it shows the list and the selected app side by side
/// when there's room (iPhone Duo unfolded, landscape on large iPhones) and a stack otherwise.
struct LibraryView: View {
    @EnvironmentObject private var store: PackageStore
    @EnvironmentObject private var signing: SigningStore
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var history: InstallHistory

    @State private var selection: AppPackage.ID?
    @State private var showingImporter = false
    @State private var showingSettings = false
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationTitle("Apps")
                .toolbar { toolbarContent }
        } detail: {
            if let id = selection, let package = store.packages.first(where: { $0.id == id }) {
                PackageDetailView(package: package)
                    .id(package.id)
            } else {
                ContentUnavailableHint(showingImporter: $showingImporter, isEmpty: store.packages.isEmpty)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.ipa, .zip], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task {
                for url in urls { await store.importIPA(from: url) }
                if selection == nil { selection = store.packages.first?.id }
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .alert("Couldn't import", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.lastError ?? "")
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            GetStartedSection(showingImporter: $showingImporter)

            Section {
                ForEach(store.packages) { package in
                    PackageRow(
                        package: package,
                        update: sources.update(for: package),
                        progress: sources.downloads[package.sourceLink?.bundleIdentifier ?? package.container.bundleIdentifier],
                        installs: history.records(for: package).map { (record: $0, status: history.status(of: $0, packages: store.packages, sources: sources)) }
                    )
                        .tag(package.id)
                }
                .onDelete { offsets in
                    for package in offsets.map({ store.packages[$0] }) {
                        if selection == package.id { selection = nil }
                        store.delete(package)
                    }
                }
            }
        }
        .refreshable { await sources.refresh() }
        .overlay {
            if store.packages.isEmpty && signing.isReady && GetStartedSection.isHidden {
                ContentUnavailableHint(showingImporter: $showingImporter, isEmpty: true)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button {
                showingSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if store.isImporting {
                ProgressView()
            } else {
                Button {
                    showingImporter = true
                } label: {
                    Label("Add App", systemImage: "plus")
                }
            }
        }
    }
}

private struct ContentUnavailableHint: View {
    @Binding var showingImporter: Bool
    var isEmpty: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "ferry.fill")
                .font(.system(size: 52))
                .foregroundStyle(.secondary)
            Text(isEmpty ? "Add an app" : "Select an app")
                .font(.title2.bold())
            Text("Add a .ipa file, or get apps from a source in the Sources tab. Its iPhone app and any Apple Watch app inside it are installed together.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            if isEmpty {
                Button {
                    showingImporter = true
                } label: {
                    Label("Add App", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PackageRow: View {
    let package: AppPackage
    var update: SourceStore.Update?
    var progress: Double?
    var installs: [(record: InstallRecord, status: InstallStatus)] = []

    /// "1.2 on iPhone, Living Room" plus what needs doing, if anything.
    private var installLine: (text: String, attention: Bool)? {
        guard !installs.isEmpty else { return nil }
        let places = installs.map { "\($0.record.version) on \($0.record.destination.title)" }.joined(separator: ", ")
        if let status = installs.first(where: { $0.status.needsAttention })?.status, let summary = status.summary {
            return ("\(places) · \(summary)", true)
        }
        return ("Installed: \(places)", false)
    }

    private var platform: String {
        if package.isAppleTVApp { return "Apple TV" }
        return package.watchApps.isEmpty ? "iPhone only" : "iPhone + Watch"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: package.isAppleTVApp ? "appletv.fill" : "shippingbox.fill")
                .font(.title2)
                .frame(width: 36)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(package.title).font(.headline)
                Text("\(package.container.shortVersion) · \(platform)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let installLine {
                    Text(installLine.text)
                        .font(.caption2)
                        .foregroundStyle(installLine.attention ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
                if let progress {
                    ProgressView(value: progress)
                } else if let update {
                    Label("Update: \(update.version.version)", systemImage: "arrow.down.circle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.tint)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// First-run checklist: the three things a new user needs, each opening the right screen and
/// ticking itself off when done. Hides once everything's done, or when dismissed.
private struct GetStartedSection: View {
    @Binding var showingImporter: Bool

    @EnvironmentObject private var store: PackageStore
    @EnvironmentObject private var signing: SigningStore
    @EnvironmentObject private var appleID: AppleIDStore
    @AppStorage(SettingsKey.mode) private var mode: InstallMode = .local
    @AppStorage(SettingsKey.host) private var host = SettingsDefault.host
    @AppStorage(Self.hiddenKey) private var dismissed = false
    @StateObject private var certificate = LocalCertificateSetup()
    @Environment(\.scenePhase) private var scenePhase

    @State private var showingSigning = false
    @State private var showingInstallMethod = false

    private static let hiddenKey = "getStarted.hidden"
    static var isHidden: Bool { UserDefaults.standard.bool(forKey: hiddenKey) }

    private var signingDone: Bool { signing.isReady || appleID.isSignedIn }
    private var installDone: Bool { mode == .remote || certificate.status == .trusted }
    private var appDone: Bool { !store.packages.isEmpty }
    private var allDone: Bool { signingDone && installDone && appDone }

    var body: some View {
        Group {
            if !dismissed && !allDone {
                Section {
                    step(1, "Sign in with your Apple ID", "Free. Or add your own certificate and profiles.", done: signingDone) {
                        showingSigning = true
                    }
                    step(2, "Allow installing from this iPhone", "Create and trust Ferry's certificate. About a minute.", done: installDone) {
                        showingInstallMethod = true
                    }
                    step(3, "Add an app", "Pick an .ipa, or get one in the Sources tab.", done: appDone) {
                        showingImporter = true
                    }
                } header: {
                    HStack {
                        Text("Get Started")
                        Spacer()
                        Button("Hide") { dismissed = true }
                            .font(.caption)
                    }
                }
            }
        }
        .onAppear { certificate.refresh(host: host) }
        .onChange(of: scenePhase) { phase in
            // Trust is turned on in the Settings app; check again on return.
            if phase == .active { certificate.refresh(host: host) }
        }
        .onChange(of: allDone) { done in
            if done { dismissed = true }
        }
        .sheet(isPresented: $showingSigning) {
            NavigationStack {
                SigningSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSigning = false } }
                    }
            }
        }
        .sheet(isPresented: $showingInstallMethod, onDismiss: { certificate.refresh(host: host) }) {
            NavigationStack {
                InstallMethodView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingInstallMethod = false } }
                    }
            }
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String, done: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                    .font(.title2)
                    .foregroundStyle(done ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(done ? Color.secondary : Color.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !done { Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary) }
            }
        }
        .buttonStyle(.plain)
        .disabled(done)
    }
}
