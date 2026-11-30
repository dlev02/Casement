import Foundation
import Testing
@testable import VantageCore

/// What a problem report may never carry, and the log file's size bound. Both are easy to break
/// silently: a pattern that stops matching leaks an address into a file someone posts publicly.
@Suite struct DiagnosticsTests {
    @Test func redactionRemovesAddressesNamesAndKeys() {
        let redactor = ReportRedactor(terms: ["Studio Mac", "Mac", "Someone's iPad"])
        let text = """
        connecting to studio-mac.tail1234.ts.net (100.64.0.7) port 47820 from fd7a:115c:a1e0::5
        local route 192.168.1.20 and 10.0.0.3, loopback 127.0.0.1:47853, link fe80::1c2b:3d4e%en0
        bonjour Studios-Mac-mini.local. answered; Studio Mac paired with Someone's iPad on a Mac
        mail you@your-pc.example.com; key tskey-api-made-up-for-this-test
        identity 3f9a1c0b7e2d4f6a8b9c0d1e2f3a4b5c6d7e8f90 and token Zm9vYmFyYmF6UXV4MTIzNDU2Nzg5MEFCQ0RFRkdI
        saved to /Users/someone/Downloads/Quarterly Report.pdf, pairing code 246810
        """
        let out = redactor.redact(text)
        for leak in ["tail1234", "100.64.0.7", "fd7a:115c", "192.168.1.20", "10.0.0.3", "127.0.0.1", "fe80::",
                     "Studios-Mac-mini", "Studio Mac", "Someone's iPad", "you@", "made-up-for-this-test", "3f9a1c0b",
                     "Zm9vYmFy", "/Users/someone", "246810"] {
            #expect(!out.contains(leak), "\(leak) survived: \(out)")
        }
        // What a reader needs stays: the kind of each address, ports, times, words.
        for kept in ["<ip:tailscale>", "<ip:lan>", "<ip:loopback>:47853", "<ip:v6>", "<tailnet-name>",
                     "port 47820", "<name> paired with <name>", "Downloads/Quarterly Report.pdf", "on a Mac"] {
            #expect(out.contains(kept), "\(kept) missing: \(out)")
        }
        #expect(redactor.redact("02:19:03.123 Swift.Error::code took 1.5 s, version 1.2.3") == "02:19:03.123 Swift.Error::code took 1.5 s, version 1.2.3")
    }

    @Test func privateValuesNeverReachTheLine() {
        let name = "Studio Mac"
        let message: LogMessage = "to \(name) as \(name, privacy: .private(mask: .hash)) on \(47820) via \(name, privacy: .public)"
        #expect(message.text.hasPrefix("to <private> as <#"))
        #expect(message.text.hasSuffix("> on 47820 via Studio Mac"))
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 61)
        let line: LogMessage = "failed: \(posix)"
        #expect(line.text.contains("NSPOSIXErrorDomain 61"))
    }

    /// Lines the integration test found carrying a computer's or device's name into the file: a
    /// refusal's words, a failed connection, a notification's title. Their call sites now write the
    /// words private; the file also keeps out every name the app knows (`LogFile.keepOut`).
    @Test func logFileKeepsOutNamesItWasGiven() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "casement-log-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = LogFile()
        file.start(in: directory, launchLine: "Test 1.0")
        file.keepOut(["Studio Mac", "Mac"], from: "computers")
        file.keepOut(["Casement Dec C"], from: "paired devices")
        file.append("refused (hostIdentity): Studio Mac's identity has changed since Casement last connected to it.", level: .error, category: "client")
        file.append("connection error: connectionFailed(\"Studio Mac refused the connection.\")", level: .error, category: "client")
        file.append("notification: Casement Dec C Paired", level: .info, category: "trust")
        let code = "hostIdentity"
        let refusal = "Studio Mac's identity has changed"
        let line: LogMessage = "refused (\(code, privacy: .public)): \(refusal, privacy: .private)"
        file.append(line.text, level: .error, category: "client")
        let contents = file.contents()
        for leak in ["Studio Mac", "Casement Dec C"] { #expect(!contents.contains(leak), "\(leak) reached the file: \(contents)") }
        for kept in ["refused (hostIdentity): <name>'s identity has changed", "refused (hostIdentity): <private>",
                     "<name> Paired", "Test 1.0"] {
            #expect(contents.contains(kept), "\(kept) missing: \(contents)")
        }
        // A source replaces its own names; another source's stay.
        file.keepOut([], from: "computers")
        file.append("still Casement Dec C, now Studio Mac", level: .error, category: "test")
        #expect(file.contents().contains("still <name>, now Studio Mac"))
    }

    @Test func logFileStaysWithinTwoSegments() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "casement-log-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = LogFile(segmentLimit: 8 * 1024)
        file.start(in: directory, launchLine: "Test 1.0")
        let line = String(repeating: "x", count: 100)
        for index in 0..<2_000 { file.append("\(index) \(line)", level: index % 500 == 0 ? .error : .info, category: "test") }
        file.flush()
        #expect(file.sizeOnDisk() <= 2 * 8 * 1024)
        let contents = file.contents()
        #expect(contents.hasSuffix("1999 \(line)\n"))
        #expect(!contents.contains(" 0 \(line)"))
        file.clear()
        #expect(file.contents().contains("logs cleared"))
        #expect(file.sizeOnDisk() < 200)
    }
}
