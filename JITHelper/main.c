// JITHelper/main.c — pure C replacement for JITHelper/main.m.
// NSExtensionMain is an SPI with no Swift (or public C) declaration, so it
// is declared extern here, exactly as main.m did. The @autoreleasepool
// around it becomes the objc_autoreleasePoolPush/Pop C runtime calls it
// compiled to, so behaviour is identical.
#include <objc/objc.h>
#include <objc/runtime.h>

extern int NSExtensionMain(int argc, char *argv[]);

int main(int argc, char *argv[]) {
    void *pool = objc_autoreleasePoolPush();
    int result = NSExtensionMain(argc, argv);
    objc_autoreleasePoolPop(pool);
    return result;
}
