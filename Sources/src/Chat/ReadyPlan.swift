extension Chat {
    package var readyPlan: String? { transcriptView.entries.last { $0.kind == .plan }?.text }
}
