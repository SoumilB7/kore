package enum CardLabels {
    package enum Plan {
        package static let keepPlanning = "No, keep planning"
        package static let approve = "Yes, manually approve edits"
        package static let autoAccept = "Yes, auto-accept edits"
    }

    package enum Implement {
        package static let title = "Implement this plan?"
        package static let implement = "Yes, implement this plan"
        package static let stay = "No, stay in Plan mode"
    }

    package enum Question {
        package static let submit = "Submit"
        package static let skip = "Skip"
    }
}
