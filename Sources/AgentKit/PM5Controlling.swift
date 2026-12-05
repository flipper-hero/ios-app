import Foundation
import FlipperKit

public protocol PM5Controlling: Sendable {
    func run(_ operation: PM5Operation) async throws -> String
}

extension PM5Client: PM5Controlling {}

/// Fallback Flipper handle used when only Proxmark 5 is connected, so chat
/// sessions can run PM5 tools while Flipper-only tools fail cleanly.
public actor DisconnectedFlipper: FlipperControlling {
    public init() {}

    public func deviceInfo() async throws -> [String: String] { throw FlipperError.notConnected }
    public func powerInfo() async throws -> [String: String] { throw FlipperError.notConnected }
    public func storageInfo(path: String) async throws -> FlipperStorageInfo { throw FlipperError.notConnected }
    public func list(path: String) async throws -> [FlipperDirEntry] { throw FlipperError.notConnected }
    public func stat(path: String) async throws -> FlipperDirEntry { throw FlipperError.notConnected }
    public func read(path: String, maxBytes: Int) async throws -> Data { throw FlipperError.notConnected }
    public func write(path: String, data: Data) async throws { throw FlipperError.notConnected }
    public func makeDirectory(path: String) async throws { throw FlipperError.notConnected }
    public func delete(path: String, recursive: Bool) async throws { throw FlipperError.notConnected }
    public func rename(from: String, to: String) async throws { throw FlipperError.notConnected }
    public func startApp(name: String, args: String) async throws { throw FlipperError.notConnected }
    public func transmitOnce(_ app: FlipperApp, path: String, button: String, hold: Duration) async throws { throw FlipperError.notConnected }
    public func emulate(_ app: FlipperApp, path: String) async throws { throw FlipperError.notConnected }
    public func loadBadKeyboardScript(path: String) async throws { throw FlipperError.notConnected }
    public func exitApp() async throws { throw FlipperError.notConnected }
    public func playAlert() async throws { throw FlipperError.notConnected }
    public func setDeviceName(_ name: String) async throws { throw FlipperError.notConnected }
    public func customDeviceName() async throws -> String? { throw FlipperError.notConnected }
    public func captureScreen(timeout: Duration) async throws -> FlipperScreenFrame { throw FlipperError.notConnected }
    public func press(_ key: FlipperKey, long: Bool) async throws { throw FlipperError.notConnected }
#if !FLIPPERHERO_STORE
    public func marauder(_ operation: MarauderOperation) async throws -> String { throw FlipperError.notConnected }
    public func gpioSetMode(pin: FlipperGPIOPin, output: Bool, pullUp: Bool?) async throws { throw FlipperError.notConnected }
    public func gpioRead(pin: FlipperGPIOPin) async throws -> Bool { throw FlipperError.notConnected }
    public func gpioWrite(pin: FlipperGPIOPin, level: Bool) async throws { throw FlipperError.notConnected }
    public func rawRPC(jsonRequest: String) async throws -> String { throw FlipperError.notConnected }
#endif
}
