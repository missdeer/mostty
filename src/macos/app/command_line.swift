import Foundation
import AppKit

enum MosttyCommandLine {
    static func run() -> Int32? {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "agent" { return runStateAgent(Array(args.dropFirst())) }
        if args.first == "pane" || args.first == "tab" { return runAgent(args) }
        if args == ["--help"] || args == ["-h"] {
            print("""
            Usage: Mostty [options]
              --font-size <float>       Font size in points (1..256)
              --background-opacity <n>  Background opacity (0..1)
              --background-blur <bool>  Enable background blur (true/false)
              +list-themes              List available theme names
              +validate-config         Validate configuration without opening a window
              --config-file <path>     Configuration to validate
              --help                    Show this help
              tab list [--json]         List tabs in the running application
              pane list [--tab ID]      List panes (JSON)
              pane get ID               Inspect a pane (JSON)
              pane read ID [--lines N] [--json]
              pane send-text ID TEXT    Send literal UTF-8 text
              pane send-keys ID KEY     Send one named key
              pane run ID COMMAND       Paste command and submit Enter
              agent list                List hook states
              agent report --pane ID --name NAME --session ID --seq N --state STATE [--start]
              agent watch [--since REV]  Stream state events as NDJSON
              agent hook NAME           claude/codex/gemini/antigravity/pi/omp/opencode
            """)
            return 0
        }
        if args == ["+list-themes"] {
            for index in 0..<mostty_config_refresh_themes() {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = mostty_config_theme_name(index, &buffer, buffer.count)
                print(String(decoding: buffer.prefix(count), as: UTF8.self))
            }
            return 0
        }
        if args.first == "+validate-config" {
            if args.count == 1 { return mostty_config_validate_file(nil) }
            guard args.count == 3, args[1] == "--config-file" else { return fail("Expected +validate-config [--config-file <path>]") }
            return mostty_config_validate_file(args[2])
        }
        var font: Float = -1, opacity: Float = -1, blur: Int32 = -1
        var index = 0
        while index < args.count {
            let key = args[index]
            // Finder may supply a process serial number to an application.
            if key.hasPrefix("-psn_") { index += 1; continue }
            guard index + 1 < args.count else { return fail("Missing value for \(key)") }
            let value = args[index + 1]
            switch key {
            case "--font-size":
                guard let number = Float(value), number.isFinite, (1...256).contains(number) else { return fail("Invalid font size") }
                font = number
            case "--background-opacity":
                guard let number = Float(value), number.isFinite, (0...1).contains(number) else { return fail("Invalid opacity") }
                opacity = number
            case "--background-blur":
                guard ["true", "false"].contains(value.lowercased()) else { return fail("Invalid blur value") }
                blur = value.lowercased() == "true" ? 1 : 0
            default: return fail("Unknown option: \(key)")
            }
            index += 2
        }
        mostty_config_apply_cli(font, opacity, blur)
        return nil
    }

