#import "TrackedTextField.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#include "glfw_keycodes.h"

extern bool isUseStackQueueCall;

// There are private functions that we are unable to find public replacements
// (Both are found by placing breakpoints)
@interface UITextField(private)
- (NSRange)insertFilteredText:(NSString *)text;
- (id) replaceRangeWithTextWithoutClosingTyping:(UITextRange *)range replacementText:(NSString *)text;
@end

@interface TrackedTextField()
@property(nonatomic) NSLayoutConstraint *keyboardBottom;
@property(nonatomic) NSLayoutConstraint *parkedBottom;
@property(nonatomic) int lastTextPos;
@property(nonatomic) CGFloat lastPointX;
@end

@implementation TrackedTextField

- (void)installAboveKeyboardInView:(UIView *)view {
    // Present the actual responder so UIKit draws the caret, selection and IME
    // composition. Never duplicate edits or resize the game surface.
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.textColor = UIColor.labelColor;
    self.font = [UIFont systemFontOfSize:18];
    self.textAlignment = NSTextAlignmentNatural;
    self.borderStyle = UITextBorderStyleRoundedRect;
    [view addSubview:self];
    UILayoutGuide *safe = view.safeAreaLayoutGuide;
    self.parkedBottom = [self.bottomAnchor constraintEqualToAnchor:view.topAnchor constant:-4];
    if (@available(iOS 15.0, *)) {
        view.keyboardLayoutGuide.followsUndockedKeyboard = YES;
        self.keyboardBottom = [self.bottomAnchor constraintEqualToAnchor:view.keyboardLayoutGuide.topAnchor constant:-6];
    } else {
        self.keyboardBottom = [self.bottomAnchor constraintEqualToAnchor:view.bottomAnchor];
    }
    self.keyboardBottom.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *top = [self.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:4];
    top.priority = UILayoutPriorityDefaultHigh + 1;
    [NSLayoutConstraint activateConstraints:@[
        [self.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:10],
        [self.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-10],
        [self.heightAnchor constraintEqualToConstant:40],
        self.parkedBottom, top
    ]];
    [self addTarget:self action:@selector(parkGameField) forControlEvents:UIControlEventEditingDidEnd];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(gameKeyboardChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(gameKeyboardChanged:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)parkGameField {
    self.keyboardBottom.active = NO;
    self.parkedBottom.active = YES;
}

- (void)gameKeyboardChanged:(NSNotification *)note {
    UIView *view = self.superview;
    if (!self.isFirstResponder || !view.window) return;
    UIScreen *screen = view.window.screen;
    if ([note.object isKindOfClass:UIScreen.class] && note.object != screen) return;
    CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect local = [view convertRect:end fromCoordinateSpace:screen.coordinateSpace];
    CGRect overlap = CGRectIntersection(view.bounds, local);
    if ([note.name isEqual:UIKeyboardWillHideNotification] || CGRectIsEmpty(overlap)) {
        [self parkGameField];
        return;
    }
    if (@available(iOS 15.0, *)) {
        // The keyboard layout guide tracks rotation and candidate bar changes.
    } else {
        self.keyboardBottom.constant = CGRectGetMinY(overlap) - CGRectGetMaxY(view.bounds) - 6;
    }
    self.parkedBottom.active = NO;
    self.keyboardBottom.active = YES;
    [view bringSubviewToFront:self];
}

- (void)sendMultiBackspaces:(int)times {
    for (int i = 0; i < times; i++) {
        self.sendKey(GLFW_KEY_BACKSPACE, 0, 1, 0);
        self.sendKey(GLFW_KEY_BACKSPACE, 0, 0, 0);
    }
}

// workaround pasted text not being caught
- (void)paste:(id)sender {
    [super paste:sender];
    [self sendText:UIPasteboard.generalPasteboard.string];
}

- (void)sendText:(NSString *)text {
    for (int i = 0; i < text.length; i++) {
        // Directly convert unichar to jchar since both are in UTF-16 encoding.
        unichar theChar = [text characterAtIndex:i];
        if (isUseStackQueueCall && self.sendCharMods != nil) {
            self.sendCharMods(theChar, 0);
        } else {
            self.sendChar(theChar);
        }
    }
}

- (void)beginFloatingCursorAtPoint:(CGPoint)point {
    [super beginFloatingCursorAtPoint:point];
    self.lastPointX = point.x;
}

// Handle cursor movement in the empty space
- (void)updateFloatingCursorAtPoint:(CGPoint)point {
    [super updateFloatingCursorAtPoint:point];

    if (self.lastPointX == 0 || (self.lastTextPos > 0 && self.lastTextPos < self.text.length)) {
        // This is handled in -[TrackedTextField closestPositionToPoint:]
        return;
    }

    CGFloat diff = point.x - self.lastPointX;
    if (ABS(diff) < 8) {
        return;
    }
    self.lastPointX = point.x;

    int key = (diff > 0) ? GLFW_KEY_DPAD_RIGHT : GLFW_KEY_DPAD_LEFT;
    self.sendKey(key, 0, 1, 0);
    self.sendKey(key, 0, 0, 0);
}

- (void)endFloatingCursor {
    [super endFloatingCursor];
    self.lastPointX = 0;
}

- (UITextPosition *)closestPositionToPoint:(CGPoint)point {
    // Handle cursor movement between characters
    UITextPosition *position = [super closestPositionToPoint:point];
    int start = [self offsetFromPosition:self.beginningOfDocument toPosition:position];
    if (start - self.lastTextPos != 0) {
        int key = (start - self.lastTextPos > 0) ? GLFW_KEY_DPAD_RIGHT : GLFW_KEY_DPAD_LEFT;
        self.sendKey(key, 0, 1, 0);
        self.sendKey(key, 0, 0, 0);
    }
    self.lastTextPos = start;
    return position;
}

- (void)deleteBackward {
    if (self.text.length > 1) {
        // Keep the first character (a space)
        [super deleteBackward];
    } else {
        self.text = @" ";
    }
    self.lastTextPos = [super offsetFromPosition:self.beginningOfDocument toPosition:self.selectedTextRange.start];

    [self sendMultiBackspaces:1];
}

- (BOOL)hasText {
    self.lastTextPos = MAX(self.lastTextPos, 1);
    return YES;
}

// Old name: insertText
- (NSRange)insertFilteredText:(NSString *)text {
    int cursorPos = [super offsetFromPosition:self.beginningOfDocument toPosition:self.selectedTextRange.start];

    int off = self.lastTextPos - cursorPos;
    if (off > 0) {
        // Handle text markup by first deleting N amount of characters equal to the replaced text
        [self sendMultiBackspaces:off];
    }
    // What else is done by past-autocomplete (insert a space after autocompletion)
    // See -[TrackedTextField replaceRangeWithTextWithoutClosingTyping:replacementText:]

    self.lastTextPos = cursorPos + text.length;

    [self sendText:text];

    NSRange range = [super insertFilteredText:text];
    return range;
}

- (id)replaceRangeWithTextWithoutClosingTyping:(UITextRange *)range replacementText:(NSString *)text
{
    int oldLength = [super offsetFromPosition:range.start toPosition:range.end];

    // Delete the range of needs for autocompletion
    [self sendMultiBackspaces:oldLength];

    // Insert the autocompleted text
    [self sendText:text];
    self.lastTextPos += text.length - oldLength;

    return [super replaceRangeWithTextWithoutClosingTyping:range replacementText:text];
}

- (void)setAttributedMarkedText:(NSAttributedString *)markedText selectedRange:(NSRange)selectedRange {
    // Delete the marked range
    NSInteger markedLength = [self offsetFromPosition:self.markedTextRange.start toPosition:self.markedTextRange.end];
    [self sendMultiBackspaces:markedLength];

    [super setAttributedMarkedText:markedText selectedRange:selectedRange];

    // Insert the new text
    [self sendText:markedText.string];
}

- (void)setText:(NSString *)text {
    [super setText:text];
    self.lastTextPos = text.length;
}

@end
