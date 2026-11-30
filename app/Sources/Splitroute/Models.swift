import Foundation

// What the app shows and stores: lists, tunnels and their state. The database owns them (`Store`), the app builds these
// from it, and the service only runs what the snapshot says. Wire types are in ServiceClient.swift.

enum Action: String, Codable, CaseIterable, Identifiable {
    /// "none": the list is kept but not applied, so it can be switched on later without downloading or typing it again.
    case none, direct, block, tunnel
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "No Action"
        case .direct: return "Direct"
        case .block: return "Block"
        case .tunnel: return "Server"
        }
    }
}

struct RouteList: Hashable, Identifiable {
    var name: String
    var action: Action
    /// Action tunnel only: the tunnel's name; nil means the default tunnel.
    var tunnel: String?
    var custom = false
    /// A custom list's rule, built from fields (sing-box's own names). Empty for any other list.
    var rules = RuleSpec()
    /// The list is a sing-box rule-set kept as it was imported (an .srs or JSON file or address): its bytes are in the
    /// database, not here. Not stored by `Store.write`: set when the list is read.
    var ruleSet = false
    /// A short note the user gave a custom list or an import; shown under its title. Nil: none.
    var description: String?
    /// Set for a list downloaded from a URL. Its entries live in the database, never in the config.
    var importSource: ImportSource?
    var id: String { name }

    init(name: String, action: Action, custom: Bool = false) {
        self.name = name
        self.action = action
        self.custom = custom
    }
}

struct ImportSource: Hashable {
    var url: String
    var refreshHours: Int?
}

struct ImportStatus: Equatable {
    var name: String
    var url: String
    var entries: Int
    var skipped: Int?
    var fetchedAt: String?
    var checkedAt: String?
    var error: String?
}

struct Config: Equatable {
    var baseURL: String?
    /// The Routing switch: off, no list applies and only the default route does.
    var routingOn = true
    var lists: [RouteList] = []
    /// Where traffic no list matches goes: direct, block or a tunnel (`finalTunnel` nil: the selected one).
    var finalAction: Action = .tunnel
    var finalTunnel: String?
    /// Refuse QUIC no list matched (browsers then use TCP, where names can be read).
    var blockQUIC = false
    /// Refuse STUN, so a browser can't show the real address (WebRTC) while its traffic goes through a server.
    var blockSTUN = false
    /// Refuse IPv6: the tunnel carries IPv4 only, so IPv6 would go around it.
    var blockIPv6 = true
    /// The browser handshake servers that use TLS get when they chose none; "" is each server's own.
    var tlsFingerprint = ""
    /// How the tunnels' own DNS lookups are made: the transport ("" is UDP) and the resolver's address in canonical text ("" is
    /// 1.1.1.1; see `ResolverAddress`), and how the tun carries packets: the stack ("" is the system one) and the MTU (0: default).
    var dnsType = ""
    var dnsServer = ""
    var tunStack = ""
    var tunMTU = 0
    /// The routing profiles (by name, in order) and the active one: `lists` are the active profile's; the default route
    /// (`finalAction`, `finalTunnel`) is global.
    var profiles = ["Default"]
    var activeProfile = "Default"
    static let tlsFingerprints = ["chrome", "firefox", "safari", "edge", "ios", "android", "random"]
    static let dnsTypes = ["", "tcp", "tls", "https", "quic"]
    static let tunStacks = ["", "gvisor", "mixed"]
}

struct ListCount: Decodable, Equatable {
    var name: String
    var action: Action
    var entries: Int
}

/// What the UI shows about the service: its own status plus what only the app knows (downloads, release warnings).
struct Status: Equatable {
    var version: String
    /// Whether the lists are applied; off, connected tunnels carry all traffic.
    var enabled: Bool
    /// The engine is up; `connected` is how many tunnels are connected right now.
    var running: Bool
    var connected: Int
    var lists: [ListCount]
    var fetched: String
    var warnings: [String]?
    var error: String?
    var imports: [ImportStatus]?
}

// Tunnels.

/// A tunnel's state as the service reports it (Go: api.State).
enum TunnelState: String, Codable {
    case disconnected, connecting, needsAuth = "needs_auth", connected, reconnecting, failed
    /// A tunnel with no session of its own (VLESS, Trojan, ...): running, but nothing proves the server answers.
    case ready

    /// A state this app doesn't know (a newer service) reads as disconnected, so one new value
    /// can't make the whole tunnel list fail to decode.
    init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = TunnelState(rawValue: s) ?? .disconnected
    }
}

