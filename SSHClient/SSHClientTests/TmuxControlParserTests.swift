import XCTest
@testable import SSHClient

final class TmuxControlParserTests: XCTestCase {
    // MARK: - stripDCSEnvelope

    func testStripsDCSPrefixAndStTerminator() {
        let s = "\u{1B}P1000p%begin 0 1 0\u{1B}\\"
        XCTAssertEqual(TmuxControlParser.stripDCSEnvelope(s), "%begin 0 1 0")
    }

    func testStripsBareEscapeTerminator() {
        let s = "\u{1B}P1000p%end 0 1 0\u{1B}"
        XCTAssertEqual(TmuxControlParser.stripDCSEnvelope(s), "%end 0 1 0")
    }

    func testLeavesUnenvelopedLineAlone() {
        XCTAssertEqual(TmuxControlParser.stripDCSEnvelope("%output %1 hi"), "%output %1 hi")
    }

    // MARK: - decodeEscapes

    func testDecodesDoubleBackslash() {
        XCTAssertEqual(TmuxControlParser.decodeEscapes("a\\\\b"), Data("a\\b".utf8))
    }

    func testDecodesOctalEscape() {
        // \033 → ESC (0x1B), \015 → CR
        XCTAssertEqual(TmuxControlParser.decodeEscapes("\\033[A\\015"), Data([0x1B, 0x5B, 0x41, 0x0D]))
    }

    func testPassesThroughOrdinaryBytes() {
        XCTAssertEqual(TmuxControlParser.decodeEscapes("hello"), Data("hello".utf8))
    }

    func testTrailingLoneBackslashIsLiteral() {
        XCTAssertEqual(TmuxControlParser.decodeEscapes("x\\"), Data("x\\".utf8))
    }

    // MARK: - feed (stateful event extraction)

    func testEmitsBeginAndEndWithBody() {
        let parser = TmuxControlParser()
        let stream = "%begin 1234 7 0\nhello\nworld\n%end 1234 7 0\n"
        let events = parser.feed(Data(stream.utf8))

        XCTAssertEqual(events.count, 2)
        guard case .beginResponse(let begID) = events[0] else {
            XCTFail("expected .beginResponse, got \(events[0])"); return
        }
        XCTAssertEqual(begID, "7")
        guard case .endResponse(let endID, let body) = events[1] else {
            XCTFail("expected .endResponse, got \(events[1])"); return
        }
        XCTAssertEqual(endID, "7")
        XCTAssertEqual(body, "hello\nworld")
    }

    func testEmitsErrorResponse() {
        let parser = TmuxControlParser()
        let events = parser.feed(Data("%begin 1 9 0\noops\n%error 1 9 0\n".utf8))
        XCTAssertEqual(events.count, 2)
        guard case .errorResponse(let id, let body) = events[1] else {
            XCTFail("expected .errorResponse, got \(events[1])"); return
        }
        XCTAssertEqual(id, "9")
        XCTAssertEqual(body, "oops")
    }

    func testEmitsExitWithReason() {
        let parser = TmuxControlParser()
        let events = parser.feed(Data("%exit detached\n".utf8))
        XCTAssertEqual(events.count, 1)
        guard case .exit(let reason) = events[0] else {
            XCTFail("expected .exit, got \(events[0])"); return
        }
        XCTAssertEqual(reason, "detached")
    }

    func testEmitsExitWithoutReason() {
        let parser = TmuxControlParser()
        let events = parser.feed(Data("%exit\n".utf8))
        guard case .exit(let reason) = events.first else {
            XCTFail("expected .exit"); return
        }
        XCTAssertNil(reason)
    }

    func testDecodesPaneOutput() {
        let parser = TmuxControlParser()
        // ESC + "[A" + CR — typical cursor-up + carriage-return sequence
        let events = parser.feed(Data("%output %1 \\033[A\\015\n".utf8))
        XCTAssertEqual(events.count, 1)
        guard case .paneOutput(let pane, let bytes) = events[0] else {
            XCTFail("expected .paneOutput, got \(events[0])"); return
        }
        XCTAssertEqual(pane, "%1")
        XCTAssertEqual(bytes, Data([0x1B, 0x5B, 0x41, 0x0D]))
    }

    func testReassemblesAcrossChunks() {
        let parser = TmuxControlParser()
        // Split the same message across three feeds; only the chunk containing
        // the newline should produce events.
        var events = parser.feed(Data("%output %2 hel".utf8))
        XCTAssertTrue(events.isEmpty)
        events = parser.feed(Data("lo".utf8))
        XCTAssertTrue(events.isEmpty)
        events = parser.feed(Data("\n".utf8))
        XCTAssertEqual(events.count, 1)
        guard case .paneOutput(let pane, let bytes) = events[0] else {
            XCTFail("expected .paneOutput"); return
        }
        XCTAssertEqual(pane, "%2")
        XCTAssertEqual(bytes, Data("hello".utf8))
    }

    func testCRLFLineEndingsAreHandled() {
        let parser = TmuxControlParser()
        let events = parser.feed(Data("%exit\r\n".utf8))
        guard case .exit = events.first else {
            XCTFail("expected .exit, got \(String(describing: events.first))"); return
        }
    }

    func testStrayNonProtocolLineEmittedAsNotification() {
        let parser = TmuxControlParser()
        let events = parser.feed(Data("hello stranger\n".utf8))
        guard case .notification(let line) = events.first else {
            XCTFail("expected .notification"); return
        }
        XCTAssertEqual(line, "hello stranger")
    }
}
