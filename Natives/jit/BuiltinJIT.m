#import "BuiltinJIT.h"
#import "DirectConnection.h"
#import "LoopbackVPN.h"
#import "LauncherPreferences.h"
#import "utils.h"
#import "../../JITPairing/AmethystPairing.h"
#import <Security/Security.h>
#import <TargetConditionals.h>
#include <dlfcn.h>

NSNotificationName const BuiltinJITStatusDidChangeNotification = @"BuiltinJITStatusDidChange";
static NSString *const RequestKey = @"amethyst-jit-request";
static NSString *const ResponseKey = @"amethyst-jit-response";

// Every helper is kept for the life of the app, together with the
// callbacks set on it. A debugger session can stay attached long after
// an operation reports success, and releasing the helper (or letting a
// late callback fire into freed state) crashed the app after an
// otherwise successful run. The generation guard still decides which
// callbacks may act, so retained stale helpers stay inert.
static NSMutableArray *RetainedHelpers(void) {
    static NSMutableArray *helpers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ helpers = [NSMutableArray new]; });
    return helpers;
}

// NSExtension is SPI. The helper uses a classic extension point so sideloaders
// can rewrite its bundle identifier together with the containing application.
@interface NSObject (AmethystJITExtension)
+ (id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *, NSArray *))block;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *, NSError *))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *))block;
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *))completion;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
@end

@interface BuiltinJIT ()
@property(nonatomic) BOOL busy, pairing, enabling, deliveredReady, loopbackKeepAliveHeld;
@property(nonatomic) id<AmethystPairingSession> pairingSession;
@property(nonatomic, copy) NSString *status, *operation;
@property(nonatomic, strong) NSNumber *txmPresent;
@property(nonatomic, strong) id helper;
@property(nonatomic, strong) NSUUID *requestIdentifier, *generation;
@property(nonatomic, strong) dispatch_source_t readinessTimer;
@property(nonatomic, copy) void (^completion)(NSError *);
@end

@implementation BuiltinJIT

+ (instancetype)shared {
    static BuiltinJIT *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [BuiltinJIT new]; });
    return manager;
}

+ (NSURL *)helperURL {
    return [NSBundle.mainBundle.builtInPlugInsURL URLByAppendingPathComponent:@"AmethystJITHelper.appex"];
}

+ (BOOL)isRunningInLiveContainer {
    // LiveContainer points the guest's HOME at its own container.
    return getenv("LC_HOME_PATH") != NULL;
}

+ (NSString *)unavailableReason {
#if TARGET_OS_SIMULATOR || TARGET_OS_MACCATALYST || TARGET_OS_TV
    return localize(@"jit.error.device", nil);
#else
    if (@available(iOS 17.4, *)) {
        if (![NSBundle bundleWithURL:self.helperURL].bundleIdentifier.length) {
            return localize(@"jit.error.helper", nil);
        }
        return nil;
    }
    return localize(@"jit.error.os", nil);
#endif
}

- (NSString *)status {
    return _status ?: localize(@"jit.status.idle", nil);
}

- (void)publishStatus:(NSString *)status {
    self.status = status;
    [NSNotificationCenter.defaultCenter postNotificationName:BuiltinJITStatusDidChangeNotification object:self];
}

- (NSMutableDictionary *)pairingQuery {
    return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".StikJIT"],
        (__bridge id)kSecAttrAccount: @"pairingFile"} mutableCopy];
}

- (NSData *)pairingData {
    NSMutableDictionary *query = self.pairingQuery;
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    return status == errSecSuccess ? CFBridgingRelease(result) : nil;
}

- (NSString *)pairingFileName {
    NSMutableDictionary *query = self.pairingQuery;
    query[(__bridge id)kSecReturnAttributes] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    NSDictionary *attributes = CFBridgingRelease(result);
    return attributes[(__bridge id)kSecAttrLabel] ?: @"pairingFile.plist";
}

