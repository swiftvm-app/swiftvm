import Foundation
import SwiftVMProtocol

/// Reads the system DHCP lease database to find the addresses a guest was given.
public enum DHCPLeases {
    public static let systemLeasesURL = URL(fileURLWithPath: "/var/db/dhcpd_leases")

    public struct Lease: Sendable, Hashable {
        /// Host name the client announced.
        public var name: String?
        public var address: IPv4Address
        /// `nil` when the client identified itself with something other than its MAC address.
        public var macAddress: MACAddress?
        /// Lease expiry as a Unix timestamp; newer leases win.
        public var expiry: UInt64
        /// The client turned the address down, so bootpd keeps the record but gives the client another.
        public var isDeclined: Bool

        /// Whether bootpd gives this address to the client with `macAddress` again, expired or not.
        public func belongs(to macAddress: MACAddress) -> Bool {
            self.macAddress == macAddress && !isDeclined
        }
    }

    public enum ReadError: Error, LocalizedError {
        case unknownFormat(URL)

        public var errorDescription: String? {
            switch self {
            case .unknownFormat(let url): "\(url.path) has records that SwiftVM doesn't understand."
            }
        }
    }

    /// Addresses of unexpired leases inside `subnet` that belong to the given MAC address or to a client that
    /// announced `hostName`, most recently issued first.
    ///
    /// Matching by host name covers guests whose DHCP client sends a generated identifier instead of its
    /// MAC. More than one address can come back: a guest may have held different leases at different stages
    /// of its boot, and an older one stays in the database until it expires.
    public static func currentAddresses(
        macAddress: MACAddress,
        hostName: String?,
        in subnet: IPv4Subnet,
        now: Date = Date(),
        leasesURL: URL = systemLeasesURL
    ) -> [IPv4Address] {
        let timestamp = UInt64(max(now.timeIntervalSince1970, 0))
        let matching = leases(in: leasesURL)
            .filter { $0.expiry > timestamp && subnet.contains($0.address) }
            .filter { lease in
                if lease.macAddress == macAddress { return true }
                guard let hostName, !hostName.isEmpty else { return false }
                return lease.name == hostName
            }
            .sorted { $0.expiry > $1.expiry }
        var seen: Set<IPv4Address> = []
        return matching.map(\.address).filter { seen.insert($0).inserted }
    }

    public static func leases(in url: URL = systemLeasesURL) -> [Lease] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return parse(text(of: data))
    }

    /// Every record of the lease database, for whoever has to know that none is missing. The file isn't
    /// there until macOS has leased its first address.
    public static func read(from url: URL = systemLeasesURL) throws -> [Lease] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let text = text(of: data)
        let leases = parse(text)
        let records = text.split(whereSeparator: \.isNewline).count { $0.trimmingCharacters(in: .whitespaces) == "{" }
        guard leases.count == records, records > 0 || text.allSatisfy(\.isWhitespace) else { throw ReadError.unknownFormat(url) }
        return leases
    }

    /// A guest chooses its host name, which doesn't have to be valid text.
    private static func text(of data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// Parses the brace-delimited `key=value` records of `dhcpd_leases`.
    public static func parse(_ text: String) -> [Lease] {
        var leases: [Lease] = []
        var fields: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" {
                fields = [:]
            } else if line == "}" {
                if let lease = lease(from: fields) {
                    leases.append(lease)
                }
                fields = [:]
            } else if let separator = line.firstIndex(of: "=") {
                fields[String(line[..<separator])] = String(line[line.index(after: separator)...])
            }
        }
        return leases
    }

    private static func lease(from fields: [String: String]) -> Lease? {
        guard let addressString = fields["ip_address"], let address = IPv4Address(addressString) else { return nil }
        // hw_address is "<type>,<id>". Type 1 is Ethernet, where the id is the MAC address with leading zeros
        // stripped from each octet ("1,2:1a:2b:3:4d:5e"); other types carry an opaque client identifier.
        var macAddress: MACAddress?
        if let hardware = fields["hw_address"] {
            let parts = hardware.split(separator: ",", maxSplits: 1)
            if parts.count == 2, parts[0] == "1" {
                macAddress = MACAddress(String(parts[1]))
            }
        }
        let expiry = fields["lease"].flatMap { UInt64($0.dropFirst(2), radix: 16) } ?? 0
        return Lease(name: fields["name"], address: address, macAddress: macAddress, expiry: expiry, isDeclined: fields["identifier"] == nil)
    }
}
