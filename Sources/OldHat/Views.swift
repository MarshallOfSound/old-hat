import AppKit
import OldHatCore
import SwiftUI

// MARK: Wording

func timeLeft(_ d: Date) -> String {
    let h = d.timeIntervalSinceNow / 3600
    if h <= 0 { return "Overdue" }
    if h < 1 { return "Under an hour left" }
    if h < 48 { return "\(Int(h)) hour\(Int(h) == 1 ? "" : "s") left" }
    return "\(Int((h / 24).rounded(.up))) days left"
}

func daysLabel(_ n: Int) -> String { n == 0 ? "None" : "\(n) day\(n == 1 ? "" : "s")" }

/// One place that turns an app's state into words, a symbol and a colour.
struct Badge {
    let text: String, symbol: String, color: Color
    @MainActor init(_ app: InstalledApp, _ model: AppModel) {
        let r = model.records[app.id]
        switch model.status(app) {
        case _ where model.mode(app.id) == .ignore: (text, symbol, color) = ("Ignored", "bell.slash", .secondary)
        case _ where model.isBlocked(app): (text, symbol, color) = ("Blocked", "lock.fill", .red)
        case .current: (text, symbol, color) = ("Up to date", "checkmark.circle.fill", .green)
        case .overdue where app.isSystem: (text, symbol, color) = ("Overdue", "exclamationmark.circle.fill", .red)
        case .due(_, let d) where model.mode(app.id) == .block || app.isSystem: (text, symbol, color) = (timeLeft(d), "clock.fill", .orange)
        case .due, .overdue: (text, symbol, color) = ("Update available", "arrow.down.circle.fill", .orange)
        case .unknown where r?.error != nil: (text, symbol, color) = ("Couldn't check", "exclamationmark.triangle.fill", .yellow)
        case .unknown where r?.lastChecked == nil: (text, symbol, color) = ("Not checked yet", "ellipsis.circle", .secondary)
        case .unknown: (text, symbol, color) = ("No update source", "questionmark.circle", .secondary)
        }
    }
}

struct AppIcon: View {
    let app: InstalledApp
    var size: CGFloat = 28
    var body: some View { Image(nsImage: app.icon).resizable().frame(width: size, height: size).accessibilityHidden(true) }
}

struct StatusPill: View {
    let badge: Badge
    var body: some View {
        Label(badge.text, systemImage: badge.symbol)
            .font(.callout.weight(.medium)).foregroundStyle(badge.color)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(badge.color.opacity(0.14), in: .capsule)
    }
}

struct VersionChange: View {
    let from: String, to: String
    var body: some View {
        HStack(spacing: 6) {
            Text(from).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            Text(to)
        }
        .monospacedDigit().lineLimit(1)
        .accessibilityElement(children: .ignore).accessibilityLabel("Installed \(from), latest \(to)")
    }
}

/// "Update" and friends: says what it will actually do, and shows progress while it does it.
struct UpdateButton: View {
    @ObservedObject var model: AppModel
    let app: InstalledApp
    var body: some View {
        if let p = model.phases[app.id] {
            if case .downloading(let f) = p, f > 0 { ProgressView(value: f).progressViewStyle(.circular).controlSize(.small).accessibilityLabel("Downloading") }
            else { ProgressView().controlSize(.small) }
        } else if case Installer.Failure.needsPermission? = model.failures[app.id] as? Installer.Failure {
            Button("Allow…", action: openAppManagement)
        } else if let r = model.route(app) {
            Button(label(r)) { model.update(app) }.help(help(r))
        }
    }
    private func label(_ r: AppModel.Route) -> String {
        switch r { case .install, .package: model.failures[app.id] == nil ? "Update" : "Try Again"; case .store: "App Store"; case .open: "Open"; case .page: "Download"; case .system: "Update…" }
    }
    private func help(_ r: AppModel.Route) -> String {
        switch r {
        case .install: "Download the latest version and replace this one"
        case .package: SilentInstall.isAvailable ? "Download the installer, check it, and install it once you approve" : "Download the installer, check it, and open it for you to approve"
        case .store: "Update in the App Store"
        case .open: "Open \(app.name) so it can update itself"
        case .page: "Go to the download page"
        case .system: "Open Software Update"
        }
    }
}

@MainActor func openAppManagement() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!)
}