- (BOOL)hasPairingFile { return self.pairingFileName != nil; }

// The Classic pairing file is a full trust credential, so it lives in
// its own Keychain item, completely separate from the RemotePairing
// file. Its contents are never logged.
- (NSMutableDictionary *)classicPairingQuery {
    return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".StikJIT"],
        (__bridge id)kSecAttrAccount: @"classicPairingFile"} mutableCopy];
}

- (NSData *)classicPairingData {
    NSMutableDictionary *query = self.classicPairingQuery;
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    return status == errSecSuccess ? CFBridgingRelease(result) : nil;
}

- (NSString *)classicPairingFileName {
    NSMutableDictionary *query = self.classicPairingQuery;
    query[(__bridge id)kSecReturnAttributes] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    NSDictionary *attributes = CFBridgingRelease(result);
    return attributes[(__bridge id)kSecAttrLabel] ?: @"classicPairingFile.plist";
}

- (BOOL)hasClassicPairingFile { return self.classicPairingFileName != nil; }

static NSError *JITError(NSString *message) {
    return [NSError errorWithDomain:@"AmethystStikJIT" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

// Inside LiveContainer the two failure modes have different fixes, so name them.
// The helper could not start. LiveContainer owns the reason, so do not claim one.
static NSError *JITHelperStartError(void) {
    return JITError(localize(BuiltinJIT.isRunningInLiveContainer ? @"jit.error.lc.helper_failed" : @"jit.error.helper", nil));
}

// The helper ran but the process still has no JIT: LiveContainer itself was not
// launched with JIT, so the attach did not take.
static NSError *JITNotReadyError(void) {
    return JITError(localize(BuiltinJIT.isRunningInLiveContainer ? @"jit.error.lc.no_jit" : @"jit.error.not_ready", nil));
}

// The helper/framework reports connection failures in protocol terms,
// e.g. "The device is not ready for JIT: Timed out connecting to
// 10.7.0.1:49152". The user cannot act on an address and port, so the
// alert says plainly what to do instead — including that Wi-Fi or
// Personal Hotspot alone is not enough without the classic pairing
// file. The technical detail stays in the log only.
static NSError *JITUserFacingError(NSString *message) {
    NSString *lower = message.lowercaseString ?: @"";
    BOOL connectionFailure = [lower containsString:@"10.7.0.1"] ||
        [lower containsString:@"timed out connecting"] ||
        [lower containsString:@"not ready for jit"] ||
        [lower containsString:@"unreachable"] ||
        [lower containsString:@"connection refused"] ||
        [lower containsString:@"could not connect"] ||
        [lower containsString:@"failed to connect"] ||
        [lower containsString:@"classic no-vpn unavailable"];
    if (connectionFailure) {
        NSLog(@"[Connection] device connection failed: %@", message);
        return JITError(localize(@"JIT is not ready\n\nAmethyst could not connect to this device.\n\nChoose one way to connect:\n• No VPN: Connect to Wi-Fi or turn on Personal Hotspot, and import a classic pairing file in JIT setup.\n• With VPN: Turn on WireGuard Loopback or LocalDevVPN.\n\nWi-Fi or Personal Hotspot alone will not work without the classic pairing file.\n\nThen tap Play again.", nil));
    }
    return JITError(message);
}

- (BOOL)importPairingFile:(NSURL *)url error:(NSError **)error {
    if (self.busy) { if (error) *error = JITError(localize(@"jit.error.busy", nil)); return NO; }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data) return NO;
    return [self storePairingData:data name:url.lastPathComponent error:error];
}

- (BOOL)storePairingData:(NSData *)data name:(NSString *)name error:(NSError **)error {
    id plist = data.length <= 2 * 1024 * 1024 ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
    NSDictionary *record = [plist isKindOfClass:NSDictionary.class] ? plist : nil;
    if (![record[@"public_key"] isKindOfClass:NSData.class] || [record[@"public_key"] length] != 32 ||
        ![record[@"private_key"] isKindOfClass:NSData.class] || [record[@"private_key"] length] != 32 ||
        ![record[@"identifier"] isKindOfClass:NSString.class] || ![record[@"identifier"] length]) {
        if (error) *error = JITError(localize(@"jit.error.pairing_format", nil));
        return NO;
    }
    NSDictionary *values = @{(__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrLabel: name,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
    NSMutableDictionary *query = self.pairingQuery;
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)values);
    if (status == errSecItemNotFound) {
        [query addEntriesFromDictionary:values];
        status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    }
    if (status != errSecSuccess) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return NO;
    }
    self.txmPresent = nil;
    [self publishStatus:localize(@"jit.status.imported", nil)];
    return YES;
}

