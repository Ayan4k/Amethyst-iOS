import UIKit

// Converted from TrackedTextField.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers
// (environ.h for isUseStackQueueCall).
//
// jchar is uint16_t (jni.h), so the character callbacks take UInt16.
// GLFW_KEY_* are macros in glfw_keycodes.h and do not reach Swift; the
// values below are copied from that header.

// glfw_keycodes.h
private let amGLFW_KEY_BACKSPACE: Int32 = 259
private let amGLFW_KEY_DPAD_RIGHT: Int32 = 262
private let amGLFW_KEY_DPAD_LEFT: Int32 = 263

@objc(TrackedTextField)
class TrackedTextField: UITextField {

    // Opt in for game input only. The Java GUI uses its own presentation.
    @objc(installAboveKeyboardInView:)
    func installAboveKeyboard(in view: UIView) {
        // Present the actual responder so UIKit draws the caret, selection and IME
        // composition. Never duplicate edits or resize the game surface.
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .secondarySystemBackground
        textColor = .label
        font = UIFont.systemFont(ofSize: 18)
        textAlignment = .natural
        borderStyle = .roundedRect
        view.addSubview(self)
        let safe = view.safeAreaLayoutGuide
        parkedBottom = bottomAnchor.constraint(equalTo: view.topAnchor, constant: -4)
        if #available(iOS 15.0, *) {
            view.keyboardLayoutGuide.followsUndockedKeyboard = true
            keyboardBottom = bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -6)
        } else {
            keyboardBottom = bottomAnchor.constraint(equalTo: view.bottomAnchor)
        }
        keyboardBottom.priority = .defaultHigh
        let top = topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 4)
        top.priority = UILayoutPriority(rawValue: UILayoutPriority.defaultHigh.rawValue + 1)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 10),
            trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            heightAnchor.constraint(equalToConstant: 40),
            parkedBottom, top
        ])
        addTarget(self, action: #selector(parkGameField), for: .editingDidEnd)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(gameKeyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(gameKeyboardChanged(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    @objc var sendChar: ((UInt16) -> Void)?
    @objc var sendCharMods: ((UInt16, Int32) -> Void)?
    @objc var sendKey: ((Int32, Int32, Int32, Int32) -> Void)?
    // Whole-string insert (paste / autocomplete): one text event instead of a
    // char-by-char burst the game cannot drain before buffers get recycled.
    @objc var sendWholeText: ((String) -> Void)?

    private var keyboardBottom: NSLayoutConstraint!
    private var parkedBottom: NSLayoutConstraint!
    private var lastTextPos: Int = 0
    private var lastPointX: CGFloat = 0

    // NSString (UTF-16) length, as in the original; nil text has length 0.
    private var textLength: Int {
        return (text as NSString?)?.length ?? 0
    }

    @objc private func parkGameField() {
        keyboardBottom.isActive = false
        parkedBottom.isActive = true
    }

    @objc private func gameKeyboardChanged(_ note: Notification) {
        guard let view = superview else { return }
        if !isFirstResponder || view.window == nil { return }
        let screen = view.window!.screen
        if let object = note.object as? UIScreen, object != screen { return }
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        let local = view.convert(end, from: screen.coordinateSpace)
        let overlap = view.bounds.intersection(local)
        if note.name == UIResponder.keyboardWillHideNotification || overlap.isEmpty {
            parkGameField()
            return
        }
        if #available(iOS 15.0, *) {
            // The keyboard layout guide tracks rotation and candidate bar changes.
        } else {
            keyboardBottom.constant = overlap.minY - view.bounds.maxY - 6
        }
        parkedBottom.isActive = false
        keyboardBottom.isActive = true
        view.bringSubviewToFront(self)
    }

    private func sendMultiBackspaces(_ times: Int) {
        for _ in 0..<times {
            // The original calls the block unguarded.
            sendKey!(amGLFW_KEY_BACKSPACE, 0, 1, 0)
            sendKey!(amGLFW_KEY_BACKSPACE, 0, 0, 0)
        }
    }

    // Copy/paste (reported broken in chat): the field holds a sentinel space
    // at index 0 that the game never sees, so selection actions must skip it,
    // and cut/paste-over-selection must tell the game what disappeared or the
    // two texts drift apart. Pasted newlines become spaces (chat is one line)
    // and a huge paste is capped so it cannot freeze the game char by char.
    private func gameSelectionRange() -> NSRange {
        guard let sel = selectedTextRange else {
            return NSRange(location: textLength, length: 0)
        }
        var start = offset(from: beginningOfDocument, to: sel.start)
        var end = offset(from: beginningOfDocument, to: sel.end)
        start = max(start, 1)
        end = max(end, start)
        return NSRange(location: start, length: end - start)
    }

    override func copy(_ sender: Any?) {
        let range = gameSelectionRange()
        if range.length == 0 { return }
        UIPasteboard.general.string = (text! as NSString).substring(with: range)
    }

    override func cut(_ sender: Any?) {
        let range = gameSelectionRange()
        if range.length == 0 { return }
        copy(sender)
        sendMultiBackspaces(range.length)
        text = (text! as NSString).replacingCharacters(in: range, with: "")
        let pos = position(from: beginningOfDocument, offset: range.location)!
        selectedTextRange = textRange(from: pos, to: pos)
        lastTextPos = range.location
    }

    override func selectAll(_ sender: Any?) {
        let start = position(from: beginningOfDocument, offset: min(1, textLength))!
        selectedTextRange = textRange(from: start, to: endOfDocument)
        lastTextPos = textLength
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasStrings
        }
        if action == #selector(copy(_:)) || action == #selector(cut(_:)) {
            return gameSelectionRange().length > 0
        }
        return super.canPerformAction(action, withSender: sender)
    }

    // workaround pasted text not being caught
    override func paste(_ sender: Any?) {
        guard let raw = UIPasteboard.general.string, !raw.isEmpty else { return }
        var text = raw.components(separatedBy: .newlines).joined(separator: " ")
        // Command blocks accept 32500 chars; the paste now travels as one text
        // event, so a long command no longer needs the old 512 cap. Keep a sane
        // ceiling so a runaway clipboard cannot wedge the field, and never split
        // a surrogate pair at the cut.
        if (text as NSString).length > 32768 {
            text = (text as NSString).substring(to: 32768)
            let last = (text as NSString).character(at: (text as NSString).length - 1)
            if last >= 0xD800 && last <= 0xDBFF {
                text = (text as NSString).substring(to: (text as NSString).length - 1)
            }
        }
        let range = gameSelectionRange()
        if range.length > 0 { sendMultiBackspaces(range.length) }
        // Insert through the field so what the player sees matches the game,
        // then forward once: super paste: does not reach insertFilteredText:.
        self.text = (self.text! as NSString).replacingCharacters(in: range, with: text)
        let pos = position(from: beginningOfDocument,
                           offset: range.location + (text as NSString).length)!
        selectedTextRange = textRange(from: pos, to: pos)
        lastTextPos = range.location + (text as NSString).length
        sendText(text)
    }

    private func sendText(_ text: String) {
        // Multi-char inserts (paste, autocomplete, marked text) go as ONE text
        // event. Sending them char by char queued hundreds of SDL text events
        // whose UTF-8 buffers live in a small ring in SDL3Bridge; the ring
        // wrapped and freed buffers the game had not read yet, so a long paste
        // arrived as its tail repeated and garbled. Single chars keep the old
        // per-char path so normal typing is unchanged.
        if (text as NSString).length > 1 && sendWholeText != nil {
            sendWholeText!(text)
            return
        }
        let nsText = text as NSString
        for i in 0..<nsText.length {
            // Directly convert unichar to jchar since both are in UTF-16 encoding.
            let theChar = nsText.character(at: i)
            if isUseStackQueueCall && sendCharMods != nil {
                sendCharMods!(theChar, 0)
            } else {
                // The original calls the block unguarded.
                sendChar!(theChar)
            }
        }
    }

    override func beginFloatingCursor(at point: CGPoint) {
        super.beginFloatingCursor(at: point)
        lastPointX = point.x
    }

    // Handle cursor movement in the empty space
    override func updateFloatingCursor(at point: CGPoint) {
        super.updateFloatingCursor(at: point)

        if lastPointX == 0 || (lastTextPos > 0 && lastTextPos < textLength) {
            // This is handled in -[TrackedTextField closestPositionToPoint:]
            return
        }

        let diff = point.x - lastPointX
        if abs(diff) < 8 {
            return
        }
        lastPointX = point.x

        let key: Int32 = (diff > 0) ? amGLFW_KEY_DPAD_RIGHT : amGLFW_KEY_DPAD_LEFT
        sendKey!(key, 0, 1, 0)
        sendKey!(key, 0, 0, 0)
    }

    override func endFloatingCursor() {
        super.endFloatingCursor()
        lastPointX = 0
    }

    override func closestPosition(to point: CGPoint) -> UITextPosition? {
        // Handle cursor movement between characters
        guard let position = super.closestPosition(to: point) else {
            return nil
        }
        let start = offset(from: beginningOfDocument, to: position)
        if start - lastTextPos != 0 {
            let key: Int32 = (start - lastTextPos > 0) ? amGLFW_KEY_DPAD_RIGHT : amGLFW_KEY_DPAD_LEFT
            sendKey!(key, 0, 1, 0)
            sendKey!(key, 0, 0, 0)
        }
        lastTextPos = start
        return position
    }

    override func deleteBackward() {
        if textLength > 1 {
            // Keep the first character (a space)
            super.deleteBackward()
        } else {
            text = " "
        }
        if let selectedTextRange = selectedTextRange {
            lastTextPos = super.offset(from: beginningOfDocument, to: selectedTextRange.start)
        }

        sendMultiBackspaces(1)
    }

    override var hasText: Bool {
        lastTextPos = max(lastTextPos, 1)
        return true
    }

    // There are private functions that we are unable to find public replacements
    // (Both are found by placing breakpoints)
    // They are reached through the superclass IMP so the exact private
    // selectors are used without recursing into this class.

    // Old name: insertText
    @objc(insertFilteredText:)
    func insertFilteredText(_ text: String) -> NSRange {
        let cursorPos = selectedTextRange.map { super.offset(from: beginningOfDocument, to: $0.start) } ?? 0

        let off = lastTextPos - cursorPos
        if off > 0 {
            // Handle text markup by first deleting N amount of characters equal to the replaced text
            sendMultiBackspaces(off)
        }
        // What else is done by past-autocomplete (insert a space after autocompletion)
        // See -[TrackedTextField replaceRangeWithTextWithoutClosingTyping:replacementText:]

        lastTextPos = cursorPos + (text as NSString).length

        sendText(text)

        typealias SuperIMP = @convention(c) (AnyObject, Selector, NSString) -> NSRange
        let selector = Selector(("insertFilteredText:"))
        let imp = class_getMethodImplementation(UITextField.self, selector)!
        let superImpl = unsafeBitCast(imp, to: SuperIMP.self)
        let range = superImpl(self, selector, text as NSString)
        return range
    }

    @objc(replaceRangeWithTextWithoutClosingTyping:replacementText:)
    func replaceRangeWithTextWithoutClosingTyping(_ range: UITextRange, replacementText text: String) -> Any? {
        let oldLength = super.offset(from: range.start, to: range.end)

        // Delete the range of needs for autocompletion
        sendMultiBackspaces(oldLength)

        // Insert the autocompleted text
        sendText(text)
        lastTextPos += (text as NSString).length - oldLength

        typealias SuperIMP = @convention(c) (AnyObject, Selector, UITextRange, NSString) -> AnyObject?
        let selector = Selector(("replaceRangeWithTextWithoutClosingTyping:replacementText:"))
        let imp = class_getMethodImplementation(UITextField.self, selector)!
        let superImpl = unsafeBitCast(imp, to: SuperIMP.self)
        return superImpl(self, selector, range, text as NSString)
    }

    override func setAttributedMarkedText(_ markedText: NSAttributedString?, selectedRange: NSRange) {
        // Delete the marked range
        var markedLength = 0
        if let markedTextRange = markedTextRange {
            markedLength = offset(from: markedTextRange.start, to: markedTextRange.end)
        }
        sendMultiBackspaces(markedLength)

        super.setAttributedMarkedText(markedText, selectedRange: selectedRange)

        // Insert the new text
        sendText(markedText?.string ?? "")
    }

    override var text: String? {
        get {
            return super.text
        }
        set {
            super.text = newValue
            lastTextPos = (newValue as NSString?)?.length ?? 0
        }
    }
}
