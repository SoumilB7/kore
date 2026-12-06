import AgentTools
import Foundation

extension ServiceGrantStore {
    /// A box's services: `grants/services`, apart from the link's grants (`GrantStore` reads only
    /// the files beside it), so no hello ever takes one.
    package init(grants: URL) { self.init(folder: grants.appendingPathComponent("services", isDirectory: true)) }
}
