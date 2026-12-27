import Foundation

@main
struct WorkspaceShortcutsSmoke {
    static func main() {
        let actions = Set(WorkspaceShortcut.defaults.map(\.actionID))
        func context(_ stage: WorkspaceShortcutStage = .prepare, active: Bool = true, modal: Bool = false,
                     text: Bool = false, busy: Bool = false, plain: Bool = true,
                     enabled: Set<String>? = nil) -> WorkspaceShortcutContext {
            WorkspaceShortcutContext(stage: stage, active: active, modal: modal, textEditing: text,
                                     busy: busy, allowsPlainKeys: plain, enabledActions: enabled ?? actions)
        }

        for stage in [WorkspaceShortcutStage.prepare, .preview, .device] {
            let registered = WorkspaceShortcut.available(in: context(stage))
            precondition(Set(registered.map(\.chord)).count == registered.count, "Conflicting shortcut in \(stage)")
            for shortcut in registered {
                precondition(WorkspaceShortcut.resolve(shortcut.chord, in: context(stage)) == shortcut.actionID)
            }
            for chord in [WorkspaceShortcutChord("x"), .init("d"), .init("\u{7f}", command: false),
                          .init("g", shift: true), .init("q"), .init("\t", command: false),
                          .init(" ", command: false)] {
                precondition(WorkspaceShortcut.resolve(chord, in: context(stage)) == nil,
                             "Reserved or destructive action unexpectedly bound")
            }
        }

        func check(_ chord: WorkspaceShortcutChord, _ context: WorkspaceShortcutContext, _ expected: String?) {
            precondition(WorkspaceShortcut.resolve(chord, in: context) == expected,
                         "Unexpected route for \(chord.label)")
        }
        check(.init("C", command: false), context(.prepare), nil)
        check(.init("C", command: false), context(.preview), "preview.source")
        check(.init("C", command: false), context(.preview, plain: false), nil)
        check(.init("C", command: false), context(.preview, enabled: []), nil)
        check(.init("l", command: false), context(.prepare), "tool.Support paint")
        check(.init("l", command: false), context(.preview), "preview.singleLayer")
        check(.init("l", command: false), context(.device), nil)
        check(.init("l", command: false), context(plain: false), nil)
        check(.init("g", command: false, shift: true), context(.preview), "preview.jumpToLayer")
        check(.init("k"), context(.device), "speed-dial")
        check(.init("k", shift: true), context(), "view.collisionVolumes")
        check(.init("k", shift: true), context(.preview), nil)
        check(.init("z", shift: true), context(), "redo")
        check(.init("y"), context(), "redo")
        check(.init("z"), context(.device), nil)
        check(.init("n"), context(), "new")
        check(.init("r"), context(.device), nil)
        check(.init("s"), context(), "save")
        check(.init("s", shift: true), context(), "save-as")
        check(.init("s", shift: true), context(enabled: ["save"]), nil)
        check(.init("s", shift: true), context(.preview), "save-as")
        check(.init("a"), context(), "selectAll")
        check(.init("a"), context(text: true), nil)
        check(.init("a"), context(.preview), nil)
        check(.init("\u{1b}", command: false), context(), "deselect")
        check(.init("\u{1b}", command: false), context(enabled: ["selectAll"]), nil)
        check(.init("v"), context(enabled: ["copy"]), nil)
        check(.init("g"), context(.preview, enabled: ["export-sliced"]), "export-sliced")
        for blocked in [context(active: false), context(modal: true), context(text: true), context(busy: true)] {
            precondition(WorkspaceShortcut.available(in: blocked).isEmpty)
            check(.init("c"), blocked, nil)
            check(.init("n"), blocked, nil)
            check(.init("l", command: false), blocked, nil)
        }
        print("PASS: workspace shortcuts have no contextual conflicts and respect routing, modal and text-edit gates")
    }
}
