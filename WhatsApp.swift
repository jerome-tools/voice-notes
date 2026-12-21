import AppKit
import ApplicationServices
import SQLite3

/// Finds WhatsApp voice messages: from WhatsApp's own database when possible (who sent it, when, how long),
/// otherwise from the audio files it has downloaded.
enum WhatsApp {
    /// Where the Mac WhatsApp app keeps its messages and downloaded media.
    static let container = ProcessInfo.processInfo.environment["VOICENOTES_WHATSAPP_DIR"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared", isDirectory: true)
    static let audioExtensions: Set<String> = ["opus", "ogg", "oga", "m4a", "mp3", "aac", "amr", "wav", "caf"]

    struct VoiceMessage {
        let url: URL?           // nil when WhatsApp hasn't downloaded it yet
        let date: Date          // when it was sent
        var sender: String?
        var duration: Double?   // seconds

        /// "Alex · Today 10:00 · 0:42"
        var label: String {
            [sender, WhatsApp.label(for: date), duration.map(WhatsApp.length)].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// The newest voice messages first.
    static func recent(limit: Int) throws -> [VoiceMessage] {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: container.path)
        } catch CocoaError.fileReadNoSuchFile {
            throw Transcriber.Failure("WhatsApp's files weren't found. Is the WhatsApp app installed on this Mac?")
        } catch {
            throw Transcriber.Failure("""
            Voice Notes isn't allowed to read WhatsApp's files. Open System Settings → Privacy & Security → \
            Full Disk Access, turn on Voice Notes, then try again.
            """)
        }
        if let messages = try? Database.voiceMessages(limit: limit), !messages.isEmpty { return messages }
        return downloadedFiles(limit: limit)
    }

    /// Fallback when the database can't be read: downloaded audio files, newest first (by download time).
    private static func downloadedFiles(limit: Int) -> [VoiceMessage] {
        let fm = FileManager.default
        let media = container.appendingPathComponent("Message", isDirectory: true)
        let root = fm.fileExists(atPath: media.path) ? media : container
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var found: [VoiceMessage] = []
        for case let url as URL in fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) ?? .init()
        where audioExtensions.contains(url.pathExtension.lowercased()) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let date = values.contentModificationDate else { continue }
            found.append(VoiceMessage(url: url, date: date))
        }
        return Array(found.sorted { $0.date > $1.date }.prefix(limit))
    }

    /// "Today 14:32", "Yesterday 09:10", "Mon 18 Oct 20:05".
    static func label(for date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday \(time)" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + " \(time)"
    }

    /// 42 → "0:42", 75 → "1:15"
    static func length(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - WhatsApp's message database

extension WhatsApp {
    enum Database {
        private static let file = container.appendingPathComponent("ChatStorage.sqlite")

        /// Voice messages newest first, with sender, sent time and length.
        static func voiceMessages(limit: Int) throws -> [VoiceMessage] {
            // WhatsApp keeps the database open, so read a copy (instant on APFS) instead of the live file.
            let copy = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
                .appendingPathComponent("VoiceNotes-\(UUID().uuidString)", isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: copy, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: copy) }
            let db = copy.appendingPathComponent("ChatStorage.sqlite")
            try fm.copyItem(at: file, to: db)
            for suffix in ["-wal", "-shm"] {
                try? fm.copyItem(at: URL(fileURLWithPath: file.path + suffix), to: URL(fileURLWithPath: db.path + suffix))
            }

            var handle: OpaquePointer?
            guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
                throw Transcriber.Failure("Couldn't open WhatsApp's message database.")
            }
            defer { sqlite3_close(handle) }

            // Only use columns this version of WhatsApp actually has.
            let message = columns("ZWAMESSAGE", handle)
            let media = columns("ZWAMEDIAITEM", handle)
            let chat = columns("ZWACHATSESSION", handle)
            let member = columns("ZWAGROUPMEMBER", handle)
            guard message.contains("ZMESSAGEDATE"), media.contains("ZMEDIALOCALPATH") else {
                throw Transcriber.Failure("WhatsApp's database looks different than expected.")
            }
            let join: String
            if media.contains("ZMESSAGE") { join = "m.Z_PK = i.ZMESSAGE" }
            else if message.contains("ZMEDIAITEM") { join = "m.ZMEDIAITEM = i.Z_PK" }
            else { throw Transcriber.Failure("WhatsApp's database looks different than expected.") }

            let duration = media.contains("ZMOVIEDURATION") ? "i.ZMOVIEDURATION" : "NULL"
            let fromMe = message.contains("ZISFROMME") ? "m.ZISFROMME" : "0"
            let chatName = chat.contains("ZPARTNERNAME") && message.contains("ZCHATSESSION") ? "s.ZPARTNERNAME" : "NULL"
            let memberName = member.contains("ZCONTACTNAME") && message.contains("ZGROUPMEMBER") ? "g.ZCONTACTNAME" : "NULL"
            let pushName = message.contains("ZPUSHNAME") ? "m.ZPUSHNAME" : "NULL"
            var joins = ""
            if chatName != "NULL" { joins += " LEFT JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION" }
            if memberName != "NULL" { joins += " LEFT JOIN ZWAGROUPMEMBER g ON g.Z_PK = m.ZGROUPMEMBER" }
            let audio = audioExtensions.map { "lower(i.ZMEDIALOCALPATH) LIKE '%.\($0)'" }.joined(separator: " OR ")
            let voiceType = message.contains("ZMESSAGETYPE") ? " OR m.ZMESSAGETYPE = 3" : ""

            let sql = """
            SELECT m.ZMESSAGEDATE, i.ZMEDIALOCALPATH, \(duration), \(fromMe), \(memberName), \(pushName), \(chatName)
            FROM ZWAMEDIAITEM i JOIN ZWAMESSAGE m ON \(join)\(joins)
            WHERE (\(audio)\(voiceType))
            ORDER BY m.ZMESSAGEDATE DESC LIMIT \(limit)
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Transcriber.Failure("Couldn't read WhatsApp's message database.")
            }
            defer { sqlite3_finalize(statement) }

            var found: [VoiceMessage] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 0))
                let path = text(statement, 1)
                let seconds = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 2)
                let sender = sqlite3_column_int(statement, 3) == 1
                    ? "You" : (text(statement, 4) ?? text(statement, 6) ?? text(statement, 5))
                found.append(VoiceMessage(url: path.flatMap(resolve), date: date, sender: sender,
                                          duration: seconds.flatMap { $0 > 0 ? $0 : nil }))
            }
            return found
        }

        private static func columns(_ table: String, _ db: OpaquePointer) -> Set<String> {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT name FROM pragma_table_info('\(table)')", -1, &statement, nil) == SQLITE_OK,
                  let statement else { return [] }
            defer { sqlite3_finalize(statement) }
            var names: Set<String> = []
            while sqlite3_step(statement) == SQLITE_ROW { if let name = text(statement, 0) { names.insert(name) } }
            return names
        }

        private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
            guard let raw = sqlite3_column_text(statement, column) else { return nil }
            let value = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        /// The database stores paths relative to WhatsApp's folder; find the actual file.
        private static func resolve(_ path: String) -> URL? {
            let fm = FileManager.default
            if path.hasPrefix("/") { return fm.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil }
            return [container.appendingPathComponent("Message"), container]
                .map { $0.appendingPathComponent(path) }
                .first { fm.fileExists(atPath: $0.path) }
        }
    }
}

// MARK: - The voice message under the mouse

extension WhatsApp {
    enum Hover {
        enum Outcome {
            case notOverWhatsApp
            case found(VoiceMessage)
            case notFound
        }

        /// Reads what WhatsApp says about the message under the mouse and finds that voice message.
        static func voiceMessageUnderMouse(among messages: [VoiceMessage]) -> Outcome {
            guard let levels = textsUnderMouse() else { return .notOverWhatsApp }
            var log = "Under the mouse:\n"
            var result: VoiceMessage?
            // The first level that mentions a time is the message itself. Anything above it is the whole chat.
            for (depth, texts) in levels.enumerated() {
                let found = clue(texts)
                log += "  level \(depth): \(texts.joined(separator: " | ").prefix(300))\n    clue: \(found)\n"
                guard !found.times.isEmpty else { continue }
                if found.times.count <= 3 { result = bestMatch(found, among: messages) }
                break
            }
            log += "Matched: \(result.map { "\($0.label) → \($0.url?.lastPathComponent ?? "not downloaded")" } ?? "nothing")\n"
            writeLog(log)
            return result.map { .found($0) } ?? .notFound
        }

        /// What WhatsApp says about one message, e.g.
        /// "Voice message, Duration: 1 minute, 31 seconds, 21 October at 22:02".
        struct Clue: CustomStringConvertible {
            var times: Set<String> = []     // "22:02", plus "1:31" when the length is written that way
            var seconds: Double?            // length written in words
            var day: Int?                   // day of the month

            var description: String { "times \(times.sorted()), seconds \(seconds.map { "\($0)" } ?? "-"), day \(day.map { "\($0)" } ?? "-")" }
        }

        static func clue(_ texts: [String]) -> Clue {
            let text = texts.joined(separator: " ")
                .replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "")
            var clue = Clue(times: clockTokens([text]))
            // "1 minute, 31 seconds" / "1 minute 31 secondes" / "45 seconds"
            let minutes = number(in: text, followedBy: #"\s*min"#)
            let seconds = number(in: text, followedBy: #"\s*s(?:ec|\b)"#)
            if minutes != nil || seconds != nil { clue.seconds = Double((minutes ?? 0) * 60 + (seconds ?? 0)) }
            // "21Octoberat22:02" / "21 octobre à 22:02"
            clue.day = number(in: text, followedBy: #"\s*[A-Za-zÀ-ÿ]{3,}\s*(?:at|à)?\s*\d{1,2}\s?[:h.]\s?\d{2}"#)
            return clue
        }

        private static func number(in text: String, followedBy suffix: String) -> Int? {
            let regex = try! NSRegularExpression(pattern: #"(?<!\d)(\d{1,3})(?="# + suffix + ")", options: [.caseInsensitive])
            guard let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(m.range(at: 1), in: text) else { return nil }
            return Int(text[range])
        }

        /// The voice message whose sent time matches, preferring one whose length and day match too.
        static func bestMatch(_ clue: Clue, among messages: [VoiceMessage]) -> VoiceMessage? {
            let scored = messages.map { ($0, score($0, clue)) }.filter { $0.1 > 0 }
            guard let best = scored.map(\.1).max() else { return nil }
            return scored.first { $0.1 == best }?.0  // newest first, so the latest of equals wins
        }

        /// 2 points for the sent time (required), 2 for the length, 1 for the day.
        static func score(_ message: VoiceMessage, _ clue: Clue) -> Int {
            let parts = Calendar.current.dateComponents([.day, .hour, .minute], from: message.date)
            let hour = parts.hour ?? 0, minute = String(format: "%02d", parts.minute ?? 0)
            let times: Set = ["\(hour):\(minute)", "\(hour % 12 == 0 ? 12 : hour % 12):\(minute)"]
            guard !times.isDisjoint(with: clue.times) else { return 0 }
            var points = 2
            if let length = message.duration {
                if let seconds = clue.seconds {
                    if abs(seconds - length) <= 1.5 { points += 2 }
                } else if !Set([-1.0, 0, 1].map { WhatsApp.length(max(0, length + $0)) }).isDisjoint(with: clue.times) {
                    points += 2
                }
            }
            if let day = clue.day, day == parts.day { points += 1 }
            return points
        }

        /// Every "10:00", "0:42", "10h00" in the texts, written as "10:00", "0:42".
        static func clockTokens(_ texts: [String]) -> Set<String> {
            let regex = try! NSRegularExpression(pattern: #"(?<!\d)(\d{1,2})\s?[:h.]\s?(\d{2})(?!\d)"#)
            var tokens: Set<String> = []
            for text in texts {
                for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    guard let a = Range(m.range(at: 1), in: text), let b = Range(m.range(at: 2), in: text),
                          let hours = Int(text[a]) else { continue }
                    tokens.insert("\(hours):\(text[b])")
                }
            }
            return tokens
        }

        /// Texts around the mouse: the element under it, then each bigger container around it.
        /// nil when the mouse isn't over WhatsApp.
        private static func textsUnderMouse() -> [[String]]? {
            let mouse = NSEvent.mouseLocation
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 1)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(mouse.x), Float(top - mouse.y), &hit) == .success,
                  let hit else { return nil }
            var pid: pid_t = 0
            AXUIElementGetPid(hit, &pid)
            let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() ?? ""
            guard bundle.contains("whatsapp") else { return nil }

            var levels: [[String]] = []
            var element: AXUIElement? = hit
            for _ in 0..<8 {
                guard let current = element else { break }
                var budget = 120
                levels.append(texts(in: current, depth: 6, budget: &budget))
                if let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() {
                    element = (parent as! AXUIElement)
                } else {
                    element = nil
                }
            }
            return levels
        }

        private static func texts(in element: AXUIElement, depth: Int, budget: inout Int) -> [String] {
            guard budget > 0 else { return [] }
            budget -= 1
            var found: [String] = []
            for name in [kAXDescriptionAttribute, kAXValueAttribute, kAXTitleAttribute, kAXHelpAttribute] {
                if let text = attribute(element, name) as? String, !text.isEmpty, !found.contains(text) { found.append(text) }
            }
            guard depth > 0, let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return found }
            for child in children { found += texts(in: child, depth: depth - 1, budget: &budget) }
            return found
        }

        private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }

        /// What the last ⌥T saw, in ~/Library/Logs/Voice Notes.log, to fix things if a message isn't found.
        private static func writeLog(_ text: String) {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Voice Notes.log")
            try? "\(Date())\n\(text)".write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
