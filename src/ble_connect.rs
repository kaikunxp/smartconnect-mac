//! Desktop-side Connect over Bluetooth LE on macOS.
//!
//! When the phone app is in the background, its Wi-Fi `/readyfor/mdns` server is stopped.
//! On macOS, BLE wake is delegated to the native CoreBluetooth helper (`smartconnect-ble` or
//! the host app's CoreBluetooth manager) when available.

use std::sync::Arc;

use anyhow::{Result, bail};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use tracing::info;

use crate::discovery;
use crate::server::Daemon;

/// Finds the paired phone by its BLE advert and writes our invite to it via `smartconnect-ble`.
pub async fn connect(daemon: &Daemon) -> Result<String> {
    let pairs: Vec<(String, String)> = {
        let store = daemon.pairing.lock().unwrap();
        store.iter().map(|(k, p)| (k.clone(), p.key.clone())).collect()
    };
    if pairs.is_empty() {
        bail!("no paired phone to wake over Bluetooth");
    }

    // Prepare the sealed invite frames for each paired phone so the CoreBluetooth helper can
    // match the phone's 0x5246 service-data nonce and write the invite to characteristic 0x0722.
    let bin = crate::helpers::binary("smartconnect-ble");
    if !bin.exists() && which_exists("smartconnect-ble").is_none() {
        bail!("macOS CoreBluetooth wake helper not installed; open Smart Connect on the phone to reconnect");
    }

    let (real_id, key) = &pairs[0];
    let frame = discovery::sealed_invite(daemon, key)?;
    let frame_b64 = B64.encode(&frame);

    info!(phone = %real_id, "ble: invoking macOS CoreBluetooth wake helper");
    let out = tokio::process::Command::new(&bin)
        .args(["wake", "--real-id", real_id, "--frame", &frame_b64])
        .output()
        .await?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!("{}", if err.is_empty() { "CoreBluetooth wake failed".into() } else { err })
    }
}

fn which_exists(name: &str) -> Option<std::path::PathBuf> {
    std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths)
            .map(|p| p.join(name))
            .find(|p| p.is_file())
    })
}

/// Watches Bluetooth adapter power state (no-op on macOS; reconnect loop handles wake).
pub async fn watch_adapter(_daemon: Arc<Daemon>) -> Result<()> {
    Ok(())
}
