#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation
import Observation

/// The few ipywidgets Kore draws, kept from the kernel's comm messages (`comm_open` with
/// `target_name: jupyter.widget`, then `comm_msg` updates): enough for tqdm.auto's bar, which is
/// an HBox of HTML (description), FloatProgress/IntProgress and HTML (counts). Any other widget
/// shows as one "widget not supported" line.
@MainActor @Observable
package final class WidgetStore {
    package private(set) var models: [String: WidgetModel] = [:]

    package init() {}

    /// What a `application/vnd.jupyter.widget-view+json` output shows.
    package func view(_ modelID: String) -> WidgetView {
        view(modelID, depth: 0)
    }

    private func view(_ id: String, depth: Int) -> WidgetView {
        guard depth < 8, let m = models[id] else { return .unsupported(name: "widget") }
        let s = m.state
        switch m.modelName {
        case "FloatProgressModel", "IntProgressModel":
            return .progress(value: s["value"]?.double ?? 0, min: s["min"]?.double ?? 0, max: s["max"]?.double ?? 100,
                             barStyle: s["bar_style"]?.string ?? "", description: s["description"]?.string ?? "")
        case "HTMLModel": return .html(s["value"]?.string ?? "")
        case "LabelModel": return .text(s["value"]?.string ?? "")
        case "HBoxModel", "VBoxModel":
            let children = (s["children"]?.array ?? []).compactMap(\.string).map { child in
                view(child.hasPrefix("IPY_MODEL_") ? String(child.dropFirst(10)) : child, depth: depth + 1)
            }
            return .box(horizontal: m.modelName == "HBoxModel", children)
        default: return .unsupported(name: String(m.modelName.dropLast(m.modelName.hasSuffix("Model") ? 5 : 0)))
        }
    }

    /// A `comm_open` for a widget.
    package func open(commID: String, modelName: String, state: [String: NotebookJSON]) {
        models[commID] = WidgetModel(modelName: modelName, state: state)
    }

    /// A `comm_msg` with `method: update` (or `echo_update`): the changed keys.
    package func update(commID: String, state: [String: NotebookJSON]) {
        guard var m = models[commID] else { return }
        m.state.merge(state) { $1 }
        models[commID] = m
    }

    package func close(commID: String) { models[commID] = nil }

    /// A restart or a new kernel: every model goes.
    package func removeAll() { models = [:] }
}

package struct WidgetModel: Hashable, Sendable {
    package let modelName: String
    package var state: [String: NotebookJSON]
}

/// A widget, resolved for drawing.
package indirect enum WidgetView: Hashable, Sendable {
    case progress(value: Double, min: Double, max: Double, barStyle: String, description: String)
    /// An HTMLModel's markup (tqdm puts plain text with &nbsp; in it).
    case html(String)
    case text(String)
    case box(horizontal: Bool, [WidgetView])
    /// "Widget not supported: Button".
    case unsupported(name: String)
}

extension NotebookJSON {
    package var double: Double? { if case .number(let n) = self { Double(n) } else { nil } }
}
#endif
