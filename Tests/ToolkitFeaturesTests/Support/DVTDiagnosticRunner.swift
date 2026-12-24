import Foundation
import Testing
import ToolkitCore
import ToolkitFeatures

/// Adds test-only recording-start and monotonic phase observations without changing deadlines.
struct DVTDiagnosticRunner: CommandRunning {
    let runner: ProcessCommandRunner
    let fixtureTraffic: DVTFixtureTraffic

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let timing = CommandExecutionTiming()
        let phase = DVTDiagnosticPhase(request)
        defer {
            if phase == .record {
                for sample in timing.samples {
                    print("[dvt timing] scope=runner stage=\(sample.phase.rawValue) elapsed_ns=\(sample.elapsedNanoseconds)")
                }
                print("[dvt timing] scope=wrapper stage=finished elapsed_ns=\(timing.elapsedNanoseconds)")
            }
        }
        do {
            let recordingStart = phase == .record ? try DVTRecordingStart() : nil
            defer {
                if let recordingStart {
                    let received = recordingStart.received
                    let status = recordingStart.cancel()
                    print("[dvt diagnostic] phase=record started=\(received) notification_cancel_status=\(status)")
                    #expect(status == 0, "DVT recording-start notification cleanup failed")
                }
            }
            var observedRequest = request
            if let recordingStart {
                observedRequest.arguments += ["--notify-tracing-started", recordingStart.name]
            }
            if phase == .record {
                print("[dvt timing] scope=wrapper stage=prepared elapsed_ns=\(timing.elapsedNanoseconds)")
            }
            let result: CommandResult
            do {
                if phase == .record {
                    result = try await runner.run(observedRequest, timing: timing)
                    print("[dvt timing] scope=wrapper stage=runner_returned elapsed_ns=\(timing.elapsedNanoseconds)")
                } else {
                    result = try await runner.run(observedRequest)
                }
            } catch {
                if phase == .record {
                    print("[dvt timing] scope=wrapper stage=runner_threw elapsed_ns=\(timing.elapsedNanoseconds)")
                    do { try await stopFixtureTraffic(timing: timing) }
                    catch { Issue.record(error) }
                }
                throw error
            }
            let readyWithIssues = result.exitCode == 2 && result.standardErrorText.localizedCaseInsensitiveContains("trace is still ready")
            if phase == .record {
                if result.succeeded || readyWithIssues {
                    try await stopFixtureTraffic(timing: timing)
                } else {
                    do { try await stopFixtureTraffic(timing: timing) }
                    catch { Issue.record(error) }
                }
            }
            let termination: String
            switch result.termination {
            case .exited(let code): termination = "exit_\(code)"
            case .signaled(let signal): termination = "signal_\(signal)"
            }
            print("[dvt diagnostic] phase=\(phase.rawValue) termination=\(termination) stdout_bytes=\(result.standardOutput.count) stderr_bytes=\(result.standardError.count) stdout_truncated=\(result.standardOutputTruncated) stderr_truncated=\(result.standardErrorTruncated) ready_with_issues=\(readyWithIssues)")
            if phase == .record {
                if result.succeeded || readyWithIssues {
                    #expect(recordingStart?.received == true, "DVT recording completed without its start notification")
                }
                let present = dvtDiagnosticOutput(request).map { FileManager.default.fileExists(atPath: $0.path) }
                let value = present.map { String($0) } ?? "unknown"
                print("[dvt diagnostic] phase=record trace_present=\(value)")
            }
            if phase == .contents || phase == .export {
                let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 16 * 1024 * 1024)
                inspection.report(phase)
            }
            return result
        } catch {
            let kind = (error as? ToolkitError)?.kind.rawValue ?? "other"
            print("[dvt diagnostic] phase=\(phase.rawValue) thrown_kind=\(kind)")
            throw error
        }
    }

    private func stopFixtureTraffic(timing: CommandExecutionTiming) async throws {
        print("[dvt timing] scope=wrapper stage=producer_stop_entered elapsed_ns=\(timing.elapsedNanoseconds)")
        defer {
            print("[dvt timing] scope=wrapper stage=producer_stop_returned elapsed_ns=\(timing.elapsedNanoseconds)")
        }
        try await fixtureTraffic.stop()
    }

    func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandStreamEvent, Error> {
        runner.stream(request)
    }

    /// Reuses the bounded structural/privacy inspection for strict TOC acceptance.
    static func contentsStartDateVerified(_ request: CommandRequest) -> Bool {
        let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 16 * 1024 * 1024)
        return inspection.status == .parsed && inspection.startDateParsed == true
    }
}

private enum DVTDiagnosticPhase: String {
    case record, contents, export, other

