import Foundation

/// A picture fetched from the address an email gave for it.
public struct RemoteImage: Equatable, Sendable {
    public let data: Data
    /// Such as `image/png`.
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

public struct ImageLoadError: Error, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// Fetches the remote images of an email, when the person asks to see them.
public protocol RemoteImageLoader: Sendable {
    func image(at url: URL) async throws(ImageLoadError) -> RemoteImage
}

/// Fetches images giving away as little as a request can: no cookies in or out, no
/// stored credentials, nothing cached to disk, no referrer, and the same plain
/// request headers for every sender. The sender's server still sees that the
/// address was fetched, and from which network address.
public struct URLSessionImageLoader: RemoteImageLoader {
    /// Larger than any picture an email should carry by reference.
    private static let sizeLimit = 25 * 1024 * 1024

    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["Accept": "image/*", "User-Agent": "Mozilla/5.0"]
        session = URLSession(configuration: configuration)
    }

    public func image(at url: URL) async throws(ImageLoadError) -> RemoteImage {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw ImageLoadError(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImageLoadError("The server answered \(http.statusCode).")
        }
        guard let mimeType = response.mimeType?.lowercased(), mimeType.hasPrefix("image/") else {
            throw ImageLoadError("That address did not return an image.")
        }
        guard data.count <= Self.sizeLimit else {
            throw ImageLoadError("The image is too large to show.")
        }
        return RemoteImage(data: data, mimeType: mimeType)
    }
}

/// Ephemeral, memory-only LRU cache and in-flight request deduplicator for remote images.
///
/// Never writes anything to disk (preserving privacy), coalesces simultaneous fetches for
/// the same image URL across threads and The Feed into a single HTTP request, and caps
/// memory strictly by total byte size and entry count. Failed loads are never cached.
public actor CachingImageLoader: RemoteImageLoader {
    private struct Entry {
        let image: RemoteImage
        var lastUsed: UInt64
    }

    private let upstream: any RemoteImageLoader
    private let maxBytes: Int
    private let maxEntries: Int
    private var entries: [URL: Entry] = [:]
    private var totalBytes = 0
    private var clock: UInt64 = 0
    private var inFlight: [URL: Task<Result<RemoteImage, ImageLoadError>, Never>] = [:]

    public init(
        upstream: any RemoteImageLoader = URLSessionImageLoader(),
        maxBytes: Int = 32 * 1024 * 1024,
        maxEntries: Int = 300
    ) {
        self.upstream = upstream
        self.maxBytes = maxBytes
        self.maxEntries = maxEntries
    }

    public func image(at url: URL) async throws(ImageLoadError) -> RemoteImage {
        if var cached = entries[url] {
            clock &+= 1
            cached.lastUsed = clock
            entries[url] = cached
            return cached.image
        }

        let task: Task<Result<RemoteImage, ImageLoadError>, Never>
        if let existing = inFlight[url] {
            task = existing
        } else {
            let upstream = self.upstream
            let created = Task<Result<RemoteImage, ImageLoadError>, Never> {
                do throws(ImageLoadError) {
                    return .success(try await upstream.image(at: url))
                } catch {
                    return .failure(error)
                }
            }
            inFlight[url] = created
            task = created
        }

        let result = await task.value
        if inFlight[url] == task {
            inFlight[url] = nil
        }
        switch result {
        case .success(let image):
            store(image, for: url)
            return image
        case .failure(let error):
            throw error
        }
    }

    private func store(_ image: RemoteImage, for url: URL) {
        let size = image.data.count
        guard size <= maxBytes else { return }
        if let existing = entries[url] {
            totalBytes -= existing.image.data.count
        }
        clock &+= 1
        entries[url] = Entry(image: image, lastUsed: clock)
        totalBytes += size
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        while (totalBytes > maxBytes || entries.count > maxEntries),
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            if let removed = entries.removeValue(forKey: oldest) {
                totalBytes -= removed.image.data.count
            }
        }
    }
}
