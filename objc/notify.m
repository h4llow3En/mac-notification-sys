#import "notify.h"

// Seconds to wait for async XPC delivery confirmation before giving up.
// Matched by DELIVERY_TIMEOUT_SECS in bridge.rs.
static const NSTimeInterval kDeliveryTimeoutSecs = 2.0;
// Query every timer tick for this long after a new wait, then every kSlowDismissQueryTicks ticks.
static const NSTimeInterval kFastDismissQueryDurationSecs = 60.0;
static const NSUInteger kSlowDismissQueryTicks = 4;

// getBundleIdentifier(app_name: &str) -> "com.apple.Terminal"
NSString* getBundleIdentifier(NSString* appName) {
    NSString* findString = [NSString stringWithFormat:@"get id of application \"%@\"", appName];
    NSAppleScript* findScript = [[NSAppleScript alloc] initWithSource:findString];
    NSAppleEventDescriptor* resultDescriptor = [findScript executeAndReturnError:nil];
    return [resultDescriptor stringValue];
}

// setApplication(new_bundle_identifier: &str) -> Result<()>
// invariant: this function should be called at most once and before `sendNotification`
BOOL setApplication(NSString* newbundleIdentifier) {
    @autoreleasepool {
        if (!installNSBundleHook()) {
            return NO;
        }
        CFArrayRef apps = LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)newbundleIdentifier, NULL);
        if (apps != NULL) {
            CFRelease(apps);
            fakeBundleIdentifier = newbundleIdentifier;
            return YES;
        }
        return NO;
    }
}

// handles both file:// and bare paths
NSImage* getImageFromURL(NSString* url) {
    NSURL* imageURL = [NSURL URLWithString:url];
    if ([[imageURL scheme] length] == 0) {
        imageURL = [NSURL fileURLWithPath:url];
    }
    return [[NSImage alloc] initWithContentsOfURL:imageURL];
}

// Extracts the raw UUID bytes from a notification's identifier string.
// NSUserNotification.identifier is an NSString (UUID canonical form); we reconstruct
// the NSUUID and write 16 bytes into `out` so Rust callbacks receive plain bytes.
// If the identifier is nil or not a valid UUID string (e.g. on very old OS versions
// or for notifications we did not create), out is zeroed — the Rust side will find
// no matching PENDING entry and silently discard the callback.
static void uuidBytesFromNotification(NSUserNotification* n, unsigned char out[16]) {
    NSUUID* uuid = n.identifier ? [[NSUUID alloc] initWithUUIDString:n.identifier] : nil;
    if (uuid) {
        [uuid getUUIDBytes:out];
    } else {
        memset(out, 0, 16);
    }
}

// Let any already-queued action or dismissal callback win over a missing notification.
static void resolveAutoDismiss(NSUUID* uuid, BOOL deliveryTimedOut) {
    unsigned char bytes[16];
    [uuid getUUIDBytes:bytes];
    if (rust_notification_is_done(bytes))
        return;
    // Drain delegate messages already queued on this run loop, then re-check.
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate date]];
    if (rust_notification_is_done(bytes) || (deliveryTimedOut && rust_notification_is_delivered(bytes)))
        return;
    rust_notification_auto_dismissed(bytes);
}

// A synchronous send can spin a nested run loop on the main thread. Schedule
// work on that run loop so it can run even inside a main-queue callback.
static void performOnMainRunLoop(void (^block)(void)) {
    CFRunLoopRef loop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(loop, kCFRunLoopDefaultMode, block);
    CFRunLoopWakeUp(loop);
}

// The timer, delivery deadlines and in-flight flag are owned by the main thread.
static NSMutableDictionary<NSUUID*, NSDate*>* pendingDismissals;
static NSTimer* dismissTimer;
static BOOL dismissPollInFlight;
static NSTimeInterval fastDismissQueriesUntil;
static NSUInteger slowDismissQueryTicks;

static void pollDismissals(NSUserNotificationCenter* center) {
    NSMutableArray<NSUUID*>* delivered = [NSMutableArray array];
    NSMutableArray<NSUUID*>* timedOut = [NSMutableArray array];
    for (NSUUID* uuid in pendingDismissals.allKeys) {
        unsigned char bytes[16];
        [uuid getUUIDBytes:bytes];
        if (rust_notification_is_done(bytes)) {
            [pendingDismissals removeObjectForKey:uuid];
        } else if (rust_notification_is_delivered(bytes)) {
            [delivered addObject:uuid];
        } else if (pendingDismissals[uuid].timeIntervalSinceNow <= 0) {
            [timedOut addObject:uuid];
        }
    }

    if (pendingDismissals.count == 0) {
        [dismissTimer invalidate];
        dismissTimer = nil;
    }
    if (timedOut.count > 0) {
        performOnMainRunLoop(^{
          for (NSUUID* uuid in timedOut) {
              resolveAutoDismiss(uuid, YES);
          }
        });
    }
    if (dismissPollInFlight || delivered.count == 0)
        return;
    if (NSProcessInfo.processInfo.systemUptime >= fastDismissQueriesUntil && ++slowDismissQueryTicks < kSlowDismissQueryTicks)
        return;
    slowDismissQueryTicks = 0;

    // The legacy center is thread-safe. Fetch one snapshot off the main thread
    // and apply it only to the UUIDs whose delivery was confirmed before the query.
    dismissPollInFlight = YES;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      @autoreleasepool {
          NSArray<NSUserNotification*>* notifications = center.deliveredNotifications;
          NSMutableSet<NSString*>* identifiers = [NSMutableSet set];
          for (NSUserNotification* notification in notifications) {
              if (notification.identifier)
                  [identifiers addObject:notification.identifier];
          }
          BOOL hasSnapshot = notifications != nil;
          performOnMainRunLoop(^{
            @autoreleasepool {
                dismissPollInFlight = NO;
                if (!hasSnapshot)
                    return;
                for (NSUUID* uuid in delivered) {
                    if (![identifiers containsObject:uuid.UUIDString])
                        resolveAutoDismiss(uuid, NO);
                }
            }
          });
      }
    });
}

