import AppKit
import Foundation
import LLMkit
import SwiftData
import os

struct AIEnhancementResult: Sendable {
    let response: EnhancementResponse
    let duration: TimeInterval
    let promptName: String?
}

@MainActor
class AIEnhancementService: ObservableObject {
    private let logger = Logger(subsystem: "io.forit.dictate", category: "AIEnhancementService")

    @Published var customPrompts: [CustomPrompt] {
        didSet {
            savePrompts()
        }
    }

    var allPrompts: [CustomPrompt] {
        return customPrompts
    }

    private let aiService: AIService
    private var requestTimeout: TimeInterval {
        EnhancementRequestSettings.timeout
    }
    private let rateLimitInterval: TimeInterval = 1.0
    private var lastRequestTime: Date?
    private let modelContext: ModelContext

    init(aiService: AIService = AIService(), modelContext: ModelContext) {
        self.aiService = aiService
        self.modelContext = modelContext

        if let savedPromptsData = UserDefaults.standard.data(forKey: "customPrompts"),
            let decodedPrompts = try? JSONDecoder().decode([CustomPrompt].self, from: savedPromptsData)
        {
            self.customPrompts = decodedPrompts
        } else {
            self.customPrompts = []
        }

        migratePromptsIfNeeded()
        repairModePromptSelections()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAPIKeyChange),
            name: .aiProviderKeyChanged,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAPIKeyChange() {
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func getAIService() -> AIService? {
        return aiService
    }

    func isConfigured(for configuration: EnhancementRuntimeConfiguration) -> Bool {
        guard let provider = configuration.provider,
            ForITProviderPolicy.allowsEnhancement(provider)
        else { return false }

        if provider == .voiceInkRefine {
            return VoiceInkRefineService.service(named: configuration.modelName)?.isAvailableInModes ?? false
        }

        guard configuration.prompt != nil else { return false }

        if provider == .localCLI || provider == .ollama {
            return true
        }

        if provider == .custom {
            guard let modelName = configuration.modelName else { return false }
            return CustomAIProviderManager.shared.requestConfiguration(forModel: modelName) != nil
        }

        return APIKeyManager.shared.hasAPIKey(forProvider: provider.rawValue)
    }

    private func waitForRateLimit() async throws {
        if let lastRequest = lastRequestTime {
            let timeSinceLastRequest = Date().timeIntervalSince(lastRequest)
            if timeSinceLastRequest < rateLimitInterval {
                try await Task.sleep(nanoseconds: UInt64((rateLimitInterval - timeSinceLastRequest) * 1_000_000_000))
            }
        }
        lastRequestTime = Date()
    }

    /// The data: the custom vocabulary, a tagged box for each context the prompt refers to, then the transcript.
    /// Vocabulary goes first because it rarely changes, so providers can reuse it between requests.
    private func contextAndTranscript(
        text: String,
        prompt: CustomPrompt,
        contextSnapshot: RecordingContextSnapshot?
    ) -> String {
        var context: [PromptVariable: String] = [:]
        context[.selectedText] = contextSnapshot?.selectedText
        context[.clipboard] = contextSnapshot?.clipboardText
        context[.screen] = contextSnapshot?.screenText

        return PromptVariable.userMessage(transcript: text, referencing: prompt.variables, context: context)
    }

    private func makeRequest(
        text: String,
        configuration: EnhancementRuntimeConfiguration,
        contextSnapshot: RecordingContextSnapshot?,
        vocabulary: RecordingVocabulary
    ) async throws -> EnhancementResponse {
        guard isConfigured(for: configuration) else {
            throw EnhancementError.notConfigured
        }

        guard let provider = configuration.provider else {
            throw EnhancementError.notConfigured
        }

        guard !text.isEmpty else {
            return EnhancementResponse(request: nil, originalText: text, providerText: "")
        }

        if provider == .voiceInkRefine {
            do {
                let (result, request) = try await aiService.enhanceWithVoiceInkRefine(
                    transcript: text,
                    vocabulary: vocabulary,
                    modelName: configuration.modelName
                )
                let filteredResult = AIEnhancementOutputFilter.filter(
                    result.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                guard !filteredResult.isEmpty else {
                    throw EnhancementError.enhancementFailed
                }
                return EnhancementResponse(request: request, originalText: text, providerText: filteredResult)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw EnhancementError.customError(error.localizedDescription)
            }
        }

        guard let prompt = configuration.prompt else {
            throw EnhancementError.notConfigured
        }

        if provider != .openRouter, provider != .ollama, provider != .localCLI {
            try await waitForRateLimit()
        }

        let modelName = configuration.modelName ?? provider.defaultModel
        let boxes = contextAndTranscript(text: text, prompt: prompt, contextSnapshot: contextSnapshot)
        let retryOnTimeout = EnhancementRequestSettings.retryOnTimeout
        do {
            let (completion, request) = try await vocabulary.sendChatRequest(
                instructions: prompt.systemText, contextAndTranscript: boxes,
                retryAfter: { error in
                    guard retryOnTimeout else { return false }
                    if case LocalAIError.timeout = error { return true }
                    if case LLMKitError.timeout = error { return true }
                    return false
                }
            ) { request in
                try await self.aiService.performChatCompletion(
                    provider: provider, modelName: modelName, messages: [.user(request.userMessage)],
                    systemPrompt: request.systemMessage, localUserPrompt: request.userMessage, timeout: self.requestTimeout,
                    // Rebuild the prompt against the live lease on every attempt.
                    retryOnTimeout: false
                )
            }
            if let openRouterCompletion = completion.openRouterCompletion {
                let routedProvider = openRouterCompletion.provider ?? "unknown"
                let routingAttempt = openRouterCompletion.metadata?.attempt ?? 0
                let reasoningTokens = openRouterCompletion.usage?.reasoningTokens ?? 0
                logger.debug(
                    "OpenRouter completed requestedModel=\(modelName, privacy: .public) routedProvider=\(routedProvider, privacy: .public) routingAttempt=\(routingAttempt, privacy: .public) reasoningTokens=\(reasoningTokens, privacy: .public)"
                )
            }
            let filteredResult = AIEnhancementOutputFilter.filter(
                completion.text.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard provider == .ollama || provider == .localCLI || !filteredResult.isEmpty else {
                throw EnhancementError.enhancementFailed
            }
            return EnhancementResponse(request: request, originalText: text, providerText: filteredResult)
        } catch let error as LLMKitError {
            throw mapLLMKitError(error)
        } catch let error as LocalAIError {
            if case .timeout = error {
                throw EnhancementError.timeout
            }
            throw EnhancementError.customError(
                error.errorDescription ?? "An unknown Ollama error occurred."
            )
        } catch let error as LocalCLIError {
            if case .timeout = error {
                throw EnhancementError.timeout
            }
            throw EnhancementError.customError(
                error.errorDescription ?? "An unknown Local CLI error occurred."
            )
        } catch let error as EnhancementError {
            throw error
        } catch {
            throw EnhancementError.customError(error.localizedDescription)
        }
    }

    private func mapLLMKitError(_ error: LLMKitError) -> EnhancementError {
        switch error {
        case .missingAPIKey:
            return .notConfigured
        case .httpError(let statusCode, let message):
            if statusCode == 429 { return .rateLimitExceeded }
            if statusCode == 408 { return .timeout }
            if (500...599).contains(statusCode) { return .serverError }
            return .customError("HTTP \(statusCode): \(message)")
        case .noResultReturned:
            return .enhancementFailed
        case .networkError:
            return .networkError
        case .timeout:
            return .timeout
        case .invalidURL, .decodingError, .encodingError:
            return .customError(error.localizedDescription)
        case .unsupportedModel(let model):
            return .customError("Unsupported model: \(model)")
        }
    }

    func enhance(
        _ text: String,
        configuration: EnhancementRuntimeConfiguration,
        contextSnapshot: RecordingContextSnapshot? = nil,
        vocabulary: RecordingVocabulary? = nil
    ) async throws -> AIEnhancementResult {
        let preparedVocabulary = vocabulary ?? CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
        let startTime = Date()
        let promptName = configuration.prompt?.title

        do {
            let response = try await makeRequest(text: text, configuration: configuration, contextSnapshot: contextSnapshot,
                                                 vocabulary: preparedVocabulary)
            let endTime = Date()
            let duration = endTime.timeIntervalSince(startTime)
            return AIEnhancementResult(
                response: response,
                duration: duration,
                promptName: promptName
            )
        } catch {
            let errorDescription = EnhancementFailureFormatter.description(for: error)
            let providerName = configuration.provider?.rawValue ?? "Unconfigured"
            let modelName = configuration.modelName ?? configuration.provider?.defaultModel ?? "Unconfigured"
            let duration = Date().timeIntervalSince(startTime)
            logger.error(
                "Enhancement failed provider=\(providerName, privacy: .public) model=\(modelName, privacy: .public) duration=\(duration, format: .fixed(precision: 3), privacy: .public)s: \(errorDescription, privacy: .public)"
            )
            throw error
        }
    }

    @discardableResult
    func addPrompt(title: String, promptText: String) -> CustomPrompt {
        let newPrompt = CustomPrompt(title: title, promptText: promptText)
        customPrompts.append(newPrompt)
        return newPrompt
    }

    func updatePrompt(_ prompt: CustomPrompt) {
        if let index = customPrompts.firstIndex(where: { $0.id == prompt.id }) {
            customPrompts[index] = prompt
        }
    }

    func deletePrompt(_ prompt: CustomPrompt) {
        customPrompts.removeAll { $0.id == prompt.id }
        repairModePromptSelections()
    }

    func repairModePromptSelections() {
        let availablePromptIds = Set(allPrompts.map { $0.id.uuidString })
        let fallbackPromptId = allPrompts.first?.id.uuidString
        let modeManager = ModeManager.shared
        var updatedConfigurations = modeManager.configurations
        var didUpdateModes = false

        for index in updatedConfigurations.indices {
            if updatedConfigurations[index].selectedAIProvider == AIProvider.voiceInkRefine.rawValue,
                VoiceInkRefineService.service(named: updatedConfigurations[index].selectedAIModel) == nil
            {
                updatedConfigurations[index].selectedAIModel = VoiceInkRefineService.defaultModelName
                didUpdateModes = true
            }

            let selectedPrompt = updatedConfigurations[index].selectedPrompt
            let hasInvalidPrompt = selectedPrompt.map { !availablePromptIds.contains($0) } ?? false
            let hasMissingPrompt = selectedPrompt == nil
            let shouldAssignPrompt = updatedConfigurations[index].isAIEnhancementEnabled && hasMissingPrompt

            guard hasInvalidPrompt || shouldAssignPrompt else {
                continue
            }

            updatedConfigurations[index].selectedPrompt = fallbackPromptId
            didUpdateModes = true
        }

        if didUpdateModes {
            modeManager.replaceConfigurations(updatedConfigurations)
        }
    }

    private func savePrompts() {
        if let encoded = try? JSONEncoder().encode(customPrompts) {
            UserDefaults.standard.set(encoded, forKey: "customPrompts")
        }
    }
}

enum EnhancementError: Error {
    case notConfigured
    case invalidResponse
    case enhancementFailed
    case outputTruncated
    case networkError
    case serverError
    case rateLimitExceeded
    case timeout
    case customError(String)
}

extension EnhancementError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "AI provider not configured. Please check your API key.")
        case .invalidResponse:
            return String(localized: "Invalid response from AI provider.")
        case .enhancementFailed:
            return String(localized: "AI enhancement failed to process the text.")
        case .outputTruncated:
            return String(localized: "The AI provider stopped before completing the enhancement.")
        case .networkError:
            return String(localized: "Network connection failed. Check your internet.")
        case .serverError:
            return String(localized: "The AI provider's server encountered an error. Please try again later.")
        case .rateLimitExceeded:
            return String(localized: "Rate limit exceeded. Please try again later.")
        case .timeout:
            return String(
                localized: "Enhancement request timed out. Check your connection or increase the timeout duration.")
        case .customError(let message):
            return message
        }
    }
}
