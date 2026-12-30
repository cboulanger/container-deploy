import AppKit
import DeployCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// One action, with its steps and its whole output
struct Run {
    enum State { case running, done, failed }
    var title: String
    var steps: [String] = []
    var lines: [String] = []
    var state = State.running
    var message = ""
    var offersRollBack = false
    var logFile: URL?
}

/// What a sheet shows
enum Sheet: Identifiable {
    case editor(Profile, isNew: Bool)
    case plan(Plan)
    case logs(Profile, String)
    case output(UUID)
    case delete(Profile)
    case remove(Profile)
    case password(Profile, ControlAction?)
    case importing([ImportItem])
    case exporting(Set<UUID>)

    var id: String {
        switch self {
        case .editor(let p, _): "editor" + p.id.uuidString
        case .plan(let plan): "plan" + plan.profile.id.uuidString
        case .logs(let p, _): "logs" + p.id.uuidString
        case .output(let id): "output" + id.uuidString
        case .delete(let p): "delete" + p.id.uuidString
        case .remove(let p): "remove" + p.id.uuidString
        case .password(let p, _): "password" + p.id.uuidString
        case .importing: "import"
        case .exporting: "export"
        }
    }
}

extension ControlAction {
    var title: String { rawValue.capitalized }
}

@MainActor
final class Model: ObservableObject {
    static let shared = Model()

    @Published private(set) var profiles: [Profile] = []
    /// The user can select several profiles, for example to export them
    @Published var selection: Set<UUID> = []
    @Published private(set) var statuses: [UUID: SiteStatus] = [:]
    @Published private(set) var checking: Set<UUID> = []
    @Published private(set) var updates: [UUID: ImageUpdate] = [:]
    @Published private(set) var runs: [UUID: Run] = [:]
    @Published var sheet: Sheet?
    @Published var problem: String?