static void watchDismissal(NSUserNotificationCenter* center, NSUUID* uuid) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:kDeliveryTimeoutSecs];
    void (^registerWait)(void) = ^{
      if (!pendingDismissals)
          pendingDismissals = [[NSMutableDictionary alloc] init];
      pendingDismissals[uuid] = deadline;
      fastDismissQueriesUntil = NSProcessInfo.processInfo.systemUptime + kFastDismissQueryDurationSecs;
      slowDismissQueryTicks = 0;
      if (!dismissTimer) {
          dismissTimer = [NSTimer timerWithTimeInterval:0.5
                                                repeats:YES
                                                  block:^(NSTimer* __unused timer) {
                                                    @autoreleasepool {
                                                        pollDismissals(center);
                                                    }
                                                  }];
          dismissTimer.tolerance = 0.1; // let the OS coalesce wakeups (Apple energy guide: >= 10% of interval)
          [[NSRunLoop mainRunLoop] addTimer:dismissTimer forMode:NSDefaultRunLoopMode];
      }
    };
    if ([NSThread isMainThread]) {
        registerWait();
    } else {
        performOnMainRunLoop(registerWait);
    }
}

// sendNotification — delivers or schedules a notification identified by notificationId (16 bytes).
// shouldWait: if NO, returns immediately after delivery (fire-and-forget).
// if YES, blocks until the user interacts or the notification is auto-dismissed.
// Result is communicated back to Rust via rust_notification_activated / rust_notification_dismissed /
// rust_notification_auto_dismissed callbacks.
void sendNotification(NSString* title, NSString* subtitle, NSString* message, NSDictionary* options, const unsigned char* notificationId, BOOL shouldWait) {
    @autoreleasepool {
        NSUserNotificationCenter* notificationCenter = [NSUserNotificationCenter defaultUserNotificationCenter];

        NSUserNotification* userNotification = [[NSUserNotification alloc] init];
        BOOL isScheduled = NO;

        NSUUID* uuid = [[NSUUID alloc] initWithUUIDBytes:notificationId];
        userNotification.identifier = uuid.UUIDString;

        // Basic text
        userNotification.title = title;
        if (![subtitle isEqualToString:@""]) {
            userNotification.subtitle = subtitle;
        }
        userNotification.informativeText = message;

        // Notification sound
        if (options[@"sound"] && ![options[@"sound"] isEqualToString:@""]) {
            if ([options[@"sound"] isEqualToString:@"NSUserNotificationDefaultSoundName"]) {
                userNotification.soundName = NSUserNotificationDefaultSoundName;
            } else {
                userNotification.soundName = options[@"sound"];
            }
        }

        // Delivery Date/Schedule
        if (options[@"deliveryDate"] && ![options[@"deliveryDate"] isEqualToString:@""]) {
            double deliveryDate = [options[@"deliveryDate"] doubleValue];
            userNotification.deliveryDate = [NSDate dateWithTimeIntervalSince1970:deliveryDate];
            isScheduled = YES;
        }

        // Main Actions Button (defaults to "Show")
        if (options[@"mainButtonLabel"] && ![options[@"mainButtonLabel"] isEqualToString:@""]) {
            userNotification.actionButtonTitle = options[@"mainButtonLabel"];
            userNotification.hasActionButton = 1;
        } else {
            userNotification.hasActionButton = 0;
        }

        // Dropdown actions
        if (options[@"actions"] && ![options[@"actions"] isEqualToString:@""]) {
            [userNotification setValue:@YES forKey:@"_showsButtons"];
            NSArray* myActions = [options[@"actions"] componentsSeparatedByString:@","];
            if (myActions.count > 1) {
                [userNotification setValue:@YES forKey:@"_alwaysShowAlternateActionMenu"];
                [userNotification setValue:myActions forKey:@"_alternateActionButtonTitles"];
            }
        }

        // Close/Other button (defaults to "Cancel")
        if (options[@"closeButtonLabel"] && ![options[@"closeButtonLabel"] isEqualToString:@""]) {
            [userNotification setValue:@YES forKey:@"_showsButtons"];
            userNotification.otherButtonTitle = options[@"closeButtonLabel"];
        }

        // Reply to the notification with a text field
        if (options[@"response"] && ![options[@"response"] isEqualToString:@""]) {
            userNotification.hasReplyButton = 1;
            userNotification.responsePlaceholder = options[@"mainButtonLabel"];
        }

        // Change the icon of the app in the notification
        if (options[@"appIcon"] && ![options[@"appIcon"] isEqualToString:@""]) {
            NSImage* icon = getImageFromURL(options[@"appIcon"]);
            [userNotification setValue:icon forKey:@"_identityImage"];
            [userNotification setValue:@(false) forKey:@"_identityImageHasBorder"];
        }

        // Change the additional content image
        if (options[@"contentImage"] && ![options[@"contentImage"] isEqualToString:@""]) {
            userNotification.contentImage = getImageFromURL(options[@"contentImage"]);
        }

        // Send or schedule notification
        if (isScheduled) {
            [notificationCenter scheduleNotification:userNotification];
        } else {
            [notificationCenter deliverNotification:userNotification];
        }

        if (!shouldWait) {
            // Block until didDeliverNotification: confirms the async XPC delivery completed,
            // so a fire-and-forget caller can't exit before the notification is shown.
            // Scheduled notifications are excluded — their delivery date is in the future and
            // didDeliverNotification: won't fire until then.  Bounded by a safety timeout so
            // we never hang if the callback is never delivered.
            if (!isScheduled) {
                if ([NSThread isMainThread]) {
                    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:kDeliveryTimeoutSecs];
                    while (!rust_notification_is_delivered(notificationId) &&
                           [deadline timeIntervalSinceNow] > 0) {
                        [[NSRunLoop currentRunLoop]
                            runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
                    }
                } else {
                    // Blocks on a timed Condvar; returns once delivered or after 2s.
                    rust_wait_for_delivery(notificationId);
                }
            }
            return;
        }

        watchDismissal(notificationCenter, uuid);
        if ([NSThread isMainThread]) {
            while (!rust_notification_is_done(notificationId)) {
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
        } else {
            // Blocks until rust_notification_auto_dismissed / rust_notification_activated /
            // rust_notification_dismissed signals the Condvar.
            rust_wait_for_notification(notificationId);
        }
    }
}

@implementation NotificationCenterDelegate

- (void)userNotificationCenter:(NSUserNotificationCenter*)center
        didDeliverNotification:(NSUserNotification*)notification {
    unsigned char bytes[16];
    uuidBytesFromNotification(notification, bytes);
    rust_notification_delivered(bytes);
}

- (void)userNotificationCenter:(NSUserNotificationCenter*)center
       didActivateNotification:(NSUserNotification*)notification {
    unsigned char bytes[16];
    uuidBytesFromNotification(notification, bytes);

    uint8_t activationType = 0;
    const char* actionValue = NULL;
    int64_t actionValueIndex = -1;

    switch (notification.activationType) {
        case NSUserNotificationActivationTypeActionButtonClicked:
        case NSUserNotificationActivationTypeAdditionalActionClicked: {
            NSArray* altTitles = [(NSObject*)notification valueForKey:@"_alternateActionButtonTitles"];
            if ([altTitles count] > 1) {
                NSNumber* altIdx = [(NSObject*)notification valueForKey:@"_alternateActionIndex"];
                unsigned long long idx = [altIdx unsignedLongLongValue];
                if (idx == (unsigned long long)LONG_MAX) {
                    actionValue = [notification.actionButtonTitle UTF8String];
                } else {
                    actionValue = [altTitles[idx] UTF8String];
                    actionValueIndex = (int64_t)idx;
                }
            } else {
                actionValue = [notification.actionButtonTitle UTF8String];
            }
            activationType = 1;
            break;
        }
        case NSUserNotificationActivationTypeContentsClicked:
            activationType = 2;
            break;
        case NSUserNotificationActivationTypeReplied:
            activationType = 3;
            actionValue = [notification.response.string UTF8String];
            break;
        case NSUserNotificationActivationTypeNone:
        default:
            break;
    }

    rust_notification_activated(bytes, activationType, actionValue, actionValueIndex);
    [center removeDeliveredNotification:notification];
}

- (void)userNotificationCenter:(NSUserNotificationCenter*)center
               didDismissAlert:(NSUserNotification*)notification {
    unsigned char bytes[16];
    uuidBytesFromNotification(notification, bytes);
    rust_notification_dismissed(bytes, [notification.otherButtonTitle UTF8String]);
    [center removeDeliveredNotification:notification];
}

+ (instancetype)sharedDelegate {
    static NotificationCenterDelegate* instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      instance = [[NotificationCenterDelegate alloc] init];
      [NSUserNotificationCenter defaultUserNotificationCenter].delegate = instance;
    });
    return instance;
}
@end

void setupDelegate(void) {
    [NotificationCenterDelegate sharedDelegate];
}
