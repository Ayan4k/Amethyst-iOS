//
//  KeyboardInput.swift
//  Amethyst
//
//  Swift conversion of input/KeyboardInput.h/.m. Same class name,
//  selectors, constants and behaviour; no redesign.
//
//  The bridging header must expose utils.h, glfw_keycodes.h and
//  sdl3_hook.h. It must NOT import input/KeyboardInput.h (this file
//  now defines the class).
//
//  The original exported the C array
//  `int keycodeTable[UIKeyboardHIDUsageKeyboardRightGUI+1]`; nothing
//  outside the .m referenced that symbol, and a Swift array does not
//  have C array layout, so the table is file-private here and the
//  symbol is dropped. A keyCode past the end of the table read out
//  of bounds in the original; here it is treated as unhandled (0).
//

import Foundation
import UIKit

// UIKeyboardHIDUsageKeyboardRightGUI (0xE7) + 1 entries.
private var keycodeTable = [Int32](repeating: 0,
                                   count: UIKeyboardHIDUsage.keyboardRightGUI.rawValue + 1)

@objc(KeyboardInput)
class KeyboardInput: NSObject {

    @objc class func initKeycodeTable() {
        for i in UIKeyboardHIDUsage.keyboardA.rawValue...UIKeyboardHIDUsage.keyboardZ.rawValue {
            keycodeTable[i] = Int32(i - UIKeyboardHIDUsage.keyboardA.rawValue) + GLFW_KEY_A
        }

        // 0-9 keys
        keycodeTable[UIKeyboardHIDUsage.keyboard0.rawValue] = GLFW_KEY_0
        for i in UIKeyboardHIDUsage.keyboard1.rawValue...UIKeyboardHIDUsage.keyboard9.rawValue {
            keycodeTable[i] = Int32(i - UIKeyboardHIDUsage.keyboard1.rawValue) + GLFW_KEY_1
        }

        // Arrow keys
        keycodeTable[UIKeyboardHIDUsage.keyboardUpArrow.rawValue] = GLFW_KEY_DPAD_UP
        keycodeTable[UIKeyboardHIDUsage.keyboardDownArrow.rawValue] = GLFW_KEY_DPAD_DOWN
        keycodeTable[UIKeyboardHIDUsage.keyboardLeftArrow.rawValue] = GLFW_KEY_DPAD_LEFT
        keycodeTable[UIKeyboardHIDUsage.keyboardRightArrow.rawValue] = GLFW_KEY_DPAD_RIGHT

        keycodeTable[UIKeyboardHIDUsage.keyboardComma.rawValue] = GLFW_KEY_COMMA
        keycodeTable[UIKeyboardHIDUsage.keyboardPeriod.rawValue] = GLFW_KEY_PERIOD

        // Alt keys
        keycodeTable[UIKeyboardHIDUsage.keyboardLeftAlt.rawValue] = GLFW_KEY_LEFT_ALT
        keycodeTable[UIKeyboardHIDUsage.keyboardRightAlt.rawValue] = GLFW_KEY_RIGHT_ALT

        // Control keys
        keycodeTable[UIKeyboardHIDUsage.keyboardLeftControl.rawValue] = GLFW_KEY_LEFT_CONTROL
        keycodeTable[UIKeyboardHIDUsage.keyboardRightControl.rawValue] = GLFW_KEY_RIGHT_CONTROL

        // Shift keys
        keycodeTable[UIKeyboardHIDUsage.keyboardLeftShift.rawValue] = GLFW_KEY_LEFT_SHIFT
        keycodeTable[UIKeyboardHIDUsage.keyboardRightShift.rawValue] = GLFW_KEY_RIGHT_SHIFT

        // Bracket keys
        keycodeTable[UIKeyboardHIDUsage.keyboardOpenBracket.rawValue] = GLFW_KEY_LEFT_BRACKET
        keycodeTable[UIKeyboardHIDUsage.keyboardCloseBracket.rawValue] = GLFW_KEY_RIGHT_BRACKET

        // Slash keys
        keycodeTable[UIKeyboardHIDUsage.keyboardSlash.rawValue] = GLFW_KEY_SLASH
        keycodeTable[UIKeyboardHIDUsage.keyboardBackslash.rawValue] = GLFW_KEY_BACKSLASH

        // Page keys
        keycodeTable[UIKeyboardHIDUsage.keyboardPageUp.rawValue] = GLFW_KEY_PAGE_UP
        keycodeTable[UIKeyboardHIDUsage.keyboardPageDown.rawValue] = GLFW_KEY_PAGE_DOWN

        // Some other keys
        keycodeTable[UIKeyboardHIDUsage.keyboardHome.rawValue] = GLFW_KEY_HOME
        keycodeTable[UIKeyboardHIDUsage.keyboardEscape.rawValue] = GLFW_KEY_ESCAPE
        keycodeTable[UIKeyboardHIDUsage.keyboardTab.rawValue] = GLFW_KEY_TAB
        keycodeTable[UIKeyboardHIDUsage.keyboardReturnOrEnter.rawValue] = GLFW_KEY_ENTER
        keycodeTable[UIKeyboardHIDUsage.keyboardSpacebar.rawValue] = GLFW_KEY_SPACE
        keycodeTable[UIKeyboardHIDUsage.keyboardDeleteOrBackspace.rawValue] = GLFW_KEY_BACKSPACE
        keycodeTable[UIKeyboardHIDUsage.keyboardDeleteForward.rawValue] = GLFW_KEY_DELETE
        keycodeTable[UIKeyboardHIDUsage.keyboardGraveAccentAndTilde.rawValue] = GLFW_KEY_GRAVE_ACCENT