    /// New values of secrets, until the next deployment has stored them on the server. Never written to a file
    private var newSecrets: [UUID: [String: String]] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let store: ProfileStore
    private var settings = Settings()
    var ionosKey: IonosKey { IonosKey(settings: settings) }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        store = ProfileStore(directory: support.appendingPathComponent("Container Deploy/Profiles"))
        settings.dnsScript = Bundle.main.path(forResource: "ionos-dns", ofType: "py") ?? ""
        load()
        selectFirst()
        refresh()
        checkImagesAgainAndAgain()
    }

    /// The profile that is shown, if exactly one is selected
    var selected: Profile? { selection.count == 1 ? profiles.first { selection.contains($0.id) } : nil }

    private func selectFirst() { selection = Set(profiles.prefix(1).map(\.id)) }
    var isRunning: Bool { runs.values.contains { $0.state == .running } }
    var servers: [(name: String, profiles: [Profile])] {
        Dictionary(grouping: profiles, by: \.sshHost).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// Two runs on one server could get in each other's way
    func isBusy(_ profile: Profile) -> Bool {
        profiles.contains { $0.sshHost == profile.sshHost && runs[$0.id]?.state == .running }
    }

    func hasNewSecrets(_ profile: Profile) -> Bool { !(newSecrets[profile.id] ?? [:]).isEmpty }

    private func load() {
        let loaded = store.load()
        profiles = loaded.profiles
        if !loaded.problems.isEmpty { problem = loaded.problems.joined(separator: "\n") }
    }

    // MARK: Profiles

    func edit(_ profile: Profile?) {
        var new = Profile()
        // Most sites are on the same server as the one that is selected
        if let selected { new.sshHost = selected.sshHost; new.ipv4 = selected.ipv4; new.ipv6 = selected.ipv6 }
        sheet = .editor(profile ?? new, isNew: profile == nil)
    }

    func duplicate(_ profile: Profile) { sheet = .editor(profile.duplicated(), isNew: true) }

    /// Returns a message if the profile can't be saved
    func save(_ edited: Profile) -> String? {
        if profiles.contains(where: { $0.id != edited.id && $0.domain == edited.domain }) { return "There is a profile for \(edited.domain) already." }
        if edited.hostPort != 0, let other = profiles.first(where: { $0.id != edited.id && $0.sshHost == edited.sshHost && $0.hostPort == edited.hostPort }) {
            return "\(other.domain) uses the port \(edited.hostPort) already."
        }
        var profile = edited, secrets = newSecrets[edited.id] ?? [:]
        for (index, variable) in profile.variables.enumerated() where variable.secret {
            if !variable.value.isEmpty { secrets[variable.name] = variable.value }
            profile.variables[index].value = ""
        }
        do { try store.save(profile) } catch { return error.localizedDescription }
        newSecrets[profile.id] = secrets
        load()
        selection = [profile.id]
        refresh([profile])
        return nil
    }

    func forget(_ profile: Profile) {
        do { try store.delete(profile) } catch { problem = error.localizedDescription }
        newSecrets[profile.id] = nil
        load()
        selection.remove(profile.id)
        if selection.isEmpty { selectFirst() }
    }

    // MARK: Import and export

    /// Shows which profiles to export. Without a choice in the list, all of them
    func askForExport() { sheet = .exporting(selection.count > 1 ? selection : selection.isEmpty ? Set(profiles.map(\.id)) : selection) }

    func export(_ ids: Set<UUID>) {
        let chosen = profiles.filter { ids.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = (chosen.count == 1 ? chosen[0].domain : "Container Deploy profiles") + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try ProfileFile.data(chosen).write(to: url, options: .atomic) } catch { problem = error.localizedDescription }
    }

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        panel.message = "Choose files with profiles of Container Deploy"
        guard panel.runModal() == .OK else { return }
        var found: [Profile] = []
        for url in panel.urls {
            do { found += try ProfileFile.profiles(Data(contentsOf: url)) } catch { problem = "\(url.lastPathComponent): \(error.localizedDescription)"; return }
        }
        sheet = .importing(ImportItem.items(found, present: profiles))
    }

    /// The profile of a site on which something runs stays as it is until that has ended
    func canImport(_ item: ImportItem) -> Bool { item.problems.isEmpty && !item.isSame && !(item.replaces.map { runs[$0.id]?.state == .running } ?? false) }

    func importItems(_ items: [ImportItem]) {
        let chosen = items.filter(canImport)
        for item in chosen {
            do { try store.save(item.profile) } catch { problem = error.localizedDescription; break }
        }
        load()
        let ids = Set(chosen.map(\.profile.id)).intersection(profiles.map(\.id))
        if !ids.isEmpty { selection = ids }
        refresh(profiles.filter { ids.contains($0.id) })
    }

    // MARK: State

    func refresh(_ some: [Profile]? = nil) {
        for (_, group) in Dictionary(grouping: some ?? profiles, by: \.sshHost) {
            let ids = Set(group.map(\.id))
            checking.formUnion(ids)
            let deployer = Deployer(settings: settings)
            Task {
                let found = await deployer.status(group)
                statuses.merge(found) { $1 }
                checking.subtract(ids)
                await checkImages(group)
            }
        }
    }

    /// Asks only the registries, so it needs no connection to a server
    private func checkImages(_ group: [Profile]) async {
        let deployer = Deployer(settings: settings)
        await withTaskGroup(of: (UUID, ImageUpdate).self) { tasks in
            for profile in group {
                guard let status = statuses[profile.id] else { continue }
                tasks.addTask { (profile.id, await deployer.imageUpdate(profile, status)) }
            }
            for await (id, update) in tasks { updates[id] = update }
        }
    }

    /// While the app is open, every hour
    private func checkImagesAgainAndAgain() {
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
                await checkImages(profiles)
            }
        }
    }

    func showLogs(_ profile: Profile) {
        let deployer = Deployer(settings: settings)
        Task {
            do { sheet = .logs(profile, try await deployer.logs(profile)) } catch { problem = error.localizedDescription }
        }
    }

    // MARK: Actions

    func preparePlan(_ profile: Profile) {
        let taken = Set(profiles.filter { $0.sshHost == profile.sshHost && $0.id != profile.id }.map(\.hostPort))
        start(profile, "Preparing the plan") { deployer, _ in
            let plan = try await deployer.plan(profile, taken: taken)
            await MainActor.run { self.sheet = .plan(plan) }
            return "The plan is ready"
        }
    }

    /// Secrets that are neither on the server nor entered in the profile
    func missingSecrets(_ plan: Plan) -> [String] { plan.missingSecrets.filter { newSecrets[plan.profile.id]?[$0] == nil } }

    /// `entered`: values of secrets that were missing
    func deploy(_ plan: Plan, password: SudoPassword, entered: [String: String]) {
        let profile = plan.profile
        let secrets = (newSecrets[profile.id] ?? [:]).merging(entered) { $1 }
        // If the deployment fails, they need not be entered again
        newSecrets[profile.id] = secrets
        // Port and proxy are fixed from now on
        do { try store.save(profile) } catch { problem = error.localizedDescription; return }
        load()
        start(profile, "Deployment", password: plan.needsPassword ? password : nil, canRollBack: true) { deployer, password in
            try await deployer.deploy(plan, password: password, secrets: secrets)
            await MainActor.run { self.newSecrets[profile.id] = nil }
            return "https://\(profile.domain) is deployed"
        }
    }

    /// Asks for the password first if the update needs it
    func askAndUpdate(_ profile: Profile) {
        guard profile.isExternal && profile.updateNeedsPassword else { return update(profile) }
        if Keychain.has(profile.sshHost) { update(profile, password: .saved()) } else { sheet = .password(profile, nil) }
    }

    func update(_ profile: Profile, password: SudoPassword? = nil) {
        start(profile, "Update", password: password, canRollBack: !profile.isExternal) { deployer, password in
            try await deployer.update(profile, password: password) ? "The update is running" : "The newest version was running already"
        }
    }

    /// Asks for the password first if the command needs it
    func askAndControl(_ profile: Profile, _ action: ControlAction) {
        guard profile.controlNeedsPassword else { return control(profile, action) }
        if Keychain.has(profile.sshHost) { control(profile, action, password: .saved()) } else { sheet = .password(profile, action) }
    }

    func control(_ profile: Profile, _ action: ControlAction, password: SudoPassword? = nil) {
        start(profile, action.title, password: password) { deployer, password in
            try await deployer.control(profile, action, password: password)
            return action == .stop ? "The container is stopped" : "The container is running"
        }
    }

    func rollBack(_ profile: Profile) {
        start(profile, "Back to the previous image") { deployer, _ in
            try await deployer.rollBack(profile)
            return "The previous image is running"
        }
    }

    func remove(_ profile: Profile, password: SudoPassword, deleteDNS: Bool, deleteProfile: Bool) {
        start(profile, "Removal", password: profile.proxy == .none ? nil : password) { deployer, password in
            let kept = try await deployer.remove(profile, password: password, deleteDNS: deleteDNS)
            let places = kept.isEmpty ? "It had no data." : "Its data are still on the server:\n" + kept.joined(separator: "\n")
            await MainActor.run {
                if deleteProfile {
                    self.forget(profile)
                    self.problem = "\(profile.domain) is removed. \(places)"
                } else {
                    // The next deployment chooses a port again
                    var kept = profile
                    kept.hostPort = 0
                    do { try self.store.save(kept) } catch { self.problem = error.localizedDescription }
                    self.statuses[profile.id] = nil
                    self.updates[profile.id] = nil
                    self.load()
                }
            }
            return "Removed. \(places)"
        }
    }

    func stop(_ profile: Profile) { tasks[profile.id]?.cancel() }

    private func start(_ profile: Profile, _ title: String, password: SudoPassword? = nil, canRollBack: Bool = false, _ work: @escaping @Sendable (Deployer, String) async throws -> String) {
        guard !isBusy(profile) else { return }
        let id = profile.id
        runs[id] = Run(title: title)
        let deployer = Deployer(settings: settings) { event in
            // The main queue keeps the order
            DispatchQueue.main.async { MainActor.assumeIsolated { Model.shared.add(event, to: id) } }
        }
        tasks[id] = Task {
            var failure: String?, message = ""
            let host = profile.sshHost
            do {
                // Not on the main thread, because macOS may ask whether the app may read it
                let text = try await Task.detached { try password?.value(for: host) ?? "" }.value
                message = try await work(deployer, text)
            } catch { failure = error.localizedDescription }
            if let password { remember(password, host, failure) }
            // Let the last lines arrive
            try? await Task.sleep(nanoseconds: 100_000_000)
            finish(profile, message: message, failure: failure, canRollBack: canRollBack)
        }
    }

    /// Saves a password that sudo has not refused, and forgets a saved one that it has
    private func remember(_ password: SudoPassword, _ host: String, _ failure: String?) {
        do {
            if DeployError.isWrongPassword(failure ?? "") { if password.isSaved { try Keychain.remove(host) }
            } else if password.save && !password.isSaved && !password.text.isEmpty { try Keychain.save(password.text, for: host) }
        } catch { problem = error.localizedDescription }
    }

    private func add(_ event: Event, to id: UUID) {
        switch event {
        case .step(let name): runs[id]?.steps.append(name); runs[id]?.lines.append("== \(name)")
        case .line(let line): runs[id]?.lines.append(line)
        }
    }

    private func finish(_ profile: Profile, message: String, failure: String?, canRollBack: Bool) {
        tasks[profile.id] = nil
        guard var run = runs[profile.id] else { return }
        run.state = failure == nil ? .done : .failed
        run.message = failure ?? message
        // Only if the new container was started
        run.offersRollBack = failure != nil && canRollBack && run.steps.contains("Start the container") && !run.steps.contains { $0.hasPrefix("Set up") }
        run.logFile = write(run, profile)
        runs[profile.id] = run
        if profiles.contains(where: { $0.id == profile.id }) { refresh([profile]) }
    }

    /// Keeps the output of each run on this Mac
    private func write(_ run: Run, _ profile: Profile) -> URL? {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let directory = library.appendingPathComponent("Logs/Container Deploy/\(profile.domain)")
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd-HHmmss"
        let file = directory.appendingPathComponent(format.string(from: Date()) + ".log")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try ([run.title] + run.lines + [run.message]).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            return file
        } catch { return nil }
    }
}
