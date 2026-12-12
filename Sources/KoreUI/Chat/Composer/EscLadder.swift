import Foundation

enum EscStep: Equatable {
    case closeOverlay
    case closeSlashMenu
    case closePopup
    case clearSelection
    case stop
    case nothing

    static func next(overlay: Bool, slashMenu: Bool, popup: Bool, selection: Bool, running: Bool, sheet: Bool) -> EscStep {
        if sheet { return .nothing }
        if overlay { return .closeOverlay }
        if slashMenu { return .closeSlashMenu }
        if popup { return .closePopup }
        if selection { return .clearSelection }
        return running ? .stop : .nothing
    }
}
