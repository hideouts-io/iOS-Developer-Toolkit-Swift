/// The same bounded producer is compiled for the simulator and the local process integration test.
enum DVTFixtureProgram {
    static let subsystem = "io.hideouts.idt.dvt-fixture"
    static let messagePrefix = "IDT_DVT_FIXTURE_EVENT"
    static let readyLine = "IDT_DVT_READY"
    static let emittedPrefix = "IDT_DVT_EMITTED:"
    static let finishedLine = "IDT_DVT_FINISHED"

    static let source = """
    import Darwin
    import Foundation
    import OSLog

    guard CommandLine.arguments.count == 2 else { exit(64) }
    let control = open(CommandLine.arguments[1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard control >= 0 else { exit(65) }

    func emit(_ token: String) throws {
        try FileHandle.standardOutput.write(contentsOf: Data((token + "\\n").utf8))
    }

    func fail(_ status: Int32) -> Never {
        let closeStatus = close(control)
        let diagnostic = "IDT_DVT_FAILED status=\\(status) close_status=\\(closeStatus)\\n"
        do {
            try FileHandle.standardError.write(contentsOf: Data(diagnostic.utf8))
        } catch {
            exit(status)
        }
        exit(status)
    }

    let logger = Logger(subsystem: "\(subsystem)", category: "recording")
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(600))
    var sequence = 0
    do {
        try emit("\(readyLine)")
        while true {
            var command: UInt8 = 0
            guard pread(control, &command, 1, 0) == 1 else { fail(66) }
            if command == 83 {
                try emit("\(finishedLine)")
                guard close(control) == 0 else { exit(70) }
                exit(0)
            }
            guard command == 82 else { fail(67) }
            guard clock.now < deadline else { fail(68) }
            sequence += 1
            logger.notice("\(messagePrefix) \\(sequence, privacy: .public)")
            if sequence == 1 || sequence.isMultiple(of: 20) {
                try emit("\(emittedPrefix)\\(sequence)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    } catch {
        fail(74)
    }
    """
}
