import AppKit
import KoreUI

@MainActor
package enum Resolution {
    case found(StoryElement)
    case revealing(StoryID)
    case missing(String)
    case waiting(String)
}

@MainActor
package struct Locator: CustomStringConvertible {
    package let description: String
    private let key: @MainActor (AppProbe) -> Result<StoryID, LocatorMiss>
    private let reveal: (@MainActor (AppProbe) -> Void)?

    package init(
        _ description: String, key: @escaping @MainActor (AppProbe) -> Result<StoryID, LocatorMiss>,
        reveal: (@MainActor (AppProbe) -> Void)? = nil
    ) {
        self.description = description
        self.key = key
        self.reveal = reveal
    }

    package func resolve(_ app: AppProbe) -> Resolution {
        switch key(app) {
        case .failure(let miss): return miss.pending ? .waiting(miss.what) : .missing(miss.what)
        case .success(let id):
            if let element = StoryElement(id) { return .found(element) }
            reveal?(app)
            return .revealing(id)
        }
    }

    package static func id(_ id: StoryID) -> Locator { Locator(id.raw, key: { _ in .success(id) }) }

    package func action(_ part: StoryID.Part) -> Locator {
        let key = key
        return Locator("\(description) › \(part.rawValue)", key: { app in key(app).map { $0.part(part) } }, reveal: reveal)
    }
}

package struct LocatorMiss: Error {
    package let what: String
    package let pending: Bool
    package init(_ what: String, pending: Bool = false) {
        self.what = what
        self.pending = pending
    }
}

extension StoryContext {
    package func element(_ locator: Locator, timeout: Duration? = nil) async throws -> StoryElement {
        var wanted: StoryID?
        var notYet: String?
        do {
            return try await wait(locator.description, timeout: timeout) { () throws -> StoryElement? in
                switch locator.resolve(self.app) {
                case .found(let element): return element
                case .revealing(let id):
                    wanted = id
                    return nil
                case .waiting(let what):
                    notYet = what
                    return nil
                case .missing(let what): throw StoryFailure.modelMissing(what)
                }
            }
        } catch StoryFailure.timedOut {
            if wanted == nil, let notYet { throw StoryFailure.modelMissing(notYet) }
            let id = wanted?.raw ?? locator.description
            throw StoryFailure.elementNotFound(id, nearby: StoryRegistry.nearest(to: id))
        }
    }
}