- (BOOL)importClassicPairingFile:(NSURL *)url error:(NSError **)error {
    if (self.busy) { if (error) *error = JITError(localize(@"jit.error.busy", nil)); return NO; }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data) return NO;
    id plist = data.length <= 2 * 1024 * 1024 ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
    NSDictionary *record = [plist isKindOfClass:NSDictionary.class] ? plist : nil;
    // A Classic record is identified by its host identity and
    // certificates. Check key names and types only; never log values.
    if (![record[@"HostID"] isKindOfClass:NSString.class] || ![record[@"HostID"] length] ||
        ![record[@"HostCertificate"] isKindOfClass:NSData.class] || ![record[@"HostCertificate"] length] ||
        ![record[@"HostPrivateKey"] isKindOfClass:NSData.class] || ![record[@"HostPrivateKey"] length] ||
        ![record[@"RootCertificate"] isKindOfClass:NSData.class] || ![record[@"RootCertificate"] length]) {
        if (error) *error = JITError(localize(@"This is not a Classic pairing file. Pick the Classic pairing file created on a computer.", nil));
        return NO;
    }
    NSDictionary *values = @{(__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrLabel: url.lastPathComponent,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
    NSMutableDictionary *query = self.classicPairingQuery;
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)values);
    if (status == errSecItemNotFound) {
        [query addEntriesFromDictionary:values];
        status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    }
    if (status != errSecSuccess) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return NO;
    }
    [self publishStatus:localize(@"Classic pairing file imported.", nil)];
    return YES;
}

+ (NSString *)onDevicePairingUnavailableReason {
    NSString *reason = self.unavailableReason;
    if (reason) return reason;
    if (@available(iOS 27.0, *)) {
        NSString *path = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"AmethystPairing.framework/AmethystPairing"];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
        return localize(@"jit.pairing.error.framework", nil);
    }
    return localize(@"jit.pairing.error.os", nil);
}

- (void)startOnDevicePairingWithCompletion:(void (^)(NSError *))completion {
    NSAssert(NSThread.isMainThread, @"Pairing starts on the main thread");
    NSString *reason = self.class.onDevicePairingUnavailableReason;
    if (!reason && self.busy) reason = localize(@"jit.error.busy", nil);
    if (reason) { completion(JITError(reason)); return; }
    NSString *path = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"AmethystPairing.framework/AmethystPairing"];
    if (!dlopen(path.UTF8String, RTLD_NOW | RTLD_LOCAL)) {
        completion(JITError(localize(@"jit.pairing.error.framework", nil)));
        return;
    }
    Class service = NSClassFromString(@"AmethystPairingService");
    id<AmethystPairingSession> session = [service new];
    if (![session respondsToSelector:@selector(startWithProgress:completion:)] ||
        ![session respondsToSelector:@selector(cancel)]) {
        completion(JITError(localize(@"jit.pairing.error.framework", nil)));
        return;
    }
    self.busy = self.pairing = YES;
    self.pairingSession = session;
    [self publishStatus:localize(@"jit.pairing.starting", nil)];
    __weak BuiltinJIT *weakSelf = self;
    [session startWithProgress:^(NSString *stage, NSString *value) {
        NSString *key = [stage isEqualToString:@"pin"] ? @"jit.pairing.pin.status" : @"jit.pairing.waiting";
        [weakSelf publishStatus:[NSString stringWithFormat:localize(key, nil), value]];
    } completion:^(NSData *record, NSError *error) {
        BuiltinJIT *manager = weakSelf;
        if (!manager) return;
        manager.pairingSession = nil;
        manager.busy = manager.pairing = NO;
        if (!record && !error) error = JITError(localize(@"jit.pairing.error.handshake", nil));
        if (!error && record) {
            [manager storePairingData:record name:@"OnDevicePairing.plist" error:&error];
        }
        if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSUserCancelledError) {
            [manager publishStatus:localize(@"jit.pairing.cancelled", nil)];
        } else {
            [manager publishStatus:error ? error.localizedDescription : localize(@"jit.pairing.complete", nil)];
        }
        completion(error);
    }];
}

