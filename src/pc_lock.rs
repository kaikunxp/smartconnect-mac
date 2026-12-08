//! Service 22 (PC lock): the phone's "Lock PC" tile on macOS.
//!
//! Protocol:
//! - phone -> PC: `{"ver":"1","cmd":1}` = lock now.
//! - PC -> phone: `{"ver":"1","cmd":2,"state":1}` once locked, `{"ver":"1","cmd":2,"state":0}`
//!   once unlocked again.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::process::Command;
use tokio::sync::broadcast::error::RecvError;
use tracing::{info, warn};

use crate::server::Daemon;

pub const SERVICE_PC_LOCK: i64 = 22;

static TRACKING: AtomicBool = AtomicBool::new(false);

pub fn is_lock_request(data: &Value) -> bool {
    data.get("cmd").and_then(Value::as_i64) == Some(1)
}

pub fn state_msg(locked: bool) -> Value {
    json!({ "ver": "1", "cmd": 2, "state": i32::from(locked) })
}

async fn is_screen_locked() -> Option<bool> {
    // Check macOS WindowServer console session lock state via python/ioreg/python3 or swift-less ioreg.
    let out = Command::new("ioreg")
        .args(["-n", "Root", "-d1", "-a"])
        .output()
        .await
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    if text.contains("<key>CGSSessionScreenIsLocked</key>\n\t\t<true/>")
        || text.contains("CGSSessionScreenIsLocked</key>\n\t<true/>")
        || text.contains("CGSSessionScreenIsLocked\" = Yes")
    {
        return Some(true);
    }
    Some(false)
}

async fn lock_macos(lock_command: Option<&str>) -> Result<(), String> {
    let mut cmd = if let Some(c) = lock_command {
        let mut cmd = Command::new("sh");
        cmd.args(["-c", c]);
        cmd
    } else {
        // Trigger macOS lock screen immediately (pmset displaysleepnow respects Require Password).
        let mut cmd = Command::new("pmset");
        cmd.arg("displaysleepnow");
        cmd
    };
    let out = cmd.output().await.map_err(|e| format!("failed to run lock command: {e}"))?;
    if out.status.success() {
        Ok(())
    } else {
        Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }
}

pub async fn run(daemon: std::sync::Arc<Daemon>, lock_command: Option<String>) {
    let mut rx = daemon.from_phone.subscribe();
    loop {
        let (svc, data) = match rx.recv().await {
            Ok(m) => m,
            Err(RecvError::Lagged(_)) => continue,
            Err(RecvError::Closed) => return,
        };
        if svc != SERVICE_PC_LOCK || !is_lock_request(&data) {
            continue;
        }
        info!("pc_lock: phone requested lock");
        if let Err(e) = lock_macos(lock_command.as_deref()).await {
            warn!("pc_lock: failed to lock Mac: {e}");
            let _ = daemon.to_phone.send((SERVICE_PC_LOCK, state_msg(false)));
            continue;
        }
        let _ = daemon.to_phone.send((SERVICE_PC_LOCK, state_msg(true)));
        if TRACKING.swap(true, Ordering::SeqCst) {
            continue;
        }
        let d = daemon.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(3)).await;
            loop {
                tokio::time::sleep(Duration::from_secs(2)).await;
                if matches!(is_screen_locked().await, Some(false)) {
                    info!("pc_lock: Mac unlocked");
                    let _ = d.to_phone.send((SERVICE_PC_LOCK, state_msg(false)));
                    break;
                }
            }
            TRACKING.store(false, Ordering::SeqCst);
        });
    }
}
