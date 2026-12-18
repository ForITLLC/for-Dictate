import AppKit
import Foundation
import os

@MainActor
final class TranscriptionDelivery {
    private let logger = Logger(subsystem: "io.forit.dictate", category: "TranscriptionDelivery")

    struct Request {
        let transcription: Transcription
        let text: String?
        let enhancement: EnhancementResponse?
        var deliveryText: String? { enhancement?.textForDelivery ?? text }
        let vocabulary: RecordingVocabulary
        let output: OutputRuntimeConfiguration
        let responseConfig: EnhancementRuntimeConfiguration?
        let responseError: String?
        let isAssistantFollowUp: Bool
        let sendAfterPaste: Bool
    }

    struct Actions {
        let setState: (RecordingState) -> Void
        let dismiss: () async -> Void
        let shouldCancel: @Sendable () -> Bool
        let sendFollowUp: (String, Transcription) async -> Void
        let showResponse: (String, String?) async -> Void
        let failResponse: (String) async -> Void
    }

    enum Completion {
        case finished(SessionMetricRecorder.TargetApp?)
        case canceledBeforeDelivery
    }

    func deliver(_ request: Request, actions: Actions) async -> Completion {
        guard !actions.shouldCancel(), !Task.isCancelled else { return .canceledBeforeDelivery }
        guard request.transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue else {
            await actions.dismiss()
            return .finished(nil)
        }

        if request.isAssistantFollowUp {
            await deliverFollowUp(request, actions: actions)
            return .finished(nil)
        }

        if request.output.outputMode == .respond,
            request.responseConfig != nil || request.responseError != nil
        {
            await deliverResponse(request, actions: actions)
            return .finished(nil)
        }

        if request.output.outputMode == .customCommand {
            return await deliverCustomCommand(request, actions: actions)
        }

        if request.text != nil {
            let sendKey = request.sendAfterPaste ? FinishAndSendSettings.selectedKey : request.output.autoSendKey
            return await paste(request, sendKey: sendKey, actions: actions)
        } else {
            await actions.dismiss()
            return .finished(nil)
        }
    }

    private func deliverFollowUp(_ item: Request, actions: Actions) async {
        SoundManager.shared.playStopSound()

        guard let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return
        }

