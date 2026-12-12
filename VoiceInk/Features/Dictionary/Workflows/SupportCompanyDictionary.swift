import Combine
import CryptoKit
import Darwin
import Foundation
import Network

/// App-wide read-only Support publication. The private build supplies the grant; the host,
/// route, tenant, response limits and permitted use are fixed by the app.
@MainActor
final class SupportCompanyDictionary: ObservableObject {
    enum State { case loading, unavailable, offline, ready }

    static let shared: SupportCompanyDictionary = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.forit.dictate/SupportPublication", isDirectory: true)
        return SupportCompanyDictionary(capability: bundledCapability(), directory: directory,
                                        transport: SupportCompanyDictionaryTransport(), publish: { snapshot, deadline in
            SharedVocabularyService.shared.setDistributionSnapshot(snapshot, validUntil: deadline)
        })
    }()

    @Published private(set) var state: State = .loading
    @Published private(set) var snapshot: SupportDictionaryPublication?

    static let offlineLifetime: TimeInterval = 24 * 60 * 60
    private let capability: String?
    private let binding: String?
    private let transport: any CompanyDictionaryTransport
    private let disk: DistributionCache?
    private let now: @Sendable () -> Date
    private let publish: (SupportDictionaryPublication?, Date?) -> Void
    private var cached: DistributionCache.Entry?
    private var didRestore = false
    private var reachable: Bool?
    private var recheckAfterFlight = false
    private var retryDelay: UInt64 = 30
    private var retryTask: Task<Void, Never>?
    private var inFlight: Task<Void, Never>?
    private var scheduler: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?

    init(capability: String?, directory: URL, transport: any CompanyDictionaryTransport,
         now: @escaping @Sendable () -> Date = { Date() },
         publish: @escaping (SupportDictionaryPublication?, Date?) -> Void = { _, _ in }) {
        self.capability = capability.flatMap { Self.validCapability($0) ? $0 : nil }
        binding = self.capability.map { DistributionCache.digest(Data($0.utf8)) }
        self.transport = transport
        disk = DistributionCache(directory: directory)
        self.now = now
        self.publish = publish
    }

    /// An in-memory presentation fixture has no transport, filesystem or timer effects.
    init(preview: State, snapshot: SupportDictionaryPublication?) {
        capability = nil
        binding = nil
        transport = SupportCompanyDictionaryTransport()
        disk = nil
        now = { Date() }
        publish = { _, _ in }
        state = preview
        self.snapshot = snapshot
    }

    private struct Grant: Decodable {
        let schemaVersion: Int
        let companyId: String
        let readCapability: String
    }

    private static func validCapability(_ value: String) -> Bool {
        value.hasPrefix("fspk_") && (32...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }

    private static func bundledCapability() -> String? {
        guard let url = Bundle.main.url(forResource: "ForITCompanyDictionaryCapability", withExtension: "plist"),
              let data = try? DistributionCache.read(url, limit: 8192),
              let grant = try? PropertyListDecoder().decode(Grant.self, from: data),
              grant.schemaVersion == 1, grant.companyId == CompanyDictionarySnapshot.supportCompanyID,
              validCapability(grant.readCapability) else { return nil }
        return grant.readCapability
    }

    deinit {
        scheduler?.cancel()
        expiryTask?.cancel()
        inFlight?.cancel()
        monitor?.cancel()
        retryTask?.cancel()
    }

    func start() {
        guard disk != nil, scheduler == nil else { return }
        scheduler = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(nanoseconds: 900_000_000_000) } catch { return }
            }
        }
        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in await self?.networkChanged(isSatisfied: online) }
        }
        monitor = watcher
        watcher.start(queue: DispatchQueue(label: "io.forit.dictate.company-dictionary.reachability"))
    }

    func networkChanged(isSatisfied: Bool) async {
        let previous = reachable
        reachable = isSatisfied
        if !isSatisfied {
            if let cached, isCurrent(cached) { state = .offline }
            return
        }
        // NWPathMonitor may replace one usable interface with another without emitting an offline state.
        if previous != nil && inFlight != nil { recheckAfterFlight = true }
        await refresh()
    }

    func refresh() async {
        guard disk != nil else { return }
        if let inFlight { await inFlight.value; return }
        let task = Task {
            defer { inFlight = nil }
            repeat {
                recheckAfterFlight = false
                await synchronize()
            } while recheckAfterFlight && reachable != false && state != .ready
        }
        inFlight = task
        await task.value
    }

    private func synchronize() async {
        guard let disk else { return }
        guard let capability, let binding else { await discard(); return }
        // Consume the durable offline permit before sending a request which could deny it.
        // After a crash or failed purge, an unvalidated copy cannot be rediscovered at launch.
        let previous: DistributionCache.Entry?
        do { previous = try await disk.take() }
        catch { await discard(); return }
        if !didRestore {
            didRestore = true
            if let entry = previous, entry.binding == binding, isCurrent(entry),
               let loaded = try? decode(entry.body), loaded.version == entry.version {
                install(loaded, entry: entry, state: .offline)
            }
        }
        await expireIfNeeded()
        if reachable == false { await markOffline(); return }
        do {
            let validator = cached?.version
            var response = try await transport.send(.init(endpoint: .distribution, credential: capability,
                                                         etag: validator))
            // Expiry can withdraw the body while revalidation is in flight. A 304
            // cannot restore that lease. Fetch a new body once, without a validator.
            if response.status == 304, let validator, response.body.isEmpty,
               response.header("ETag") == validator, cached.map(isCurrent) != true {
                await discard()
                guard reachable != false else { return }
                response = try await transport.send(.init(endpoint: .distribution, credential: capability,
                                                          etag: nil))
            }
            switch response.status {
            case 200:
                guard response.header("Content-Type")?.split(separator: ";").first?
                    .trimmingCharacters(in: .whitespaces).lowercased() == "application/json",
                      let loaded = try? decode(response.body),
                      response.header("ETag") == loaded.version,
                      snapshot?.version != loaded.version || snapshot == loaded
                else { await discard(); return }
                let entry = DistributionCache.Entry(binding: binding, version: loaded.version,
                                                     checkedAt: now(), body: response.body)
                install(loaded, entry: entry, state: reachable == false ? .offline : .ready)
                resetBackoff()
                await disk.save(entry)
            case 304:
                guard var entry = cached, isCurrent(entry), let snapshot, response.body.isEmpty,
                      response.header("ETag") == entry.version else { await discard(); return }
                entry.checkedAt = now()
                install(snapshot, entry: entry, state: reachable == false ? .offline : .ready)
                resetBackoff()
                await disk.save(entry)
            case 408, 429, 500...599:
                await markOffline()
                scheduleRetry()
            default:
                await discard()
            }
        } catch CompanyDictionaryTransportError.unavailable {
            await markOffline()
            scheduleRetry()
        } catch let error as URLError where error.code != .cancelled {
            await markOffline()
            scheduleRetry()
        } catch {
            await discard()
        }
    }

    private func decode(_ data: Data) throws -> SupportDictionaryPublication {
        guard data.count <= CompanyDictionaryRequest.Endpoint.distribution.maximumBytes else {
            throw CompanyDictionaryTransportError.bodyTooLarge
        }
        return try JSONDecoder().decode(SupportDictionaryPublication.self, from: data)
    }

    private func isCurrent(_ entry: DistributionCache.Entry) -> Bool {
        let age = now().timeIntervalSince(entry.checkedAt)
        return age >= 0 && age < Self.offlineLifetime
    }

    private func install(_ value: SupportDictionaryPublication, entry: DistributionCache.Entry, state: State) {
        let deadline = entry.checkedAt.addingTimeInterval(Self.offlineLifetime)
        publish(value, deadline)
        cached = entry
        snapshot = value
        self.state = state
        expiryTask?.cancel()
        let wait = max(0, min(Self.offlineLifetime, deadline.timeIntervalSince(now())))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) } catch { return }
            await self?.expireIfNeeded()
        }
    }

    func expireIfNeeded() async {
        guard let cached, !isCurrent(cached) else { return }
        await discard()
    }

    private func markOffline() async {
        guard let cached, isCurrent(cached) else { await discard(); return }
        state = .offline
        await disk?.save(cached)
    }

    private func resetBackoff() {
        retryTask?.cancel()
        retryTask = nil
        retryDelay = 30
    }

    private func scheduleRetry() {
        guard scheduler != nil, reachable != false else { return }
        retryTask?.cancel()
        let seconds = retryDelay
        retryDelay = min(seconds * 2, 900)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    private func discard() async {
        expiryTask?.cancel()
        expiryTask = nil
        publish(nil, nil)
        cached = nil
        snapshot = nil
        state = .unavailable
        await disk?.clear()
    }
}