@MainActor func progressText(_ p: Installer.Phase) -> String {
    switch p {
    case .downloading(let f): f > 0 ? "Downloading \(Int(f * 100))%" : "Downloading…"
    case .verifying: "Checking signature…"
    case .quitting: "Waiting for it to quit…"
    case .installing: "Installing…"
    case .approving: "Waiting for your approval…"
    case .waiting: "Finish in Installer…"
    }
}

// MARK: Menu bar

struct MenuView: View {
    @ObservedObject var model: AppModel
    var openSettings: (Pane) -> Void
    @Environment(\.dismiss) private var dismiss

    private func show(_ pane: Pane) { dismiss(); openSettings(pane) }

    var body: some View {
        let list = model.outdated
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title(list.count)).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await model.checkAll() } } label: {
                    if model.checking { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.glass).buttonBorderShape(.circle).disabled(model.checking)
                .help("Check for updates").accessibilityLabel("Check for updates")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)

            if list.isEmpty {
                Image(systemName: "checkmark.seal.fill").font(.system(size: 40)).foregroundStyle(.green)
                    .padding(.top, 14).padding(.bottom, 24).accessibilityHidden(true)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(list) { app in MenuRow(model: model, app: app) { show(.app(app.id)) } }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(CGFloat(list.count) * 54, 324))
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            Divider().padding(.horizontal, 16)
            HStack {
                Button("Settings…") { show(.policy) }.keyboardShortcut(",")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.vertical, 11)
        }
        .frame(width: 330)
    }

    private func title(_ n: Int) -> String {
        if model.settings.paused { return "Blocking is paused" }
        return n == 0 ? "Everything is up to date" : "\(n) update\(n == 1 ? "" : "s") needed"
    }
    private var subtitle: String {
        guard let last = model.records.values.compactMap(\.lastChecked).max() else { return "Not checked yet" }
        return -last.timeIntervalSinceNow < 60 ? "Checked just now" : "Checked \(last.formatted(.relative(presentation: .named)))"
    }
}

private struct MenuRow: View {
    @ObservedObject var model: AppModel
    let app: InstalledApp
    var open: () -> Void
    @State private var hovering = false

