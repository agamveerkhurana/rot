import RotCore
import Foundation

public struct SkillContextNeeds: Codable, Equatable, Sendable {
    public let screen: String       // "required" | "optional" | "never"
    public let browserPage: String
    public let documents: String
    public let memory: String       // "read" | "none"

    public init(screen: String = "optional", browserPage: String = "optional", documents: String = "optional", memory: String = "read") {
        self.screen = screen
        self.browserPage = browserPage
        self.documents = documents
        self.memory = memory
    }
}

public struct SkillDefinition: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let version: String
    public let output: String
    public let allowedTools: [String]
    public let mcpServers: [String]
    public let modelTier: String
    public let contextNeeds: SkillContextNeeds
    public let consent: String
    public let execution: String
    public let body: String
    public let sourcePath: String

    public init(
        id: String,
        name: String,
        description: String,
        version: String = "2.0.0",
        output: String = "answer",
        allowedTools: [String] = [],
        mcpServers: [String] = [],
        modelTier: String = "balanced",
        contextNeeds: SkillContextNeeds = SkillContextNeeds(),
        consent: String = "ask_if_external",
        execution: String = "inline",
        body: String,
        sourcePath: String
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.version = version
        self.output = output
        self.allowedTools = allowedTools
        self.mcpServers = mcpServers
        self.modelTier = modelTier
        self.contextNeeds = contextNeeds
        self.consent = consent
        self.execution = execution
        self.body = body
        self.sourcePath = sourcePath
    }
}

public struct SkillRoutingSummary: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let modelTier: String
    public let output: String
}

