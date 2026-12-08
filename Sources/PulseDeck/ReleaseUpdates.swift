import AppKit
import SwiftUI

struct ReleaseVersion: Comparable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ value: String) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

struct ReleaseUpdates {
    static let feedKey = "PulseDeckReleaseFeedURL"

    struct Release: Decodable {
        let version: String
        let build: Int
        let minimumMacOS: String
        let releaseURL: URL
    }

    private struct Feed: Decodable {
        let releases: [Release]
    }

    enum Result {
        case current, available(Release), newerRequiresMacOS(String)
    }

    enum Failure: Error {
        case invalidResponse
    }

    private final class FeedRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let origin = task.originalRequest?.url, let destination = request.url,
                  ReleaseUpdates.isHTTPS(destination), origin.host?.lowercased() == destination.host?.lowercased(),
                  (origin.port ?? 443) == (destination.port ?? 443) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func check(feed url: URL, installed: ReleaseVersion, build: Int, system: ReleaseVersion,
                      session: URLSession = .shared) async throws -> Result {
        guard isHTTPS(url) else { throw Failure.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: FeedRedirect())
        let maximumBytes = 256 * 1024
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= maximumBytes else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw Failure.invalidResponse }
            data.append(byte)
        }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        var latest: (version: ReleaseVersion, release: Release)?
        var lowestNewerRequirement: (version: ReleaseVersion, label: String)?
        for release in feed.releases {
            guard let version = ReleaseVersion(release.version), let minimum = ReleaseVersion(release.minimumMacOS),
                  release.build > 0, isHTTPS(release.releaseURL) else { throw Failure.invalidResponse }
            let candidate = (version, release.build)
            guard candidate > (installed, build) else { continue }
            if minimum <= system {
                if latest.map({ ($0.version, $0.release.build) < candidate }) ?? true {
                    latest = (version, release)
                }
            } else if lowestNewerRequirement.map({ minimum < $0.version }) ?? true {
                lowestNewerRequirement = (minimum, release.minimumMacOS)
            }
        }
        if let latest { return .available(latest.release) }
        if let lowestNewerRequirement { return .newerRequiresMacOS(lowestNewerRequirement.label) }
        return .current
    }
}

struct ReleaseUpdateSetting: View {
    @Environment(\.openURL) private var openURL
    @State private var checking = false
    @State private var failed = false
    @State private var result: ReleaseUpdates.Result?

    private var feed: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: ReleaseUpdates.feedKey) as? String,
              let url = URL(string: value), ReleaseUpdates.isHTTPS(url) else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Check for Updates") { Task { await check() } }
                    .disabled(feed == nil || checking)
                if checking { ProgressView().controlSize(.small).accessibilityLabel("Checking for updates") }
            }
            if feed == nil {
                Text("This build has no release feed.")
            } else if failed {
                Text("Could not check for updates. Try again later.")
            } else if let result {
                switch result {
                case .current: Text("PulseDeck is up to date.")
                case .available(let release):
                    Text("PulseDeck \(release.version) (build \(release.build)) is available.")
                    Button("Open Release Page") { openURL(release.releaseURL) }
                case .newerRequiresMacOS(let version):
                    Text("A newer release requires macOS \(version) or later.")
                }
            }
        }
    }

    private func check() async {
        guard let feed, !checking else { return }
        checking = true
        failed = false
        result = nil
        defer { checking = false }
        let macOS = ProcessInfo.processInfo.operatingSystemVersion
        guard let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let installed = ReleaseVersion(value),
              let buildValue = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(buildValue), build > 0,
              let system = ReleaseVersion("\(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)") else {
            failed = true
            return
        }
        do {
            result = try await ReleaseUpdates.check(feed: feed, installed: installed, build: build, system: system)
        } catch {
            failed = true
        }
    }
}
