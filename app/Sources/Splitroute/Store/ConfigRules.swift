import Foundation

// The rules for lists: validation and the pure edits, ported from the daemon's config package. They work on
// canonical entry lines: the service's `canon_entries` turns what the user typed into canonical lines first (or
// refuses it), so the edits here never parse entry syntax themselves.

extension Config {
    static let defaultBaseURL = "https://raw.githubusercontent.com/split-route/routing-rules/release"
    static let defaultRefreshHours = 24
    static let maxRefreshHours = 7 * 24
    static let maxEntries = 100_000
    private static let maxNameLength = 64
    static let maxDescription = 120
    private static let maxURLLength = 2048

    /// What a new database starts with.
    static var initial: Config {
        var c = Config()
        c.lists = [RouteList(name: "ir-cidr", action: .direct)]
        return c
    }

    /// The release download address, without a trailing slash.
    var listsURL: String {
        guard let b = baseURL, !b.isEmpty else { return Config.defaultBaseURL }
        return b.hasSuffix("/") ? String(b.dropLast()) : b
    }

    private static let releaseName = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9-]*$")

    /// Accepts https addresses without credentials (a password in the address would sit in the database).
    static func validateImportURL(_ raw: String) throws {
        guard raw.count <= maxURLLength else { throw StoreError("Import address longer than \(maxURLLength) characters.") }
        guard let u = URL(string: raw), u.scheme == "https", let host = u.host, !host.isEmpty else {
            throw StoreError("Import address \"\(raw)\": it must be https://host/...")
        }
        if u.user != nil || u.password != nil {
            throw StoreError("The import address must not hold a user name or password (the settings are readable by every local user).")
        }
    }

    /// Checks everything a write must keep true; the schema's constraints are a second line of defense.
    func validate() throws {
        if let b = baseURL, !b.isEmpty, !b.hasPrefix("https://") { throw StoreError("The release address must be https.") }
        if finalAction == .none { throw StoreError("The default route must go direct, be blocked or use a server.") }
        if !Config.dnsTypes.contains(dnsType) { throw StoreError("\"\(dnsType)\" is not a DNS type.") }
        // The only text stored is the canonical one, so what the service is sent is what it accepts.
        if !dnsServer.isEmpty && ResolverAddress.canonical(dnsServer) != dnsServer { throw StoreError("The DNS server must be an IP address, like 1.1.1.1.") }
        if !Config.tunStacks.contains(tunStack) { throw StoreError("\"\(tunStack)\" is not a network stack.") }
        if tunMTU != 0 && !(1280...9000).contains(tunMTU) { throw StoreError("The MTU must be from 1280 to 9000.") }
        if !tlsFingerprint.isEmpty && !Config.tlsFingerprints.contains(tlsFingerprint) { throw StoreError("\"\(tlsFingerprint)\" is not a known TLS fingerprint.") }
        if let t = finalTunnel, !t.isEmpty {
            if finalAction != .tunnel { throw StoreError("Only the server action can name a server.") }
            if t.utf8.count > Config.maxNameLength || t.trimmingCharacters(in: .whitespaces) != t {
                throw StoreError("The server name \"\(t)\" is not valid.")
            }
        }
        var seen = Set<String>()
        for l in lists {
            let n = l.name
            if n.isEmpty || n.utf8.count > Config.maxNameLength || n.trimmingCharacters(in: .whitespaces) != n {
                throw StoreError("Rule name \"\(n)\": 1-\(Config.maxNameLength) characters, no leading or trailing spaces.")
            }
            if let d = l.description {
                if d.count > Config.maxDescription || d.contains(where: \.isNewline) || d.trimmingCharacters(in: .whitespaces) != d {
                    throw StoreError("Rule \"\(n)\": the description is one line of at most \(Config.maxDescription) characters.")
                }
                if !l.custom && l.importSource == nil { throw StoreError("Rule \"\(n)\": only custom rules and imports have a description of their own.") }
            }
            if l.custom && l.importSource != nil { throw StoreError("Rule \"\(n)\" is custom or an import, not both.") }
            if !l.custom, l.importSource == nil,
               Config.releaseName.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) == nil {
                throw StoreError("Invalid rule name \"\(n)\".")
            }
            if !l.custom && !l.rules.isEmpty { throw StoreError("Rule \"\(n)\": only custom rules have fields of their own.") }
            if let t = l.tunnel, !t.isEmpty {
                if l.action != .tunnel { throw StoreError("Rule \"\(n)\": only a rule that uses a server can name one.") }
                if t.utf8.count > Config.maxNameLength || t.trimmingCharacters(in: .whitespaces) != t {
                    throw StoreError("Rule \"\(n)\": the server name \"\(t)\" is not valid.")
                }
            }
            if !seen.insert(n).inserted { throw StoreError("Rule \"\(n)\" appears twice.") }
            if let im = l.importSource {
                try Config.validateImportURL(im.url)
                if let h = im.refreshHours, h < 0 || h > Config.maxRefreshHours {
                    throw StoreError("Rule \"\(n)\": refresh must be 1-\(Config.maxRefreshHours) hours.")
                }
            }
        }
    }

    // MARK: Edits. Each returns a new Config; the caller validates and writes it.

    private func index(_ name: String) -> Int? { lists.firstIndex { $0.name == name } }

    private func adding(_ l: RouteList) throws -> Config {
        if index(l.name) != nil { throw StoreError("Rule \"\(l.name)\" already exists.") }
        var c = self
        c.lists.append(l)
        try c.validate()
        return c
    }

    func creating(_ name: String, _ a: Action, description: String? = nil) throws -> Config {
        var l = RouteList(name: name, action: a, custom: true)
        l.description = description?.nilIfEmpty
        return try adding(l)
    }

    func enablingRelease(_ name: String, _ a: Action) throws -> Config { try adding(RouteList(name: name, action: a)) }

    func importing(_ name: String, _ a: Action, url: String, description: String? = nil) throws -> Config {
        var l = RouteList(name: name, action: a)
        l.description = description?.nilIfEmpty
        l.importSource = ImportSource(url: url, refreshHours: nil)
        return try adding(l)
    }

    func removing(_ name: String) throws -> Config {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        var c = self
        c.lists.remove(at: i)
        return c
    }

    /// Release lists are named by the release, so only custom lists and imports can be renamed.
    func renaming(_ name: String, to new: String) throws -> Config {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        if !lists[i].custom && lists[i].importSource == nil {
            throw StoreError("\"\(name)\" is a ready-made rule; only custom rules and imports can be renamed.")
        }
        if new != name && index(new) != nil { throw StoreError("Rule \"\(new)\" already exists.") }
        var c = self
        c.lists[i].name = new
        try c.validate()
        return c
    }

    /// Where traffic no list matches goes. `tunnel` names a tunnel for the tunnel action; nil is the selected one.
    func settingFinal(_ a: Action, tunnel: String?) throws -> Config {
        var c = self
        c.finalAction = a
        c.finalTunnel = (tunnel?.isEmpty ?? true) ? nil : tunnel
        try c.validate()
        return c
    }

    /// Points an import at another address; its entries are dropped until the new one is downloaded (the store does that).
    func settingImportURL(_ name: String, to url: String) throws -> Config {
        guard let i = index(name), lists[i].importSource != nil else { throw StoreError("\"\(name)\" is not a rule from a URL.") }
        try Config.validateImportURL(url)
        var c = self
        c.lists[i].importSource?.url = url
        try c.validate()
        return c
    }

    /// A custom list's or import's description; empty clears it.
    func settingDescription(_ name: String, _ text: String?) throws -> Config {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        var c = self
        c.lists[i].description = text?.nilIfEmpty
        try c.validate()
        return c
    }

    /// `tunnel` names the tunnel for the tunnel action; nil means the default tunnel, and it must be nil for the others.
    func settingAction(_ name: String, _ a: Action, tunnel: String?) throws -> Config {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        var c = self
        c.lists[i].action = a
        c.lists[i].tunnel = (tunnel?.isEmpty ?? true) ? nil : tunnel
        try c.validate()
        return c
    }

    func moving(_ name: String, to pos: Int) throws -> Config {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        guard pos >= 0, pos < lists.count else { throw StoreError("Position \(pos + 1) is out of range (1-\(lists.count)).") }
        var c = self
        let l = c.lists.remove(at: i)
        c.lists.insert(l, at: pos)
        return c
    }

    private func customIndex(_ name: String) throws -> Int {
        guard let i = index(name) else { throw StoreError("No rule named \"\(name)\".") }
        if let im = lists[i].importSource { throw StoreError("\"\(name)\" is an import; its entries come from \(im.url).") }
        if !lists[i].custom { throw StoreError("\"\(name)\" is a ready-made rule; entries can only be changed in custom rules.") }
        return i
    }

    /// Sets a custom list's rule. The service checks every value when the list is applied, and the editor asks it before
    /// saving, so what reaches here is already known good.
    func settingRules(_ name: String, _ spec: RuleSpec) throws -> Config {
        let i = try customIndex(name)
        var c = self
        c.lists[i].rules = spec
        try c.validate()
        return c
    }
}

