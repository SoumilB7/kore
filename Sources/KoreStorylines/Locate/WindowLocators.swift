import KoreUI

extension Locator {
    package static func tab(_ n: Int) -> Locator {
        Locator("tab \(n)") { app in
            guard let tabs = app.workspace?.tabs else { return .failure(LocatorMiss("tab \(n): no workspace")) }
            guard tabs.indices.contains(n - 1) else { return .failure(LocatorMiss("tab \(n): the window has \(tabs.count) tabs")) }
            return .success(StoryID.Tabs.tab(tabs[n - 1].id))
        }
    }

    package static func hiddenTab(_ n: Int) -> Locator {
        Locator("tab \(n) in the hidden tabs") { app in
            guard let tabs = app.workspace?.tabs else { return .failure(LocatorMiss("tab \(n): no workspace")) }
            guard tabs.indices.contains(n - 1) else { return .failure(LocatorMiss("tab \(n): the window has \(tabs.count) tabs")) }
            return .success(StoryID.Titlebar.hiddenTab(tabs[n - 1].id))
        }
    }

    package static func tab(titled title: String) -> Locator {
        Locator("the “\(title)” tab") { app in
            guard let tabs = app.workspace?.tabs else { return .failure(LocatorMiss("the “\(title)” tab: no workspace")) }
            guard let tab = tabs.first(where: { $0.title == title }) else {
                return .failure(LocatorMiss("the “\(title)” tab: the tabs are \(tabs.map { "“\($0.title)”" }.joined(separator: ", "))"))
            }
            return .success(StoryID.Tabs.tab(tab.id))
        }
    }
}
