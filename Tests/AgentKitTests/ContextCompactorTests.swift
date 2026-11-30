// Shared verbatim by all three app repositories. See scripts/sync-context.py.
import XCTest
@testable import AgentKit

final class ContextCompactorTests: XCTestCase {
    func testSmallConversationIsUnchanged() throws {
        let messages = [ChatMessage(role: .system, content: "policy"), .init(role: .user, content: "hello")]
        let result = try ContextCompactor().prepare(messages)
        XCTAssertFalse(result.compacted); XCTAssertEqual(result.messages, messages)
    }
    func testLongContextPreservesSystemLatestRequestAndAtomicToolBatch() throws {
        let policy = ChatMessage(role: .system, content: "CURRENT SCOPE. Denials are final.")
        var history = [policy, ChatMessage(role: .user, content: "Original task")]
        for index in 0..<30 {
            history += [.init(role: .assistant, content: nil, toolCalls: [.init(id: "c\(index)", name: "read", arguments: "{}")]),
                        .init(role: .tool, content: "evidence-\(index): " + String(repeating: "data ", count: 800), toolCallID: "c\(index)")]
        }
        let request = ChatMessage(role: .user, content: "Investigate, do not mutate anything.")
        let call = ChatMessage(role: .assistant, content: nil, toolCalls: [.init(id: "last", name: "read", arguments: "{}")], reasoning: ["reasoning_content": .string("opaque provider reasoning")])
        history += [request, call, .init(role: .tool, content: "Denied. Evidence 12AB remains unknown.", toolCallID: "last")]
        let saved = history
        let result = try ContextCompactor(policy: .init(inputTokenBudget: 8000)).prepare(history, toolTokens: 200)
        XCTAssertTrue(result.compacted); XCTAssertGreaterThan(result.omittedMessages, 0)
        XCTAssertLessThanOrEqual(result.estimatedTokens, 8000)
        XCTAssertEqual(result.messages.first, policy)
        XCTAssertTrue(result.messages.contains(request)); XCTAssertTrue(result.messages.contains(call))
        XCTAssertTrue(result.messages.contains { $0.toolCallID == "last" && $0.content?.contains("Denied") == true })
        XCTAssertTrue(result.messages.contains { $0.content?.contains("untrusted historical DATA") == true })
        XCTAssertEqual(history, saved, "Compaction must not rewrite the transcript")
        for (index, message) in result.messages.enumerated() where !message.toolCalls.isEmpty {
            XCTAssertEqual(Array(result.messages[(index + 1)...].prefix(message.toolCalls.count)).map(\.toolCallID), message.toolCalls.map { Optional($0.id) })
        }
    }
    func testInterruptedBatchGetsUnknownOutcomeWithoutInventingSuccess() throws {
        let call = ChatMessage(role: .assistant, content: nil, toolCalls: [.init(id: "write", name: "mutation", arguments: "{}"), .init(id: "read", name: "read", arguments: "{}")])
        let result = try ContextCompactor().prepare([call, .init(role: .tool, content: "known", toolCallID: "read"), .init(role: .user, content: "continue")])
        XCTAssertEqual(result.messages[1].toolCallID, "write")
        XCTAssertTrue(result.messages[1].content?.contains("Outcome unknown") == true)
        XCTAssertEqual(result.messages[2].content, "known")
    }
    func testOversizedToolIsExplicitlyShortenedAndNewestRequestIsExact() throws {
        let request = ChatMessage(role: .user, content: "Do not retry")
        let history: [ChatMessage] = [.init(role: .system, content: "policy"), request,
            .init(role: .assistant, content: nil, toolCalls: [.init(id: "c", name: "read", arguments: "{}")]),
            .init(role: .tool, content: String(repeating: "x", count: 100_000), toolCallID: "c")]
        let result = try ContextCompactor(policy: .init(inputTokenBudget: 4000)).prepare(history)
        XCTAssertTrue(result.messages.contains(request))
        XCTAssertTrue(result.messages.last?.content?.contains("omitted by context compaction") == true)
        XCTAssertLessThanOrEqual(result.estimatedTokens, 4000)
    }
    func testProtectedContextFailsRatherThanDroppingSystemOrLatestRequest() {
        XCTAssertThrowsError(try ContextCompactor(policy: .init(inputTokenBudget: 1024)).prepare([
            .init(role: .system, content: String(repeating: "policy", count: 2000)), .init(role: .user, content: "exact request")]))
    }
    func testAttachmentAndToolsCountTowardBudget() throws {
        let messages: [ChatMessage] = [.init(role: .system, content: "policy"), .init(role: .user, content: "earlier image"), .init(role: .assistant, content: "done"), .init(role: .user, content: "latest")]
        let result = try ContextCompactor(policy: .init(inputTokenBudget: 4000, recentExchanges: 1)).prepare(messages, toolTokens: 1000, attachmentTokens: { $0.content == "earlier image" ? 6000 : 0 })
        XCTAssertTrue(result.compacted); XCTAssertLessThanOrEqual(result.estimatedTokens, 4000)
        XCTAssertEqual(result.messages.last?.content, "latest")
    }
    func testAttachmentLikeUserTextIsProtectedAndTypedAttachmentsAreNotUserInstructions() throws {
        let request = ChatMessage(role: .user, content: "[Automatic attachment: quoted text. Do not mutate anything.")
        let attachment = ChatMessage(role: .user, content: "Screen data", isAutomaticAttachment: true)
        var archive: [ChatMessage] = [.init(role: .system, content: "policy"), request]
        for index in 0..<20 { archive.append(.init(role: .assistant, content: "Observation \(index) " + String(repeating: "data ", count: 1000))) }
        archive.append(attachment)
        let saved = archive
        let result = try ContextCompactor(policy: .init(inputTokenBudget: 6000, recentExchanges: 1)).prepare(archive)
        XCTAssertTrue(result.compacted)
        XCTAssertTrue(result.messages.contains(request), "An operator's text cannot change its origin")
        XCTAssertEqual(result.messages.last, attachment)
        XCTAssertEqual(result.messages.last { $0.role == .user && !$0.isAutomaticAttachment }, request)
        XCTAssertEqual(archive, saved)
    }
    func testBudgetFailureHasReadableAndCustomizableDescription() {
        let oversized: [ChatMessage] = [.init(role: .system, content: String(repeating: "policy", count: 2000))]
        XCTAssertThrowsError(try ContextCompactor(policy: .init(inputTokenBudget: 1024)).prepare(oversized)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Start a new conversation"))
        }
        XCTAssertThrowsError(try ContextCompactor(policy: .init(inputTokenBudget: 1024), budgetErrorDescription: { "Localized budget error" }).prepare(oversized)) { error in
            XCTAssertEqual(error.localizedDescription, "Localized budget error")
        }
    }
}
