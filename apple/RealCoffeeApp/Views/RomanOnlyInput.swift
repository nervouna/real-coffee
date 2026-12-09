import AppKit
import SwiftUI

@MainActor
final class RomanOnlyInputController {
    private static let controllers = NSMapTable<NSWindow, RomanOnlyInputController>.weakToStrongObjects()

    private weak var window: NSWindow?
    private weak var restrictedEditor: NSTextView?
    private var previousSource: String?
    private var isSuspended = false
    private var observation: NSKeyValueObservation?
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    @discardableResult
    static func install(on window: NSWindow) -> RomanOnlyInputController {
        if let existing = controllers.object(forKey: window) {
            existing.refresh()
            return existing
        }
        let controller = RomanOnlyInputController(window: window)
        controllers.setObject(controller, forKey: window)
        controller.refresh()
        return controller
    }

    private init(window: NSWindow) {
        self.window = window
        observation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSuspended = true
                    self?.release()
                }
            }
        )
        notificationTokens.append(
            center.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main) { [weak self] note in
                let editorWindow = (note.object as? NSView)?.window
                MainActor.assumeIsolated {
                    guard let self, editorWindow === self.window else {
                        return
                    }
                    self.refresh()
                }
            }
        )
        notificationTokens.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSuspended = false
                    self?.refresh()
                }
            }
        )
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refresh() {
        let target = Self.secureFieldEditor(in: window?.firstResponder)
        if let restrictedEditor, restrictedEditor !== target {
            release()
        }
        if let target, restrictedEditor == nil, !isSuspended {
            restrict(target)
        }
    }

    private static func secureFieldEditor(in responder: NSResponder?) -> NSTextView? {
        guard let editor = responder as? NSTextView, editor.isFieldEditor, editor.delegate is NSSecureTextField else {
            return nil
        }
        return editor
    }

    private func restrict(_ editor: NSTextView) {
        guard let context = editor.inputContext else {
            return
        }
        previousSource = context.selectedKeyboardInputSource
        context.allowedInputSourceLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        restrictedEditor = editor
    }

    private func release() {
        guard let editor = restrictedEditor else {
            return
        }
        restrictedEditor = nil
        let previous = previousSource
        previousSource = nil
        guard let context = editor.inputContext else {
            return
        }
        context.allowedInputSourceLocales = nil
        if let previous, context.selectedKeyboardInputSource != previous {
            context.selectedKeyboardInputSource = previous
        }
    }
}

private final class RomanOnlyInputProbeView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            return
        }
        MainActor.assumeIsolated {
            RomanOnlyInputController.install(on: window)
        }
    }
}

private struct RomanOnlyInputProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        RomanOnlyInputProbeView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension View {
    func romanOnlyInput() -> some View {
        background(RomanOnlyInputProbe())
    }
}
