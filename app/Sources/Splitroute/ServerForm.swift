import Foundation

/// What the edit dialog shows for a server, by protocol. The options are sing-box's own JSON (the file the server was
/// imported as); a field reads and writes one key by its path and nothing else, so what the dialog doesn't show is kept
/// exactly as it was, and the JSON tab shows and edits every key (certificates, headers, a Hysteria2 realm...). Only what
/// the engine runs is offered: Xray-only transports (mKCP, XHTTP) and the keys the core refuses (`detour`, `*_path`...)
/// are not here, and the service refuses them in the JSON tab too. A field is only added after the real engine started
/// with it (`TestNewProtocolsStart` in the core): `core.CheckTunnel` doesn't know sing-box's option names.
enum ServerForm {
    typealias Options = [String: Any]

    struct Choice: Equatable {
        var value: String
        var label: String
    }

    enum Kind {
        case text, secret, toggle, list
        /// Several lines of PEM text (a certificate, a key), stored as sing-box's array of lines.
        case pem
        /// A number that is only typed (a port).
        case int
        case choice([Choice])
        /// A few choices side by side as pills (the network, the security).
        case segmented([Choice])
        /// Values that are on or off in a list (ALPN); the current ones the table doesn't list are shown too.
        case chips([String])
        /// A number moved by minus and plus (and typed); the first press from nothing starts at `start`, and minus at the low end removes the key.
        case stepper(range: ClosedRange<Int>, start: Int, step: Int = 1)
    }

    struct Field {
        var title: String
        var path: [String]
        var kind: Kind
        var placeholder = ""
        var hint: String?
        /// Shown under "Advanced", folded away until opened.
        var advanced = false
        /// A secret that may stay empty (a SOCKS password, a pre-shared key).
        var optional = false
        /// A list whose values are numbers (WireGuard's `reserved` is three bytes).
        var ints = false
        var visible: (Options) -> Bool = { _ in true }
        /// The value a choice shows when it isn't the key's own (the security is two keys).
        var read: ((Options) -> String)?
        /// How a chosen value is written when it isn't just the key (a transport starts again, so another type's keys go).
        var apply: ((inout Options, String) -> Void)?
    }

    /// The dialog's tabs; a section belongs to one. JSON has no section: it is every key as text.
    enum Tab: String, CaseIterable, Identifiable {
        case connection = "Connection", transport = "Transport", security = "Security", json = "JSON"
        var id: String { rawValue }
    }

    struct Section {
        var title: String
        var tab: Tab
        var fields: [Field]
    }

    // MARK: Reading and writing a path
    // A path is keys; a number in it is an index into a list (WireGuard's first peer is `peers`, `0`).

    static func value(_ o: Options, _ path: [String]) -> Any? {
        var cur: Any? = o
        for k in path {
            if let d = cur as? [String: Any] { cur = d[k] }
            else if let a = cur as? [Any], let i = Int(k), a.indices.contains(i) { cur = a[i] }
            else { return nil }
        }
        return cur
    }

    static func string(_ o: Options, _ path: [String]) -> String {
        switch value(o, path) {
        case let s as String: return s
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
        default: return ""
        }
    }

    /// On: true, or an object that is enabled (`udp_over_tcp` is either).
    static func bool(_ o: Options, _ path: [String]) -> Bool {
        switch value(o, path) {
        case let b as Bool: return b
        case let d as [String: Any]: return (d["enabled"] as? Bool) ?? false
        default: return false
        }
    }

    static func list(_ o: Options, _ path: [String]) -> String { list_(o, path).joined(separator: ", ") }

    static func list_(_ o: Options, _ path: [String]) -> [String] {
        switch value(o, path) {
        case let a as [String]: return a
        case let a as [Any]: return a.compactMap { x in (x as? String) ?? (x as? NSNumber).map { $0.stringValue } }
        case let s as String: return [s]
        default: return []
        }
    }

    /// PEM text as the person sees it: the lines of the option, one per line.
    static func pem(_ o: Options, _ path: [String]) -> String { list_(o, path).joined(separator: "\n") }

    /// PEM text becomes sing-box's array of lines; blank lines go and an empty text removes the key.
    static func setPEM(_ o: inout Options, _ path: [String], _ s: String) {
        let lines = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        set(&o, path, lines.isEmpty ? nil : lines)
    }

    /// Sets the value at `path`, creating the objects and lists on the way; nil removes it and what it leaves empty.
    static func set(_ o: inout Options, _ path: [String], _ v: Any?) {
        o = (put(o, path[...], v) as? Options) ?? [:]
    }

    private static func put(_ node: Any?, _ path: ArraySlice<String>, _ v: Any?) -> Any? {
        guard let k = path.first else { return v }
        let rest = path.dropFirst()
        if let i = Int(k) {
            var a = (node as? [Any]) ?? []
            let child = put(i < a.count ? a[i] : nil, rest, v)
            if let child {
                while a.count <= i { a.append(Options()) }
                a[i] = child
            } else if i < a.count { a.remove(at: i) }
            return a.isEmpty ? nil : a
        }
        var d = (node as? Options) ?? [:]
        if let child = put(d[k], rest, v) { d[k] = child } else { d.removeValue(forKey: k) }
        return d.isEmpty ? nil : d
    }

    static func setString(_ o: inout Options, _ path: [String], _ s: String) { set(&o, path, s.isEmpty ? nil : s) }

    /// Digits only; empty removes the key.
    static func setInt(_ o: inout Options, _ path: [String], _ s: String) {
        let digits = s.filter(\.isNumber)
        set(&o, path, Int(digits.prefix(9)))
    }

