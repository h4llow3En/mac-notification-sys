#![allow(deprecated)]

use std::{
    ffi::c_void,
    ptr,
    sync::{
        Arc, Condvar, LazyLock, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst},
    },
    thread,
    time::{Duration, Instant},
};

use libtest_mimic::{Arguments, Trial};
use objc2::{
    ClassType, define_class, msg_send,
    rc::{Retained, autoreleasepool},
    runtime::{AnyClass, AnyObject, Bool, Imp, Sel},
    sel,
};
use objc2_foundation::{
    NSArray, NSDate, NSDictionary, NSObject, NSObjectProtocol, NSRunLoop, NSString, NSThread,
    NSUserNotification, NSUserNotificationCenter,
};

#[path = "../src/error.rs"]
mod error;
#[allow(dead_code)]
#[path = "../src/notification.rs"]
mod notification;
pub use notification::{MainButton, Notification, NotificationResponse};
#[allow(dead_code, unused_imports)]
#[path = "../src/bridge.rs"]
mod bridge;
#[path = "../src/pending_guard.rs"]
mod pending_guard;

fn send_notification(
    _title: &str,
    _subtitle: Option<&str>,
    _message: &str,
    _options: Option<&Notification<'_>>,
) -> error::NotificationResult<NotificationResponse> {
    unreachable!("the integration fixture calls the native boundary directly")
}

#[link(name = "AppKit", kind = "framework")]
unsafe extern "C" {}

#[link(name = "CoreServices", kind = "framework")]
unsafe extern "C" {}

#[link(name = "notify", kind = "static")]
unsafe extern "C" {
    fn sendNotification(
        title: *const NSString,
        subtitle: *const NSString,
        message: *const NSString,
        options: *const NSDictionary<NSString, NSString>,
        uuid: *const u8,
        should_wait: Bool,
    );
    fn setupDelegate();
    static _dispatch_main_q: c_void;
    fn dispatch_async_f(
        queue: *const c_void,
        context: *mut c_void,
        work: unsafe extern "C" fn(*mut c_void),
    );
}

const FIRST_BATCH_SIZE: usize = 3;
const LATE: usize = FIRST_BATCH_SIZE;
const MAIN_THREAD: usize = LATE + 1;
const UNCONFIRMED: usize = MAIN_THREAD + 1;
const RESET: usize = UNCONFIRMED + 1;
const NIL_SNAPSHOT: usize = RESET + 1;
const DELIVERY_ONLY: usize = NIL_SNAPSHOT + 1;
const POLICY: usize = DELIVERY_ONLY + 1;
const RESET_POLICY: usize = POLICY + 1;
const SLOW_REMOVAL: usize = RESET_POLICY + 1;
const NOTIFICATION_COUNT: usize = SLOW_REMOVAL + 1;

static ENTRIES: LazyLock<Mutex<Vec<Option<Arc<pending_guard::PendingEntry>>>>> =
    LazyLock::new(|| Mutex::new(vec![None; NOTIFICATION_COUNT]));
static FETCHES: AtomicUsize = AtomicUsize::new(0);
static FETCHED_ON_MAIN: AtomicBool = AtomicBool::new(false);
static RETURN_NIL_SNAPSHOT: AtomicBool = AtomicBool::new(false);
static MAIN_SEND_RETURNED: AtomicBool = AtomicBool::new(false);
static RELEASE_FIRST_FETCH: (Mutex<bool>, Condvar) = (Mutex::new(false), Condvar::new());
static VISIBLE: Mutex<Vec<String>> = Mutex::new(Vec::new());

