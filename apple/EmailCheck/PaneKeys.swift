#if os(macOS)
    import SwiftUI

    /// Moves focus between the list and the reader, and scrolls the reader, with the keyboard.
    /// The macOS list and web view use arrow keys before SwiftUI key handlers can get them.
    /// Put this view in the background of the reader's scroll content.
    struct PaneKeys: NSViewRepresentable {
        var focusedPane: FocusState<MailPane?>.Binding
        let nav: MailNavigation

        func makeNSView(context: Context) -> KeyView { KeyView() }
        func updateNSView(_ view: KeyView, context: Context) {
            view.focusedPane = focusedPane
            view.nav = nav
        }

        final class KeyView: NSView {
            var focusedPane: FocusState<MailPane?>.Binding?
            var nav: MailNavigation?
            private var monitor: Any?

            // SwiftUI loses focus when a focus binding moves it to a different split view column.
            // To focus the reader, make this view the first responder.
            override var acceptsFirstResponder: Bool { true }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard window != nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
                    return handled ? nil : event
                }
                // Wait until SwiftUI adds the reader to the window and removes the old one.
                Task { [weak self] in
                    guard let self, let nav, nav.keepReaderFocus else { return }
                    nav.keepReaderFocus = false
                    if focusedPane?.wrappedValue == nil { window?.makeFirstResponder(self) }
                }
            }

            private func handle(_ event: NSEvent) -> Bool {
                guard nav?.searchFocused != true, let window, event.window === window,
                    window.attachedSheet == nil,
                    event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                    let key = event.specialKey, let focusedPane
                else { return false }

                if focusedPane.wrappedValue == .list {
                    guard key == .rightArrow else { return false }
                    return window.makeFirstResponder(self)
                }
                // A click in HTML mail gives focus to the web view, not to the SwiftUI pane.
                guard let scrollView = enclosingScrollView,
                    focusedPane.wrappedValue == .detail
                        || (window.firstResponder as? NSView)?.isDescendant(of: scrollView) == true
                else { return false }

                let page = scrollView.contentView.bounds.height - scrollView.contentInsets.top
                switch key {
                case .leftArrow: focusedPane.wrappedValue = .list
                case .upArrow: scroll(scrollView, by: -40)
                case .downArrow: scroll(scrollView, by: 40)
                case .pageUp: scroll(scrollView, by: -page * 0.9)
                case .pageDown: scroll(scrollView, by: page * 0.9)
                case .home: scroll(scrollView, by: -.greatestFiniteMagnitude)
                case .end: scroll(scrollView, by: .greatestFiniteMagnitude)
                default: return false
                }
                return true
            }

            private func scroll(_ scrollView: NSScrollView, by distance: CGFloat) {
                let clip = scrollView.contentView
                let insets = scrollView.contentInsets
                let top = -insets.top
                let height = scrollView.documentView?.frame.height ?? 0
                let bottom = max(top, height + insets.bottom - clip.bounds.height)
                let y = min(max(clip.bounds.minY + distance, top), bottom)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
                scrollView.reflectScrolledClipView(clip)
            }
        }
    }
#endif