    init(_ request: CommandRequest) {
        if request.arguments.starts(with: ["xctrace", "record"]) { self = .record }
        else if request.arguments.starts(with: ["xctrace", "export"]), request.arguments.contains("--toc") { self = .contents }
        else if request.arguments.starts(with: ["xctrace", "export"]), request.arguments.contains("--xpath") { self = .export }
        else { self = .other }
    }
}

private func dvtDiagnosticOutput(_ request: CommandRequest) -> URL? {
    guard request.arguments.filter({ $0 == "--output" }).count == 1,
          let index = request.arguments.firstIndex(of: "--output"),
          request.arguments.indices.contains(index + 1) else { return nil }
    let path = request.arguments[index + 1]
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    return URL(fileURLWithPath: path)
}

private enum DVTDiagnosticColumn: String, CaseIterable {
    case time, process, subsystem, category, message
    case messageType = "message-type"
    case formatString = "format-string"
}

private struct DVTXMLInspection {
    enum Status: String {
        case parsed, missingOutput, metadataFailed, notRegular, overByteLimit, readFailed, invalidByteLimit
        case malformedXML, structureLimit, entitiesRejected
    }

    let status: Status
    let bytes: Int?
    let shape: DVTXMLShape?
    let startDateParsed: Bool?

    /// Reads at most 16 MiB of the completed command's XML; never emits its text or attributes.
    static func readOutput(of request: CommandRequest, maximumBytes: Int) -> DVTXMLInspection {
        guard (1...(16 * 1024 * 1024)).contains(maximumBytes) else {
            return DVTXMLInspection(status: .invalidByteLimit, bytes: nil, shape: nil, startDateParsed: nil)
        }
        guard let url = dvtDiagnosticOutput(request) else {
            return DVTXMLInspection(status: .missingOutput, bytes: nil, shape: nil, startDateParsed: nil)
        }
        let values: URLResourceValues
        do { values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]) }
        catch { return DVTXMLInspection(status: .metadataFailed, bytes: nil, shape: nil, startDateParsed: nil) }
        guard values.isRegularFile == true, values.isSymbolicLink == false else {
            return DVTXMLInspection(status: .notRegular, bytes: values.fileSize, shape: nil, startDateParsed: nil)
        }
        guard let bytes = values.fileSize, bytes >= 0 else {
            return DVTXMLInspection(status: .metadataFailed, bytes: nil, shape: nil, startDateParsed: nil)
        }
        guard bytes <= maximumBytes else {
            return DVTXMLInspection(status: .overByteLimit, bytes: values.fileSize, shape: nil, startDateParsed: nil)
        }
        guard let stream = InputStream(url: url) else {
            return DVTXMLInspection(status: .readFailed, bytes: bytes, shape: nil, startDateParsed: nil)
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= maximumBytes {
            let count = stream.read(&buffer, maxLength: min(buffer.count, maximumBytes + 1 - data.count))
            guard count >= 0 else {
                return DVTXMLInspection(status: .readFailed, bytes: bytes, shape: nil, startDateParsed: nil)
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maximumBytes else {
            return DVTXMLInspection(status: .overByteLimit, bytes: data.count, shape: nil, startDateParsed: nil)
        }
        let parser = XMLParser(data: data)
        let shape = DVTXMLShape()
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = shape
        let parsed = parser.parse()
        let status: Status = shape.entitiesRejected ? .entitiesRejected
            : shape.limitReached ? .structureLimit : parsed ? .parsed : .malformedXML
        return DVTXMLInspection(status: status, bytes: data.count, shape: shape, startDateParsed: CollectedLogs.startDate(tableOfContents: data) != nil)
    }

    func report(_ phase: DVTDiagnosticPhase) {
        print(summary(phase))
    }

    func summary(_ phase: DVTDiagnosticPhase) -> String {
        let size = bytes.map { String($0) } ?? "unknown"
        guard let shape else {
            return "[dvt diagnostic] phase=\(phase.rawValue) xml_status=\(status.rawValue) xml_bytes=\(size)"
        }
        let columns = DVTDiagnosticColumn.allCases.map { "\($0.rawValue)=\(shape.columns.contains($0))" }.joined(separator: " ")
        let date = startDateParsed.map { String($0) } ?? "unknown"
        return "[dvt diagnostic] phase=\(phase.rawValue) xml_status=\(status.rawValue) xml_bytes=\(size) rows=\(shape.rows) nodes=\(shape.nodes) max_depth=\(shape.maximumDepth) runs=\(shape.runs) os_log_tables=\(shape.osLogTables) os_log_schemas=\(shape.osLogSchemas) unknown_columns=\(shape.unknownColumns) bounded_mnemonics=\(shape.boundedMnemonics) start_date_present=\(shape.startDatePresent) start_date_parsed=\(date) \(columns)"
    }
}

/// Counts structure and recognizes only fixed schema names. Message, identity and path values are discarded.
private final class DVTXMLShape: NSObject, XMLParserDelegate {
    var rows = 0
    var nodes = 0
    var maximumDepth = 0
    var runs = 0
    var osLogTables = 0
    var osLogSchemas = 0
    var unknownColumns = 0
    var boundedMnemonics = 0
    var startDatePresent = false
    var limitReached = false
    var entitiesRejected = false
    var columns: Set<DVTDiagnosticColumn> = []
    private var depth = 0
    private var rowDepth: Int?
    private var mnemonic: Data?

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        nodes += 1
        maximumDepth = max(maximumDepth, depth)
        guard depth <= 64, nodes <= 250_000 else {
            limitReached = true
            parser.abortParsing()
            return
        }
        if name == "row" { rows += 1; rowDepth = depth }
        if name == "run" { runs += 1 }
        if name == "table", attributes["schema"] == "os-log" { osLogTables += 1 }
        if name == "schema", attributes["name"] == "os-log" { osLogSchemas += 1 }
        if name == "start-date" { startDatePresent = true }
        if name == "mnemonic", rowDepth == nil { mnemonic = Data() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard mnemonic != nil else { return }
        let remaining = 64 - (mnemonic?.count ?? 0)
        let prefix = string.utf8.prefix(max(remaining, 0))
        mnemonic?.append(contentsOf: prefix)
        if string.utf8.count > remaining { boundedMnemonics += 1 }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard mnemonic != nil else { return }
        let remaining = 64 - (mnemonic?.count ?? 0)
        mnemonic?.append(contentsOf: CDATABlock.prefix(max(remaining, 0)))
        if CDATABlock.count > remaining { boundedMnemonics += 1 }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "mnemonic", let value = mnemonic {
            if let column = DVTDiagnosticColumn(rawValue: String(decoding: value, as: UTF8.self)) { columns.insert(column) }
            else { unknownColumns += 1 }
            mnemonic = nil
        }
        if name == "row" { rowDepth = nil }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        entitiesRejected = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        entitiesRejected = true
        parser.abortParsing()
    }
}

@Suite("DVT structural diagnostics")
private struct DVTDiagnosticTests {
    @Test func countsExportStructureWithoutEmittingValues() throws {
        let canary = "private-dvt-value-canary"
        let xml = CollectedLogTests.exportedXML
            .replacingOccurrences(of: "<mnemonic>message</mnemonic>", with: "<mnemonic>\(canary)</mnemonic>")
            .replacingOccurrences(of: "Launched Weather", with: canary)
        try withExport(Data(xml.utf8)) { request in
            let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 16 * 1024 * 1024)
            #expect(inspection.status == .parsed)
            #expect(inspection.shape?.rows == 3)
            #expect(inspection.shape?.osLogSchemas == 1)
            #expect(inspection.shape?.columns.contains(.formatString) == true)
            #expect(inspection.shape?.columns.contains(.message) == false)
            let summary = inspection.summary(.export)
            let outputPath = try #require(request.arguments.last)
            let hidesCanary = !summary.contains(canary)
            let hidesOutputPath = !summary.contains(outputPath)
            #expect(hidesCanary)
            #expect(hidesOutputPath)
        }
    }

    @Test func reportsMalformedAndOverLimitFilesExplicitly() throws {
        try withExport(Data("<private-canary><row>".utf8)) { request in
            let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 256)
            #expect(inspection.status == .malformedXML)
            let hidesCanary = !inspection.summary(.export).contains("private-canary")
            #expect(hidesCanary)
        }
        try withExport(Data(repeating: 0x20, count: 257)) { request in
            let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 256)
            #expect(inspection.status == .overByteLimit)
            #expect(inspection.bytes == 257)
            #expect(inspection.shape == nil)
        }
    }

    @Test func rejectsEntityExpansionBeforeReadingValues() throws {
        let xml = #"<!DOCTYPE root [<!ENTITY privateCanary "private-dvt-entity-canary">]><root>&privateCanary;</root>"#
        try withExport(Data(xml.utf8)) { request in
            let inspection = DVTXMLInspection.readOutput(of: request, maximumBytes: 256)
            #expect(inspection.status == .entitiesRejected)
            let hidesCanary = !inspection.summary(.export).contains("private-dvt-entity-canary")
            #expect(hidesCanary)
        }
    }

    private func withExport(_ data: Data, body: (CommandRequest) throws -> Void) throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-diagnostic-test")
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("DVT diagnostic fixture cleanup failed.") }
        }
        let output = directory.appendingPathComponent("os-log.xml")
        try SecureFileIO.writeNewFile(data, to: output, mode: SecureFileIO.privateFileMode)
        let request = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["xctrace", "export", "--output", output.path], displayName: "DVT diagnostic fixture")
        try body(request)
    }
}
