import AppKit

/// Dock and menu-bar presence are independent of each other and the window.
/// Both may be off for CLI/macros-only use; reopening always reveals Dashboard.
struct InterfaceSurfaces: Equatable {
    enum Surface { case dock, menuBar }
    var dock: Bool
    var menuBar: Bool
    static let dockKey = "interface.showInDock"
    static let menuBarKey = "interface.showInMenuBar"
    static let defaults = InterfaceSurfaces(dock: false, menuBar: true)

    static func load(from defaults: UserDefaults) -> InterfaceSurfaces {
        InterfaceSurfaces(dock: defaults.object(forKey: dockKey) as? Bool ?? Self.defaults.dock,
                          menuBar: defaults.object(forKey: menuBarKey) as? Bool ?? Self.defaults.menuBar)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(dock, forKey: Self.dockKey)
        defaults.set(menuBar, forKey: Self.menuBarKey)
    }

    func setting(_ surface: Surface, to on: Bool) -> InterfaceSurfaces {
        var next = self
        switch surface {
        case .dock: next.dock = on
        case .menuBar: next.menuBar = on
        }
        return next
    }

    var activationPolicy: NSApplication.ActivationPolicy { dock ? .regular : .accessory }
}
