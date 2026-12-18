import CryptoKit
import Darwin
import Dispatch
import FluidAudio
import Foundation

private struct TrialError: Error { let code: String; init(_ code: String) { self.code = code } }
private struct Fixture: Decodable { let id, file, sha256: String }
private struct Manifest: Decodable { let schemaVersion: Int; let casesSHA256: String; let fixtures: [Fixture] }
private struct Row: Encodable { let id, audioSHA256, text: String; let correctionNanoseconds: UInt64? }
private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func readBounded(_ file: URL, max: Int) throws -> Data {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: max + 1) ?? Data()
    guard data.count <= max else { throw TrialError("input_size") }
    return data
}
private func signal(_ value: String) { print(value); fflush(stdout) }

@main
private enum Replay {
    static let primary = "688c14e2f6d3d39ae9dbecf6ecc85bd803c5a741573aeb9b78fb527ff7f46116"
    static let aliases = "a4282e9e35710418728ce2ab2b4425dc14a2a70975a9d7e3a503eef4e30bf3bc"
    static let company = Build.dto
    static func main() async {
        do {
            AppLogger.minimumLevel = .fault
            AppLogger.mirrorsToConsole = false
            ModelHub.offlineMode = true
            try await run()
        } catch {
            let code = (error as? TrialError)?.code ?? "operation_failed"
            FileHandle.standardError.write(Data(("REPLAY-ERROR " + code + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--identity"] {
            signal("IDENTITY \(Build.role) \(Build.source) \(Build.sdk) \(Build.binding)")
            return
        }
        let catalog = SharedVocabularyCatalog.bundled
        let local = SharedVocabularyResolver.resolve(catalog: catalog, preferences: .init(), personalWords: [])
        guard local.omittedCount == 0 else { throw TrialError("catalog_budget") }
        let catalogData = try SharedVocabularyFiles.encode(catalog)
#if CANDIDATE
        if args.count == 2 && args[0] == "--check-fixture" {
            let fixture = try readBounded(URL(fileURLWithPath: args[1]), max: 256 * 1024)
            guard digest(fixture) == company else { throw TrialError("dto_hash") }
            let arm = try CompanyArm(baselineData: catalogData, companyData: fixture)
            guard arm.termCount > 0, arm.termCount == arm.includedCount, arm.providerTerms == local.words,
                  arm.effectiveTerms != local.words else { throw TrialError("company_scope") }
            signal("FIXTURE_OK active=\(arm.termCount) included=\(arm.includedCount) dto=\(company)")
            return
        }
        if args == ["--self-test"] {
            let fixture = #"{"schemaVersion":1,"version":"\"0000000000000000000000000000000000000000000000000000000000000000\"","total":1,"terms":[{"canonical_spelling":"OpenAI","spoken_forms":["o p a"],"observed_spoken_forms":["o p a"]}]}"#
            let arm = try CompanyArm(baselineData: catalogData, companyData: Data(fixture.utf8))
            guard arm.providerTerms == local.words, arm.effectiveTerms.contains("OpenAI"),
                  try await arm.correct("o p a") == "OpenAI" else { throw TrialError("self_test") }
            let sample = "o p a"
            let result = try await arm.stages(sample)
            guard result.final == (try await arm.correct(sample)) else { throw TrialError("composition") }
            var totals = StageCounts()
            totals.observe(sample, result.personal, result.final)
            guard totals.values["observed"] == 1, totals.values["netChanged"] == 1 else { throw TrialError("stage_counts") }
            try DecoderSpanEvidence.selfTest()
            signal("SELFTEST candidate")
            return
        }
#else
        let baseline = RecordingVocabulary(savedTerms: local.words)
        if args == ["--self-test"] {
            guard !local.words.isEmpty,
                  try await baseline.correctTranscription("A short sentence.") == "A short sentence."
            else { throw TrialError("self_test") }
            signal("SELFTEST baseline")
            return
        }
#endif
        guard args.count == 5 else { throw TrialError("arguments") }
        let manifestURL = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath()
        let manifestData = try readBounded(manifestURL, max: 256 * 1024)
        let manifestHash = digest(manifestData)
        guard manifestHash == primary || manifestHash == aliases else { throw TrialError("manifest_hash") }
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        let isPrimary = manifestHash == primary
        guard manifest.schemaVersion == 1, manifest.fixtures.count == (isPrimary ? 37 : 12),
              manifest.casesSHA256 == (isPrimary ? "c656110bec03a06489554e7613426851636c023cbcf5516c5e10e5a3a64e4ed2" : "a8fc80f184a73aff60c2b985f42622dc59290813b78b8ef6d10a2907a500b6d2"),
              Set(manifest.fixtures.map(\.id)).count == manifest.fixtures.count else { throw TrialError("manifest") }
        let modelDir = URL(fileURLWithPath: args[2], isDirectory: true)
        let output = URL(fileURLWithPath: args[3], isDirectory: true)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: output.path), args[4] == Build.source else { throw TrialError("output_or_source") }
#if CANDIDATE
        let dto = try readBounded(URL(fileURLWithPath: args[1]), max: 256 * 1024)
        guard digest(dto) == company else { throw TrialError("dto_hash") }
        let candidate = try CompanyArm(baselineData: catalogData, companyData: dto)
        guard candidate.includedCount == candidate.termCount, candidate.termCount > 0,
              candidate.effectiveTerms != local.words, candidate.providerTerms == local.words
        else { throw TrialError("company_scope") }
#else
        guard args[1] == "-" else { throw TrialError("baseline_scope") }
#endif
#if CANDIDATE
        // The production recording path prewarms the system English embedding for a nonempty
        // saved vocabulary. Keep this setup outside the per-utterance correction clock.
        if !local.words.isEmpty { EnglishLexicon.shared.prepare() }
#endif
        let root = manifestURL.deletingLastPathComponent()
        let paths = try manifest.fixtures.map { item -> URL in
            guard item.id.range(of: #"^[A-Za-z0-9_-]{1,48}$"#, options: .regularExpression) != nil,
                  item.file == "audio/\(item.id).wav" else { throw TrialError("fixture_path") }
            let path = root.appendingPathComponent(item.file)
            guard path.path == path.resolvingSymlinksInPath().path,
                  digest(try readBounded(path, max: 8 * 1024 * 1024)) == item.sha256
            else { throw TrialError("fixture_hash") }
            return path
        }
        guard modelDir.lastPathComponent == Repo.parakeetV3.folderName,
              AsrModels.modelsExist(at: modelDir, version: .v3, encoderPrecision: .int8)
        else { throw TrialError("missing_models") }
        let models = try AsrModels.loadLocal(from: modelDir, version: .v3, configuration: nil, encoderPrecision: .int8)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        UserDefaults.standard.setVolatileDomain(["FillerWords": FillerWordManager.defaultFillerWords], forName: UserDefaults.argumentDomain)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let started = Date()
        var rows = Data()
        var decoded = 0
        var stages = StageCounts()
        guard let anchorData = Data(base64Encoded: Build.anchorData) else { throw TrialError("decoder_plan") }
        let anchors = try JSONDecoder().decode([SpanAnchor].self, from: anchorData)
        var decoderEvidence = DecoderSpanEvidence()
        signal("READY \(Build.role) \(Build.source) \(Build.sdk) \(manifestHash) \(Build.binding)")
        for (i, item) in manifest.fixtures.enumerated() {
            guard readLine() == item.id else { throw TrialError("fixture_order") }
            var text = ""
            var nanos: UInt64?
            if await RecordedInputSignal.silentDuration(for: paths[i]) == nil {
                var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
                let result = try await asr.transcribe(paths[i], decoderState: &state, language: nil)
                if isPrimary {
                    try decoderEvidence.record(id: item.id, audio: item.sha256, raw: result.text, anchors: anchors)
                }
                let cleaned = TranscriptionOutputFilter.filter(result.text).trimmingCharacters(in: .whitespacesAndNewlines)
                let start = DispatchTime.now().uptimeNanoseconds
#if CANDIDATE
                let stage = try await candidate.stages(cleaned)
                text = stage.final
#else
                text = try await baseline.correctTranscription(cleaned)
#endif
                nanos = DispatchTime.now().uptimeNanoseconds - start
#if CANDIDATE
                stages.observe(cleaned, stage.personal, stage.final)
#endif
                decoded += 1
            }
            rows.append(try encoder.encode(Row(id: item.id, audioSHA256: item.sha256, text: text, correctionNanoseconds: nanos)))
            rows.append(10)
            signal("DONE \(item.id)")
        }
        guard readLine() == "FINISH" else { throw TrialError("incomplete") }
#if CANDIDATE
        guard candidate.effectiveTerms != local.words else { throw TrialError("expired") }
#endif
        await asr.cleanup()
        var receipt = ["role": Build.role, "source": Build.source, "sdk": Build.sdk,
                       "manifestSHA256": manifestHash, "rowsSHA256": digest(rows), "catalogSHA256": digest(catalogData),
                       "dtoSHA256": Build.role == "candidate" ? company : "", "decoded": String(decoded),
                       "silenceFiltered": String(paths.count - decoded), "model": "parakeet-tdt-0.6b-v3",
                       "precision": "int8", "settings": "local file; batch; auto language; VAD off",
                       "startUTC": ISO8601DateFormatter().string(from: started),
                       "endUTC": ISO8601DateFormatter().string(from: Date()),
                       "macOS": ProcessInfo.processInfo.operatingSystemVersionString]
        let stageData = try encoder.encode(stages.values)
        receipt["qualificationBindingSHA256"] = Build.binding
        receipt["stageCountsSHA256"] = digest(stageData)
        receipt["companyActive"] = String(candidate.termCount)
        receipt["companyIncluded"] = String(candidate.includedCount)
        try fm.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if isPrimary {
            try decoderEvidence.validate(anchors)
            let evidence = try encoder.encode(decoderEvidence)
            receipt["decoderSpanEvidenceSHA256"] = digest(evidence)
            receipt["decoderPlanSHA256"] = Build.decoderPlan
            try evidence.write(to: output.appendingPathComponent("decoder-span-evidence.json"), options: .withoutOverwriting)
        }
        try stageData.write(to: output.appendingPathComponent("stage-counts.json"), options: .withoutOverwriting)
        try rows.write(to: output.appendingPathComponent("rows.jsonl"), options: .withoutOverwriting)
        try encoder.encode(receipt).write(to: output.appendingPathComponent("receipt.json"), options: .withoutOverwriting)
        signal("COMPLETED")
    }
}