/// Loads, validates, and hot-reloads open-standard `SKILL.md` v2 definitions with YAML frontmatter.
public actor SkillsRegistry {
    private let directories: [URL]
    private var skills: [String: SkillDefinition] = [:]
    private var mtimes: [String: Date] = [:]

    public init(directories: [URL]) {
        self.directories = directories
    }

    @discardableResult
    public func reload() throws -> [SkillDefinition] {
        let fm = FileManager.default
        var loaded: [String: SkillDefinition] = [:]
        var nextMTimes: [String: Date] = [:]

        for dir in directories {
            guard fm.fileExists(atPath: dir.path) else { continue }
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let candidate: URL
                let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    candidate = child.appendingPathComponent("SKILL.md")
                } else if child.pathExtension.lowercased() == "md" {
                    candidate = child
                } else {
                    continue
                }
                guard fm.fileExists(atPath: candidate.path) else { continue }
                let mtime = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                nextMTimes[candidate.path] = mtime
                let raw = try String(contentsOf: candidate, encoding: .utf8)
                let skill = try Self.parse(raw, sourcePath: candidate.path)
                loaded[skill.id] = skill
            }
        }
        self.skills = loaded
        self.mtimes = nextMTimes
        return listSkills()
    }

    /// Hot-reloads only if any SKILL.md modification timestamp or file list changed.
    @discardableResult
    public func reloadIfChanged() throws -> Bool {
        let fm = FileManager.default
        var current: [String: Date] = [:]
        for dir in directories where fm.fileExists(atPath: dir.path) {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let candidate = isDir ? child.appendingPathComponent("SKILL.md") : (child.pathExtension.lowercased() == "md" ? child : nil)
                guard let candidate, fm.fileExists(atPath: candidate.path) else { continue }
                current[candidate.path] = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            }
        }
        if current != mtimes {
            _ = try reload()
            return true
        }
        return false
    }

    public func listSkills() -> [SkillDefinition] {
        skills.values.sorted { $0.id < $1.id }
    }

    public func skill(id: String) -> SkillDefinition? {
        skills[id]
    }

    public func routingSummaries() -> [SkillRoutingSummary] {
        listSkills().map {
            SkillRoutingSummary(id: $0.id, name: $0.name, description: $0.description, modelTier: $0.modelTier, output: $0.output)
        }
    }

    // MARK: - Strict Zero-Dependency YAML Frontmatter Parser

    public static func parse(_ markdown: String, sourcePath: String) throws -> SkillDefinition {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else {
            throw AppError(code: .invalidInput, userMessage: "Skill file missing YAML frontmatter.", technicalDetail: sourcePath)
        }
        let afterStart = normalized.dropFirst(4)
        guard let endRange = afterStart.range(of: "\n---\n") ?? afterStart.range(of: "\n---") else {
            throw AppError(code: .invalidInput, userMessage: "Skill frontmatter is unterminated.", technicalDetail: sourcePath)
        }
        let yamlText = String(afterStart[..<endRange.lowerBound])
        let body = String(afterStart[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)

        let parsed = parseYAMLSubset(yamlText)
        let id = (parsed.scalars["id"] ?? parsed.scalars["name"] ?? "").trimmingCharacters(in: .whitespaces)
        guard id.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil else {
            throw AppError(code: .invalidInput, userMessage: "Skill id/name must be lowercase alphanumeric/hyphens.", technicalDetail: "id=\(id)")
        }
        let name = parsed.scalars["name"] ?? id
        let description = parsed.scalars["description"] ?? ""
        guard !description.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Skill description is required.", technicalDetail: "id=\(id)")
        }
        let ctxMap = parsed.maps["context-needs"] ?? [:]
        let contextNeeds = SkillContextNeeds(
            screen: ctxMap["screen"] ?? "optional",
            browserPage: ctxMap["browser_page"] ?? ctxMap["browser-page"] ?? "optional",
            documents: ctxMap["documents"] ?? "optional",
            memory: ctxMap["memory"] ?? "read"
        )

        return SkillDefinition(
            id: id,
            name: name,
            description: description,
            version: parsed.scalars["version"] ?? "2.0.0",
            output: parsed.scalars["output"] ?? "answer",
            allowedTools: parsed.lists["allowed-tools"] ?? [],
            mcpServers: parsed.lists["mcp-servers"] ?? [],
            modelTier: parsed.scalars["model-tier"] ?? parsed.scalars["model"] ?? "balanced",
            contextNeeds: contextNeeds,
            consent: parsed.scalars["consent"] ?? "ask_if_external",
            execution: parsed.scalars["execution"] ?? "inline",
            body: body,
            sourcePath: sourcePath
        )
    }

    private struct ParsedYAML {
        var scalars: [String: String] = [:]
        var lists: [String: [String]] = [:]
        var maps: [String: [String: String]] = [:]
    }

    private static func parseYAMLSubset(_ text: String) -> ParsedYAML {
        var out = ParsedYAML()
        let lines = text.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                i += 1
                continue
            }
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else {
                i += 1
                continue
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let valueRaw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            if valueRaw == ">" || valueRaw == "|" {
                var block: [String] = []
                i += 1
                while i < lines.count, lines[i].hasPrefix("  ") || lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    let b = lines[i].trimmingCharacters(in: .whitespaces)
                    if !b.isEmpty { block.append(b) }
                    i += 1
                }
                out.scalars[key] = block.joined(separator: valueRaw == "|" ? "\n" : " ")
                continue
            }

            if valueRaw.hasPrefix("[") && valueRaw.hasSuffix("]") {
                let inner = valueRaw.dropFirst().dropLast()
                out.lists[key] = inner.split(separator: ",").map { unquote($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
                i += 1
                continue
            }

            if valueRaw.isEmpty {
                var listItems: [String] = []
                var mapItems: [String: String] = [:]
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    let nt = next.trimmingCharacters(in: .whitespaces)
                    if nt.isEmpty || nt.hasPrefix("#") {
                        i += 1
                        continue
                    }
                    guard next.hasPrefix("  ") || next.hasPrefix("\t") else { break }
                    if nt.hasPrefix("- ") {
                        listItems.append(unquote(String(nt.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
                    } else if let c = nt.firstIndex(of: ":") {
                        let mk = nt[..<c].trimmingCharacters(in: .whitespaces)
                        let mv = unquote(nt[nt.index(after: c)...].trimmingCharacters(in: .whitespaces))
                        mapItems[mk] = mv
                    }
                    i += 1
                }
                if !listItems.isEmpty { out.lists[key] = listItems }
                if !mapItems.isEmpty { out.maps[key] = mapItems }
                continue
            }

            out.scalars[key] = unquote(valueRaw)
            i += 1
        }
        return out
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            return String(s.dropFirst().dropLast())
        }
        return s
    }
}