/// A tunnel as the UI shows it: the stored row joined with what the service reports about it.
struct Tunnel: Identifiable, Equatable {
    var name: String
    /// The tunnel's row in the settings database: stable across renames, never reused. Credentials and per-run state are
    /// keyed by it.
    var rowID: Int64 = 0
    /// The core's protocol name ("openvpn", "vless", ...). Old services send none: OpenVPN.
    var protocolName: String = "openvpn"
    /// A login of its own (OpenVPN, OpenConnect); see `StoreTunnel.hasSession`.
    var hasSession: Bool { protocolName == "openvpn" || protocolName == "openconnect" }
    /// The subscription the tunnel came from; nil is the default group.
    var group: String?
    var warning: String?
    /// How the proxy carries traffic ("WebSocket", "gRPC", "TCP"...), read from its options; nil when it has none.
    var transport: String?
    var remotes: [String]?
    /// OpenVPN: the server used in place of the profile's ("host" or "host:port"); empty when there is none.
    var serverOverride = ""
    /// The server this one connects to its own server through (a chain; see `ChainRules`), by row ID and name; nil: directly.
    var viaID: Int64?
    var viaName: String?
    var needsAuth: Bool
    var keyEncrypted: Bool
    var state: TunnelState
    var error: String?
    /// "auth" or "key" while state is needs_auth.
    var need: String?
    var localIP: String?
    var since: String?
    /// Where the server is (two-letter code), looked up by the service; empty when unknown or behind a CDN.
    var country = ""
    var id: String { name }

    var isActive: Bool { state != .disconnected && state != .failed }
    /// The core's tunnel ID (`StoreTunnel.coreID`).
    var coreID: String { "t\(rowID)" }
}

/// A group of tunnels that came from one URL. The URL is a 0600 file (`AppFiles.subscriptionURLFile`), never in the database.
struct Subscription: Equatable, Identifiable {
    var name: String
    var tunnels: Int
    var updatedAt: String?
    var error: String?
    /// What the provider reported with the last download; nil if it sent nothing.
    var usage: SubscriptionUsage?
    var id: String { name }
}

/// The provider's Subscription-Userinfo, saved beside the subscription's address. Nil `total` or `expire`: none was given.
struct SubscriptionUsage: Codable, Equatable {
    var upload: Int64
    var download: Int64
    var total: Int64?
    var expire: Int64?  // unix seconds
}

/// What a subscription update changed.
struct UpdateResult: Equatable {
    var added: Int
    var updated: Int
    var removed: Int
    /// Tunnels the provider dropped that stay because a list uses them or they are selected.
    var kept: Int?
    var skipped: [SkippedNode]?
}

/// A link or node that was not imported, and why (Go: api.Skipped).
struct SkippedNode: Decodable, Equatable, Identifiable {
    var label: String
    var reason: String
    var id: String { label + reason }
}

/// What adding links or a subscription did.
struct AddResult: Equatable {
    var added: Int
    var skipped: [SkippedNode]?
    var group: String?
}

/// The tunnels and the switches around them, as the UI shows them (built from the database and the service's status).
struct TunnelList: Equatable {
    var tunnels: [Tunnel]
    var subscriptions: [Subscription]?
    /// Whether the VPN is on, and the name of the tunnel that carries all traffic no list names.
    var vpn: Bool?
    var selected: String?
    /// How proxy servers' names are found (`Store.bootstrap`).
    var bootstrap: String?
    /// The kill switch setting, and whether the service has the rules loaded.
    var killSwitch: Bool?
    var killSwitchLAN: Bool?
    var killSwitchArmed: Bool?
    /// Why tunnels can't run here (OpenVPN missing or not matching the build).
    var unavailable: String?
}

/// What a profile asks for, before it is imported.
struct TunnelCheck: Decodable, Equatable {
    var remotes: [String]?
    var needsAuth: Bool
    var keyEncrypted: Bool
    var scripts: [String]?
    /// Why the engine can't run the profile ("" or nil when it can): what it asks for is still shown.
    var refused: String?

    enum CodingKeys: String, CodingKey {
        case remotes, needsAuth = "needs_auth", keyEncrypted = "key_encrypted", scripts, refused
    }
}

/// Credentials for one connection. The service keeps them in memory only.
struct TunnelSecrets: Codable, Equatable {
    var username = ""
    var password = ""
    var keyPassword = ""
}

/// A release list described for people (`Catalog`). The name stays the list's key; the title and description are what
/// the app shows.
struct ListInfo: Hashable, Identifiable {
    var name: String
    var title: String
    var description: String
    var action: Action
    var id: String { name }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// One tunnel's connectivity test: the time of a request through it, or why it failed ("Timeout").
enum TunnelTest: Equatable {
    case ms(Int)
    /// `detail` is the engine's own message behind a plain "Failed", for a tooltip.
    case failed(String, detail: String?)
}

extension TunnelTest {
    /// What the row's tooltip and VoiceOver say: the engine's message when there is one, else what the label means.
    var explanation: String {
        switch self {
        case .ms(let ms): return "\(ms) milliseconds"
        case .failed(let why, let detail):
            if let detail, !detail.isEmpty { return detail }
            switch why {
            case "Timeout": return "No answer from this server within 5 seconds."
            case "Needs sign-in": return "This server needs its credentials: open its edit button (the i), then sign in."
            default: return "The engine stopped this server without saying why. Open its edit button (the i), then Show Log."
            }
        }
    }
}