        keycodeTable[UIKeyboardHIDUsage.keyboardHyphen.rawValue] = GLFW_KEY_MINUS
        keycodeTable[UIKeyboardHIDUsage.keyboardEqualSign.rawValue] = GLFW_KEY_EQUAL
        keycodeTable[UIKeyboardHIDUsage.keyboardSemicolon.rawValue] = GLFW_KEY_SEMICOLON

        // Lock keys
        keycodeTable[UIKeyboardHIDUsage.keyboardCapsLock.rawValue] = GLFW_KEY_CAPS_LOCK
        keycodeTable[UIKeyboardHIDUsage.keypadNumLock.rawValue] = GLFW_KEY_NUM_LOCK
        keycodeTable[UIKeyboardHIDUsage.keyboardScrollLock.rawValue] = GLFW_KEY_SCROLL_LOCK

        // Numpad keys
        keycodeTable[UIKeyboardHIDUsage.keypadSlash.rawValue] = GLFW_KEY_NUMPAD_DIVIDE
        keycodeTable[UIKeyboardHIDUsage.keypadAsterisk.rawValue] = GLFW_KEY_NUMPAD_MULTIPLY
        keycodeTable[UIKeyboardHIDUsage.keypadHyphen.rawValue] = GLFW_KEY_NUMPAD_SUBTRACT
        keycodeTable[UIKeyboardHIDUsage.keypadPlus.rawValue] = GLFW_KEY_NUMPAD_ADD
        keycodeTable[UIKeyboardHIDUsage.keypadEnter.rawValue] = GLFW_KEY_NUMPAD_ENTER
        keycodeTable[UIKeyboardHIDUsage.keypadEqualSign.rawValue] = GLFW_KEY_NUMPAD_EQUAL
        keycodeTable[UIKeyboardHIDUsage.keypad0.rawValue] = GLFW_KEY_NUMPAD_0
        for i in UIKeyboardHIDUsage.keypad1.rawValue...UIKeyboardHIDUsage.keypad9.rawValue {
            keycodeTable[i] = Int32(i - UIKeyboardHIDUsage.keypad1.rawValue) + GLFW_KEY_NUMPAD_1
        }

        // Function keys
        for i in UIKeyboardHIDUsage.keyboardF1.rawValue...UIKeyboardHIDUsage.keyboardF12.rawValue {
            keycodeTable[i] = Int32(i - UIKeyboardHIDUsage.keyboardF1.rawValue) + GLFW_KEY_F1
        }
    }

    @objc(sendKeyEvent:down:)
    class func sendKeyEvent(_ key: UIKey, down isDown: Bool) -> Bool {
        return sendKeyEvent(key, down: isDown, textFieldActive: false)
    }

    @objc(sendKeyEvent:down:textFieldActive:)
    class func sendKeyEvent(_ key: UIKey, down isDown: Bool, textFieldActive: Bool) -> Bool {
        var modifiers: Int32 = 0

        // convert UIKey's modifiers to GLFW
        if key.modifierFlags.contains(.alphaShift) {
            modifiers |= GLFW_MOD_CAPS_LOCK
        }
        if key.modifierFlags.contains(.shift) {
            modifiers |= GLFW_MOD_SHIFT
        }
        if key.modifierFlags.contains(.alternate) {
            modifiers |= GLFW_MOD_ALT
        }
        if key.modifierFlags.contains(.control) {
            modifiers |= GLFW_MOD_CONTROL
        }

        // UIKey.modifierFlags on a modifier key's own release can still carry
        // that modifier, so the game was told Shift is held after it was let
        // go (stuck shift-click / sneak until the next key event). Make the
        // modifier key itself authoritative for its own bit.
        let keyCodeIndex = key.keyCode.rawValue
        let keycode: Int32 = (keyCodeIndex >= 0 && keyCodeIndex < keycodeTable.count)
            ? keycodeTable[keyCodeIndex] : 0
        if keycode == GLFW_KEY_LEFT_SHIFT || keycode == GLFW_KEY_RIGHT_SHIFT {
            modifiers = isDown ? (modifiers | GLFW_MOD_SHIFT) : (modifiers & ~GLFW_MOD_SHIFT)
        } else if keycode == GLFW_KEY_LEFT_CONTROL || keycode == GLFW_KEY_RIGHT_CONTROL {
            modifiers = isDown ? (modifiers | GLFW_MOD_CONTROL) : (modifiers & ~GLFW_MOD_CONTROL)
        } else if keycode == GLFW_KEY_LEFT_ALT || keycode == GLFW_KEY_RIGHT_ALT {
            modifiers = isDown ? (modifiers | GLFW_MOD_ALT) : (modifiers & ~GLFW_MOD_ALT)
        }

        // send the keycode
        if textFieldActive && (keycode == GLFW_KEY_BACKSPACE || keycode == GLFW_KEY_ENTER) {
            return true
        }
        if keycode != 0 {
            CallbackBridge_nativeSendKey(keycode, 0 /* scancode */, isDown ? 1 : 0, modifiers)
        } else {
            NSLog("KeyboardInput: Unhandled key %lu", UInt(keyCodeIndex))
        }

        // key.characters.length < 11: skip sending characters if the string starts with UIKeyInput
        // (NSString length / characterAtIndex are UTF-16 units.)
        let characters = Array(key.characters.utf16)
        if isDown && !textFieldActive && characters.count < 11 {
            for keychar in characters {
                if AmethystSDL3InputActive() {
                    if keychar >= 0x20 && keychar != 0x7F {
                        _ = CallbackBridge_nativeSendChar(keychar)
                    }
                    continue
                }
                _ = CallbackBridge_nativeSendCharMods(keychar, modifiers)
                _ = CallbackBridge_nativeSendChar(keychar)
            }
        }

        return keycode != 0 || isDown
    }
}