    private static func runAgent(_ args: [String]) -> Int32 {
        do {
            guard args.count >= 2 else { return fail("Missing agent command; use --help") }
            let tabs = args[0] == "tab", verb = args[1]
            let actions = ["list": "list", "get": "get", "read": "read", "send-text": "input", "send-keys": "keys", "run": "run"]
            guard let action = actions[verb], !tabs || verb == "list" else { return fail("Unknown agent command") }
            var request: [String: Any] = ["action": action]
            var index = 2, json = false, tab: String?
            if action != "list" {
                guard index < args.count, !args[index].isEmpty, !args[index].hasPrefix("--") else { return fail("Missing pane ID") }
                request["id"] = args[index]; index += 1
            }
            if ["input", "keys", "run"].contains(action) {
                guard index < args.count else { return fail("Missing text or key") }
                request["text"] = args[index]; index += 1
            }
            while index < args.count {
                let option = args[index]; index += 1
                if option == "--json" { json = true; continue }
                guard index < args.count else { return fail("Missing value for \(option)") }
                let value = args[index]; index += 1
                if option == "--lines", action == "read", let lines = Int(value), (1...65535).contains(lines) {
                    request["lines"] = lines
                } else if option == "--tab", action == "list", !tabs {
                    tab = value
                } else { return fail("Unexpected agent argument: \(option)") }
            }
            var response = try sendRequest(request)
            if action == "read", !json {
                print(response["text"] as? String ?? "")
                return 0
            }
            if action == "list" {
                var seen = Set<String>()
                let panes = response["terminals"] as? [[String: Any]] ?? []
                let items = panes.filter { pane in
                    guard let id = pane["tab_id"] as? String else { return false }
                    if let filter = tab, filter != id { return false }
                    return !tabs || seen.insert(id).inserted
                }
                response = ["ok": true, "items": tabs ? items.map { ["id": $0["tab_id"]!, "title": $0["tab_title"]!, "active": $0["tab_active"]!] } : items]
            }
            print(String(decoding: try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]), as: UTF8.self))
            return 0
        } catch { return fail(error.localizedDescription) }
    }

    private static func runStateAgent(_ args: [String]) -> Int32 {
        let hookMode = args.first == "hook"
        do {
            let bytes = Array(try JSONSerialization.data(withJSONObject: args))
            var output = [UInt8](repeating: 0, count: 65536)
            let count = mostty_agent_cli_parse(bytes, bytes.count, &output, output.count)
            guard count > 0,
                  let parsed = try JSONSerialization.jsonObject(with: Data(output.prefix(count))) as? [String: Any],
                  let command = parsed["command"] as? [String: Any],
                  var request = command["request"] as? [String: Any] else { throw TerminalAutomation.Failure("Invalid agent arguments; use --help") }
            if hookMode {
                guard let pane = ProcessInfo.processInfo.environment["MOSTTY_PANE_ID"], !pane.isEmpty else { return 0 }
                var input = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: 4096), !chunk.isEmpty {
                    input.append(chunk)
                    guard input.count <= 65536 else { throw TerminalAutomation.Failure("Hook input exceeds 64 KiB") }
                }
                guard input.count <= 65536, let name = command["hook"] as? String else { throw TerminalAutomation.Failure("Invalid hook input") }
                let nameBytes = Array(name.utf8), paneBytes = Array(pane.utf8), inputBytes = Array(input)
                let length = mostty_agent_hook_request(nameBytes, nameBytes.count, paneBytes, paneBytes.count,
                                                       inputBytes, inputBytes.count, &output, output.count)
                guard length > 0 else { throw TerminalAutomation.Failure("Invalid hook payload") }
                let decoded = try JSONSerialization.jsonObject(with: Data(output.prefix(length)), options: [.fragmentsAllowed])
                guard let report = decoded as? String else { return 0 }
                let tty = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/tty"))
                defer { try? tty.close() }
                try tty.write(contentsOf: Data(report.utf8))
                return 0
            }
            let watch = command["watch"] as? Bool ?? false
            while true {
                let response = try sendRequest(request)
                guard response["ok"] as? Bool == true else {
                    throw TerminalAutomation.Failure(response["error"] as? String ?? "AgentRequestFailed")
                }
                if hookMode { return 0 }
                let agent = request["agent"] as! [String: Any]
                if watch && agent["action"] as? String == "events" {
                    guard response["gap"] as? Bool != true else { throw TerminalAutomation.Failure("AgentEventGapResnapshotRequired") }
                    for event in response["events"] as? [[String: Any]] ?? [] {
                        print(String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self))
                    }
                } else {
                    print(String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self))
                }
                fflush(stdout)
                if !watch { return 0 }
                request["agent"] = ["action": "events", "since": response["revision"]!]
                Thread.sleep(forTimeInterval: 0.25)
            }
        } catch {
            _ = fail(error.localizedDescription)
            return hookMode ? 1 : 2
        }
    }

    private static func sendRequest(_ request: [String: Any]) throws -> [String: Any] {
            guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.dfordsoft.mostty.terminal")
                .filter({ $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }).count == 1 else {
                throw TerminalAutomation.Failure("Expected one running Mostty application")
            }
            let data = try JSONSerialization.data(withJSONObject: request)
            guard data.count <= 65536 else { throw TerminalAutomation.Failure("RequestTooLarge") }
            // Pass JSON as argv, never interpolate terminal text into AppleScript.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", """
                on run argv
                    tell application id "com.dfordsoft.mostty.terminal"
                        return agent request (item 1 of argv)
                    end tell
                end run
                """, String(decoding: data, as: UTF8.self)]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output; process.standardError = errors
            try process.run()
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw TerminalAutomation.Failure(String(decoding: diagnostics, as: UTF8.self)) }
            guard let response = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else { throw TerminalAutomation.Failure("InvalidResponse") }
            return response
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("Mostty: \(message)\n".utf8))
        return 2
    }
}