    var body: some View {
        let badge = Badge(app, model)
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    AppIcon(app: app, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(app.name).fontWeight(.medium).lineLimit(1)
                        if let p = model.phases[app.id] { Text(progressText(p)).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                        else if let e = model.failures[app.id] { Text(e.localizedDescription).font(.caption).foregroundStyle(.red).lineLimit(2) }
                        else { Text(badge.text).font(.caption).foregroundStyle(badge.color) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            UpdateButton(model: model, app: app).buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        }
        .padding(.horizontal, 8)
        .frame(height: 52)
        .background(.primary.opacity(hovering ? 0.08 : 0), in: .rect(cornerRadius: 12))
        .onHover { hovering = $0 }
        .help("\(app.version.display) → \(model.status(app).latest ?? "")")
    }
}

// MARK: Blocked dialog

struct BlockedView: View {
    @ObservedObject var model: AppModel
    let app: InstalledApp
    var update: () -> Void, page: () -> Void, dismiss: () -> Void
    var resized: (CGSize) -> Void

    var body: some View {
        let s = model.status(app), left = model.passesLeft(app.id)
        let hasPage = model.records[app.id]?.updateURL != nil
        // Apps without an updater inside are better served by the download page.
        let pageFirst = hasPage && (app.isStoreApp || !app.selfUpdates || left == 0)
        let route = model.route(app), canInstall = route == .install || route == .package
        VStack(spacing: 0) {
            AppIcon(app: app, size: 84)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "lock.fill").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 28, height: 28).background(.red.gradient, in: .circle).accessibilityHidden(true)
                }
                .padding(.bottom, 14)
            Text("Update \(app.name) to open it").font(.title2.weight(.bold)).multilineTextAlignment(.center)
            if let latest = s.latest { VersionChange(from: app.version.display, to: latest).font(.title3).padding(.top, 8) }
            if let d = s.deadline {
                Text("Due \(d.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary).padding(.top, 4)
            }
            VStack(spacing: 8) {
                if let p = model.phases[app.id] {
                    VStack(spacing: 8) {
                        if case .downloading(let f) = p, f > 0 { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                        Text(progressText(p)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .padding(.vertical, 12)
                } else if canInstall {
                    if let e = model.failures[app.id] {
                        Text(e.localizedDescription).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }
                    if case Installer.Failure.needsPermission? = model.failures[app.id] as? Installer.Failure { primary("Allow in System Settings", openAppManagement) }
                    else { primary(model.failures[app.id] == nil ? (route == .package && !SilentInstall.isAvailable ? "Download Update" : "Update and Open") : "Try Again") { model.update(app) } }
                    if app.selfUpdates, left > 0 { secondary("Open for \(AppModel.passMinutes) Minutes", update) }
                    else if hasPage { secondary("Go to Download Page", page) }
                } else if pageFirst {
                    primary(app.isStoreApp ? "Update in App Store" : "Get the Update", page)
                    if !app.isStoreApp, left > 0 { secondary("Open for \(AppModel.passMinutes) Minutes", update) }
                } else {
                    primary("Open for \(AppModel.passMinutes) Minutes to Update", update).disabled(left == 0)
                    if hasPage { secondary("Go to Download Page", page) }
                }
                secondary("Not Now", dismiss).keyboardShortcut(.cancelAction)
            }
            .controlSize(.extraLarge).buttonBorderShape(.capsule)
            .padding(.top, 22)
            if !app.isStoreApp, !canInstall || app.selfUpdates, model.phases[app.id] == nil {
                Text(left == 0 ? "You've used today's \(AppModel.passesPerDay) update windows."
                               : "\(left) update window\(left == 1 ? "" : "s") left today. \(app.name) will be asked to quit if it isn't updated in time.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 14)
            }
        }
        .padding(28)
        .frame(width: 350)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
        .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
        .padding(40) // room for the shadow
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
    }

    private func primary(_ t: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Text(t).frame(maxWidth: .infinity) }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
    }
    private func secondary(_ t: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Text(t).frame(maxWidth: .infinity) }.buttonStyle(.glass)
    }
}

// MARK: Settings

enum Pane: Hashable { case policy, app(String) }

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var query = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $model.pane) {
                if query.isEmpty { Label("Policy", systemImage: "calendar.badge.clock").tag(Pane.policy) }
                section("Needs Updating") { model.mode($0.id) != .ignore && model.status($0).latest != nil }
                section("Up to Date") { model.mode($0.id) != .ignore && model.status($0) == .current }
                section("Not Tracked") { model.mode($0.id) != .ignore && model.status($0) == .unknown }
                section("Ignored") { model.mode($0.id) == .ignore }
            }
            .searchable(text: $query, placement: .sidebar, prompt: "Search apps")
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 320)
        } detail: {
            switch model.pane {
            case .app(let id): if let a = model.apps.first(where: { $0.id == id }) { AppDetail(model: model, app: a).id(id) }
                else { ContentUnavailableView("This app is no longer installed", systemImage: "app.dashed") }
            default: PolicyPane(model: model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.checkAll() } } label: { Label("Check for Updates", systemImage: "arrow.clockwise") }
                    .disabled(model.checking).help("Check all apps for updates")
            }
        }
        .frame(minWidth: 720, minHeight: 480)
    }

    @ViewBuilder private func section(_ title: String, _ match: (InstalledApp) -> Bool) -> some View {
        let apps = model.apps.filter { match($0) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
        if !apps.isEmpty {
            Section(title) {
                ForEach(apps) { app in
                    let b = Badge(app, model)
                    HStack(spacing: 8) {
                        AppIcon(app: app, size: 22)
                        Text(app.name).lineLimit(1)
                        Spacer(minLength: 4)
                        if model.status(app).latest != nil || model.records[app.id]?.error != nil {
                            Image(systemName: b.symbol).foregroundStyle(b.color).help(b.text).accessibilityLabel(b.text)
                        }
                    }
                    .tag(Pane.app(app.id))
                }
            }
        }
    }
}