private actor DistributionCache {
    struct Entry: Codable, Sendable {
        let binding: String
        let version: String
        var checkedAt: Date
        let body: Data
        let checksum: String

        init(binding: String, version: String, checkedAt: Date, body: Data) {
            self.binding = binding
            self.version = version
            self.checkedAt = checkedAt
            self.body = body
            self.checksum = DistributionCache.digest(body)
        }
    }

    private let directory: URL
    private let file: URL

    init(directory: URL) {
        self.directory = directory
        file = directory.appendingPathComponent("active-publication.plist")
    }

    nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func read(_ url: URL, limit: Int) throws -> Data {
        let metadata = try FileManager.default.attributesOfItem(atPath: url.path)
        guard metadata[.type] as? FileAttributeType == .typeRegular,
              let size = metadata[.size] as? NSNumber, size.intValue <= limit
        else { throw CompanyDictionaryTransportError.bodyTooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count == size.intValue, data.count <= limit else { throw CompanyDictionaryTransportError.invalidResponse }
        return data
    }

    func take() throws -> Entry? {
        let entry = load()
        try invalidate()
        return entry
    }

    private func invalidate() throws {
        // A failed lookup (e.g. EACCES) is not proof of absence. Never probe
        // the server while a prior offline permit might survive a denial.
        try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            if Darwin.unlink(path) != 0 && errno != ENOENT {
                try Data().write(to: file, options: .atomic)
            }
        }
    }

    private func load() -> Entry? {
        guard let data = try? Self.read(file, limit: CompanyDictionaryRequest.Endpoint.distribution.maximumBytes + 64 * 1024),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.body.count <= CompanyDictionaryRequest.Endpoint.distribution.maximumBytes,
              entry.checksum == Self.digest(entry.body) else { return nil }
        return entry
    }

    func save(_ entry: Entry) {
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(entry)
            try data.write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            var cacheURL = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try cacheURL.setResourceValues(values)
        } catch {
            clear()
        }
    }

    func clear() {
        try? invalidate()
    }
}
