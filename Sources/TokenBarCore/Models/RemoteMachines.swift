import Darwin
import Foundation

/// Saved SSH destinations. Only the selected machine participates in a scan.
public struct RemoteMachines: Equatable {
    public private(set) var hosts: [String] = []
    public private(set) var selected = ""
    public private(set) var enabled = false

    public init(hosts: [String] = [], selected: String = "", enabled: Bool = false) {
        for host in hosts.compactMap(Self.destination) where !self.hosts.contains(host) {
            self.hosts.append(host)
        }
        // Previous installations stored just the selected host and toggle.
        if let host = Self.destination(selected) {
            select(host, enabled: enabled)
        }
    }

    /// Accept an SSH alias, user@host or IPv6 literal. SSH options belong in ssh_config.
    public static func destination(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, text.utf8.count <= 255, let host = parts.last else { return nil }
        for part in parts {
            guard !part.isEmpty, !part.hasPrefix("-") else { return nil }
        }
        func validName(_ part: Substring) -> Bool {
            part.contains(where: { $0.isLetter || $0.isNumber }) &&
            part.allSatisfy { $0.isLetter || $0.isNumber || "._-+".contains($0) }
        }
        if parts.count == 2 && !validName(parts[0]) { return nil }
        if host.contains(":") {
            var address = in6_addr()
            guard !host.contains("\0"), inet_pton(AF_INET6, String(host), &address) == 1 else { return nil }
        } else if !validName(host) { return nil }
        return text
    }

    public mutating func select(_ input: String, enabled: Bool = true) {
        guard let host = Self.destination(input) else { return }
        if !hosts.contains(host) { hosts.append(host) }
        selected = host
        self.enabled = enabled
    }

    public mutating func setEnabled(_ value: Bool) {
        enabled = value && !selected.isEmpty
    }

    public mutating func remove(_ host: String) {
        hosts.removeAll { $0 == host }
        if selected == host {
            // Removing a host must never initiate a connection to a different one.
            selected = ""
            enabled = false
        }
    }
}