    /// A false switch removes its key: for every key here, absent means off.
    static func setBool(_ o: inout Options, _ path: [String], _ on: Bool) { set(&o, path, on ? true : nil) }

    static func setList(_ o: inout Options, _ path: [String], _ s: String, ints: Bool = false) {
        let items = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A number that isn't one yet stays text, so typing "1, 2" doesn't lose its place; `problem` refuses it before saving.
        set(&o, path, items.isEmpty ? nil : (ints ? items.map { Int($0) as Any? ?? $0 } : items.map { $0 as Any }))
    }

    /// What the choice at `field` offers: its own, plus the current value when the options hold one it doesn't list.
    static func choices(_ f: Field, _ o: Options) -> [Choice] {
        let list: [Choice]
        switch f.kind {
        case .choice(let l), .segmented(let l): list = l
        default: return []
        }
        let cur = current(f, o)
        return cur.isEmpty || list.contains { $0.value == cur } ? list : list + [Choice(value: cur, label: cur)]
    }

    /// What a choice shows now.
    static func current(_ f: Field, _ o: Options) -> String { f.read?(o) ?? string(o, f.path) }

    /// The ALPN values to offer: the table's, then any the options hold.
    static func chipValues(_ f: Field, _ o: Options) -> [String] {
        guard case .chips(let list) = f.kind else { return [] }
        let held = list_(o, f.path)
        return list + held.filter { !list.contains($0) }
    }

    static func toggleChip(_ o: inout Options, _ path: [String], _ v: String) {
        var l = list_(o, path)
        if let i = l.firstIndex(of: v) { l.remove(at: i) } else { l.append(v) }
        set(&o, path, l.isEmpty ? nil : l)
    }

    static func step(_ o: inout Options, _ f: Field, by d: Int) {
        guard case .stepper(let range, let start, let step) = f.kind else { return }
        guard let cur = value(o, f.path) as? Int else { if d > 0 { set(&o, f.path, start) }; return }
        let next = cur + d * step
        set(&o, f.path, next < range.lowerBound ? nil : min(next, range.upperBound))
    }

    static func choose(_ f: Field, _ v: String, in o: inout Options) {
        if let apply = f.apply { apply(&o, v) } else { setString(&o, f.path, v) }
    }

    // MARK: The fields

    private static func c(_ pairs: [(String, String)]) -> Kind { .choice(pairs.map { Choice(value: $0.0, label: $0.1) }) }
    private static func same(_ values: [String]) -> Kind { .choice(values.map { Choice(value: $0, label: $0) }) }
    private static func withDefault(_ values: [String], as label: String = "Default") -> Kind {
        .choice([Choice(value: "", label: label)] + values.map { Choice(value: $0, label: $0) })
    }
    /// A choice whose value is a number in the options (it is a string in the control).
    private static func numbers(_ values: [Int]) -> (kind: Kind, apply: (inout Options, String) -> Void) {
        (same(values.map(String.init)), { o, v in set(&o, ["version"], Int(v)) })
    }

    private static let networks: Kind = .segmented([("", "TCP"), ("ws", "WebSocket"), ("http", "HTTP/2"), ("grpc", "gRPC"), ("httpupgrade", "HTTPUpgrade"), ("quic", "QUIC")].map { Choice(value: $0.0, label: $0.1) })

    private static var packetEncoding: Field { Field(title: "Packet encoding", path: ["packet_encoding"], kind: c([("", "None"), ("xudp", "xudp"), ("packetaddr", "packetaddr")]), advanced: true) }

