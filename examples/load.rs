use std::thread::JoinHandle;

use mac_notification_sys::*;
use objc2_foundation::{NSDate, NSRunLoop};

fn main() {
    let bundle = get_bundle_identifier_or_default("zed");
    set_application(&bundle).unwrap();

    let handles: Vec<_> = (0..340)
        .map(|i| {
            std::thread::spawn(move || {
                send_notification(
                    &format!("Dismiss poll stress {i}"),
                    Some("Leave these notifications unclicked"),
                    "Clear these later from Notification Center",
                    Some(Notification::new().main_button(MainButton::SingleAction("OK"))),
                )
                .unwrap()
            })
        })
        .collect();

    // Keep callbacks and the notification dismissal poll running while waiters block.
    let run_loop = NSRunLoop::mainRunLoop();
    while handles.iter().any(|handle| !handle.is_finished()) {
        run_loop.runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(0.1));
    }

    for response in handles
        .into_iter()
        .map(JoinHandle::join)
        .filter_map(Result::ok)
        .enumerate()
        .filter(|(_, r)| r.has_content())
    {
        println!("{:?}", response);
    }
}
