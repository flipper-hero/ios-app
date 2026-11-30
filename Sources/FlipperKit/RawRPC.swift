#if !FLIPPERHERO_STORE
import Foundation
import FlipperProto

extension FlipperRPCClient {
    public func rawRPC(jsonRequest: String) async throws -> String {
        try await rawRPC(jsonRequest: jsonRequest, timeout: .seconds(20))
    }

    /// Sends one protobuf request assembled from the model's JSON and returns the responses as JSON.
    /// Only the `content` field is taken from the request; command id and framing stay ours.
    /// Engagement mode capability `raw_rpc` gates who may call this.
    public func rawRPC(jsonRequest: String, timeout: Duration) async throws -> String {
        let trimmed = jsonRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 16 * 1024 else {
            throw FlipperError.rpc("request larger than 16 KB")
        }
        let normalizedJSON = try Self.normalizeRawRPCJSON(trimmed)
        let parsed = try PB_Main(jsonString: normalizedJSON)
        guard parsed.content != nil else {
            throw FlipperError.rpc("request must set a command field, e.g. {\"systemPingRequest\":{}}")
        }
        let parts = try await call(parsed.content!, timeout: timeout)
        var out = ""
        for (index, part) in parts.prefix(50).enumerated() {
            if index > 0 { out += "\n" }
            out += (try? part.jsonString()) ?? "{\"commandStatus\":\"ERROR_INTERNAL\"}"
            if out.utf8.count > 16 * 1024 {
                out += "\n[truncated]"
                break
            }
        }
        return out
    }

    static func normalizeRawRPCJSON(_ trimmed: String) throws -> String {
        guard let data = trimmed.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw FlipperError.rpc("request must be a JSON object")
        }
        let reserved = ["command_id", "commandId", "command_status", "commandStatus", "has_next", "hasNext"]
        for key in reserved { obj.removeValue(forKey: key) }
        if let wrapped = obj["content"] as? [String: Any], obj.count == 1 {
            obj = wrapped
            for key in reserved { obj.removeValue(forKey: key) }
        } else if obj["content"] != nil {
            throw FlipperError.rpc("'content' must be the sole JSON object wrapper or omitted")
        }
        guard !obj.isEmpty else {
            throw FlipperError.rpc("request must set a command field, e.g. {\"systemPingRequest\":{}}")
        }
        let normalizedData = try JSONSerialization.data(withJSONObject: obj)
        return String(decoding: normalizedData, as: UTF8.self)
    }
}
#endif
