import Darwin
import Foundation

struct PublicIPCountry: Equatable {
    let code: String

    var name: String { Locale.autoupdatingCurrent.localizedString(forRegionCode: code) ?? code }

    var flag: String {
        String(String.UnicodeScalarView(code.unicodeScalars.compactMap {
            UnicodeScalar($0.value + 0x1F1E6 - 65)
        }))
    }
}

struct IPCountryDirectory: Sendable {
    private let data: Data
    private let ipv4Count: Int
    private let ipv6Count: Int
    private static let headerSize = 13

    static let bundled: IPCountryDirectory? = {
        let resource = "IPCountry"
        if let url = Bundle.main.url(forResource: "Ranges", withExtension: "bin", subdirectory: resource) {
            return try? IPCountryDirectory(url: url)
        }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.url(forResource: "Ranges", withExtension: "bin", subdirectory: resource) {
            return try? IPCountryDirectory(url: url)
        }
        #endif
        return nil
    }()

    init(url: URL) throws {
        let table = try Data(contentsOf: url, options: .mappedIfSafe)
        guard table.count >= Self.headerSize, table.starts(with: "IPCT1".utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let ipv4Count = table[5..<9].reduce(0) { ($0 << 8) | Int($1) }
        let ipv6Count = table[9..<13].reduce(0) { ($0 << 8) | Int($1) }
        guard ipv4Count > 0, ipv6Count > 0,
              table.count == Self.headerSize + ipv4Count * 6 + ipv6Count * 18 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = table
        self.ipv4Count = ipv4Count
        self.ipv6Count = ipv6Count
    }

    func country(for address: String) -> PublicIPCountry? {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            return withUnsafeBytes(of: &ipv4) { lookup($0, offset: Self.headerSize, count: ipv4Count) }
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, address, &ipv6) == 1 else { return nil }
        return withUnsafeBytes(of: &ipv6) { bytes in
            // An IPv4-mapped IPv6 address belongs to the same country as its IPv4 address.
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return lookup(UnsafeRawBufferPointer(rebasing: bytes[12..<16]), offset: Self.headerSize, count: ipv4Count)
            }
            return lookup(bytes, offset: Self.headerSize + ipv4Count * 6, count: ipv6Count)
        }
    }

    private func lookup(_ address: UnsafeRawBufferPointer, offset: Int, count: Int) -> PublicIPCountry? {
        data.withUnsafeBytes { table -> PublicIPCountry? in
            let width = address.count + 2
            // Each row starts a run that ends immediately before the next row.
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                let row = table.baseAddress!.advanced(by: offset + middle * width)
                if memcmp(row, address.baseAddress!, address.count) <= 0 {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            guard lower > 0 else { return nil }
            let codeStart = offset + (lower - 1) * width + address.count
            let codeBytes = table[codeStart..<(codeStart + 2)]
            guard codeBytes.allSatisfy({ (65...90).contains($0) }) else { return nil }
            let code = String(decoding: codeBytes, as: UTF8.self)
            return code == "ZZ" ? nil : PublicIPCountry(code: code)
        }
    }
}
