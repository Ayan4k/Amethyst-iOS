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

// Copy/paste (reported broken in chat): the field holds a sentinel space
// at index 0 that the game never sees, so selection actions must skip it,
// and cut/paste-over-selection must tell the game what disappeared or the
// two texts drift apart. Pasted newlines become spaces (chat is one line)
// and a huge paste is capped so it cannot freeze the game char by char.
- (NSRange)gameSelectionRange {
    UITextRange *sel = self.selectedTextRange;
    if (!sel) return NSMakeRange(self.text.length, 0);
    NSInteger start = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start];
    NSInteger end = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.end];
    start = MAX(start, 1);
    end = MAX(end, start);
    return NSMakeRange(start, end - start);
}

- (void)copy:(id)sender {
    NSRange range = [self gameSelectionRange];
    if (range.length == 0) return;
    UIPasteboard.generalPasteboard.string = [self.text substringWithRange:range];
}

- (void)cut:(id)sender {
    NSRange range = [self gameSelectionRange];
    if (range.length == 0) return;
    [self copy:sender];
    [self sendMultiBackspaces:(int)range.length];
    self.text = [self.text stringByReplacingCharactersInRange:range withString:@""];
    UITextPosition *pos = [self positionFromPosition:self.beginningOfDocument offset:range.location];
    self.selectedTextRange = [self textRangeFromPosition:pos toPosition:pos];
    self.lastTextPos = range.location;
}

- (void)selectAll:(id)sender {
    UITextPosition *start = [self positionFromPosition:self.beginningOfDocument offset:MIN(1, (NSInteger)self.text.length)];
    self.selectedTextRange = [self textRangeFromPosition:start toPosition:self.endOfDocument];
    self.lastTextPos = self.text.length;
}

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(paste:))
        return UIPasteboard.generalPasteboard.hasStrings;
    if (action == @selector(copy:) || action == @selector(cut:))
        return [self gameSelectionRange].length > 0;
    return [super canPerformAction:action withSender:sender];
}

// workaround pasted text not being caught
- (void)paste:(id)sender {
    NSString *raw = UIPasteboard.generalPasteboard.string;
    if (raw.length == 0) return;
    NSString *text = [[raw componentsSeparatedByCharactersInSet:
        NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    // Command blocks accept 32500 chars; the paste now travels as one text
    // event, so a long command no longer needs the old 512 cap. Keep a sane
    // ceiling so a runaway clipboard cannot wedge the field, and never split
    // a surrogate pair at the cut.
    if (text.length > 32768) {
        text = [text substringToIndex:32768];
        unichar last = [text characterAtIndex:text.length - 1];
        if (last >= 0xD800 && last <= 0xDBFF) text = [text substringToIndex:text.length - 1];
    }
    NSRange range = [self gameSelectionRange];
    if (range.length > 0) [self sendMultiBackspaces:(int)range.length];
    // Insert through the field so what the player sees matches the game,
    // then forward once: super paste: does not reach insertFilteredText:.
    self.text = [self.text stringByReplacingCharactersInRange:range withString:text];
    UITextPosition *pos = [self positionFromPosition:self.beginningOfDocument
                                              offset:range.location + text.length];
    self.selectedTextRange = [self textRangeFromPosition:pos toPosition:pos];
    self.lastTextPos = range.location + text.length;
    [self sendText:text];
}

- (void)sendText:(NSString *)text {
    // Multi-char inserts (paste, autocomplete, marked text) go as ONE text
    // event. Sending them char by char queued hundreds of SDL text events
    // whose UTF-8 buffers live in a small ring in SDL3Bridge; the ring
    // wrapped and freed buffers the game had not read yet, so a long paste
    // arrived as its tail repeated and garbled. Single chars keep the old
    // per-char path so normal typing is unchanged.
    if (text.length > 1 && self.sendWholeText != nil) {
        self.sendWholeText(text);
        return;
    }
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
