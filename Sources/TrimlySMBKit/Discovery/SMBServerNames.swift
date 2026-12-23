import Foundation
import Network

/// The rules for the names and addresses of servers.
enum SMBServerNames {
    /// Without the zone of an IPv6 address (`%en0`), trailing dot, brackets and
    /// surrounding blanks.
    static func sanitized(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let zone = host.firstIndex(of: "%") {
            host = String(host[..<zone])
        }
        while host.hasSuffix(".") && !host.hasSuffix("..") {
            host.removeLast()
        }
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        return host
    }

    static func isIPAddress(_ host: String) -> Bool {
        // IPv6, the zone already gone.
        if host.contains(":"), !host.contains(".") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = UInt8(part) else { return false }
            return String(value) == part
        }
    }

    /// The `.local` host name of an announced service. Bonjour gives the name
    /// people gave the machine ("Alex's Mac mini"), so this repeats what Apple
    /// makes a host name of it: ASCII, lower case, punctuation dropped, and the
    /// gaps between words as single hyphens.
    static func localHostName(for name: String) -> String {
        if name.hasSuffix(".local") { return name }
        let ascii = name.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? name
        var result = ""
        var pendingHyphen = false
        for scalar in ascii.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if pendingHyphen && !result.isEmpty { result.append("-") }
                pendingHyphen = false
                result.unicodeScalars.append(scalar)
            } else if scalar == " " || scalar == "-" || scalar == "_" || scalar == "." {
                pendingHyphen = true
            }
        }
        return "\(result.isEmpty ? name : result).local"
    }

    /// What to connect to for an announced service. A resolved DNS name, else
    /// the `.local` name: resolving often gives a scoped link-local address,
    /// which is no good to keep.
    static func preferredHost(serviceName: String, resolved: String?) -> String {
        guard let resolved = resolved.map(sanitized), !resolved.isEmpty, !isIPAddress(resolved) else {
            return localHostName(for: serviceName)
        }
        return resolved
    }

    /// One spelling of an IP address, `nil` for anything else. The zone is
    /// dropped, and an IPv4-mapped IPv6 address reads as its IPv4 one.
    static func normalizedAddress(_ raw: String) -> String? {
        let host = sanitized(raw)
        if let address = IPv4Address(host) { return "\(address)" }
        guard let address = IPv6Address(host) else { return nil }
        if let mapped = address.asIPv4 { return "\(mapped)" }
        return "\(address)".lowercased()
    }

    /// One spelling of a machine's name, `nil` for an address: "Home NAS" and
    /// `home-nas.local.` are both `home-nas`.
    static func normalizedName(_ raw: String) -> String? {
        let host = sanitized(raw).lowercased()
        guard !host.isEmpty, normalizedAddress(host) == nil else { return nil }
        var name = localHostName(for: host)
        if name.hasSuffix(".local") { name.removeLast(".local".count) }
        return name.isEmpty ? nil : name
    }

    /// The host names a NetBIOS name may stand for. They are only candidates:
    /// each still has to lead to the address it came from. None unless the name
    /// is a valid DNS label.
    static func candidateHostNames(_ netBIOSName: String) -> [String] {
        let name = netBIOSName.lowercased()
        guard !name.isEmpty, name.utf8.count <= 63,
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              !name.hasPrefix("-"), !name.hasSuffix("-") else { return [] }
        return ["\(name).local", name]
    }
}
