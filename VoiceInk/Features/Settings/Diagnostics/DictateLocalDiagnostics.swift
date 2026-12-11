import Combine
import Foundation
import ForITCommon

/// A separate preference domain keeps consent out of settings backups. Every
/// access synchronizes the domain so another instance observes revocation.
struct DictateDiagnosticsConsent: Sendable {
    let domain: String
    private let key = "KeepDiagnosticEventsLocally"

    // This distinct key is accepted only when macOS reports that a profile forces it.
    // An ordinary defaults write must never masquerade as device management.
    static let managedKey = "ManagedLocalDiagnosticsEnabled"
    var managedValue: @Sendable (String) throws -> Bool? = { domain in
        guard CFPreferencesAppSynchronize(domain as CFString) else { throw CocoaError(.fileReadUnknown) }
        let key = DictateDiagnosticsConsent.managedKey as CFString
        guard CFPreferencesAppValueIsForced(key, domain as CFString) else { return nil }
        guard let value = CFPreferencesCopyAppValue(key, domain as CFString),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value as? Bool == true
    }

    private func localValue(_ name: String) throws -> CFPropertyList? {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileReadUnknown)
        }
        return CFPreferencesCopyValue(name as CFString, domain as CFString,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    // A user stop fences capture for the rest of this profile, including across restarts.
    static let stoppedByUser: TimeInterval = -1

    func read() throws -> Bool {
        if let managed = try managedValue(domain) {
            guard managed else { return false }
            return try managedStart() != Self.stoppedByUser
        }
        guard let value = try localValue(key) else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && (value as? Bool == true)
    }

    // Receipt of the active managed period, in Unix seconds. Zero means managed off.
    // A missing marker means this app has not applied a policy, or it has removed it.
    func managedStart() throws -> TimeInterval? {
        guard let value = try localValue("ManagedObservationStart") else { return nil }
        guard CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber,
              number.doubleValue.isFinite, (number.doubleValue >= 0 || number.doubleValue == Self.stoppedByUser) else { throw CocoaError(.fileReadCorruptFile) }
        return number.doubleValue
    }

    func saveManagedStart(_ seconds: TimeInterval?) throws {
        CFPreferencesSetValue("ManagedObservationStart" as CFString, seconds.map { NSNumber(value: $0) },
                              domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func write(_ enabled: Bool) throws {
        CFPreferencesSetValue(key as CFString, enabled ? kCFBooleanTrue : nil, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

@MainActor
final class DictateLocalDiagnostics: ObservableObject {
    static let shared: DictateLocalDiagnostics = {
        let domain = Bundle.main.bundleIdentifier.map { $0 + ".local-diagnostics" }
        let consent = domain.map { DictateDiagnosticsConsent(domain: $0) }
        let ring = ForITLocalDiagnostics.current { try consent?.read() ?? false }
        let model = DictateLocalDiagnostics(ring: ring, consent: consent)
        // Managed preferences can change while a menu-bar app is running in a locked session.
        model.policyUpdates = Timer.publish(every: 30, tolerance: 5, on: .main, in: .common)
            .autoconnect().sink { [weak model] _ in model?.refreshPolicy() }
        return model
    }()

    enum Failure {
        case unavailable, resume, enable, erase, write, read
    }

    @Published private(set) var enabled = false
    @Published private(set) var failure: Failure?
    @Published private(set) var observationStart = Date()
    @Published private(set) var latestSilentInput: Date?

    @Published private(set) var managed: Bool?
    private var policyUpdates: AnyCancellable?
    private var policyApplied = false
    private let ring: ForITLocalDiagnostics?
    private let consent: DictateDiagnosticsConsent?

    init(ring: ForITLocalDiagnostics?, consent: DictateDiagnosticsConsent?) {
        self.ring = ring
        self.consent = consent
        resume()
    }

    private func resume() {
        policyApplied = false
        refreshPolicy()
    }

    func refreshPolicy() {
        guard let ring, let consent else { failure = .unavailable; return }
        do {
            let policy = try consent.managedValue(consent.domain)
            guard !policyApplied || policy != managed else { return }
            policyApplied = false
            managed = policy
            let previousStart = try consent.managedStart()
            switch policy {
            case true where previousStart == DictateDiagnosticsConsent.stoppedByUser:
                try ring.deactivate { }
                enabled = false
            case true:
                if let previousStart, previousStart > 0, try ring.resume() {
                    observationStart = Date(timeIntervalSince1970: previousStart)
                } else {
                    let start = Date()
                    try ring.activate { try consent.saveManagedStart(start.timeIntervalSince1970) }
                    observationStart = start
                }
                enabled = true
            case false:
                try ring.deactivate {
                    if previousStart != DictateDiagnosticsConsent.stoppedByUser { try consent.saveManagedStart(0) }
                }
                enabled = false
            default:
                if previousStart != nil {
                    // A profile never writes the user's own switch. On removal, restore
                    // their choice and isolate any personal period from managed evidence.
                    enabled = try consent.read()
                    if enabled {
                        try ring.activate { try consent.saveManagedStart(nil) }
                        observationStart = Date()
                    } else {
                        try ring.deactivate { try consent.saveManagedStart(nil) }
                    }
                } else {
                    enabled = try ring.resume()
                }
            }
            policyApplied = true
            failure = nil
            readEvidence()
        } catch ForITLocalDiagnostics.AvailabilityError.writerInUse {
            enabled = false
            latestSilentInput = nil
            failure = .unavailable
        } catch {
            policyApplied = false
            enabled = false
            latestSilentInput = nil
            failure = .resume
        }
    }

    func setEnabled(_ value: Bool) {
        guard let ring, let consent else { failure = .unavailable; return }
        latestSilentInput = nil
        do {
            if let policy = try consent.managedValue(consent.domain) {
                guard policy, !value else { refreshPolicy(); return }
                try ring.deactivate {
                    try consent.saveManagedStart(DictateDiagnosticsConsent.stoppedByUser)
                    try consent.write(false)
                }
                resume()
                return
            }
            if value {
                try ring.activate { try consent.write(true) }
                observationStart = Date()
            } else {
                try ring.deactivate { try consent.write(false) }
            }
            enabled = value
            failure = nil
        } catch {
            enabled = (try? consent.read()) == true
            failure = value ? .enable : .erase
        }
    }

    func recordSilentInput() {
        refreshPolicy()
        guard enabled, failure != .erase, failure != .resume, let ring else { return }
        do {
            try ring.recordSilentInput()
            refreshEvidence()
        } catch {
            failure = .write
        }
    }

    func refreshEvidence() {
        refreshPolicy()
        readEvidence()
    }

    private func readEvidence() {
        guard enabled, failure != .erase, failure != .resume, let ring else { latestSilentInput = nil; return }
        do {
            latestSilentInput = try ring.latestSilentInput(after: observationStart)
        } catch {
            latestSilentInput = nil
            failure = .read
        }
    }

    func retry() {
        switch failure {
        case .enable: setEnabled(true)
        case .erase: setEnabled(false)
        case .unavailable, .resume, .write, .read: resume()
        case nil: break
        }
    }
}
