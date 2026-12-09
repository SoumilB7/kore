import Testing

@testable import LinkProtocol

struct ControlRouteTests {
    private func leaf(_ route: ControlRoute) -> String {
        switch route {
        case .chat(let op): "\(op)"
        case .window(let op): "\(op)"
        case .history(let op): "\(op)"
        case .account(let op): "\(op)"
        case .login(let op): "\(op)"
        case .files(let op): "\(op)"
        case .pipe(let op): "\(op)"
        case .move(let op): "\(op)"
        case .sync(let op): "\(op)"
        case .folders(let op): "\(op)"
        case .layout(let op): "\(op)"
        case .arsenalStopAll, .arsenalSwitch, .macStayAwake, .authGh, .chatCopyVia: "\(route)"
        }
    }

    @Test func everyKindRoutesUnderItsOwnName() {
        for kind in ControlKind.allCases {
            #expect(leaf(kind.route) == "\(kind)", "\(kind.rawValue)")
        }
    }

    @Test func everyGroupMemberIsAKind() {
        let groups: [String] =
            ChatControl.allCases.map { "\($0)" } + WindowControl.allCases.map { "\($0)" } + HistoryControl.allCases.map { "\($0)" }
            + AccountControl.allCases.map { "\($0)" } + LoginControl.allCases.map { "\($0)" } + FileControl.allCases.map { "\($0)" }
            + PipeControl.allCases.map { "\($0)" } + MoveControl.allCases.map { "\($0)" } + SyncControl.allCases.map { "\($0)" }
            + FolderControl.allCases.map { "\($0)" } + LayoutControl.allCases.map { "\($0)" }
        let singles = ["arsenalStopAll", "arsenalSwitch", "macStayAwake", "authGh", "chatCopyVia"]
        #expect((groups + singles).sorted() == ControlKind.allCases.map { "\($0)" }.sorted())
    }

    @Test func chatAndFileKindsFollowTheirGroups() {
        for kind in ControlKind.allCases {
            if case .chat = kind.route { #expect(kind.onChat) } else { #expect(!kind.onChat) }
            #expect(kind.onFiles == (kind.rawValue.hasPrefix("fs.") || kind.rawValue.hasPrefix("pipe.") || kind == .syncApply), "\(kind.rawValue)")
        }
    }
}