        actions.setState(.enhancing)
        await actions.sendFollowUp(text, item.transcription)
    }

    private func deliverResponse(_ item: Request, actions: Actions) async {
        SoundManager.shared.playStopSound()

        if let responseError = item.responseError {
            await actions.failResponse(String(format: String(localized: "Enhancement failed: %@"), responseError))
        } else if let text = item.deliveryText,
            item.responseConfig != nil
        {
            // The local Refine system prompt is kept in request history only.
            let continuationPrompt = item.responseConfig?.provider == .voiceInkRefine ? nil : item.enhancement?.request?.systemMessage
            await actions.showResponse(item.vocabulary.finalizeCompanySpelling(text), continuationPrompt)
        } else {
            await actions.failResponse(String(localized: "No response was generated."))
        }
    }

    private func deliverCustomCommand(_ item: Request, actions: Actions) async -> Completion {
        guard let text = item.enhancement?.companyFallback ?? item.deliveryText else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.noTextToDeliver)
            SoundManager.shared.playStopSound()
            await actions.dismiss()
            return .finished(nil)
        }

        guard let customCommand = item.output.customCommand,
            let command = customCommand.trimmedCommand
        else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.commandNotConfigured)
            SoundManager.shared.playStopSound()
            await actions.dismiss()
            return .finished(nil)
        }

        let finishAndSendKey: FinishAndSendKey = item.sendAfterPaste ? FinishAndSendSettings.selectedKey : .none
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        guard !actions.shouldCancel(), !Task.isCancelled else { return .canceledBeforeDelivery }
        let targetApp = Self.frontmostTargetApp()
        // A user-configured executable receives only the original/personal transcript.
        await runCustomCommand(command: command, commandText: text, finishAndSendKey: finishAndSendKey,
                               shouldCancel: actions.shouldCancel)
        return .finished(targetApp)
    }

    private func runCustomCommand(command: String, commandText: String, finishAndSendKey: FinishAndSendKey,
                                  shouldCancel: () -> Bool) async {
        let startTime = Date()
        logger.notice("Custom command started")

        do {
            let result = try await CustomCommandDeliveryRunner.run(
                command: command,
                timeout: 10,
                context: CustomCommandDeliveryContext(transcript: commandText)
            )

            let duration = Date().timeIntervalSince(startTime)
            let stdoutBytes = result.stdout.utf8.count
            let stderrBytes = result.stderr.utf8.count

            logger.notice(
                "Custom command succeeded duration=\(Self.formattedDuration(duration), privacy: .public)s stdoutBytes=\(stdoutBytes, privacy: .public) stderrBytes=\(stderrBytes, privacy: .public)"
            )

            if finishAndSendKey.isEnabled {
                // Let the target app finish pasting before sending.
                try await Task.sleep(nanoseconds: 150_000_000)
                guard !shouldCancel(), !Task.isCancelled else { return }
                CursorPaster.performSendKey(finishAndSendKey)
            }
        } catch {
            notifyCustomCommandFailure(error, duration: Date().timeIntervalSince(startTime))
        }
    }

    private func notifyCustomCommandFailure(_ error: Error, duration: TimeInterval? = nil) {
        let code = (error as NSError).code
        if let duration {
            logger.error(
                "Custom command failed duration=\(Self.formattedDuration(duration), privacy: .public)s code=\(code, privacy: .public)"
            )
        } else {
            logger.error("Custom command failed code=\(code, privacy: .public)")
        }
    }

    private static func formattedDuration(_ duration: TimeInterval) -> String {
        String(format: "%.3f", duration)
    }

    private func paste(_ request: Request, sendKey: FinishAndSendKey, actions: Actions) async -> Completion {
        let appendSpace = UserDefaults.standard.bool(forKey: "AppendTrailingSpace")
        actions.setState(.idle)
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        guard !actions.shouldCancel(), !Task.isCancelled else { return .canceledBeforeDelivery }
        guard let text = request.deliveryText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .finished(nil)
        }
        let suffix = appendSpace ? " " : ""
        let targetApp = Self.frontmostTargetApp()
        let pasteTask = CursorPaster.startPasteAtCursor(text + suffix, sendKey: sendKey, vocabulary: request.vocabulary,
                                                       companyFallback: request.enhancement?.companyFallback.map { $0 + suffix },
                                                       shouldCancel: actions.shouldCancel)
        let pasteOutcome = await withTaskCancellationHandler {
            await pasteTask.value
        } onCancel: { pasteTask.cancel() }

        if (actions.shouldCancel() || Task.isCancelled),
            pasteOutcome.result != .commandPosted && pasteOutcome.result != .commandPartiallyPosted {
            return .canceledBeforeDelivery
        }
        if sendKey.isEnabled && pasteOutcome.result.didPostPasteCommand {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !actions.shouldCancel(), !Task.isCancelled else { return .finished(targetApp) }
            if let generation = pasteOutcome.autoLearnGeneration {
                await AutoLearnService.shared.cancelForAutoSend(generation: generation)
            }
            guard !actions.shouldCancel(), !Task.isCancelled else { return .finished(targetApp) }
            CursorPaster.performSendKey(sendKey)
        }
        return .finished(targetApp)
    }

    /// The app in front, unless it is VoiceInk itself. Needs no permission and never blocks.
    private static func frontmostTargetApp() -> SessionMetricRecorder.TargetApp? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            let bundleID = app.bundleIdentifier,
            !bundleID.isEmpty,
            bundleID != Bundle.main.bundleIdentifier
        else {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SessionMetricRecorder.TargetApp(bundleID: bundleID, name: name.isEmpty ? bundleID : name)
    }
}