// MARK: Entries

/// The stored form of a custom list's entries: a kind and a value per row, with the "#" lines before it as a note.
enum Entries {
    struct Row: Equatable { var kind: String; var value: String; var note: String }

    private static let ipv4 = try! NSRegularExpression(pattern: #"^\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?$"#)

    /// The typed entries: the line starts with its kind, and the stored value is what follows.
    private static let typed: [(prefix: String, kind: String)] = [
        ("full:", "domain"), ("keyword:", "keyword"), ("regexp:", "regex"), ("port:", "port"), ("app:", "app"), ("process:", "process"),
    ]

    /// The kind of a canonical entry line: a typed entry (`full:`, `keyword:`, `regexp:`, `port:`, `app:`, `process:`),
    /// `AS123`, an address or range, or a domain with its subdomains.
    static func kind(_ line: String) -> String {
        if let t = typed.first(where: { line.hasPrefix($0.prefix) }) { return t.kind }
        if line.hasPrefix("AS"), line.dropFirst(2).allSatisfy(\.isNumber), line.count > 2 { return "asn" }
        if line.contains(":") || ipv4.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return "cidr" }
        return "domain_suffix"
    }

    /// The stored value: the line without its kind marker.
    static func value(_ line: String) -> String {
        if let t = typed.first(where: { line.hasPrefix($0.prefix) }) { return String(line.dropFirst(t.prefix.count)) }
        if kind(line) == "asn" { return String(line.dropFirst(2)) }
        return line
    }