- (void)cancelOnDevicePairing {
    [self.pairingSession cancel];
}

- (BOOL)removePairingFile:(NSError **)error {
    if (self.busy) { if (error) *error = JITError(localize(@"jit.error.busy", nil)); return NO; }
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)self.pairingQuery);
    if (status != errSecSuccess && status != errSecItemNotFound) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return NO;
    }
    self.txmPresent = nil;
    [self publishStatus:localize(@"jit.status.idle", nil)];
    return YES;
}

- (BOOL)removeClassicPairingFile:(NSError **)error {
    if (self.busy) { if (error) *error = JITError(localize(@"jit.error.busy", nil)); return NO; }
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)self.classicPairingQuery);
    if (status != errSecSuccess && status != errSecItemNotFound) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return NO;
    }
    [self publishStatus:localize(@"Classic pairing file removed.", nil)];
    return YES;
}

- (void)prepareWithCompletion:(void (^)(NSError *))completion {
    [self runOperation:@"prepare" completion:completion];
}

- (void)resetDDIWithCompletion:(void (^)(NSError *))completion {
    [self runOperation:@"resetDDI" completion:completion];
}

- (void)enableWithReadyHandler:(void (^)(NSError *))handler {
    [self runOperation:@"enable" completion:handler];
}

- (void)runOperation:(NSString *)operation completion:(void (^)(NSError *))completion {
    NSAssert(NSThread.isMainThread, @"JIT requests must start on the main thread");
    NSString *reason = self.class.unavailableReason;
    if (!reason && self.busy) reason = localize(@"jit.error.busy", nil);
    if (!reason && !getEntitlementValue(@"get-task-allow")) reason = localize(@"jit.error.signing", nil);
    NSData *pairing = nil;
    NSData *classicPairing = nil;
    if (!reason && ![operation isEqualToString:@"resetDDI"]) {
        pairing = self.pairingData;
        classicPairing = self.classicPairingData;
        // Either file is enough: the helper tries the no-VPN Classic
        // path first when it has one and falls back to the VPN path.
        if (!pairing.length && !classicPairing.length) reason = localize(@"jit.error.pairing_missing", nil);
    }
    if (reason) { completion(JITError(reason)); return; }

    NSMutableDictionary *request = [@{@"operation": operation, @"targetPID": @(getpid()),
        @"forceScript": @(getPrefBool(@"jit.force_script"))} mutableCopy];
    if (pairing) request[@"pairingData"] = pairing;
    if (classicPairing) request[@"classicPairingData"] = classicPairing;
    if (![operation isEqualToString:@"resetDDI"]) {
        NSLog(@"[Connection] classic pairing file %@", classicPairing.length ? @"present" : @"missing");
    }
    // Tell the helper what the app's own lockdownd probe found. The
    // helper still discovers and targets its own candidate; this is
    // only so a helper that sees a different address (or none) than
    // the app shows up in the log instead of failing silently.
    DirectConnection *direct = DirectConnection.shared;
    if (direct.status == DirectConnectionStatusReachable && direct.interfaceName && direct.address) {
        request[@"directInterface"] = direct.interfaceName;
        request[@"directAddress"] = direct.address;
        NSLog(@"[Connection] app direct candidate %@ (%@), asking helper to try direct first",
              direct.interfaceName, direct.address);
    } else {
        NSLog(@"[Connection] app direct status %ld%@",
              (long)direct.status,
              direct.lastErrorDescription ?
                  [NSString stringWithFormat:@": %@", direct.lastErrorDescription] : @"");
    }
    BOOL enabling = [operation isEqualToString:@"enable"];
    if (enabling) {
        NSData *script = [NSData dataWithContentsOfURL:[NSBundle.mainBundle URLForResource:@"UniversalJIT26" withExtension:@"js"]];
        if (!script.length) { completion(JITError(localize(@"jit.error.script", nil))); return; }
        request[@"scriptBase64"] = [script base64EncodedStringWithOptions:0];
        // Respect the same JIT_FLAGS overrides as the existing Java launcher.
        request[@"forceScript"] = @(getPrefBool(@"jit.force_script") || DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM));
    }

    Class extensionClass = NSClassFromString(@"NSExtension");
    if (!extensionClass) {
        dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
        extensionClass = NSClassFromString(@"NSExtension");
    }
    NSError *error;
    NSString *identifier = [NSBundle bundleWithURL:self.class.helperURL].bundleIdentifier;
    id helper = [extensionClass extensionWithIdentifier:identifier error:&error];
    if (!helper) { completion(error ?: JITHelperStartError()); return; }
    [RetainedHelpers() addObject:helper];

    // Hand the WireGuard responder to the helper process.  Attaching the
    // debugger suspends every thread in this process, so a responder
    // living here dies mid-Prepare/Enable and the helper's connection to
    // 10.7.0.1 resets (the tunnel itself is fine; reflect logs prove it).
    // The helper binds its own responder on the freed port and is not
    // suspended when it attaches to us.  LocalDevVPN needs no responder;
    // the helper binding one anyway is harmless there.
    if (![operation isEqualToString:@"resetDDI"]) {
        [LoopbackVPN.shared stopForHelperHandoff];
        self.loopbackKeepAliveHeld = YES;
    }
    self.helper = helper;
    self.busy = YES;
    self.enabling = enabling;
    self.operation = operation;
    self.deliveredReady = NO;
    self.completion = completion;
    NSUUID *generation = self.generation = NSUUID.UUID;
    __weak BuiltinJIT *weakSelf = self;
    [helper setRequestCompletionBlock:^(NSUUID *uuid, NSArray *items) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![weakSelf.generation isEqual:generation]) return;
            id response = [items.firstObject isKindOfClass:NSExtensionItem.class] ? [items.firstObject userInfo][ResponseKey] : nil;
            if (![response isKindOfClass:NSDictionary.class]) {
                [weakSelf finish:JITError(localize(@"jit.error.response", nil))];
                return;
            }
            weakSelf.txmPresent = [response[@"txmPresent"] isKindOfClass:NSNumber.class] ? response[@"txmPresent"] : nil;
            // The helper's NSLog lives in its own process and never
            // reaches this log; it returns its connection steps in
            // the response so the direct attempt is visible here.
            if ([response[@"connectionLog"] isKindOfClass:NSArray.class]) {
                for (id line in response[@"connectionLog"]) {
                    if ([line isKindOfClass:NSString.class]) {
                        NSLog(@"[Connection] helper %@", line);
                    }
                }
            }
            if ([response[@"directFailure"] isKindOfClass:NSString.class]) {
                NSLog(@"[Connection] direct attempt failed: %@", response[@"directFailure"]);
            }
            NSError *result = [response[@"success"] boolValue] ? nil : JITUserFacingError(response[@"message"] ?: localize(@"jit.error.response", nil));
            if (!result && weakSelf.enabling && !weakSelf.deliveredReady && !isJITEnabled(NO)) {
                result = JITNotReadyError();
            }
            [weakSelf finish:result];
        });
    }];
    [helper setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([weakSelf.generation isEqual:generation]) [weakSelf finish:error ?: JITError(localize(@"jit.error.interrupted", nil))];
        });
    }];
    [helper setRequestInterruptionBlock:^(NSUUID *uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([weakSelf.generation isEqual:generation]) [weakSelf finish:JITError(localize(@"jit.error.interrupted", nil))];
        });
    }];
    [self publishStatus:localize(@"jit.status.working", nil)];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{RequestKey: request};
    [helper beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![weakSelf.generation isEqual:generation]) {
                if (uuid) [helper cancelExtensionRequestWithIdentifier:uuid];
                return;
            }
            weakSelf.requestIdentifier = uuid;
            if (!uuid) [weakSelf finish:JITHelperStartError()];
        });
    }];
    if (enabling) {
        self.readinessTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(self.readinessTimer, DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(self.readinessTimer, ^{
            if (isJITEnabled(NO)) [weakSelf deliverReady];
        });
        dispatch_resume(self.readinessTimer);
    }
    // A script can legitimately remain attached for the entire game. The startup
    // deadline applies only until readiness, never to an active debugger session.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if ([weakSelf.generation isEqual:generation] && !weakSelf.deliveredReady) {
            [weakSelf abort:JITError(localize(@"jit.error.timeout", nil))];
        }
    });
}

