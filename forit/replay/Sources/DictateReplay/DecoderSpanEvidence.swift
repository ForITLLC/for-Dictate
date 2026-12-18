import Foundation
import CryptoKit

private func spanHash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
struct SpanAnchor: Decodable {
    let key, left, right: Int
    let id, prefix, target, suffix: String
}
private struct SpanObservation: Encodable {
    let key: Int
    let id, audioSHA256, rawSHA256, status: String
    let span: String?
}
struct DecoderSpanEvidence: Encodable {
    let plan = Build.decoderPlan
    let layer = "asr.transcribe.result.text"
    private var rows = [SpanObservation]()
    private var fallback = [String:String]()
    init() {}
    enum Fault: Error { case invalid }
    mutating func record(id: String, audio: String, raw: String, anchors: [SpanAnchor]) throws {
        let targets = anchors.filter { $0.id == id }
        guard !targets.isEmpty else { return }
        let bytes = Data(raw.utf8)
        guard bytes.count <= 4096 else { throw Fault.invalid }
        let rawHash = spanHash(bytes)
        for a in targets {
            var status = "contextChanged"
            var changed: String?
            if bytes.count >= a.left + a.right,
               spanHash(Data(bytes.prefix(a.left))) == a.prefix,
               spanHash(Data(bytes.suffix(a.right))) == a.suffix {
                let middle = bytes.subdata(in: a.left..<(bytes.count - a.right))
                if spanHash(middle) == a.target {
                    status = "confirmed"
                } else {
                    guard let value = String(data: middle, encoding: .utf8) else { throw Fault.invalid }
                    status = "changed"
                    changed = value
                }
            } else {
                fallback[id] = raw
            }
            rows.append(SpanObservation(key: a.key,id: id,audioSHA256: audio,rawSHA256: rawHash,status: status,span: changed))
        }
    }
    static func selfTest() throws {
        let anchor = SpanAnchor(key: 1, left: 2, right: 1, id: "sample",
                                prefix: spanHash(Data("A ".utf8)), target: spanHash(Data("word".utf8)),
                                suffix: spanHash(Data("!".utf8)))
        var evidence = Self()
        try evidence.record(id: "other", audio: "", raw: "ignore", anchors: [anchor])
        try evidence.record(id: "sample", audio: "", raw: "A word!", anchors: [anchor])
        try evidence.record(id: "sample", audio: "", raw: "A é!", anchors: [anchor])
        try evidence.record(id: "sample", audio: "", raw: "Changed!", anchors: [anchor])
        guard evidence.rows.count == 3,
              evidence.rows[0].status == "confirmed", evidence.rows[0].span == nil,
              evidence.rows[1].status == "changed", evidence.rows[1].span == "é",
              evidence.rows[2].status == "contextChanged", evidence.rows[2].span == nil,
              evidence.fallback == ["sample":"Changed!"] else { throw Fault.invalid }
    }
    func validate(_ anchors: [SpanAnchor]) throws {
        guard anchors.count == 16, rows.count == anchors.count,
              Set(rows.map(\.key)) == Set(anchors.map(\.key)) else { throw Fault.invalid }
    }
}