    /// The line a stored entry reads back as.
    static func text(kind: String, value: String) -> String {
        if let t = typed.first(where: { $0.kind == kind }) { return t.prefix + value }
        return kind == "asn" ? "AS" + value : value
    }

    static func noteLines(_ note: String) -> [String] {
        note.isEmpty ? [] : note.split(separator: "\n", omittingEmptySubsequences: false).map { "# \($0)".trimmingCharacters(in: .whitespaces) }
    }

    /// Turns canonical lines into rows, dropping duplicates. "#" lines become the note of the next entry; those after
    /// the last entry become the list's note.
    static func rows(_ lines: [String]) throws -> (rows: [Row], note: String) {
        var out: [Row] = []
        var pending: [String] = []
        var seen = Set<String>()
        for raw in lines {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l.hasPrefix("#") {
                pending.append(String(l.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }
            let k = kind(l), v = value(l)
            guard v.utf8.count >= 1, v.utf8.count <= 1024 else { throw StoreError("\"\(l)\" is not a valid entry.") }
            if seen.insert(k + " " + v).inserted {
                out.append(Row(kind: k, value: v, note: pending.joined(separator: "\n")))
                pending = []
            }
        }
        return (out, pending.joined(separator: "\n"))
    }
}

// MARK: The catalog (content, not engine)

/// Titles and descriptions of the release lists, and the action most people want (see the release's sources.yaml).
enum Catalog {
    static let all: [ListInfo] = ([
        ("ir-cidr", "Iran IP ranges", "Addresses registered in Iran. Direct keeps Iranian sites off the server.", .direct),
        ("ir-domains", "Iranian websites", "Iranian domains, .ir and sites hosted in Iran.", .direct),
        ("ir-injected", "Iran block pages", "Addresses Iran's DNS returns for filtered sites.", .block),
        ("private", "Local networks", "Private and special-use ranges, such as your home network.", .direct),
        ("malware", "Malware", "Known malware and command servers.", .block),
        ("phishing", "Phishing", "Sites that imitate others to steal passwords.", .block),
        ("cryptominers", "Crypto miners", "In-browser cryptocurrency miners.", .block),
        ("ads", "Ads and trackers", "Ad networks and trackers, Iranian ones included.", .block),
        ("ads-lite", "Ads and trackers (lite)", "A smaller ads rule for low-memory devices.", .block),
        ("tracking", "Device telemetry", "Telemetry from Windows, phones and smart TVs.", .block),
        ("sanctioned", "Sites that block Iran", "Services that refuse Iranian IP addresses.", .tunnel),
        ("social", "Social networks", "Major social networks and their apps.", .tunnel),
        ("nsfw", "Adult content", "Adult websites.", .block),
        ("arvancloud", "ArvanCloud", "Iranian CDN and cloud, including its servers abroad.", .direct),
        ("parspack", "ParsPack", "Iranian hosting and cloud servers.", .direct),
        ("derak", "Derak Cloud", "Iranian CDN.", .direct),
        ("cloudflare", "Cloudflare", "Cloudflare's CDN and services.", .tunnel),
        ("cloudfront", "Amazon CloudFront", "Amazon's CDN.", .tunnel),
        ("fastly", "Fastly", "Fastly's CDN.", .tunnel),
        ("gcore", "Gcore", "Gcore's CDN and cloud.", .tunnel),
        ("telegram", "Telegram", "Telegram's servers.", .tunnel),
        ("tor-exit", "Tor exit nodes", "Addresses Tor traffic leaves the Tor network from.", .tunnel),
        ("netflix", "Netflix", "Netflix's own network.", .tunnel),
    ] as [(String, String, String, Action)]).map { ListInfo(name: $0.0, title: $0.1, description: $0.2, action: $0.3) }

    /// The entry for `name`, or one with the bare name as its title for a list the release added after this build.
    static func describe(_ name: String) -> ListInfo {
        all.first { $0.name == name } ?? ListInfo(name: name, title: name, description: "", action: .direct)
    }
}