define_class!(
    #[unsafe(super(NSObject))]
    struct TestCenter;

    impl TestCenter {
        #[unsafe(method_id(defaultUserNotificationCenter))]
        fn default_center() -> Retained<Self> {
            unsafe { msg_send![Self::class(), new] }
        }

        #[unsafe(method(deliverNotification:))]
        fn deliver(&self, notification: &NSUserNotification) {
            let identifier = notification.identifier().unwrap();
            let index = uuid::Uuid::parse_str(&identifier.to_string()).unwrap().as_bytes()[15] as usize;
            if index != UNCONFIRMED {
                VISIBLE.lock().unwrap().push(identifier.to_string());
                let delegate_class = AnyClass::get(c"NotificationCenterDelegate").unwrap();
                unsafe {
                    let delegate: Retained<AnyObject> = msg_send![delegate_class, sharedDelegate];
                    let _: () = msg_send![&*delegate, userNotificationCenter: self didDeliverNotification: notification];
                }
            }
        }

        #[unsafe(method(scheduleNotification:))]
        fn schedule(&self, _notification: &NSUserNotification) {}

        #[unsafe(method(setDelegate:))]
        fn set_delegate(&self, _delegate: *mut AnyObject) {}

        #[unsafe(method(removeDeliveredNotification:))]
        fn remove(&self, notification: &NSUserNotification) {
            let identifier = notification.identifier().unwrap().to_string();
            VISIBLE.lock().unwrap().retain(|id| *id != identifier);
        }

        #[unsafe(method_id(deliveredNotifications))]
        fn snapshot(&self) -> Option<Retained<NSArray<NSUserNotification>>> {
            if NSThread::isMainThread_class() {
                FETCHED_ON_MAIN.store(true, SeqCst);
            }
            let identifiers = VISIBLE.lock().unwrap().clone();
            if FETCHES.fetch_add(1, SeqCst) == 0 {
                let (lock, ready) = &RELEASE_FIRST_FETCH;
                let _ = ready
                    .wait_timeout_while(lock.lock().unwrap(), Duration::from_secs(8), |ready| !*ready)
                    .unwrap();
            }
            if RETURN_NIL_SNAPSHOT.swap(false, SeqCst) {
                None
            } else {
                let notifications: Vec<_> = identifiers.iter().map(|id| notification(id)).collect();
                Some(NSArray::from_retained_slice(&notifications))
            }
        }
    }

    unsafe impl NSObjectProtocol for TestCenter {}
);

fn notification(identifier: &str) -> Retained<NSUserNotification> {
    let notification = NSUserNotification::new();
    notification.setIdentifier(Some(&NSString::from_str(identifier)));
    notification
}

fn notification_id(index: usize) -> [u8; 16] {
    let mut id = [0; 16];
    id[15] = index.try_into().unwrap();
    id
}

fn insert_pending(id: [u8; 16], should_wait: bool) -> Arc<pending_guard::PendingEntry> {
    let entry = Arc::new(pending_guard::PendingEntry {
        result: Mutex::new(NotificationResponse::None),
        done: AtomicBool::new(!should_wait),
        condvar: Condvar::new(),
        delivered: Mutex::new(false),
        delivered_cv: Condvar::new(),
    });
    pending_guard::pending()
        .lock()
        .unwrap()
        .insert(id, Arc::clone(&entry));
    entry
}

fn send(index: usize, should_wait: bool, options: &[(&str, &str)]) {
    let id = notification_id(index);
    let entry = insert_pending(id, should_wait);
    ENTRIES.lock().unwrap()[index] = Some(Arc::clone(&entry));
    let _guard = pending_guard::PendingGuard { id };
    let keys: Vec<_> = options
        .iter()
        .map(|(key, _)| NSString::from_str(key))
        .collect();
    let values: Vec<_> = options
        .iter()
        .map(|(_, value)| NSString::from_str(value))
        .collect();
    let keys: Vec<_> = keys.iter().map(|key| &**key).collect();
    let options = NSDictionary::from_retained_objects(&keys, &values);
    let title = NSString::from_str("Test");
    let subtitle = NSString::new();
    let message = NSString::from_str("Dismissal polling");
    unsafe {
        sendNotification(
            &*title,
            &*subtitle,
            &*message,
            &*options,
            id.as_ptr(),
            Bool::new(should_wait),
        );
    }
    drop(entry);
}

