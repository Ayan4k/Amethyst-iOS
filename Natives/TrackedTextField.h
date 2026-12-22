#import <UIKit/UIKit.h>

#include "jni.h"

@interface TrackedTextField : UITextField

// Opt in for game input only. The Java GUI uses its own presentation.
- (void)installAboveKeyboardInView:(UIView *)view;

@property(nonatomic, copy) void(^sendChar)(jchar codepoint);
@property(nonatomic, copy) void(^sendCharMods)(jchar codepoint, int mods);
@property(nonatomic, copy) void(^sendKey)(int key, int scancode, int action, int mods);
// Whole-string insert (paste / autocomplete): one text event instead of a
// char-by-char burst the game cannot drain before buffers get recycled.
@property(nonatomic, copy) void(^sendWholeText)(NSString *text);

@end
