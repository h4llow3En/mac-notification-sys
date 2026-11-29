#import <Cocoa/Cocoa.h>
#include <assert.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <unistd.h>

extern void sendNotification(NSString*, NSString*, NSString*, NSDictionary*, const unsigned char*, BOOL);

enum { waiting,
       dismissed,
       activated,
       closed };
enum { firstBatchSize = 8,
       lateNotification = firstBatchSize,
       mainThreadNotification,
       unconfirmedNotification,
       notificationCount };
static atomic_int responses[notificationCount];
static atomic_bool delivered[notificationCount];
static atomic_int fetches;
static atomic_bool fetchedOnMain;
static dispatch_semaphore_t releaseFirstFetch;
static NSMutableArray<NSUserNotification*>* visible;

@interface TestCenter: NSObject
@end

@implementation TestCenter
- (void)deliverNotification:(NSUserNotification*)notification {
    unsigned char uuid[16];
    NSUUID* notificationID = [[[NSUUID alloc] initWithUUIDString:notification.identifier] autorelease];
    [notificationID getUUIDBytes:uuid];
    if (uuid[15] == unconfirmedNotification)
        return; // Simulate an unconfirmed delivery.
    @synchronized(visible) {
        [visible addObject:notification];
    }
    atomic_store(&delivered[uuid[15]], true);
}

- (NSArray<NSUserNotification*>*)deliveredNotifications {
    if ([NSThread isMainThread])
        atomic_store(&fetchedOnMain, true);

    NSArray* snapshot;
    @synchronized(visible) {
        snapshot = [[visible copy] autorelease];
    }
    if (atomic_fetch_add(&fetches, 1) == 0) {
        dispatch_semaphore_wait(releaseFirstFetch, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC));
    }
    return snapshot;
}
@end

static id testCenter(id __unused receiver, SEL __unused selector) {
    static TestCenter* center;
    if (!center)
        center = [[TestCenter alloc] init];
    return center;
}

static void complete(const unsigned char* uuid, int response) {
    int expected = waiting;
    atomic_compare_exchange_strong(&responses[uuid[15]], &expected, response);
}

BOOL rust_notification_is_done(const unsigned char* uuid) { return atomic_load(&responses[uuid[15]]) != waiting; }
BOOL rust_notification_is_delivered(const unsigned char* uuid) { return atomic_load(&delivered[uuid[15]]); }
void rust_notification_auto_dismissed(const unsigned char* uuid) { complete(uuid, dismissed); }
void rust_notification_activated(const unsigned char* uuid, uint8_t __unused type, const char* __unused action, int64_t __unused index) { complete(uuid, activated); }
void rust_notification_dismissed(const unsigned char* uuid, const char* __unused title) { complete(uuid, closed); }
void rust_notification_delivered(const unsigned char* uuid) { atomic_store(&delivered[uuid[15]], true); }
void rust_wait_for_notification(const unsigned char* uuid) {
    while (!rust_notification_is_done(uuid))
        usleep(1000);
}
void rust_wait_for_delivery(const unsigned char* __unused uuid) { abort(); }

static void sendTestNotification(unsigned char index) {
    unsigned char uuid[16] = {0};
    uuid[15] = index;
    sendNotification(@"Test", @"", @"Dismissal polling", @ {}, uuid, YES);
}

static void spinUntil(BOOL (^condition)(void)) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:4.0];
    while (!condition() && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    assert(condition());
}

int main(void) {
    alarm(25);
    @autoreleasepool {
        visible = [[NSMutableArray alloc] init];
        releaseFirstFetch = dispatch_semaphore_create(0);
        // Initialize the stub before workers can concurrently call the accessor.
        testCenter(nil, NULL);
        Method accessor = class_getClassMethod([NSUserNotificationCenter class], @selector(defaultUserNotificationCenter));
        method_setImplementation(accessor, (IMP)testCenter);

        dispatch_queue_t workers = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        for (unsigned char index = 0; index < firstBatchSize; index++) {
            dispatch_async(workers, ^{
              sendTestNotification(index);
            });
        }
        spinUntil(^BOOL {
          return atomic_load(&fetches) > 0;
        });
        assert(!atomic_load(&fetchedOnMain));

        // A delivery confirmed after the blocked snapshot was captured must survive that snapshot.
        dispatch_async(workers, ^{
          sendTestNotification(lateNotification);
        });
        spinUntil(^BOOL {
          return atomic_load(&delivered[lateNotification]);
        });
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        assert(atomic_load(&fetches) == 1);
        dispatch_semaphore_signal(releaseFirstFetch);
        spinUntil(^BOOL {
          return atomic_load(&fetches) >= 2;
        });
        assert(atomic_load(&responses[lateNotification]) == waiting);

        unsigned char clicked[16] = {0};
        unsigned char explicitlyClosed[16] = {[15] = 1};
        rust_notification_activated(clicked, 2, NULL, -1);
        rust_notification_dismissed(explicitlyClosed, "Close");
        @synchronized(visible) {
            [visible removeAllObjects];
        }
        spinUntil(^BOOL {
          for (int index = 2; index <= lateNotification; index++) {
              if (atomic_load(&responses[index]) != dismissed)
                  return NO;
          }
          return YES;
        });
        assert(atomic_load(&responses[0]) == activated);
        assert(atomic_load(&responses[1]) == closed);
        int afterClear = atomic_load(&fetches);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        assert(atomic_load(&fetches) == afterClear);

        // A synchronous send from a main-queue callback needs the nested run loop to receive the result.
        __block BOOL mainSendReturned = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
          sendTestNotification(mainThreadNotification);
          mainSendReturned = YES;
        });
        dispatch_async(workers, ^{
          while (!atomic_load(&delivered[mainThreadNotification]))
              usleep(1000);
          @synchronized(visible) {
              [visible removeAllObjects];
          }
        });
        spinUntil(^BOOL {
          return mainSendReturned;
        });
        assert(atomic_load(&responses[mainThreadNotification]) == dismissed);
        assert(!atomic_load(&fetchedOnMain));

        dispatch_async(workers, ^{
          sendTestNotification(unconfirmedNotification);
        });
        spinUntil(^BOOL {
          return atomic_load(&responses[unconfirmedNotification]) == dismissed;
        });
    }
}
