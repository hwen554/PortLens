import Foundation
import AppKit

if CommandLine.arguments.contains("--fixture-listener") {
    do { try fixtureListener() } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
} else if CommandLine.arguments.contains("--scan-json") {
    do {
        let result = try Scanner.scan()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(result.listeners), as: UTF8.self))
        if let warning = result.warning { FileHandle.standardError.write(Data((warning + "\n").utf8)) }
    } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
} else if CommandLine.arguments.contains("--self-test") {
    do { try runTests() } catch { FileHandle.standardError.write(Data(("FAIL: " + error.localizedDescription + "\n").utf8)); exit(1) }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