struct PolicyPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let tracked = model.apps.filter { model.records[$0.id]?.source != nil }.count
        Form {
            Section {
                HStack(spacing: 0) {
                    stat(model.outdated.count, "need updating", model.outdated.isEmpty ? .primary : .orange)
                    Divider()
                    stat(model.blockedCount, "blocked", model.blockedCount == 0 ? .primary : .red)
                    Divider()
                    stat(tracked, "of \(model.apps.count) tracked", .primary)
                }
                .padding(.vertical, 6)
            }
            Section {
                Picker("When an app is out of date", selection: $model.settings.policy.mode) {
                    Text("Block it after the deadline").tag(Mode.block)
                    Text("Only remind me").tag(Mode.warn)
                }
                LabeledContent("Time allowed to update") {
                    HStack(spacing: 8) {
                        Text(daysLabel(model.settings.policy.graceDays)).monospacedDigit()
                        Stepper("Time allowed to update", value: $model.settings.policy.graceDays, in: 0...90).labelsHidden()
                    }
                }
                .disabled(model.settings.policy.mode == .warn)
                Toggle(isOn: $model.settings.paused) {
                    Text("Pause blocking")
                    Text("Every app opens normally until you turn this off.")
                }
                if LaunchBlocker.isIncluded || ProcessInfo.processInfo.environment["OLDHAT_DEMO"] != nil { BlockerRow(model: model, blocker: model.blocker) }
            } footer: {
                Footnote("The clock starts with the first update you miss, and later updates don't restart it. Apps that are already open aren't closed.")
            }
            Section("Checking") {
                Picker("Check for updates", selection: $model.settings.checkHours) {
                    ForEach([1, 4, 12, 24], id: \.self) { Text($0 == 1 ? "Every hour" : $0 == 24 ? "Every day" : "Every \($0) hours").tag($0) }
                }
                Toggle(isOn: $model.settings.useRegistry) {
                    Text("Use Homebrew's version list as a fallback")
                    Text("Only for apps whose maker has no update feed. Homebrew isn't used to install anything.")
                }
            }
            Section {
                Toggle(isOn: Binding(get: { model.opensAtLogin }, set: { model.opensAtLogin = $0 })) {
                    Text("Open at login")
                    Text(model.settings.blockBeforeOpening ? "Needed to check for updates and explain what's blocked." : "Old Hat can only block apps while it's running.")
                }
            } footer: { Footnote("Knows where to find updates for \(model.checker.catalog.count.formatted()) apps.") }
            SelfUpdateSection(model: model, updater: model.updater)
        }
        .formStyle(.grouped)
        .navigationTitle("Policy")
    }

    private func stat(_ n: Int, _ label: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(n)").font(.system(size: 30, weight: .semibold, design: .rounded)).foregroundStyle(color).contentTransition(.numericText())
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
}

/// The switch for stopping apps before they open, and whatever macOS still needs from you.
private struct BlockerRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var blocker: LaunchBlocker

    var body: some View {
        Toggle(isOn: $model.settings.blockBeforeOpening) {
            Text("Stop apps before they open")
            Text("Otherwise a blocked app may appear for a moment before it's closed. Works even when Old Hat isn't running.")
        }
        switch blocker.state {
        case .off, .on: EmptyView()
        case .starting: LabeledContent("Turning on…") { ProgressView().controlSize(.small) }
        case .needsApproval: step("Allow Old Hat's extension", "In System Settings, turn on Old Hat under Endpoint Security Extensions.")
        case .needsDiskAccess: step("Give it Full Disk Access", "macOS requires this for anything that can stop apps opening. Old Hat doesn't read your files.")
        case .failed(let why):
            LabeledContent { Button("Try Again") { blocker.turnOn() } } label: { Text("Couldn't turn this on"); Text(why) }
        }
    }

    private func step(_ title: String, _ detail: String) -> some View {
        LabeledContent { Button("Open Settings") { blocker.openApprovalSettings() } } label: { Text(title); Text(detail) }
    }
}

struct SelfUpdateSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: SelfUpdater

    var body: some View {
        Section("Old Hat") {
            LabeledContent {
                switch updater.state {
                case .checking, .working: ProgressView().controlSize(.small)
                default:
                    if updater.repository == nil { EmptyView() }
                    else if updater.available != nil { Button("Update and Reopen") { Task { await updater.install() } } }
                    else { Button("Check Now") { Task { await updater.check() } } }
                }
            } label: {
                Text("Version \(updater.version)")
                Text(status)
            }
            if updater.repository != nil {
                Toggle("Update Old Hat automatically", isOn: $model.settings.automaticUpdates)
                Toggle(isOn: $model.settings.betaUpdates) {
                    Text("Get beta versions")
                    Text("New features sooner, with more rough edges.")
                }
                .onChange(of: model.settings.betaUpdates) { Task { await updater.check() } }
            }
        }
    }

    private var status: String {
        switch updater.state {
        case .checking: "Checking for updates…"
        case .working(let p): progressText(p)
        case .failed(let why): why
        case .idle:
            if let v = updater.available?.version { "Version \(v) is ready to install." }
            else if updater.repository == nil { "This is a development build, so it doesn't update itself." }
            else if updater.lastChecked == nil { "Not checked yet." } else { "Up to date." }
        }
    }
}

