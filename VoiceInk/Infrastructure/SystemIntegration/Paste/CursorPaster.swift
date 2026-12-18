import AppKit
import Carbon
import Foundation
import os

class CursorPaster {
    private typealias ClipboardItemSnapshot = [(NSPasteboard.PasteboardType, Data)]
    private typealias ClipboardSnapshot = [ClipboardItemSnapshot]
    private static let logger = Logger(subsystem: "io.forit.dictate", category: "CursorPaster")

    typealias PasteResult = ClipboardPasteResult

    struct PasteOutcome {
        let result: PasteResult
        let autoLearnGeneration: UInt64?
    }

    private static let prePasteDelay: TimeInterval = 0.05
    private static let pasteShortcutEventDelay: TimeInterval = 0.01
    private static let minimumClipboardRestoreDelay: TimeInterval = 0.25
    // How long a failed paste keeps watching for a late read.
    private static let lateReadWindow: TimeInterval = 3.0
    private static let clipboardPollInterval: TimeInterval = 0.05

    @MainActor
    private static var pasteQueueTask: Task<Void, Never>?
    @MainActor
    private static var pasteRequestCount = 0
    private static let textContextReader = PasteTextContextReader()

    static func pasteAtCursor(_ text: String) {
        Task {
            let pasteTask = await MainActor.run {
                startPasteAtCursor(text)
            }
            _ = await pasteTask.value
        }
    }

    @MainActor
    @discardableResult
    static func startPasteAtCursor(_ text: String, sendKey: FinishAndSendKey = .none,
                                   vocabulary: RecordingVocabulary? = nil, companyFallback: String? = nil,
                                   shouldCancel: @escaping @Sendable () -> Bool = { false }) -> Task<PasteOutcome, Never> {
        let requestedAt = ProcessInfo.processInfo.systemUptime
        pasteRequestCount += 1
        let requestNumber = pasteRequestCount
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        let previousPasteTask = pasteQueueTask
        let sessionTask = Task { @MainActor in
            await previousPasteTask?.value
            return await performPasteSession(
                text, sendKey: sendKey, requestedAt: requestedAt, requestNumber: requestNumber,
                vocabulary: vocabulary, companyFallback: companyFallback, isSessionCancelled: { cancellation.withLock { $0 } || shouldCancel() }
            )
        }

        pasteQueueTask = Task { @MainActor in
            let session = await sessionTask.value
            await session.clipboardRestoreTask?.value
        }

        return Task { @MainActor in
            await withTaskCancellationHandler {
                let session = await sessionTask.value
                return session.outcome
            } onCancel: {
                cancellation.withLock { $0 = true }
                sessionTask.cancel()
            }
        }
    }