fn send_waiting(index: usize) -> thread::JoinHandle<()> {
    thread::spawn(move || autoreleasepool(|_| send(index, true, &[])))
}

fn entry(index: usize) -> Arc<pending_guard::PendingEntry> {
    Arc::clone(ENTRIES.lock().unwrap()[index].as_ref().unwrap())
}

fn has_entry(index: usize) -> bool {
    ENTRIES.lock().unwrap()[index].is_some()
}

fn is_done(index: usize) -> bool {
    entry(index).done.load(SeqCst)
}

fn response(index: usize) -> NotificationResponse {
    entry(index).result.lock().unwrap().clone()
}

fn delivered(index: usize) -> bool {
    ENTRIES.lock().unwrap()[index]
        .as_ref()
        .is_some_and(|entry| *entry.delivered.lock().unwrap())
}

fn run_for(seconds: f64) {
    NSRunLoop::currentRunLoop().runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(seconds));
}

#[track_caller]
fn spin_until(mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(8);
    while !condition() && Instant::now() < deadline {
        run_for(0.01);
    }
    assert!(condition(), "timed out waiting for notification state");
}

unsafe extern "C" fn send_on_main(_context: *mut c_void) {
    send(MAIN_THREAD, true, &[]);
    MAIN_SEND_RETURNED.store(true, SeqCst);
}

type SystemUptimeFn = unsafe extern "C" fn(*mut AnyObject, Sel) -> f64;

static REAL_SYSTEM_UPTIME: OnceLock<SystemUptimeFn> = OnceLock::new();
static CLOCK_OFFSET: AtomicU64 = AtomicU64::new(0);

unsafe extern "C" fn fake_system_uptime(this: *mut AnyObject, cmd: Sel) -> f64 {
    let real = REAL_SYSTEM_UPTIME.get().unwrap();
    unsafe { real(this, cmd) + f64::from_bits(CLOCK_OFFSET.load(SeqCst)) }
}

fn advance_clock(seconds: f64) {
    let offset = f64::from_bits(CLOCK_OFFSET.load(SeqCst)) + seconds;
    CLOCK_OFFSET.store(offset.to_bits(), SeqCst);
}

fn install_fake_center() {
    let selector = sel!(defaultUserNotificationCenter);
    let real = NSUserNotificationCenter::class()
        .class_method(selector)
        .unwrap();
    let fake = TestCenter::class().class_method(selector).unwrap();
    unsafe { real.exchange_implementation(fake) };
    unsafe { setupDelegate() };

    // `processInfo` is a private subclass that overrides `systemUptime`, so swizzle its runtime class.
    let info: Retained<AnyObject> =
        unsafe { msg_send![AnyClass::get(c"NSProcessInfo").unwrap(), processInfo] };
    let uptime = info.class().instance_method(sel!(systemUptime)).unwrap();
    let real: SystemUptimeFn = unsafe { std::mem::transmute(uptime.implementation()) };
    REAL_SYSTEM_UPTIME
        .set(real)
        .expect("systemUptime swizzled twice");
    let fake: Imp = unsafe { std::mem::transmute(fake_system_uptime as SystemUptimeFn) };
    unsafe { uptime.set_implementation(fake) };
}

