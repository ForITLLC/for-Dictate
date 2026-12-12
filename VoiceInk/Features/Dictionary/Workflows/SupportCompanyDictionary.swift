import Combine
import CryptoKit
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
    @Published private(set) var snapshot: CompanyDictionarySnapshot?

    static let offlineLifetime: TimeInterval = 24 * 60 * 60
    private let capability: String?
    private let binding: String?
    private let transport: any CompanyDictionaryTransport
    private let disk: DistributionCache?
    private let now: @Sendable () -> Date
    private let publish: (CompanyDictionarySnapshot?, Date?) -> Void
    private var cached: DistributionCache.Entry?
    private var didRestore = false
    private var inFlight: Task<Void, Never>?
    private var scheduler: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?

    init(capability: String?, directory: URL, transport: any CompanyDictionaryTransport,
         now: @escaping @Sendable () -> Date = { Date() },
         publish: @escaping (CompanyDictionarySnapshot?, Date?) -> Void = { _, _ in }) {
        self.capability = capability.flatMap { Self.validCapability($0) ? $0 : nil }
        binding = self.capability.map { DistributionCache.digest(Data($0.utf8)) }
        self.transport = transport
        disk = DistributionCache(directory: directory)
        self.now = now
        self.publish = publish
    }

    /// An in-memory presentation fixture has no transport, filesystem or timer effects.
    init(preview: State, snapshot: CompanyDictionarySnapshot?) {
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
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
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
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        monitor = watcher
        watcher.start(queue: DispatchQueue(label: "io.forit.dictate.company-dictionary.reachability"))
    }

    func refresh() async {
        guard disk != nil else { return }
        if let inFlight { await inFlight.value; return }
        let task = Task { await self.synchronize() }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func synchronize() async {
        guard let disk else { return }
        guard let capability, let binding else { await discard(); return }
        if !didRestore {
            didRestore = true
            if let entry = await disk.load(), entry.binding == binding, isCurrent(entry),
               let loaded = try? decode(entry.body), loaded.version == entry.version {
                install(loaded, entry: entry, state: .offline)
            } else {
                await disk.clear()
            }
        }
        if let cached, !isCurrent(cached) { await discard() }
        do {
            let response = try await transport.send(.init(endpoint: .distribution, credential: capability,
                                                          etag: cached?.version))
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
                install(loaded, entry: entry, state: .ready)
                await disk.save(entry)
            case 304:
                guard var entry = cached, let snapshot, response.body.isEmpty,
                      response.header("ETag") == entry.version else { await discard(); return }
                entry.checkedAt = now()
                install(snapshot, entry: entry, state: .ready)
                await disk.save(entry)
            case 408, 429, 500...599:
                await markOffline()
            default:
                await discard()
            }
        } catch CompanyDictionaryTransportError.unavailable {
            await markOffline()
        } catch let error as URLError where error.code != .cancelled {
            await markOffline()
        } catch {
            await discard()
        }
    }

    private func decode(_ data: Data) throws -> CompanyDictionarySnapshot {
        guard data.count <= CompanyDictionaryRequest.Endpoint.distribution.maximumBytes else {
            throw CompanyDictionaryTransportError.bodyTooLarge
        }
        let value = try JSONDecoder().decode(CompanyDictionarySnapshot.self, from: data)
        guard !value.canEdit, value.terms.allSatisfy(\.isActive) else {
            throw CompanyDictionaryTransportError.invalidResponse
        }
        return value
    }

    private func isCurrent(_ entry: DistributionCache.Entry) -> Bool {
        let age = now().timeIntervalSince(entry.checkedAt)
        return age >= 0 && age < Self.offlineLifetime
    }

    private func install(_ value: CompanyDictionarySnapshot, entry: DistributionCache.Entry, state: State) {
        let deadline = entry.checkedAt.addingTimeInterval(Self.offlineLifetime)
        publish(value, deadline)
        cached = entry
        snapshot = value
        self.state = state
        expiryTask?.cancel()
        let wait = max(0, min(Self.offlineLifetime, deadline.timeIntervalSince(now())))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) } catch { return }
            guard let self, let cached = self.cached, !self.isCurrent(cached) else { return }
            await self.discard()
        }
    }

    private func markOffline() async {
        guard let cached, isCurrent(cached) else { await discard(); return }
        state = .offline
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

    func load() -> Entry? {
        guard let data = try? Self.read(file, limit: 1024 * 1024),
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
        // Atomic tombstone is a fallback if unlink fails on a writable existing file.
        if FileManager.default.fileExists(atPath: file.path) {
            do { try FileManager.default.removeItem(at: file) }
            catch { try? Data().write(to: file, options: .atomic) }
        }
    }
}
