import Combine
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Network

/// Persist a sleep-inclusive clock only within the boot in which it was read.
/// A wall clock alone cannot establish the remaining allowance after relaunch.
struct SupportBootTime: Codable, Sendable {
    let session: UUID
    let seconds: TimeInterval

    private static let bootSession: UUID? = {
        var buffer = [CChar](repeating: 0, count: 64)
        var size = buffer.count
        let result = buffer.withUnsafeMutableBytes {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, size > 0, size <= buffer.count, buffer[size - 1] == 0 else { return nil }
        return UUID(uuidString: String(cString: buffer))
    }()

    static func current() -> Self? {
        var scale = mach_timebase_info_data_t()
        guard let bootSession, mach_timebase_info(&scale) == KERN_SUCCESS,
              scale.numer > 0, scale.denom > 0 else { return nil }
        let seconds = Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1e9
        return Self(session: bootSession, seconds: seconds)
    }

    func elapsed(to current: Self?) -> TimeInterval? {
        guard let current, session == current.session, seconds >= 0, current.seconds >= seconds else { return nil }
        return current.seconds - seconds
    }
}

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
            SharedVocabularyService.shared.setDistributionSnapshot(snapshot, validity: deadline)
        })
    }()

    @Published private(set) var state: State = .loading
    @Published private(set) var snapshot: SupportDictionaryPublication?

    static let offlineLifetime = PublicationValidity.lifetime
    private var validity: PublicationValidity?
    private let capability: String?
    private let binding: String?
    private let transport: any CompanyDictionaryTransport
    private let disk: DistributionCache?
    private let now: @Sendable () -> Date
    private let publish: (SupportDictionaryPublication?, PublicationValidity?) -> Void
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
    private var clockObserver: AnyCancellable?
    private let bootTime: @Sendable () -> SupportBootTime?

    init(capability: String?, directory: URL, transport: any CompanyDictionaryTransport,
         now: @escaping @Sendable () -> Date = { Date() },
         bootTime: @escaping @Sendable () -> SupportBootTime? = { SupportBootTime.current() },
         publish: @escaping (SupportDictionaryPublication?, PublicationValidity?) -> Void = { _, _ in }) {
        self.capability = capability.flatMap { Self.validCapability($0) ? $0 : nil }
        binding = self.capability.map { DistributionCache.digest(Data($0.utf8)) }
        self.transport = transport
        disk = DistributionCache(directory: directory)
        self.now = now
        self.bootTime = bootTime
        self.publish = publish
    }

    /// An in-memory presentation fixture has no transport, filesystem or timer effects.
    init(preview: State, snapshot: SupportDictionaryPublication?) {
        capability = nil
        binding = nil
        transport = SupportCompanyDictionaryTransport()
        disk = nil
        now = { Date() }
        bootTime = { nil }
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
        value.hasPrefix("fspk_") && (32...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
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
        clockObserver = NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.expireIfNeeded() }
            }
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
            await expireIfNeeded()
            if let cached, isCurrent(cached) { state = .offline }
            return
        }
        // NWPathMonitor may replace one usable interface with another without emitting an offline state.
        if previous != nil && inFlight != nil {
            recheckAfterFlight = true
            return
        }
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
            } while recheckAfterFlight && reachable != false
        }
        inFlight = task
        await task.value
    }

    private func synchronize() async {
        guard let disk else { return }
        // A second running copy must neither probe nor revive this owner's permit.
        guard await disk.acquireOwnership() else {
            withdraw()
            return
        }
        guard let capability, let binding else { await discard(); return }
        // Consume the durable offline permit before sending a request which could deny it.
        // After a crash or failed purge, an unvalidated copy cannot be rediscovered at launch.
        let previous: DistributionCache.Entry?
        do { previous = try await disk.take() }
        catch { await discard(); return }
        if !didRestore {
            didRestore = true
            // Count time spent decoding or suspended after sampling either clock.
            let instant = ContinuousClock().now
            let sampledAt = now()
            if let entry = previous, entry.binding == binding,
               let elapsed = entry.bootTime?.elapsed(to: bootTime()), elapsed < Self.offlineLifetime,
               sampledAt >= entry.checkedAt, sampledAt.timeIntervalSince(entry.checkedAt) < Self.offlineLifetime,
               let loaded = try? decode(entry.body), loaded.version == entry.version {
                let window = PublicationValidity(checkedAt: entry.checkedAt, now: sampledAt,
                                                 elapsed: elapsed, instant: instant)
                if window.permits(now()) {
                    install(loaded, entry: entry, state: .offline, window: window)
                }
            }
        }
        await expireIfNeeded()
        if reachable == false { await markOffline(); return }
        do {
            guard await disk.ownsDirectory() else { withdraw(); return }
            let validator = cached?.version
            var response = try await transport.send(.init(endpoint: .distribution, credential: capability,
                                                         etag: validator))
            guard await disk.ownsDirectory() else { withdraw(); return }
            if response.status == 304 {
                guard let validator, response.body.isEmpty, response.header("ETag") == validator else {
                    await discard()
                    return
                }
                // Decide once after ownership validation, with no suspension
                // between testing the old window and installing the new one.
                let (baseline, instant, checkedAt) = validationSample()
                if var entry = cached, let snapshot, entry.version == validator,
                   validity?.permits(checkedAt, instant: instant) == true {
                    entry.checkedAt = checkedAt
                    entry.bootTime = baseline
                    let window = PublicationValidity(checkedAt: checkedAt, now: checkedAt, instant: instant)
                    install(snapshot, entry: entry, state: reachable == false ? .offline : .ready, window: window)
                    resetBackoff()
                    if !(await disk.save(entry)) { withdraw() }
                    return
                }
                // The matching body expired in flight. Only a fresh 200 can
                // restore access. Another 304 goes to the rejection path below.
                await discard()
                guard reachable != false, await disk.ownsDirectory() else { return }
                response = try await transport.send(.init(endpoint: .distribution, credential: capability,
                                                          etag: nil))
                guard await disk.ownsDirectory() else { withdraw(); return }
            }
            switch response.status {
            case 200:
                guard response.header("Content-Type")?.split(separator: ";").first?
                    .trimmingCharacters(in: .whitespaces).lowercased() == "application/json",
                      let loaded = try? decode(response.body),
                      response.header("ETag") == loaded.version,
                      snapshot?.version != loaded.version || snapshot == loaded
                else { await discard(); return }
                let (baseline, instant, checkedAt) = validationSample()
                let entry = DistributionCache.Entry(binding: binding, version: loaded.version,
                                                     checkedAt: checkedAt, bootTime: baseline, body: response.body)
                let window = PublicationValidity(checkedAt: checkedAt, now: checkedAt, instant: instant)
                install(loaded, entry: entry, state: reachable == false ? .offline : .ready, window: window)
                resetBackoff()
                if !(await disk.save(entry)) { withdraw() }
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

    /// Sample the durable baseline first on both 200 and 304. A suspension
    /// between clock reads must never give a restarted client extra time.
    private func validationSample() -> (SupportBootTime?, ContinuousClock.Instant, Date) {
        let baseline = bootTime()
        let instant = ContinuousClock().now
        return (baseline, instant, now())
    }

    private func isCurrent(_ entry: DistributionCache.Entry) -> Bool {
        let date = now()
        let age = date.timeIntervalSince(entry.checkedAt)
        return validity?.permits(date) == true && age >= 0 && age < Self.offlineLifetime
    }

    private func install(_ value: SupportDictionaryPublication, entry: DistributionCache.Entry, state: State,
                         window: PublicationValidity) {
        validity = window
        publish(value, window)
        cached = entry
        snapshot = value
        self.state = state
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(until: window.deadline, clock: .continuous) } catch { return }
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
        if await disk?.save(cached) != true { withdraw() }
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

    private func withdraw() {
        expiryTask?.cancel()
        expiryTask = nil
        validity = nil
        publish(nil, nil)
        cached = nil
        snapshot = nil
        state = .unavailable
    }

    private func discard() async {
        withdraw()
        await disk?.clear()
    }
}

/// Check the reference that will receive the metadata, even if its original
/// path has since been restored to the expected directory.
enum PublicationBackup {
    static func exclude(_ reference: CFURL, folder: Int32, sibling: URL) throws {
        var held = stat(), adjacent = stat()
        let keys = [URLResourceKey.fileIdentifierKey.rawValue, URLResourceKey.volumeIdentifierKey.rawValue]
        guard Darwin.fstat(folder, &held) == 0, Darwin.lstat(sibling.path, &adjacent) == 0,
              held.st_dev == adjacent.st_dev,
              let volume = try sibling.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let properties = CFURLCopyResourcePropertiesForKeys(reference, keys as CFArray, nil)?.takeRetainedValue()
        else { throw CocoaError(.fileWriteNoPermission) }
        let values = properties as NSDictionary
        guard let inode = values[URLResourceKey.fileIdentifierKey.rawValue] as? NSNumber,
              inode.uint64Value == held.st_ino,
              let targetVolume = values[URLResourceKey.volumeIdentifierKey.rawValue] as? NSObject,
              targetVolume.isEqual(volume),
              CFURLSetResourcePropertyForKey(reference, kCFURLIsExcludedFromBackupKey, kCFBooleanTrue, nil)
        else { throw CocoaError(.fileWriteNoPermission) }
    }
}

private actor DistributionCache {
    struct Entry: Codable, Sendable {
        let binding: String
        let version: String
        var checkedAt: Date
        var bootTime: SupportBootTime?
        let body: Data
        let checksum: String

        init(binding: String, version: String, checkedAt: Date, bootTime: SupportBootTime?, body: Data) {
            self.binding = binding
            self.version = version
            self.checkedAt = checkedAt
            self.bootTime = bootTime
            self.body = body
            self.checksum = DistributionCache.digest(body)
        }
    }

    private let directory: URL
    private let lockFile: URL
    private let name = "active-publication.plist"
    private var owner: Int32 = -1
    private var folder: Int32 = -1

    init(directory: URL) {
        self.directory = directory
        lockFile = directory.deletingLastPathComponent().appendingPathComponent("." + directory.lastPathComponent + ".lock")
    }

    deinit {
        if folder >= 0 { _ = Darwin.close(folder) }
        if owner >= 0 { _ = Darwin.close(owner) }
    }

    /// The lock lives beside the cache. Replacing the cache cannot create a second
    /// owner. All removals and commits are relative to the original directory.
    func acquireOwnership() -> Bool {
        if owner >= 0 { return ownsDirectory() }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            owner = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW,
                                mode_t(0o600))
            guard owner >= 0 else { return false }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            return ownsDirectory()
        } catch {
            relinquish()
            return false
        }
    }

    private func relinquish() {
        if folder >= 0 { _ = Darwin.close(folder); folder = -1 }
        if owner >= 0 { _ = Darwin.close(owner); owner = -1 }
    }

    private func matches(_ fd: Int32, _ path: String) -> Bool {
        var held = stat(), current = stat()
        return fd >= 0 && Darwin.fstat(fd, &held) == 0 && Darwin.lstat(path, &current) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    private func identitiesMatch() -> Bool {
        return matches(owner, lockFile.path) && matches(folder, directory.path)
    }

    private func excludeOwnedDirectoryFromBackup() throws {
        // Keep the file reference for the mutation. A path URL could be
        // redirected to an unrelated directory between validation and use.
        // Resolve it from a new URL: the stored one keeps the file identity
        // it first read, so a replaced directory would be refused forever.
        let current = URL(fileURLWithPath: directory.path, isDirectory: true)
        guard let reference = CFURLCreateFileReferenceURL(nil, current as CFURL, nil)?.takeRetainedValue(),
              identitiesMatch()
        else { throw CocoaError(.fileWriteNoPermission) }
        try PublicationBackup.exclude(reference, folder: folder, sibling: lockFile)
    }

    func ownsDirectory() -> Bool {
        guard identitiesMatch() else {
            relinquish()
            return false
        }
        return true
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
        guard ownsDirectory() else { throw CocoaError(.fileReadNoPermission) }
        let entry = load()
        // Inaccessible is not absent. Refuse the probe unless the prior permit
        // has been consumed or absence was established in the owned directory.
        guard ownsDirectory(), Darwin.unlinkat(folder, name, 0) == 0 || errno == ENOENT else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return entry
    }

    private func load() -> Entry? {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0))
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        let limit = CompanyDictionaryRequest.Endpoint.distribution.maximumBytes + 64 * 1024
        guard Darwin.fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0, metadata.st_size <= Int64(limit),
              let data = try? handle.read(upToCount: limit + 1), data.count == metadata.st_size,
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.body.count <= CompanyDictionaryRequest.Endpoint.distribution.maximumBytes,
              entry.checksum == Self.digest(entry.body) else { return nil }
        return entry
    }

    /// Return false on lost ownership. A disk write failure alone does not
    /// invalidate a fresh server response, but must not leave an older permit.
    func save(_ entry: Entry) -> Bool {
        guard ownsDirectory() else { return false }
        let temporary = "." + UUID().uuidString
        do {
            // Exclude the cache directory before creating any temporary content.
            try excludeOwnedDirectoryFromBackup()
            guard ownsDirectory() else { return false }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(entry)
            let fd = openat(folder, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            // Keep the directory descriptor alive for cleanup on identity loss.
            defer { _ = Darwin.unlinkat(folder, temporary, 0) }
            guard identitiesMatch() else { throw CocoaError(.fileWriteNoPermission) }
            try handle.write(contentsOf: data)
            try handle.close()
            guard identitiesMatch() else { throw CocoaError(.fileWriteNoPermission) }
            guard Darwin.renameat(folder, temporary, folder, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            clear()
        }
        return ownsDirectory()
    }

    func clear() {
        guard ownsDirectory() else { return }
        _ = Darwin.unlinkat(folder, name, 0)
    }
}