- (void)stopReadinessTimer {
    if (self.readinessTimer) dispatch_source_cancel(self.readinessTimer);
    self.readinessTimer = nil;
}

- (void)endLoopbackKeepAlive {
    if (!self.loopbackKeepAliveHeld) return;
    self.loopbackKeepAliveHeld = NO;
    // The helper operation is over, so take the responder back for status
    // detection.  The helper stops its responder as its request
    // completes; resume retries briefly while it releases the port and
    // does not report our own handoff as a port conflict.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{ [LoopbackVPN.shared resumeAfterHelperHandoff]; });
}

- (void)deliverReady {
    if (self.deliveredReady) return;
    self.deliveredReady = YES;
    [self stopReadinessTimer];
    // Do not take the responder back yet: the helper's debugger session
    // can stay attached for the whole game, and its responder owns the
    // port until finish:.
    [self publishStatus:localize(@"jit.status.attached", nil)];
    void (^completion)(NSError *) = self.completion;
    self.completion = nil;
    if (completion) completion(nil);
}

- (void)finish:(NSError *)error {
    [self stopReadinessTimer];
    [self endLoopbackKeepAlive];
    void (^completion)(NSError *) = self.completion;
    self.completion = nil;
    self.generation = nil;
    self.requestIdentifier = nil;
    // Deliberately keep self.helper (and the static retained copy):
    // the helper and its callbacks live for the whole app lifetime.
    self.busy = NO;
    NSString *successKey = self.enabling ? @"jit.status.enabled" : ([self.operation isEqualToString:@"resetDDI"] ? @"jit.status.reset" : @"jit.status.prepared");
    [self publishStatus:error ? error.localizedDescription : localize(successKey, nil)];
    NSLog(@"[StikJIT] %@", self.status);
    if (completion) completion(error);
}

- (void)abort:(NSError *)error {
    id helper = self.helper;
    NSUUID *identifier = self.requestIdentifier;
    [self finish:error];
    if (identifier) [helper cancelExtensionRequestWithIdentifier:identifier];
}

- (void)cancelPendingEnable {
    if (self.busy && self.enabling && !self.deliveredReady) {
        [self abort:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]];
    }
}

@end
