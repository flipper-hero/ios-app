import XCTest
import FlipperKit
@testable import AgentKit

final class PM5ToolTests: XCTestCase {
    func testArgumentValidationAndRiskLevels() throws {
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"unknown"}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"rgb","r":256,"g":0,"b":0}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"rgb","r":1,"g":2}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"ble_set_name","name":"0123456789ABCDEF"}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"wifi_start","ssid":""}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"wifi_start","ssid":"ap","port":0}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"autooff_set"}"#))
        XCTAssertThrowsError(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"powersave_set"}"#))

        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"info"}"#)).level, .low)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"alert"}"#)).level, .low)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"tune"}"#)).level, .medium)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"hf14a_read"}"#)).level, .medium)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"ble_set_name","name":"PM5"}"#)).level, .medium)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"wifi_stop"}"#)).level, .medium)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"autooff_set","enabled":true}"#)).level, .medium)
        XCTAssertEqual(RiskAssessor.assess(try ToolInvocation(name: "proxmark5", arguments: #"{"action":"wifi_start","ssid":"Lab"}"#)).level, .high)
    }

    func testDeniedWifiStartRunsNothing() async {
        let pm5 = FakePM5()
        let gate = ScriptedGate(answer: false)
        let executor = ToolExecutor(flipper: FakeFlipper(), pm5: pm5, gate: gate, audit: InMemoryAuditLog(),
                                    settings: { ApprovalSettings(yolo: false) })
        let result = await executor.execute(ToolCall(id: "wifi", name: "proxmark5",
                                                     arguments: #"{"action":"wifi_start","ssid":"Lab","password":"pw"}"#))
        XCTAssertEqual(result.kind, .denied)
        XCTAssertEqual(gate.requests.count, 1)
        XCTAssertEqual(gate.requests.first?.risk, .high)
        let calls = await pm5.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testOutputIsUntrustedAndDisconnectedReturnsError() async {
        let pm5 = FakePM5()
        let executor = ToolExecutor(flipper: FakeFlipper(), pm5: pm5, gate: ScriptedGate(answer: true), audit: InMemoryAuditLog())
        let result = await executor.execute(ToolCall(id: "hf", name: "proxmark5", arguments: #"{"action":"hf14a_read"}"#))
        XCTAssertEqual(result.kind, .ok)
        XCTAssertTrue(result.content.contains("<<<FLIPPER_DATA"))
        XCTAssertTrue(result.content.contains("ATQA: 00 44"))
        let tainted = await executor.isTainted
        XCTAssertTrue(tainted)

        let disconnected = ToolExecutor(flipper: DisconnectedFlipper(), pm5: nil, gate: ScriptedGate(answer: true), audit: InMemoryAuditLog())
        let errResult = await disconnected.execute(ToolCall(id: "pm5", name: "proxmark5", arguments: #"{"action":"info"}"#))
        XCTAssertEqual(errResult.kind, .error)
    }
}
