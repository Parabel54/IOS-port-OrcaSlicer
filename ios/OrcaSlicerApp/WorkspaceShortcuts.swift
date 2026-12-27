import Foundation

struct WorkspaceShortcutChord: Hashable {
    let input: String
    let command: Bool
    let shift: Bool

    init(_ input: String, command: Bool = true, shift: Bool = false) {
        self.input = input.lowercased()
        self.command = command
        self.shift = shift
    }

    var label: String {
        (shift ? "⇧" : "") + (command ? "⌘" : "") + (input == "\r" ? "↩" : input == "\u{1b}" ? "Esc" : input.uppercased())
    }
}

enum WorkspaceShortcutStage {
    case prepare, preview, device
}

struct WorkspaceShortcut {
    enum Scope: CaseIterable, Hashable {
        case workspace, canvas, prepare, preview

        func includes(_ stage: WorkspaceShortcutStage) -> Bool {
            switch self {
            case .workspace: true
            case .canvas: stage != .device
            case .prepare: stage == .prepare
            case .preview: stage == .preview
            }
        }
    }

    let chord: WorkspaceShortcutChord
    let actionID: String
    let scope: Scope

    private init(_ input: String, _ actionID: String, scope: Scope = .workspace,
                 command: Bool = true, shift: Bool = false) {
        chord = WorkspaceShortcutChord(input, command: command, shift: shift)
        self.actionID = actionID
        self.scope = scope
    }

    // Default Mac chords from src/slic3r/GUI/Shortcuts.cpp. Cmd-K remains the
    // existing mobile Speed Dial shortcut. Shift-Cmd-Z is the iOS redo alias.
    static let defaults: [WorkspaceShortcut] = [
        .init("n", "new"),
        .init("o", "open"),
        .init("i", "append"),
        .init("s", "save"),
        .init("s", "save-as", shift: true),
        .init("e", "publish-3mf", shift: true),
        .init("r", "slice", scope: .canvas),
        .init("g", "export-sliced", scope: .canvas),
        .init(",", "preferences"),
        .init("f", "settings", scope: .canvas),
        .init("k", "speed-dial"),

        .init("z", "undo", scope: .prepare),
        .init("y", "redo", scope: .prepare),
        .init("z", "redo", scope: .prepare, shift: true),
        .init("a", "selectAll", scope: .prepare),
        .init("\u{1b}", "deselect", scope: .prepare, command: false),
        .init("c", "copy", scope: .prepare),
        .init("v", "paste", scope: .prepare),

        .init("0", "camera.fitPlate", scope: .canvas),
        .init("1", "camera.Top", scope: .canvas),
        .init("2", "camera.Bottom", scope: .canvas),
        .init("3", "camera.Front", scope: .canvas),
        .init("4", "camera.Back", scope: .canvas),
        .init("5", "camera.Left", scope: .canvas),
        .init("6", "camera.Right", scope: .canvas),
        .init("7", "camera.Plate", scope: .canvas),
        .init("e", "view.labels", scope: .prepare),
        .init("k", "view.collisionVolumes", scope: .prepare, shift: true),
        .init("\r", "view.wireframe", scope: .prepare, shift: true),

        .init("m", "tool.Move", scope: .prepare, command: false),
        .init("r", "tool.Rotate", scope: .prepare, command: false),
        .init("s", "tool.Scale", scope: .prepare, command: false),
        .init("f", "tool.Lay on face", scope: .prepare, command: false),
        .init("u", "tool.Measure", scope: .prepare, command: false),
        .init("l", "tool.Support paint", scope: .prepare, command: false),
        .init("p", "tool.Seam paint", scope: .prepare, command: false),
        .init("h", "tool.Fuzzy paint", scope: .prepare, command: false),
        .init("n", "tool.MMU paint", scope: .prepare, command: false),
        .init("e", "tool.Brim ears", scope: .prepare, command: false),
        .init("c", "preview.source", scope: .preview, command: false),
        .init("l", "preview.singleLayer", scope: .preview, command: false),
        .init("b", "preview.beltRaw", scope: .preview, command: false),
        .init("g", "preview.jumpToLayer", scope: .preview, command: false, shift: true)
    ]

    static func available(in context: WorkspaceShortcutContext) -> [WorkspaceShortcut] {
        guard context.active && !context.modal && !context.textEditing && !context.busy else { return [] }
        return defaults.filter { shortcut in
            shortcut.scope.includes(context.stage) && context.enabledActions.contains(shortcut.actionID) &&
                (shortcut.chord.command || context.allowsPlainKeys)
        }
    }

    static func resolve(_ chord: WorkspaceShortcutChord, in context: WorkspaceShortcutContext) -> String? {
        let matches = available(in: context).filter { $0.chord == chord }
        return matches.count == 1 ? matches.first?.actionID : nil
    }
}

struct WorkspaceShortcutContext {
    let stage: WorkspaceShortcutStage
    let active: Bool
    let modal: Bool
    let textEditing: Bool
    let busy: Bool
    let allowsPlainKeys: Bool
    let enabledActions: Set<String>
}

#if canImport(UIKit)
import SwiftUI
import UIKit

final class WorkspaceShortcutEndpoint {
    weak var controller: WorkspaceShortcutController?
}

private struct WorkspaceShortcutEndpointKey: EnvironmentKey {
    static let defaultValue: WorkspaceShortcutEndpoint? = nil
}

extension EnvironmentValues {
    var workspaceShortcutEndpoint: WorkspaceShortcutEndpoint? {
        get { self[WorkspaceShortcutEndpointKey.self] }
        set { self[WorkspaceShortcutEndpointKey.self] = newValue }
    }
}

