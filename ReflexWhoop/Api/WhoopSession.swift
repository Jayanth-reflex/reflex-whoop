import Foundation

extension URLSession {
    /// The session for every WHOOP request. Unlike `.shared` it leaves nothing on disk:
    /// the inbox is where responses are kept.
    static let whoop: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}