struct Footnote: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AppDetail: View {
    @ObservedObject var model: AppModel
    let app: InstalledApp
    @State private var feed = ""
    @State private var showFeed = false

    private func override<T>(_ key: WritableKeyPath<Override, T>) -> Binding<T> {
        Binding(get: { (model.settings.overrides[app.id] ?? Override())[keyPath: key] }, set: { v in
            var o = model.settings.overrides[app.id] ?? Override()
            o[keyPath: key] = v
            model.settings.overrides[app.id] = o.isEmpty ? nil : o
        })
    }

    var body: some View {
        let r = model.records[app.id], s = model.status(app)
        Form {
            Section {
                HStack(spacing: 14) {
                    AppIcon(app: app, size: 64)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(app.name).font(.title2.weight(.bold))
                        StatusPill(badge: Badge(app, model))
                    }
                    Spacer()
                    if s.latest != nil { UpdateButton(model: model, app: app).buttonStyle(.glassProminent).controlSize(.large) }
                }
                .padding(.vertical, 4)
                if let p = model.phases[app.id] { Text(progressText(p)).foregroundStyle(.secondary).monospacedDigit() }
                else if let e = model.failures[app.id] {
                    Label(e.localizedDescription, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    if r?.updateURL != nil { Button("Go to Download Page") { model.openUpdatePage(app) } }
                }
            }
            Section {
                LabeledContent("Version") {
                    if let l = s.latest { VersionChange(from: app.version.display, to: l) } else { Text(app.version.display).monospacedDigit() }
                }
                if let d = s.deadline, model.mode(app.id) == .block || app.isSystem {
                    LabeledContent("Deadline", value: d.formatted(date: .abbreviated, time: .shortened))
                }
                if model.isExploited(app.id) {
                    Label("Fixes a flaw attackers are already using", systemImage: "exclamationmark.shield.fill").foregroundStyle(.red)
                }
                LabeledContent("Checked using", value: r?.source ?? "Nothing found")
                if let e = r?.error { LabeledContent("Last check failed", value: e) }
            }
            Section {
                Picker("When out of date", selection: override(\.mode)) {
                    Text(app.isSystem ? "Remind me" : "Use my policy").tag(Mode?.none)
                    Divider()
                    if !app.isSystem {
                        Text("Block").tag(Mode?.some(.block))
                        Text("Only remind me").tag(Mode?.some(.warn))
                    }
                    Text("Ignore").tag(Mode?.some(.ignore))
                }
                Picker("Time allowed", selection: override(\.graceDays)) {
                    Text("Use my policy").tag(Int?.none)
                    Divider()
                    ForEach([0, 1, 2, 3, 5, 7, 14, 30], id: \.self) { Text(daysLabel($0)).tag(Int?.some($0)) }
                }
                .disabled(model.mode(app.id) != .block && !app.isSystem)
            } footer: {
                if app.isSystem { Footnote("Old Hat reminds you every day once this is overdue. It can't block macOS itself, and it only counts updates to the version you're on, not upgrades to the next one.") }
                if r?.trusted == false {
                    Footnote("This App Store listing is shared with iPhone, where versions can run ahead of the Mac, so your policy only reminds you. Choose Block to enforce it anyway.")
                }
            }
            if !app.isSystem { Section(isExpanded: $showFeed) {
                TextField("Address", text: $feed, prompt: Text("https://…"))
                HStack {
                    Footnote("A Sparkle appcast, GitHub repository, electron-builder manifest, or JSON file with a version field.")
                    Button("Save and Check") {
                        let f = feed.trimmingCharacters(in: .whitespaces)
                        override(\.feedURL).wrappedValue = f.isEmpty ? nil : f
                        Task { await model.check([app]) }
                    }
                }
            } header: { Text("Custom Update Source") } }
        }
        .formStyle(.grouped)
        .navigationTitle(app.name)
        .onAppear {
            feed = model.settings.overrides[app.id]?.feedURL ?? ""
            showFeed = !feed.isEmpty || r?.source == nil
        }
    }
}
