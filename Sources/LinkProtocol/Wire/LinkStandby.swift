import Foundation

/// Make before break (0.3.14, the replica doc's §7b; reconnect RCA cause 2): a Mac moving its link
/// from SSH to KoreNet dials the KoreNet link beside the live one, and moves over only once the new
/// one answers. Until then the box keeps both: the new link, said `beside` in its KoreNet hello,
/// isn't routed to (no tool call, no chat's events, no window shown) and replaces nothing; it
/// gets the box's state as any link does. The Mac's `link.take` on it makes it the device's link:
/// the box stops routing to the device's others, which the Mac closes once they've answered what
/// they owed. A new link that never answers leaves the old one as it was.
package enum LinkStandby {
    /// In a welcome's caps: this box keeps a `beside` link standing by and takes `link.take`.
    package static let cap = "beside"
    /// In a KoreNet hello's `linkCaps`: this link stands by beside the device's live one.
    package static let hint = "beside"
    /// The Mac's word on the new link that it's the one now.
    package static let takeType = "link.take"
    package static let take = Data(#"{"t":"link.take"}"#.utf8)
}
