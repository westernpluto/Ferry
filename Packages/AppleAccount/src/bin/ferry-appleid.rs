//! `ferry-appleid`: signs in with a free Apple ID and writes a development certificate and
//! profiles, for Ferry's install page workflow.
//!
//! Reads a JSON request on stdin (see `ProvisionRequest`) and writes the result as JSON to
//! stdout. Messages go to stderr. When Apple asks for a two-factor code, it prints
//! `NEED_CODE` and waits for the file given in `FERRY_CODE_FILE` to appear, then reads the code
//! from it (the workflow fetches it from the install page). `FERRY_CODE_TIMEOUT` (seconds,
//! default 600) limits the wait.

use std::io::Read;
use std::time::{Duration, Instant};

fn main() {
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        fail("Couldn't read the request.");
    }
    let request: appleaccount::ProvisionRequest =
        serde_json::from_str(&input).unwrap_or_else(|e| fail(&format!("Bad request: {e}")));

    let code_file = std::env::var("FERRY_CODE_FILE").ok();
    let timeout = std::env::var("FERRY_CODE_TIMEOUT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(600u64);

    let result = appleaccount::provision(request, move |ask: appleaccount::CodeRequest| {
        let path = code_file.clone()?;
        let _ = std::fs::remove_file(&path);
        match (&ask.last_error, &ask.sms_number) {
            (Some(error), _) => {
                eprintln!("That code didn't work ({error}). Waiting for a new one.")
            }
            (None, Some(digits)) => {
                eprintln!("Apple sent a code by text message to the number ending {digits}.")
            }
            (None, None) => eprintln!("Apple sent a code to your devices."),
        }
        println!("NEED_CODE");
        let deadline = Instant::now() + Duration::from_secs(timeout);
        while Instant::now() < deadline {
            if let Ok(code) = std::fs::read_to_string(&path) {
                let _ = std::fs::remove_file(&path);
                let code: String = code.chars().filter(|c| c.is_ascii_digit()).collect();
                if !code.is_empty() {
                    return Some(code);
                }
            }
            std::thread::sleep(Duration::from_secs(2));
        }
        eprintln!("No code arrived in time.");
        None
    });

    match result {
        Ok(result) => println!("{}", serde_json::to_string(&result).unwrap_or_default()),
        Err(message) => fail(&message),
    }
}

fn fail(message: &str) -> ! {
    eprintln!("{message}");
    println!("{}", serde_json::json!({ "error": message }));
    std::process::exit(1);
}