fn dismissal_polling() {
    install_fake_center();
    send(0, false, &[("deliveryDate", "1")]);
    run_for(0.05);
    assert_eq!(
        FETCHES.load(SeqCst),
        0,
        "scheduled sends must not start polling"
    );

    let delivery_only = thread::spawn(|| {
        autoreleasepool(|_| send(DELIVERY_ONLY, false, &[("mainButtonLabel", "Open")]))
    });
    spin_until(|| delivery_only.is_finished());
    delivery_only.join().unwrap();
    assert_eq!(
        FETCHES.load(SeqCst),
        0,
        "fire-and-forget sends must not start polling"
    );

    let mut workers: Vec<_> = (0..FIRST_BATCH_SIZE).map(send_waiting).collect();
    spin_until(|| FETCHES.load(SeqCst) > 0);
    assert!(!FETCHED_ON_MAIN.load(SeqCst));

    workers.push(send_waiting(LATE));
    spin_until(|| delivered(LATE));
    run_for(0.1);
    assert_eq!(
        FETCHES.load(SeqCst),
        1,
        "late delivery must not join an old snapshot"
    );

    let timeout_started = Instant::now();
    workers.push(send_waiting(UNCONFIRMED));
    spin_until(|| has_entry(UNCONFIRMED) && is_done(UNCONFIRMED));
    assert_eq!(response(UNCONFIRMED), NotificationResponse::None);
    assert!((1.5..3.0).contains(&timeout_started.elapsed().as_secs_f64()));
    assert_eq!(FETCHES.load(SeqCst), 1);
    *RELEASE_FIRST_FETCH.0.lock().unwrap() = true;
    RELEASE_FIRST_FETCH.1.notify_one();
    spin_until(|| FETCHES.load(SeqCst) >= 2);
    assert!(!is_done(LATE));

    let before_unrelated = FETCHES.load(SeqCst);
    VISIBLE
        .lock()
        .unwrap()
        .push(uuid::Uuid::new_v4().to_string());
    spin_until(|| FETCHES.load(SeqCst) > before_unrelated);
    assert!(
        !is_done(LATE),
        "unrelated snapshots must not complete waits"
    );

    let closed_id = uuid::Uuid::from_bytes(notification_id(1))
        .to_string()
        .to_uppercase();
    let explicitly_closed = notification(&closed_id);
    let delegate_class = AnyClass::get(c"NotificationCenterDelegate").unwrap();
    unsafe {
        let delegate: Retained<AnyObject> = msg_send![delegate_class, sharedDelegate];
        let center: Retained<TestCenter> = msg_send![TestCenter::class(), new];
        let _: () = msg_send![&*delegate, userNotificationCenter: &*center didDismissAlert: &*explicitly_closed];
    }
    spin_until(|| is_done(1));
    assert_eq!(
        response(1),
        NotificationResponse::CloseButton(String::new())
    );

    let activated_id = uuid::Uuid::from_bytes(notification_id(0))
        .to_string()
        .to_uppercase();
    let activated = notification(&activated_id);
    let activation_type_key = NSString::from_str("activationType");
    unsafe {
        let number_class = AnyClass::get(c"NSNumber").unwrap();
        let activation_type: Retained<AnyObject> =
            msg_send![number_class, numberWithInteger: 1isize];
        let _: () =
            msg_send![&*activated, setValue: &*activation_type forKey: &*activation_type_key];
        let delegate: Retained<AnyObject> = msg_send![delegate_class, sharedDelegate];
        let center: Retained<TestCenter> = msg_send![TestCenter::class(), new];
        let _: () = msg_send![&*delegate, userNotificationCenter: &*center didActivateNotification: &*activated];
    }
    spin_until(|| is_done(0));
    assert_eq!(response(0), NotificationResponse::Click);

    workers.push(send_waiting(RESET));
    spin_until(|| delivered(RESET));
    VISIBLE.lock().unwrap().clear();
    spin_until(|| {
        (2..=LATE).all(|index| is_done(index) && response(index) == NotificationResponse::None)
            && is_done(RESET)
            && response(RESET) == NotificationResponse::None
    });
    assert_eq!(response(0), NotificationResponse::Click);
    assert_eq!(
        response(1),
        NotificationResponse::CloseButton(String::new())
    );

    let after_clear = FETCHES.load(SeqCst);
    run_for(0.6);
    assert_eq!(
        FETCHES.load(SeqCst),
        after_clear,
        "idle timer must stop querying"
    );

    unsafe {
        dispatch_async_f(
            ptr::addr_of!(_dispatch_main_q),
            ptr::null_mut(),
            send_on_main,
        )
    };
    workers.push(thread::spawn(|| {
        while !delivered(MAIN_THREAD) {
            thread::sleep(Duration::from_millis(1));
        }
        VISIBLE.lock().unwrap().clear();
    }));
    spin_until(|| MAIN_SEND_RETURNED.load(SeqCst));
    assert!(is_done(MAIN_THREAD));
    assert_eq!(response(MAIN_THREAD), NotificationResponse::None);
    assert!(!FETCHED_ON_MAIN.load(SeqCst));

    let before_nil = FETCHES.load(SeqCst);
    RETURN_NIL_SNAPSHOT.store(true, SeqCst);
    workers.push(send_waiting(NIL_SNAPSHOT));
    spin_until(|| {
        delivered(NIL_SNAPSHOT)
            && FETCHES.load(SeqCst) > before_nil
            && !RETURN_NIL_SNAPSHOT.load(SeqCst)
    });
    VISIBLE.lock().unwrap().clear();
    run_for(0.05);
    assert!(!is_done(NIL_SNAPSHOT), "nil is not an empty snapshot");
    spin_until(|| is_done(NIL_SNAPSHOT));
    assert_eq!(response(NIL_SNAPSHOT), NotificationResponse::None);

    workers.push(send_waiting(POLICY));
    workers.push(send_waiting(SLOW_REMOVAL));
    spin_until(|| delivered(POLICY) && delivered(SLOW_REMOVAL));
    let fast_before = FETCHES.load(SeqCst);
    run_for(2.0);
    let fast = FETCHES.load(SeqCst) - fast_before;
    assert!(
        fast >= 3,
        "fast mode must query on most ticks: {fast} queries in 2s"
    );

    advance_clock(61.0);
    let slow_before = FETCHES.load(SeqCst);
    run_for(3.0);
    let slow = FETCHES.load(SeqCst) - slow_before;
    assert!(
        (1..=2).contains(&slow),
        "slow mode must query about every 4th tick and keep polling: {slow} queries in 3s"
    );

    let removed_id = uuid::Uuid::from_bytes(notification_id(SLOW_REMOVAL))
        .to_string()
        .to_uppercase();
    VISIBLE.lock().unwrap().retain(|id| *id != removed_id);
    spin_until(|| is_done(SLOW_REMOVAL));
    assert_eq!(
        response(SLOW_REMOVAL),
        NotificationResponse::None,
        "silent removal must complete a wait in slow mode"
    );
    assert!(
        !is_done(POLICY),
        "the other slow-mode wait must stay pending"
    );

    workers.push(send_waiting(RESET_POLICY));
    spin_until(|| delivered(RESET_POLICY));
    let reset_before = FETCHES.load(SeqCst);
    run_for(2.0);
    let reset = FETCHES.load(SeqCst) - reset_before;
    assert!(
        reset >= 3,
        "a new wait must restart fast mode: {reset} queries in 2s"
    );

    VISIBLE.lock().unwrap().clear();
    spin_until(|| is_done(POLICY) && is_done(RESET_POLICY));
    assert_eq!(response(POLICY), NotificationResponse::None);
    assert_eq!(response(RESET_POLICY), NotificationResponse::None);

    for worker in workers {
        worker.join().unwrap();
    }
}

fn main() {
    let mut args = Arguments::from_args();
    args.test_threads = Some(1);
    let tests = vec![Trial::test("dismissal_polling", || {
        assert!(
            NSThread::isMainThread_class(),
            "this regression needs the process main thread"
        );
        thread::spawn(|| {
            thread::sleep(Duration::from_secs(45));
            eprintln!("dismissal polling regression exceeded its 45-second timeout");
            std::process::exit(1);
        });
        autoreleasepool(|_| dismissal_polling());
        Ok(())
    })];
    libtest_mimic::run(&args, tests).exit();
}