    @MainActor
    private static func performPasteSession(
        _ text: String, sendKey: FinishAndSendKey, requestedAt: TimeInterval, requestNumber: Int,
        vocabulary: RecordingVocabulary?, companyFallback: String?, isSessionCancelled: @escaping @Sendable () -> Bool
    ) async -> (
        outcome: PasteOutcome, clipboardRestoreTask: Task<Void, Never>?
    ) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let queueWaitMs = elapsedMilliseconds(since: requestedAt)
        let sessionID = UUID().uuidString
        let method = PasteMethod.current()
        // Every paste method sends keystrokes, which macOS drops without full control access.
        // Check before touching the clipboard so a refused paste leaves it unchanged.
        guard ControlPermission.isGranted else {
            logger.error("Paste skipped: no full control permission id=\(sessionID, privacy: .public) controlPermission=\(ControlPermission.diagnosticValue, privacy: .public)")
            showControlPermissionNotice()
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }
        let originalText = method.usesClipboard ? text : DirectTextTyper.normalizedText(text)
        var textToDeliver = originalText
        var originalFallback = companyFallback.map { method.usesClipboard ? $0 : DirectTextTyper.normalizedText($0) }
        let smartPunctuation = UserDefaults.standard.bool(forKey: SmartPunctuation.settingsKey)
        let pasteboard: NSPasteboard? = method.usesClipboard ? NSPasteboard.general : nil
        if smartPunctuation {
            // Settle focus before reading, rather than retaining context across the paste delay.
            if method.usesClipboard || method == .remoteTyping { await wait(prePasteDelay) }
            if let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                let snapshot = await textContextReader.read(processID: processID) {
                let adjusted = SmartPunctuation.adjusted(originalText, context: snapshot.context)
                let adjustedFallback = originalFallback.map { SmartPunctuation.adjusted($0, context: snapshot.context) }
                if adjusted != originalText || adjustedFallback != originalFallback {
                    let current = await textContextReader.read(processID: processID)
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                        PasteTextContextReader.matches(snapshot, current) {
                        textToDeliver = adjusted
                        originalFallback = adjustedFallback
                    }
                }
            }
        }
        if method == .remoteTyping && !smartPunctuation { await wait(prePasteDelay) }
        func canceled() -> Bool { Task.isCancelled || isSessionCancelled() }
        guard !canceled() else { return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil) }
        let safeText = textToDeliver
        let correctedText = vocabulary?.finalizeCompanySpelling(safeText) ?? safeText
        func prepared(_ value: String) -> String {
            method == .remoteTyping ? RemoteTextTyper.textForTyping(value) ?? value : value
        }
        let fallback = prepared(originalFallback ?? safeText)
        let scoped = prepared(correctedText)
        func allowed(_ value: String) -> Bool {
            !canceled() && (value == fallback || vocabulary?.permitsCompanyCorrection == true)
        }
        textToDeliver = allowed(scoped) ? scoped : fallback
        let shouldRestoreClipboard = pasteboard != nil
            && UserDefaults.standard.bool(forKey: "restoreClipboardAfterPaste")
        let savedContents = shouldRestoreClipboard ? pasteboard.map(snapshotClipboard(from:)) ?? [] : []
        var readWatcher: PasteReadWatcher?
        func stage(_ value: String, on pasteboard: NSPasteboard) -> ClipboardPasteOwnership? {
            guard !canceled() else { return nil }
            let watcher = PasteReadWatcher(text: value, fallback: fallback) {
                !isSessionCancelled() && vocabulary?.permitsCompanyCorrection == true
            }
            guard watcher.write(to: pasteboard, transient: shouldRestoreClipboard, sessionID: sessionID),
                let changeCount = watcher.writtenChangeCount
            else { return nil }
            readWatcher = watcher
            return .init(text: value, sessionID: sessionID, changeCount: changeCount)
        }
        var clipboardOwnership: ClipboardPasteOwnership?
        if let pasteboard {
            clipboardOwnership = stage(textToDeliver, on: pasteboard)
            guard clipboardOwnership != nil else {
                return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
            }
        }
        var application: NSRunningApplication?
        let focusDiagnostics = PasteFocusDiagnostics(sessionID: sessionID)
        func dispatch(_ value: String, ownership: ClipboardPasteOwnership?) async -> PasteResult {
            guard allowed(value) else { return .commandNotPosted }
            application = NSWorkspace.shared.frontmostApplication
            focusDiagnostics.captureAroundPaste(processID: application?.processIdentifier,
                appIdentifier: application?.bundleIdentifier ?? "unknown")
            readWatcher?.commandWillPost()
            return await deliverText(value, method: method, sendKey: sendKey, sessionID: sessionID,
                                     clipboardOwnership: ownership, canPost: { allowed(value) })
        }
        var pasteResult = await ClipboardPasteCoordinator.deliver(
            ownership: clipboardOwnership,
            current: {
                guard let pasteboard else { return .init(text: nil, sessionID: nil, changeCount: -1) }
                return clipboardSnapshot(from: pasteboard, ownership: clipboardOwnership)
            },
            waitBeforePaste: { if !smartPunctuation { await wait(prePasteDelay) } },
            canPost: { allowed(textToDeliver) },
            dispatch: { await dispatch(textToDeliver, ownership: clipboardOwnership) }
        )
        // If expiry/sign-out won the wait, replace only the clipboard generation we still own.
        // Retry the safe text only before any paste or typing was posted.
        if canceled() || (textToDeliver != fallback && !allowed(textToDeliver)) {
            var canRetry = !canceled() && pasteResult == .commandNotPosted
            if let pasteboard, let staged = clipboardOwnership {
                if staged.owns(clipboardSnapshot(from: pasteboard, ownership: staged)) {
                    if canRetry {
                        clipboardOwnership = stage(fallback, on: pasteboard)
                        canRetry = clipboardOwnership != nil
                    } else if canceled() {
                        // Cancellation cannot leave a private staging value on a still-owned clipboard.
                        pasteboard.clearContents()
                        if !savedContents.isEmpty { pasteboard.writeObjects(pasteboardItems(from: savedContents)) }
                        clipboardOwnership = nil
                    }
                } else {
                    canRetry = false
                }
            }
            if canRetry {
                textToDeliver = fallback
                pasteResult = await dispatch(fallback, ownership: clipboardOwnership)
            }
        }
        if pasteResult == .clipboardChanged {
            NotificationManager.shared.showNotification(
                title: String(localized: "Clipboard changed during paste. Check the text field. Your dictation is saved in History."),
                type: .warning
            )
        }
        let appIdentifier = application?.bundleIdentifier ?? "unknown"
        focusDiagnostics.captureAfterPaste(
            commandPosted: pasteResult.didPostPasteCommand,
            commandProcessID: application?.processIdentifier
        )
        var pasteRead = "not-checked"
        var verdictMs = 0
        if let readWatcher, pasteResult.didPostPasteCommand {
            let verdictStartedAt = ProcessInfo.processInfo.systemUptime
            let verdict = await readWatcher.waitForVerdict(processID: application?.processIdentifier)
            verdictMs = elapsedMilliseconds(since: verdictStartedAt)
            pasteRead = verdict.rawValue
            if verdict == .notRead || verdict == .appNotResponding {
                pasteResult = .commandNotReceived
            }
        }
        logger.notice(
            "Paste id=\(sessionID, privacy: .public) app=\(appIdentifier, privacy: .public) method=\(method.rawValue, privacy: .public) commandPosted=\(pasteResult.didPostPasteCommand, privacy: .public) pasteRead=\(pasteRead, privacy: .public) verdictMs=\(verdictMs, privacy: .public) queueMs=\(queueWaitMs, privacy: .public) elapsedMs=\(elapsedMilliseconds(since: startedAt), privacy: .public)"
        )
        if canceled() {
            if let pasteboard, let clipboardOwnership,
                clipboardOwnership.owns(clipboardSnapshot(from: pasteboard, ownership: clipboardOwnership))
            {
                pasteboard.clearContents()
                if !savedContents.isEmpty { pasteboard.writeObjects(pasteboardItems(from: savedContents)) }
            }
            return (PasteOutcome(result: pasteResult, autoLearnGeneration: nil), nil)
        }
        let keptOnClipboard = readWatcher != nil && pasteResult != .clipboardChanged && !pasteResult.didPostPasteCommand
        let autoLearnGeneration: UInt64?
        if AutoLearnSettings.isEnabled && textToDeliver == fallback && !canceled() {
            autoLearnGeneration = await AutoLearnService.shared.pasteDidFinish(
                text: textToDeliver,
                processID: application?.processIdentifier,
                commandPosted: pasteResult.didPostPasteCommand
            )
        } else {
            autoLearnGeneration = nil
        }
        let clipboardRestoreTask: Task<Void, Never>?
        if keptOnClipboard, let pasteboard, let readWatcher, let clipboardOwnership,
            clipboardOwnership.owns(clipboardSnapshot(from: pasteboard, ownership: clipboardOwnership))
        {
            clipboardRestoreTask = keepTextOnClipboard(
                fallback,
                watcher: readWatcher,
                savedContents: savedContents,
                shouldRestoreClipboard: shouldRestoreClipboard,
                ownership: clipboardOwnership,
                requestNumber: requestNumber,
                on: pasteboard
            )
        } else if shouldRestoreClipboard, let pasteboard, let clipboardOwnership {
            clipboardRestoreTask = scheduleClipboardRestore(
                savedContents,
                ownership: clipboardOwnership,
                pasteResult: pasteResult,
                requestNumber: requestNumber,
                on: pasteboard
            )
        } else {
            // The pasteboard caches a fulfilled promise. A retained clipboard entry
            // must remain usable after the recording's company authorization expires.
            if textToDeliver != fallback, let pasteboard, let clipboardOwnership,
                clipboardOwnership.owns(clipboardSnapshot(from: pasteboard, ownership: clipboardOwnership))
            {
                _ = ClipboardManager.copyToClipboard(fallback)
            }
            clipboardRestoreTask = nil
        }

        return (
            PasteOutcome(result: pasteResult, autoLearnGeneration: autoLearnGeneration),
            clipboardRestoreTask
        )
    }

    private static func snapshotClipboard(from pasteboard: NSPasteboard) -> ClipboardSnapshot {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                if let data = item.data(forType: type) {
                    return (type, data)
                }
                return nil
            }
        }
    }

    @MainActor
    private static func deliverText(
        _ text: String, method: PasteMethod, sendKey: FinishAndSendKey, sessionID: String,
        clipboardOwnership: ClipboardPasteOwnership?, canPost: () -> Bool
    ) async -> PasteResult {
        guard canPost() else { return .commandNotPosted }
        switch method {
        case .appleScript:
            guard let clipboardOwnership else { return .commandNotPosted }
            return ClipboardPasteCoordinator.postAppleScript(
                ownership: clipboardOwnership,
                current: { clipboardSnapshot(from: NSPasteboard.general, ownership: clipboardOwnership) },
                canPost: canPost,
                post: { pasteUsingAppleScript(sessionID: sessionID) }
            )
        case .standard:
            guard let clipboardOwnership else { return .commandNotPosted }
            return await pasteFromClipboard(sessionID: sessionID, ownership: clipboardOwnership, canPost: canPost)
        case .remoteTyping:
            switch await RemoteTextTyper.type(text, sendKey: sendKey, canPost: canPost) {
            case .posted:
                return .commandPosted
            case .notPosted:
                if !text.isEmpty {
                    NotificationManager.shared.showNotification(
                        title: String(localized: "Remote typing could not start. Check Accessibility access and keyboard layout."),
                        type: .error
                    )
                }
                return .commandNotPosted
            case .unsupportedCharacters:
                NotificationManager.shared.showNotification(
                    title: String(localized: "Remote typing could not find any characters it can type."),
                    type: .error
                )
                return .commandNotPosted
            case .partiallyPosted:
                NotificationManager.shared.showNotification(
                    title: String(localized: "Remote typing was interrupted. Check the destination before retrying."),
                    type: .error
                )
                return .commandPartiallyPosted
            }
        case .directTyping:
            // Never retry partial typing: a retry could duplicate text.
            let result: PasteResult
            switch await DirectTextTyper.type(text, canPost: canPost) {
            case .posted: result = .commandPosted
            case .notPosted: result = .commandNotPosted
            case .partiallyPosted: result = .commandPartiallyPosted
            }
            return result
        }
    }

    @MainActor
    private static func scheduleClipboardRestore(
        _ savedContents: ClipboardSnapshot,
        ownership: ClipboardPasteOwnership,
        pasteResult: PasteResult,
        requestNumber: Int,
        on pasteboard: NSPasteboard
    ) -> Task<Void, Never> {
        let delay = min(
            max(
                UserDefaults.standard.double(forKey: "clipboardRestoreDelay"),
                minimumClipboardRestoreDelay
            ),
            5.0
        )
        let startedAt = ProcessInfo.processInfo.systemUptime
        return Task { @MainActor in
            // Restore early if another paste is waiting.
            while ProcessInfo.processInfo.systemUptime - startedAt < delay {
                if pasteRequestCount != requestNumber,
                    ProcessInfo.processInfo.systemUptime - startedAt >= minimumClipboardRestoreDelay {
                    break
                }
                await wait(clipboardPollInterval)
            }
            let restored = ClipboardPasteCoordinator.restoreIfOwned(
                ownership: ownership,
                pasteResult: pasteResult,
                currentChangeCount: { pasteboard.changeCount },
                restore: {
                    pasteboard.clearContents()
                    if !savedContents.isEmpty, !pasteboard.writeObjects(pasteboardItems(from: savedContents)) {
                        logger.error("Clipboard restore failed id=\(ownership.sessionID, privacy: .public)")
                    } else {
                        logger.notice("Clipboard restored id=\(ownership.sessionID, privacy: .public)")
                    }
                }
            )
            if !restored {
                logger.notice("Clipboard restore skipped: clipboard changed id=\(ownership.sessionID, privacy: .public)")
            }
        }
    }

    private static func clipboardSnapshot(from pasteboard: NSPasteboard, ownership: ClipboardPasteOwnership?) -> ClipboardPasteOwnership.Snapshot {
        let changeCount = pasteboard.changeCount
        // The unchanged generation and session marker identify our own promised string.
        // Reading the string here would falsely acknowledge a paste from this process.
        let sessionID = pasteboard.string(forType: ClipboardManager.pasteSessionType)
        // A foreign write during the individual reads cannot become an accepted snapshot.
        guard pasteboard.changeCount == changeCount else {
            return .init(text: nil, sessionID: nil, changeCount: changeCount)
        }
        return .init(text: ownership?.text, sessionID: sessionID, changeCount: changeCount)
    }

    /// Shows "Copied to clipboard". If the app reads the text late, takes the notice
    /// back and restores like a normal paste; otherwise replaces the promise with a
    /// normal clipboard entry.
    @MainActor
    private static func keepTextOnClipboard(
        _ text: String,
        watcher: PasteReadWatcher,
        savedContents: ClipboardSnapshot,
        shouldRestoreClipboard: Bool,
        ownership: ClipboardPasteOwnership,
        requestNumber: Int,
        on pasteboard: NSPasteboard
    ) -> Task<Void, Never> {
        let sessionID = ownership.sessionID
        let noticeID = NotificationManager.shared.showNotification(
            title: String(localized: "Copied to clipboard"),
            type: .copied,
            duration: 4.0
        )
        let startedAt = ProcessInfo.processInfo.systemUptime
        return Task { @MainActor in
            // Checks run after every wait, so nothing is replaced once the clipboard changes.
            while true {
                guard pasteboard.changeCount == watcher.writtenChangeCount else {
                    logger.notice("Paste not received; clipboard changed since id=\(sessionID, privacy: .public)")
                    return
                }
                if watcher.wasReadAfterCommand {
                    NotificationManager.shared.dismissNotification(ifCurrent: noticeID)
                    logger.notice("Paste read late id=\(sessionID, privacy: .public) afterMs=\(elapsedMilliseconds(since: startedAt), privacy: .public)")
                    if shouldRestoreClipboard {
                        await scheduleClipboardRestore(
                            savedContents,
                            ownership: ownership,
                            pasteResult: .commandPosted,
                            requestNumber: requestNumber,
                            on: pasteboard
                        ).value
                    } else if ownership.text != text {
                        _ = ClipboardManager.copyToClipboard(text)
                    }
                    return
                }
                if pasteRequestCount != requestNumber
                    || ProcessInfo.processInfo.systemUptime - startedAt >= lateReadWindow {
                    break
                }
                await wait(clipboardPollInterval)
            }
            let copied = ClipboardManager.copyToClipboard(text)
            logger.notice("Paste not received; kept text on clipboard id=\(sessionID, privacy: .public) copied=\(copied, privacy: .public)")
        }
    }

    private static func pasteboardItems(from snapshot: ClipboardSnapshot) -> [NSPasteboardItem] {
        snapshot.map { itemSnapshot in
            let item = NSPasteboardItem()
            for (type, data) in itemSnapshot {
                item.setData(data, forType: type)
            }
            return item
        }
    }

    // MARK: - AppleScript paste

    // "X – QWERTY ⌘" layouts remap to QWERTY when Command is held, so keystroke "v" resolves
    // the wrong key code. key code 9 (physical V) bypasses layout translation for those layouts.
    private static func makeScript(_ source: String) -> NSAppleScript? {
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        script?.compileAndReturnError(&error)
        return script
    }

    private static let pasteScriptKeystroke = makeScript(
        "tell application \"System Events\" to keystroke \"v\" using command down")
    private static let pasteScriptKeyCode = makeScript(
        "tell application \"System Events\" to key code 9 using command down")

    @MainActor
    private static var layoutSwitchesToQWERTYOnCommand: Bool {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let nameRef = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) else { return false }
        return (Unmanaged<CFString>.fromOpaque(nameRef).takeUnretainedValue() as String).hasSuffix("⌘")
    }

    @MainActor
    private static func pasteUsingAppleScript(sessionID: String) -> Bool {
        // System Events creates its own key events. AppleScript does not expose
        // their Core Graphics user-data field to the calling app.
        guard let script = layoutSwitchesToQWERTYOnCommand ? pasteScriptKeyCode : pasteScriptKeystroke else {
            logger.error("AppleScript paste script is unavailable id=\(sessionID, privacy: .public)")
            return false
        }

        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            logger.error("AppleScript paste failed id=\(sessionID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        return error == nil
    }

    // MARK: - CGEvent paste

    // Posts Cmd+V via CGEvent without modifying the active input source.
    @MainActor
    private static func pasteFromClipboard(
        sessionID: String, ownership: ClipboardPasteOwnership, canPost: () -> Bool
    ) async -> PasteResult {
        guard AXIsProcessTrusted() else {
            logger.error("Accessibility permission is required to paste with simulated key events id=\(sessionID, privacy: .public)")
            return .commandNotPosted
        }

        let source = CGEventSource(stateID: .privateState)

        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
            let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
            let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false),
            let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
        else {
            logger.error("Failed to create Cmd+V keyboard events id=\(sessionID, privacy: .public)")
            return .commandNotPosted
        }

        cmdDown.flags = .maskCommand
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand
        cmdUp.flags = []

        return await ClipboardPasteCoordinator.postShortcut(
            ownership: ownership,
            current: { clipboardSnapshot(from: NSPasteboard.general, ownership: ownership) },
            waitBetweenEvents: { await wait(pasteShortcutEventDelay) },
            canPost: canPost,
            post: { event in
                switch event {
                case .commandDown: DictatePasteKeyEvent.post(cmdDown)
                case .vDown: DictatePasteKeyEvent.post(vDown)
                case .vUp: DictatePasteKeyEvent.post(vUp)
                case .commandUp: DictatePasteKeyEvent.post(cmdUp)
                }
            }
        )
    }

    private static func elapsedMilliseconds(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
    }

    private static func wait(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    @MainActor
    private static func showControlPermissionNotice() {
        NotificationManager.shared.showNotification(
            title: ControlPermission.statusNote
                ?? String(localized: "Couldn't paste. Allow VoiceInk in \(ControlPermission.settingsName)."),
            type: .error,
            duration: 7.0,
            actionButton: (String(localized: "Open Settings"), ControlPermission.openSettings)
        )
    }

    // MARK: - Send Key

    static func performSendKey(_ key: FinishAndSendKey) {
        guard key.isEnabled else { return }
        guard ControlPermission.isGranted else { return }

        let source = CGEventSource(stateID: .privateState)
        let enterDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true)
        let enterUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)

        switch key {
        case .none: return
        case .enter: break
        case .shiftEnter:
            enterDown?.flags = .maskShift
            enterUp?.flags = .maskShift
        case .commandEnter:
            enterDown?.flags = .maskCommand
            enterUp?.flags = .maskCommand
        }

        DictatePasteKeyEvent.post(enterDown)
        DictatePasteKeyEvent.post(enterUp)
    }
}
