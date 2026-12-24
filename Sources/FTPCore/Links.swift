import Foundation

public enum LinkTimes: Sendable, Equatable {
    /// Any time up to this many seconds.
    case upTo(Int)
    /// The service decides.
    case fixed(Int)
}
/// Storage that can hand out a link to one file which stops working by itself.
public protocol LinkingSession: RemoteSession {
    var linkTimes: LinkTimes { get }
    /// Anyone with the link can download the file until it runs out.
    func link(_ path: String, seconds: Int) async throws -> URL
}