    /// Every protocol the dialog edits, in the order the Type menu lists them.
    static let order = ["vless", "vmess", "trojan", "shadowsocks", "hysteria2", "tuic", "anytls", "hysteria", "socks", "http", "ssh", "snell", "wireguard", "openconnect"]
    static let kinds = Set(order)
    /// TLS is part of the protocol: there is no switch for it.
    private static let alwaysTLS: Set<String> = ["hysteria2", "tuic", "anytls", "hysteria"]
    /// TLS is a choice (and these have a Security tab).
    private static let optionalTLS: Set<String> = ["vless", "vmess", "trojan", "http"]
    /// Protocols with a TCP connection of their own (TCP Fast Open and the keep-alive settings apply).
    private static let tcpBased: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "http", "ssh", "snell"]
    private static let multiplexed: Set<String> = ["vless", "vmess", "trojan", "shadowsocks"]
    private static let withNetwork: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "snell"]

    static func tlsOn(_ kind: String, _ o: Options) -> Bool { alwaysTLS.contains(kind) || (optionalTLS.contains(kind) && bool(o, ["tls", "enabled"])) }

    static func sections(_ kind: String) -> [Section] {
        guard kinds.contains(kind) else { return [] }
        var main: [Field] = []
        if kind == "wireguard" {
            main = wireguard()
        } else if kind == "openconnect" {
            main = openConnect()
        } else {
            main = [
                Field(title: "Address", path: ["server"], kind: .text, placeholder: "example.com"),
                Field(title: "Port", path: ["server_port"], kind: .int, placeholder: "443"),
            ] + credentials(kind)
        }
        var out = [Section(title: "Server", tab: .connection, fields: main)]

        if optionalTLS.contains(kind) || alwaysTLS.contains(kind) {
            out.append(Section(title: "Security", tab: .security, fields: tls(kind)))
        }
        if ["vless", "vmess", "trojan"].contains(kind) {
            out.append(Section(title: "Transport", tab: .transport, fields: transport()))
        }
        if kind == "wireguard" {
            for i in 1..<maxPeers { out.append(Section(title: "Peer \(i + 1)", tab: .connection, fields: wireguardPeer(i))) }
        }
        if shadowTLSKinds.contains(kind) { out.append(Section(title: "ShadowTLS", tab: .security, fields: shadowTLS(kind))) }
        if multiplexed.contains(kind) { out.append(Section(title: "Multiplex", tab: .connection, fields: multiplex())) }
        let adv = dial(kind)
        if !adv.isEmpty { out.append(Section(title: "Advanced", tab: .connection, fields: adv)) }
        return out
    }

    /// Who you are to the server, and the protocol's own settings.
    private static func credentials(_ kind: String) -> [Field] {
        switch kind {
        case "vless":
            return [
                Field(title: "UUID", path: ["uuid"], kind: .secret),
                Field(title: "Flow", path: ["flow"], kind: c([("", "None"), ("xtls-rprx-vision", "xtls-rprx-vision")]), hint: "xtls-rprx-vision needs TCP + TLS or Reality."),
                packetEncoding,
            ]
        case "vmess":
            return [
                Field(title: "UUID", path: ["uuid"], kind: .secret),
                Field(title: "Encryption", path: ["security"], kind: same(["auto", "none", "zero", "aes-128-gcm", "chacha20-poly1305"])),
                Field(title: "Alter ID", path: ["alter_id"], kind: .stepper(range: 0...65535, start: 0)),
                packetEncoding,
                Field(title: "Global padding", path: ["global_padding"], kind: .toggle, advanced: true),
                Field(title: "Authenticated length", path: ["authenticated_length"], kind: .toggle, advanced: true),
            ]
        case "trojan":
            return [Field(title: "Password", path: ["password"], kind: .secret)]
        case "shadowsocks":
            return [
                Field(title: "Method", path: ["method"], kind: same([
                    "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
                    "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305", "none",
                ])),
                Field(title: "Password", path: ["password"], kind: .secret),
                Field(title: "Plugin", path: ["plugin"], kind: c([("", "None"), ("obfs-local", "obfs-local"), ("v2ray-plugin", "v2ray-plugin")])),
                Field(title: "Plugin options", path: ["plugin_opts"], kind: .text, placeholder: "obfs=tls;obfs-host=example.com", visible: { !string($0, ["plugin"]).isEmpty }),
                Field(title: "UDP over TCP", path: ["udp_over_tcp"], kind: .toggle, advanced: true),
            ]
        case "hysteria2":
            return [
                Field(title: "Password", path: ["password"], kind: .secret),
                Field(title: "Upload (Mbps)", path: ["up_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10)),
                Field(title: "Download (Mbps)", path: ["down_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10)),
                Field(title: "Obfuscation", path: ["obfs", "type"], kind: c([("", "None"), ("salamander", "Salamander")]),
                      apply: { o, v in
                          let password = string(o, ["obfs", "password"])
                          set(&o, ["obfs"], v.isEmpty ? nil : ["type": v, "password": password] as Options)
                      }),
                Field(title: "Obfuscation password", path: ["obfs", "password"], kind: .secret, visible: { string($0, ["obfs", "type"]) == "salamander" }),
                Field(title: "Port hopping", path: ["server_ports"], kind: .list, placeholder: "20000:30000", advanced: true),
                Field(title: "Hop interval", path: ["hop_interval"], kind: .text, placeholder: "30s", advanced: true),
                Field(title: "Hop interval (max)", path: ["hop_interval_max"], kind: .text, placeholder: "60s", advanced: true),
                Field(title: "BBR profile", path: ["bbr_profile"], kind: withDefault(["conservative", "standard", "aggressive"]), advanced: true),
                Field(title: "Brutal debug", path: ["brutal_debug"], kind: .toggle, advanced: true),
                Field(title: "Disable Chrome parrot", path: ["disable_chrome_parrot"], kind: .toggle, advanced: true),
            ]
        case "tuic":
            return [
                Field(title: "UUID", path: ["uuid"], kind: .secret),
                Field(title: "Password", path: ["password"], kind: .secret),
                Field(title: "Congestion control", path: ["congestion_control"], kind: withDefault(["cubic", "new_reno", "bbr"])),
                Field(title: "UDP relay mode", path: ["udp_relay_mode"], kind: withDefault(["native", "quic"])),
                Field(title: "UDP over stream", path: ["udp_over_stream"], kind: .toggle, advanced: true),
                Field(title: "Zero-RTT handshake", path: ["zero_rtt_handshake"], kind: .toggle, advanced: true),
                Field(title: "Heartbeat", path: ["heartbeat"], kind: .text, placeholder: "10s", advanced: true),
            ]
        case "anytls":
            return [
                Field(title: "Password", path: ["password"], kind: .secret),
                Field(title: "Idle check interval", path: ["idle_session_check_interval"], kind: .text, placeholder: "30s", advanced: true),
                Field(title: "Idle timeout", path: ["idle_session_timeout"], kind: .text, placeholder: "30s", advanced: true),
                Field(title: "Minimum idle sessions", path: ["min_idle_session"], kind: .stepper(range: 0...1000, start: 1), advanced: true),
                Field(title: "Client metadata", path: ["client_metadata"], kind: .text, advanced: true),
            ]
        case "hysteria":
            return [
                Field(title: "Auth string", path: ["auth_str"], kind: .secret, optional: true),
                Field(title: "Upload (Mbps)", path: ["up_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10)),
                Field(title: "Download (Mbps)", path: ["down_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10)),
                Field(title: "Obfuscation password", path: ["obfs"], kind: .secret, optional: true),
                Field(title: "Port hopping", path: ["server_ports"], kind: .list, placeholder: "20000:30000", advanced: true),
                Field(title: "Hop interval", path: ["hop_interval"], kind: .text, placeholder: "30s", advanced: true),
                Field(title: "Receive window (connection)", path: ["recv_window_conn"], kind: .int, placeholder: "Default", advanced: true),
                Field(title: "Receive window", path: ["recv_window"], kind: .int, placeholder: "Default", advanced: true),
                Field(title: "Disable MTU discovery", path: ["disable_mtu_discovery"], kind: .toggle, advanced: true),
            ]
        case "socks":
            return [
                Field(title: "Version", path: ["version"], kind: c([("", "5"), ("4a", "4a"), ("4", "4")])),
                Field(title: "Username", path: ["username"], kind: .text, placeholder: "Optional"),
                Field(title: "Password", path: ["password"], kind: .secret, optional: true),
                Field(title: "UDP over TCP", path: ["udp_over_tcp"], kind: .toggle, advanced: true),
            ]
        case "http":
            return [
                Field(title: "Username", path: ["username"], kind: .text, placeholder: "Optional"),
                Field(title: "Password", path: ["password"], kind: .secret, optional: true),
                Field(title: "Path", path: ["path"], kind: .text, placeholder: "/", advanced: true),
            ]
        case "ssh":
            return [
                Field(title: "User", path: ["user"], kind: .text, placeholder: "root"),
                Field(title: "Password", path: ["password"], kind: .secret, hint: "Or a private key, in the JSON tab.", optional: true),
                Field(title: "Key passphrase", path: ["private_key_passphrase"], kind: .secret, optional: true),
                Field(title: "Host keys", path: ["host_key"], kind: .list, placeholder: "ssh-ed25519 AAAA…", advanced: true),
                Field(title: "Host key algorithms", path: ["host_key_algorithms"], kind: .list, placeholder: "ssh-ed25519", advanced: true),
                Field(title: "Client version", path: ["client_version"], kind: .text, placeholder: "SSH-2.0-OpenSSH_9.0", advanced: true),
                Field(title: "Ciphers", path: ["cipher"], kind: .list, advanced: true),
                Field(title: "MACs", path: ["mac"], kind: .list, advanced: true),
                Field(title: "Key exchange", path: ["kex_algorithm"], kind: .list, advanced: true),
            ]
        case "snell":
            let v = numbers([4, 6])
            return [
                Field(title: "Version", path: ["version"], kind: v.kind, apply: v.apply),
                Field(title: "Pre-shared key", path: ["psk"], kind: .secret),
                Field(title: "Obfuscation", path: ["obfs_mode"], kind: c([("", "None"), ("http", "HTTP"), ("tls", "TLS")])),
                Field(title: "Obfuscation host", path: ["obfs_host"], kind: .text, placeholder: "example.com", visible: { !string($0, ["obfs_mode"]).isEmpty }),
                Field(title: "User key", path: ["userkey"], kind: .secret, advanced: true, optional: true),
                Field(title: "Reuse connections", path: ["reuse"], kind: .toggle, advanced: true),
            ]
        default:
            return []
        }
    }

    /// WireGuard: this device's addresses and key, and its first peer (the server).
    private static func wireguard() -> [Field] {
        [
            Field(title: "Local addresses", path: ["address"], kind: .list, placeholder: "10.0.0.2/32, fd00::2/128"),
            Field(title: "Private key", path: ["private_key"], kind: .secret),
            Field(title: "Peer address", path: ["peers", "0", "address"], kind: .text, placeholder: "example.com"),
            Field(title: "Peer port", path: ["peers", "0", "port"], kind: .int, placeholder: "51820"),
            Field(title: "Peer public key", path: ["peers", "0", "public_key"], kind: .text),
            Field(title: "Pre-shared key", path: ["peers", "0", "pre_shared_key"], kind: .secret, optional: true),
            Field(title: "Allowed IPs", path: ["peers", "0", "allowed_ips"], kind: .list, placeholder: "0.0.0.0/0, ::/0"),
            Field(title: "Reserved bytes", path: ["peers", "0", "reserved"], kind: .list, placeholder: "1, 2, 3", hint: "Three numbers some services (Cloudflare WARP) ask for.", advanced: true, ints: true),
            Field(title: "Keepalive (s)", path: ["peers", "0", "persistent_keepalive_interval"], kind: .stepper(range: 1...65535, start: 25), advanced: true),
            Field(title: "MTU", path: ["mtu"], kind: .stepper(range: 576...65535, start: 1408), advanced: true),
            Field(title: "Listen port", path: ["listen_port"], kind: .int, placeholder: "Random", advanced: true),
            Field(title: "Name", path: ["name"], kind: .text, advanced: true),
            Field(title: "UDP timeout", path: ["udp_timeout"], kind: .text, placeholder: "5m", advanced: true),
            Field(title: "Workers", path: ["workers"], kind: .stepper(range: 1...64, start: 2), advanced: true),
        ]
    }

    /// Protocols that can sit behind ShadowTLS, a TCP transport in front of them: the engine makes a second outbound from the `shadowtls`
    /// object of the options (the core's, not a sing-box key) and sends the server through it. Shadowsocks needs UDP over TCP then,
    /// or its DNS and other UDP would not work.
    static let shadowTLSKinds: Set<String> = ["shadowsocks", "vmess", "trojan", "vless"]

    private static func shadowTLS(_ kind: String) -> [Field] {
        let on: (Options) -> Bool = { value($0, ["shadowtls"]) is [String: Any] }
        let versionOf: (Options) -> Int = { (value($0, ["shadowtls", "version"]) as? NSNumber)?.intValue ?? 1 }
        return [
            Field(title: "ShadowTLS", path: ["shadowtls", "version"],
                  kind: c([("", "Off"), ("1", "Version 1"), ("2", "Version 2"), ("3", "Version 3")]),
                  hint: "Hides the connection inside a TLS handshake with another site. The server must run ShadowTLS too.",
                  read: { on($0) ? String(versionOf($0)) : "" },
                  apply: { o, v in
                      guard let n = Int(v) else { set(&o, ["shadowtls"], nil); return }
                      var st = (value(o, ["shadowtls"]) as? Options) ?? [:]
                      st["version"] = n
                      o["shadowtls"] = st
                      if kind == "shadowsocks" { set(&o, ["udp_over_tcp"], true) }
                  }),
            Field(title: "ShadowTLS password", path: ["shadowtls", "password"], kind: .secret, visible: { on($0) && versionOf($0) >= 2 }),
            Field(title: "ShadowTLS server name", path: ["shadowtls", "server_name"], kind: .text, placeholder: "www.example.com",
                  hint: "The site the handshake asks for: one the ShadowTLS server relays to.", visible: on),
        ]
    }

    /// OpenConnect (AnyConnect, GlobalProtect, Fortinet, F5, Pulse, NetScaler): the server is an https address with its port in it.
    /// The user name and password are not here: they are asked for when the server connects, never saved with its options.
    private static func openConnect() -> [Field] {
        [
            Field(title: "Server", path: ["server"], kind: .text, placeholder: "vpn.example.com", hint: "An https address; add :port when it isn't 443."),
            Field(title: "VPN family", path: ["flavor"], kind: c([("", "Cisco AnyConnect"), ("gp", "GlobalProtect"), ("fortinet", "Fortinet"), ("f5", "F5"), ("pulse", "Pulse / Ivanti"), ("nc", "Juniper Network Connect")])),
            Field(title: "Group", path: ["auth_group"], kind: .text, placeholder: "Optional", optional: true),
            Field(title: "Allow insecure certificate", path: ["tls", "insecure"], kind: .toggle,
                  hint: "Skips the certificate check. Anyone on the path can read the traffic.", advanced: true),
            Field(title: "Without UDP", path: ["no_udp"], kind: .toggle, hint: "Carries traffic over the TCP connection only.", advanced: true),
            Field(title: "MTU", path: ["mtu"], kind: .stepper(range: 576...9000, start: 1400), advanced: true),
            Field(title: "Dead peer detection", path: ["dpd_interval"], kind: .text, placeholder: "30s", advanced: true),
            Field(title: "Reconnect for", path: ["reconnect_timeout"], kind: .text, placeholder: "1m", advanced: true),
            Field(title: "User agent", path: ["user_agent"], kind: .text, placeholder: "Default", advanced: true),
            Field(title: "Reported OS", path: ["reported_os"], kind: withDefault(["linux", "linux-64", "win", "mac-intel", "android", "apple-ios"]), advanced: true),
        ]
    }

    /// Another WireGuard peer (the first is in the Server card): up to `maxPeers` in the form, more in the JSON tab. The next peer
    /// shows once the one before has an address.
    static let maxPeers = 4
    private static func wireguardPeer(_ i: Int) -> [Field] {
        let p = String(i)
        let shown: (Options) -> Bool = { i == 1 || !string($0, ["peers", String(i - 1), "address"]).trimmingCharacters(in: .whitespaces).isEmpty }
        func f(_ title: String, _ key: String, _ kind: Kind, _ placeholder: String = "", optional: Bool = false, ints: Bool = false) -> Field {
            Field(title: title, path: ["peers", p, key], kind: kind, placeholder: placeholder, optional: optional, ints: ints, visible: shown)
        }
        return [
            f("Peer address", "address", .text, "Another peer's address", optional: true),
            f("Peer port", "port", .int, "51820"),
            f("Peer public key", "public_key", .text),
            f("Pre-shared key", "pre_shared_key", .secret, optional: true),
            f("Allowed IPs", "allowed_ips", .list, "10.1.0.0/24"),
            f("Keepalive (s)", "persistent_keepalive_interval", .stepper(range: 1...65535, start: 25)),
            f("Reserved bytes", "reserved", .list, "1, 2, 3", ints: true),
        ]
    }

    /// TLS: the switch (when the protocol has one), the names, the fingerprint and Reality, then every other setting.
    private static func tls(_ kind: String) -> [Field] {
        let hasReality = ["vless", "vmess", "trojan"].contains(kind)
        let quic = ["hysteria", "hysteria2", "tuic"].contains(kind)
        let isReality: (Options) -> Bool = { bool($0, ["tls", "reality", "enabled"]) }
        let on: (Options) -> Bool = { tlsOn(kind, $0) }
        var f: [Field] = []
        if optionalTLS.contains(kind) {
            f.append(Field(title: "Security", path: ["tls", "enabled"],
                           kind: .segmented([Choice(value: "none", label: "None"), Choice(value: "tls", label: "TLS")] + (hasReality ? [Choice(value: "reality", label: "Reality")] : [])),
                           read: { isReality($0) ? "reality" : (bool($0, ["tls", "enabled"]) ? "tls" : "none") },
                           apply: { o, v in
                               set(&o, ["tls", "reality"], nil)
                               set(&o, ["tls", "enabled"], v == "none" ? nil : true)
                               if v == "reality" { set(&o, ["tls", "reality", "enabled"], true) }
                           }))
        }
        f += [Field(title: "SNI", path: ["tls", "server_name"], kind: .text, placeholder: "Same as the address", visible: on)]
        if hasReality {
            f += [
                Field(title: "Public key", path: ["tls", "reality", "public_key"], kind: .text, placeholder: "Reality public key", visible: { on($0) && isReality($0) }),
                Field(title: "Short ID", path: ["tls", "reality", "short_id"], kind: .text, placeholder: "hex, up to 16 characters", visible: { on($0) && isReality($0) }),
            ]
        }
        if !quic {
            f.append(Field(title: "Fingerprint", path: ["tls", "utls", "fingerprint"],
                           kind: withDefault(["chrome", "firefox", "edge", "safari", "ios", "android", "360", "qq", "random", "randomized",
                                              "chrome_psk", "chrome_psk_shuffle", "chrome_padding_psk_shuffle", "chrome_pq", "chrome_pq_psk"], as: "None"),
                           visible: on))
        }
        f += [
            Field(title: "ALPN", path: ["tls", "alpn"], kind: .chips(quic ? ["h3"] : ["h2", "http/1.1"]), visible: { on($0) && !isReality($0) }),
            Field(title: "Allow insecure certificate", path: ["tls", "insecure"], kind: .toggle,
                  hint: "Skips the certificate check. Anyone on the path can read the traffic.", visible: { on($0) && !isReality($0) }),
        ]
        func adv(_ title: String, _ path: String..., kind: Kind, placeholder: String = "") -> Field {
            Field(title: title, path: ["tls"] + path, kind: kind, placeholder: placeholder, advanced: true, visible: { on($0) && !isReality($0) })
        }
        f += [
            adv("Minimum TLS version", "min_version", kind: withDefault(["1.0", "1.1", "1.2", "1.3"])),
            adv("Maximum TLS version", "max_version", kind: withDefault(["1.0", "1.1", "1.2", "1.3"])),
            adv("Cipher suites", "cipher_suites", kind: .list),
            adv("Curve preferences", "curve_preferences", kind: .list, placeholder: "X25519, P256"),
            adv("Pin certificate (SHA-256, base64)", "certificate_public_key_sha256", kind: .list),
            adv("Disable SNI", "disable_sni", kind: .toggle),
            adv("Fragment", "fragment", kind: .toggle),
            adv("Fragment fallback delay", "fragment_fallback_delay", kind: .text, placeholder: "500ms"),
            adv("Record fragment", "record_fragment", kind: .toggle),
            adv("Handshake timeout", "handshake_timeout", kind: .text, placeholder: "15s"),
            adv("ECH", "ech", "enabled", kind: .toggle),
            adv("ECH query name", "ech", "query_server_name", kind: .text),
            adv("CA certificate (PEM)", "certificate", kind: .pem, placeholder: "-----BEGIN CERTIFICATE-----"),
            adv("Client certificate (PEM)", "client_certificate", kind: .pem, placeholder: "-----BEGIN CERTIFICATE-----"),
            adv("Client key (PEM)", "client_key", kind: .pem, placeholder: "-----BEGIN PRIVATE KEY-----"),
            adv("Spoof", "spoof", kind: .text),
            adv("Spoof method", "spoof_method", kind: withDefault(["wrong-sequence", "wrong-checksum", "wrong-ack", "wrong-md5", "wrong-timestamp"])),
        ]
        return f
    }

    private static func transport() -> [Field] {
        func isTransport(_ t: String) -> (Options) -> Bool { { string($0, ["transport", "type"]) == t } }
        func tp(_ title: String, _ key: String, _ kind: Kind, _ t: String, placeholder: String = "", advanced: Bool = false) -> Field {
            Field(title: title, path: ["transport", key], kind: kind, placeholder: placeholder, advanced: advanced, visible: isTransport(t))
        }
        return [
            Field(title: "Network", path: ["transport", "type"], kind: networks,
                  apply: { o, v in set(&o, ["transport"], v.isEmpty ? nil : ["type": v] as Options) }),
            tp("Path", "path", .text, "ws", placeholder: "/"),
            Field(title: "Host header", path: ["transport", "headers", "Host"], kind: .text, placeholder: "Same as the address", visible: isTransport("ws")),
            tp("Early data size", "max_early_data", .stepper(range: 0...65536, start: 2048, step: 256), "ws", advanced: true),
            tp("Early data header", "early_data_header_name", .text, "ws", placeholder: "Sec-WebSocket-Protocol", advanced: true),
            tp("Host", "host", .list, "http", placeholder: "example.com"),
            tp("Path", "path", .text, "http", placeholder: "/"),
            tp("Method", "method", .text, "http", placeholder: "GET", advanced: true),
            tp("Idle timeout", "idle_timeout", .text, "http", placeholder: "15s", advanced: true),
            tp("Ping timeout", "ping_timeout", .text, "http", placeholder: "15s", advanced: true),
            tp("Host", "host", .text, "httpupgrade", placeholder: "Same as the address"),
            tp("Path", "path", .text, "httpupgrade", placeholder: "/"),
            tp("Service name", "service_name", .text, "grpc"),
            tp("Idle timeout", "idle_timeout", .text, "grpc", placeholder: "15s", advanced: true),
            tp("Ping timeout", "ping_timeout", .text, "grpc", placeholder: "15s", advanced: true),
            tp("Permit without stream", "permit_without_stream", .toggle, "grpc", advanced: true),
        ]
    }

    private static func multiplex() -> [Field] {
        let mux: (Options) -> Bool = { bool($0, ["multiplex", "enabled"]) }
        let brutal: (Options) -> Bool = { bool($0, ["multiplex", "enabled"]) && bool($0, ["multiplex", "brutal", "enabled"]) }
        return [
            Field(title: "Multiplex", path: ["multiplex", "enabled"], kind: .toggle, hint: "Share one connection between many streams"),
            Field(title: "Protocol", path: ["multiplex", "protocol"], kind: withDefault(["smux", "yamux", "h2mux"]), visible: mux),
            Field(title: "Max connections", path: ["multiplex", "max_connections"], kind: .stepper(range: 1...64, start: 4), visible: mux),
            Field(title: "Min streams", path: ["multiplex", "min_streams"], kind: .stepper(range: 1...256, start: 4), visible: mux),
            Field(title: "Max streams", path: ["multiplex", "max_streams"], kind: .stepper(range: 1...256, start: 8), visible: mux),
            Field(title: "Padding", path: ["multiplex", "padding"], kind: .toggle, visible: mux),
            Field(title: "Brutal", path: ["multiplex", "brutal", "enabled"], kind: .toggle, hint: "A fixed sending rate; needs the server's Brutal module", visible: mux),
            Field(title: "Brutal upload (Mbps)", path: ["multiplex", "brutal", "up_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10), visible: brutal),
            Field(title: "Brutal download (Mbps)", path: ["multiplex", "brutal", "down_mbps"], kind: .stepper(range: 1...100000, start: 100, step: 10), visible: brutal),
        ]
    }

    /// The dial settings every protocol shares (the connection to the server).
    private static func dial(_ kind: String) -> [Field] {
        var f: [Field] = [Field(title: "Connect timeout", path: ["connect_timeout"], kind: .text, placeholder: "5s", advanced: true)]
        if withNetwork.contains(kind) { f.append(Field(title: "UDP relay", path: ["network"], kind: c([("", "On"), ("tcp", "Off")]), advanced: true)) }
        if tcpBased.contains(kind) {
            // Not AnyTLS (the engine refuses `tcp_fast_open` there: checked by starting it); the QUIC protocols have no TCP.
            f += [
                Field(title: "TCP Fast Open", path: ["tcp_fast_open"], kind: .toggle, hint: "Faster handshakes; some networks drop it", advanced: true),
                Field(title: "Multipath TCP", path: ["tcp_multi_path"], kind: .toggle, advanced: true),
                Field(title: "Disable TCP keep-alive", path: ["disable_tcp_keep_alive"], kind: .toggle, advanced: true),
                Field(title: "TCP keep-alive", path: ["tcp_keep_alive"], kind: .text, placeholder: "5m", advanced: true),
                Field(title: "TCP keep-alive interval", path: ["tcp_keep_alive_interval"], kind: .text, placeholder: "75s", advanced: true),
            ]
        }
        return f
    }

    static func label(_ kind: String) -> String {
        var t = Tunnel(name: "", needsAuth: false, keyEncrypted: false, state: .disconnected)
        t.protocolName = kind
        return t.protocolLabel
    }

    /// The options of another protocol, made from these: the address, the port and every key the new protocol also has
    /// (a UUID goes from VLESS to VMess, a password from Trojan to Shadowsocks) stay; the rest goes, because the engine
    /// refuses a key the protocol doesn't have. The protocols with TLS built in get it on. The person fills in what is missing.
    static func converted(_ o: Options, to kind: String) -> Options {
        var o = o
        // WireGuard names its server as a peer, the others as `server` and `server_port`.
        if kind == "openconnect" { o.removeValue(forKey: "server_port") } // the port is part of its address
        if kind == "wireguard", let host = value(o, ["server"]) as? String, o["peers"] == nil {
            set(&o, ["peers", "0", "address"], host)
            if let port = value(o, ["server_port"]) as? Int { set(&o, ["peers", "0", "port"], port) }
        } else if kind != "wireguard", o["server"] == nil, let host = value(o, ["peers", "0", "address"]) as? String {
            o["server"] = host
            if let port = value(o, ["peers", "0", "port"]) as? Int { o["server_port"] = port }
        }
        let fields = sections(kind).flatMap(\.fields)
        var top = Set(fields.compactMap(\.path.first)).union(["type"])
        if kind != "wireguard" { top.insert("server") }
        if kind != "wireguard" && kind != "openconnect" { top.insert("server_port") }
        let tlsKeys = Set(fields.filter { $0.path.first == "tls" && $0.path.count > 1 }.map { $0.path[1] })
        var out = o.filter { top.contains($0.key) }
        out["type"] = kind
        if var tls = out["tls"] as? Options {
            tls = tls.filter { tlsKeys.contains($0.key) }
            if ["hysteria", "hysteria2", "tuic"].contains(kind) { tls.removeValue(forKey: "utls") }
            out["tls"] = tls
        }
        if alwaysTLS.contains(kind) { set(&out, ["tls", "enabled"], true) }
        return out
    }

    /// The options of a server made by hand, before anything is typed: its type, the usual port, and TLS where the protocol can't go without it.
    static func blank(_ kind: String) -> Options {
        var o: Options = ["type": kind]
        if kind == "wireguard" {
            set(&o, ["peers", "0", "port"], 51820)
            return o
        }
        if kind == "openconnect" { return o } // no port: it is in the address
        o["server_port"] = ["socks": 1080, "http": 8080, "ssh": 22][kind] ?? 443
        if alwaysTLS.contains(kind) { set(&o, ["tls", "enabled"], true) } // the others start with no security: the person turns it on
        return o
    }

    // MARK: Checking

    /// What is wrong with the options before the engine sees them, or nil. The service checks the rest (it refuses unknown
    /// or unsafe keys) when the options are saved.
    static func problem(_ kind: String, _ o: Options) -> String? {
        if kind == "wireguard" {
            if list_(o, ["address"]).isEmpty { return "Local addresses is empty." }
            if string(o, ["peers", "0", "address"]).trimmingCharacters(in: .whitespaces).isEmpty { return "The peer's address is empty." }
            guard let port = value(o, ["peers", "0", "port"]) as? Int, (1...65535).contains(port) else { return "The peer's port must be a number from 1 to 65535." }
            if string(o, ["peers", "0", "public_key"]).isEmpty { return "The peer's public key is empty." }
            for i in 0..<maxPeers {
                let p = String(i), n = i + 1
                if let why = reservedProblem(o, ["peers", p, "reserved"]) { return "Peer \(n): \(why)" }
                guard i > 0 else { continue }
                let blank = string(o, ["peers", p, "address"]).trimmingCharacters(in: .whitespaces).isEmpty
                if blank && string(o, ["peers", p, "public_key"]).isEmpty { continue } // an empty extra peer is dropped on save
                if blank { return "Peer \(n): the address is empty." }
                guard let port = value(o, ["peers", p, "port"]) as? Int, (1...65535).contains(port) else { return "Peer \(n): the port must be a number from 1 to 65535." }
                if string(o, ["peers", p, "public_key"]).isEmpty { return "Peer \(n): the public key is empty." }
            }
        } else if kind == "openconnect" {
            let server = string(o, ["server"]).trimmingCharacters(in: .whitespaces)
            if server.isEmpty { return "The address is empty." }
            if server.lowercased().hasPrefix("http://") { return "The address must be https." }
        } else {
            if string(o, ["server"]).trimmingCharacters(in: .whitespaces).isEmpty { return "The address is empty." }
            guard let port = value(o, ["server_port"]) as? Int, (1...65535).contains(port) else { return "The port must be a number from 1 to 65535." }
        }
        if let st = value(o, ["shadowtls"]) as? Options {
            let version = (st["version"] as? NSNumber)?.intValue ?? 1
            let name = string(o, ["shadowtls", "server_name"]).trimmingCharacters(in: .whitespaces)
            if name.isEmpty || name.contains("/") || name.contains(" ") { return "ShadowTLS needs the server name its handshake asks for (a host name, like www.example.com)." }
            if version >= 2 && string(o, ["shadowtls", "password"]).isEmpty { return "ShadowTLS version \(version) needs a password." }
            if kind == "shadowsocks" && !bool(o, ["udp_over_tcp"]) { return "Shadowsocks behind ShadowTLS needs UDP over TCP (under Advanced)." }
        }
        if list_(o, ["tls", "client_certificate"]).isEmpty != list_(o, ["tls", "client_key"]).isEmpty {
            return "A client certificate needs its key, and the key its certificate."
        }
        for f in sections(kind).flatMap(\.fields) where f.visible(o) && !f.optional {
            if case .secret = f.kind, string(o, f.path).isEmpty { return "\(f.title) is empty." }
        }
        if bool(o, ["tls", "reality", "enabled"]) {
            if string(o, ["tls", "reality", "public_key"]).isEmpty { return "Reality needs a public key." }
            if string(o, ["tls", "server_name"]).isEmpty { return "Reality needs a server name (SNI)." }
        }
        return nil
    }

    /// "Reserved bytes" must be three numbers from 0 to 255, or nothing.
    private static func reservedProblem(_ o: Options, _ path: [String]) -> String? {
        guard let a = value(o, path) as? [Any], !a.isEmpty else { return nil }
        let bytes = a.compactMap { ($0 as? NSNumber)?.intValue }
        return bytes.count == 3 && a.count == 3 && bytes.allSatisfy({ (0...255).contains($0) }) ? nil : "reserved bytes are three numbers from 0 to 255."
    }

    /// The keys that follow from others: a fingerprint turns uTLS on, Reality needs one (Chrome, as the importer does),
    /// and a server name nobody typed is no key at all.
    static func normalized(_ o: Options) -> Options {
        var o = o
        if o["server"] != nil { setString(&o, ["server"], string(o, ["server"]).trimmingCharacters(in: .whitespaces)) }
        // An extra WireGuard peer nobody filled in is not a peer.
        if o["peers"] != nil {
            for i in stride(from: maxPeers - 1, through: 1, by: -1)
            where string(o, ["peers", String(i), "address"]).trimmingCharacters(in: .whitespaces).isEmpty && string(o, ["peers", String(i), "public_key"]).isEmpty {
                set(&o, ["peers", String(i)], nil)
            }
        }
        if o["tls"] != nil {
            if !string(o, ["tls", "utls", "fingerprint"]).isEmpty {
                set(&o, ["tls", "utls", "enabled"], true)
            } else if bool(o, ["tls", "reality", "enabled"]) {
                set(&o, ["tls", "utls"], ["enabled": true, "fingerprint": "chrome"] as Options)
            } else {
                set(&o, ["tls", "utls"], nil)
            }
        }
        return o
    }

    /// The service's parser reads sing-box configurations, so a server is checked as the one outbound of one (WireGuard,
    /// an endpoint in sing-box, as the one endpoint).
    static func wrapped(_ o: Options) throws -> String {
        var item = o
        item["tag"] = "edit"
        let key = ["wireguard", "openconnect"].contains(o["type"] as? String ?? "") ? "endpoints" : "outbounds"
        let data = try JSONSerialization.data(withJSONObject: [key: [item]], options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// Every key as text, for the JSON tab.
    static func json(_ o: Options) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}
