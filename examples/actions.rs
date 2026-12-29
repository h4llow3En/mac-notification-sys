use mac_notification_sys::*;

fn main() {
    env_logger::init();
    let bundle = get_bundle_identifier_or_default("terminal");
    println!("{}", bundle);

    set_application(&bundle).unwrap();

    // wait for the reply
    log::info!("waiting for reply");
    let response = Notification::new()
        .title("take reply")
        .message("type something")
        .main_button(MainButton::Response(r#"you want "foobar""#))
        .send()
        .unwrap();
    handle_repsonse(response);

    // wait for close button to be clicked
    log::info!("waiting for close button");
    let response = Notification::new()
        .title("close button only")
        .message("close it well")
        .close_button("Nevermind...")
        .send()
        .unwrap();
    handle_repsonse(response);

    // wait for button
    log::info!("waiting for button");
    let response = Notification::new()
        .title("Single Action")
        .message("ok?")
        .main_button(MainButton::SingleAction("Ok"))
        .send()
        .unwrap();
    handle_repsonse(response);

    // wait for selection
    log::info!("waiting for selection");
    let response = Notification::new()
        .title("main button with drop down")
        .message("choose wisely")
        .main_button(MainButton::DropdownActions(
            "Dropdown",
            &["🔴 Red Pill", "🔵 Blue Pill"],
        ))
        .send()
        .unwrap();
    handle_repsonse(response);

    // wait for click
    log::info!("waiting for click");
    let response = Notification::new()
        .title("Click this notification")
        .message("Click the notification body to continue.")
        .wait_for_click(true)
        .send()
        .unwrap();
    handle_repsonse(response);

    // wait for dismissal
    log::info!("waiting for dismissal");
    let response = Notification::new()
        .title("This is waiting for you to dismiss it")
        .message("you can use the X button or \"Clear all\"")
        .wait_for_dismissal(true)
        .send()
        .unwrap();
    handle_repsonse(response);
}

fn handle_repsonse(response: NotificationResponse) {
    use NotificationResponse::*;

    match dbg!(response) {
        // Requires main_button to be a MainButton::SingleAction or MainButton::DropdownActions
        ActionButton(action_name) => {
            if action_name == "Action 1" {
                println!("Clicked on Action 1")
            } else if action_name == "Action 2" {
                println!("Clicked on Action 2")
            }
        }
        Click => println!("Clicked on the notification itself"),
        CloseButton(close_name) => println!(
            "Dismissed the notification with the close button called {}",
            close_name
        ),
        // Requires main_button to be a MainButton::Response
        Reply(response) => {
            println!("Replied to the notification with {}", response)
        }
        None => println!("No interaction with the notification occured"),
    };
}
