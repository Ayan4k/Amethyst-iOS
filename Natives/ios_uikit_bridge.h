#pragma once
#import <UIKit/UIKit.h>
#include "jni.h"

#define CLIPBOARD_COPY 2000
#define CLIPBOARD_PASTE 2001

extern UIViewController* tmpRootVC;

void showDialog(NSString* title, NSString* message);
void internal_showDialog(NSString* title, NSString* message);
jstring UIKit_accessClipboard(JNIEnv* env, jint action, jbyteArray copySrc);
void UIKit_launchMinecraftSurfaceVC(UIWindow *window, NSDictionary *metadata);
void UIKit_returnToSplitView(void);
void launchInitialViewController(UIWindow *window);

void AWTInputBridge_sendKey(int keycode);
