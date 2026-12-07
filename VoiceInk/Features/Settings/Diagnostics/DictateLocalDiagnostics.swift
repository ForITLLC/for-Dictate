import Combine
import Foundation
import ForITCommon

/// A separate preference domain keeps consent out of settings backups. Every
/// access synchronizes the domain so another instance observes revocation.
struct DictateDiagnosticsConsent: Sendable {
    let domain: String
    private let key = "KeepDiagnosticEventsLocally"

    func read() throws -> Bool {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileReadUnknown)
        }
        guard let value = CFPreferencesCopyValue(key as CFString, domain as CFString,
                                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && (value as? Bool == true)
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
        return DictateLocalDiagnostics(ring: ring, consent: consent)
    }()

    enum Failure {
        case unavailable, resume, enable, erase, write, read
    }

    @Published private(set) var enabled = false
    @Published private(set) var failure: Failure?
    @Published private(set) var observationStart = Date()
    @Published private(set) var latestSilentInput: Date?

    private let ring: ForITLocalDiagnostics?
    private let consent: DictateDiagnosticsConsent?

    init(ring: ForITLocalDiagnostics?, consent: DictateDiagnosticsConsent?) {
        self.ring = ring
        self.consent = consent
        resume()
    }

    private func resume() {
        guard let ring, consent != nil else { failure = .unavailable; return }
        do {
            enabled = try ring.resume()
            failure = nil
            refreshEvidence()
        } catch ForITLocalDiagnostics.AvailabilityError.writerInUse {
            enabled = false
            latestSilentInput = nil
            failure = .unavailable
        } catch {
            enabled = (try? consent?.read()) == true
            latestSilentInput = nil
            failure = .resume
        }
    }

    func setEnabled(_ value: Bool) {
        guard let ring, let consent else { failure = .unavailable; return }
        latestSilentInput = nil
        do {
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
        guard enabled, failure != .erase, failure != .resume, let ring else { return }
        do {
            try ring.recordSilentInput()
            refreshEvidence()
        } catch {
            failure = .write
        }
    }

    func refreshEvidence() {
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