struct WorkspaceShortcutHost<Content: View>: UIViewControllerRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    @ViewBuilder let content: () -> Content

    func makeUIViewController(context: Context) -> WorkspaceShortcutController {
        let controller = WorkspaceShortcutController(rootView: AnyView(EmptyView()))
        controller.endpoint.controller = controller
        controller.rootView = root(for: controller)
        return controller
    }

    func updateUIViewController(_ controller: WorkspaceShortcutController, context: Context) {
        controller.rootView = root(for: controller)
    }

    private func root(for controller: WorkspaceShortcutController) -> AnyView {
        AnyView(content().environment(\.workspaceShortcutEndpoint, controller.endpoint)
            .environment(\.scenePhase, scenePhase))
    }
}

struct WorkspaceShortcutRegistration: UIViewRepresentable {
    @Environment(\.workspaceShortcutEndpoint) private var endpoint
    var registration: WorkspaceShortcutRegistrationData

    func makeUIView(context: Context) -> UIView { UIView(frame: .zero) }

    func updateUIView(_ view: UIView, context: Context) {
        endpoint?.controller?.register(registration)
    }
}

struct WorkspaceShortcutRegistrationData {
    let stage: WorkspaceShortcutStage
    let active: Bool
    let modal: Bool
    let busy: Bool
    let allowsPlainKeys: Bool
    let actions: [String: String]
    let run: @MainActor (String) -> Void
}

final class WorkspaceShortcutController: UIHostingController<AnyView> {
    let endpoint = WorkspaceShortcutEndpoint()
    private var registration: WorkspaceShortcutRegistrationData?

    override func viewDidLoad() {
        super.viewDidLoad()
        let notifications: [Notification.Name] = [
            UITextField.textDidBeginEditingNotification, UITextField.textDidEndEditingNotification,
            UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification
        ]
        for notification in notifications {
            NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: notification, object: nil)
        }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        restoreKeyboardResponder()
    }

    private func restoreKeyboardResponder() {
        guard let window = viewIfLoaded?.window, window.isKeyWindow, !isFirstResponder,
              presentedViewController == nil, UIFocusSystem.focusSystem(for: window)?.focusedItem == nil,
              Self.firstResponder(in: window) == nil else { return }
        becomeFirstResponder()
    }

    @objc private func editingChanged(_ notification: Notification) {
        guard let control = notification.object as? UIView, control.window === viewIfLoaded?.window else { return }
        UIMenuSystem.main.setNeedsRebuild()
        if notification.name == UITextField.textDidEndEditingNotification ||
            notification.name == UITextView.textDidEndEditingNotification {
            // Focus can move directly to another editor on the next turn.
            DispatchQueue.main.async { [weak self] in self?.restoreKeyboardResponder() }
        }
    }

    func register(_ next: WorkspaceShortcutRegistrationData) {
        let previous = registration
        registration = next
        if previous?.stage != next.stage || previous?.active != next.active || previous?.busy != next.busy ||
            previous?.modal != next.modal || previous?.allowsPlainKeys != next.allowsPlainKeys || previous?.actions != next.actions {
            UIMenuSystem.main.setNeedsRebuild()
        }
    }

    private var shortcutContext: WorkspaceShortcutContext? {
        guard let registration, let window = viewIfLoaded?.window else { return nil }
        let modal = registration.modal || sequence(first: self as UIViewController, next: { $0.parent })
            .contains { $0.presentedViewController != nil }
        let responder = Self.firstResponder(in: window)
        return WorkspaceShortcutContext(stage: registration.stage,
            active: registration.active && window.isKeyWindow, modal: modal,
            textEditing: responder is UIKeyInput || responder is UITextInput, busy: registration.busy,
            allowsPlainKeys: registration.allowsPlainKeys && UIFocusSystem.focusSystem(for: window)?.focusedItem == nil,
            enabledActions: Set(registration.actions.keys))
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        // UIKit and WebKit editors may have no SwiftUI FocusState.
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let responder = firstResponder(in: child) { return responder }
        }
        return nil
    }

    override var keyCommands: [UIKeyCommand]? {
        guard let context = shortcutContext else { return super.keyCommands }
        let registered = WorkspaceShortcut.available(in: context).map { shortcut in
            var flags: UIKeyModifierFlags = []
            if shortcut.chord.command { flags.insert(.command) }
            if shortcut.chord.shift { flags.insert(.shift) }
            let command = UIKeyCommand(input: shortcut.chord.input, modifierFlags: flags,
                                       action: #selector(runShortcut(_:)))
            command.discoverabilityTitle = registration?.actions[shortcut.actionID]
            command.wantsPriorityOverSystemBehavior = false
            return command
        }
        return (super.keyCommands ?? []) + registered
    }

    private func actionID(_ sender: Any?) -> String? {
        guard let command = sender as? UIKeyCommand, let input = command.input, let context = shortcutContext,
              command.modifierFlags.subtracting([.command, .shift]).isEmpty else { return nil }
        let chord = WorkspaceShortcutChord(input, command: command.modifierFlags.contains(.command),
                                           shift: command.modifierFlags.contains(.shift))
        return WorkspaceShortcut.resolve(chord, in: context)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(runShortcut(_:)) {
            if let sender { return actionID(sender) != nil }
            return shortcutContext.map { !WorkspaceShortcut.available(in: $0).isEmpty } ?? false
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func runShortcut(_ command: UIKeyCommand) {
        guard let id = actionID(command) else { return }
        registration?.run(id)
    }
}
#endif
