//! BLE "negChannel" peripheral: the Bluetooth side of Smart Connect pairing.
//!
//! On macOS, CoreBluetooth's `CBPeripheralManager` runs inside the native Swift app (advertising
//! service 0x5246 and hosting the GATT characteristics), while `smartconnectd` obtains the Mac's
//! Bluetooth MAC address (from `SMARTCONNECT_BLE_ADDRESS` or `system_profiler SPBluetoothDataType`)
//! so the pairing QR carries `bleAddress`.

use anyhow::{Context, Result};
use tracing::info;

use crate::identity::Identity;

pub struct BleHandles {
    /// The adapter's Bluetooth MAC, which the QR advertises as `bleAddress`.
    pub address: String,
}

pub async fn start(_identity: &Identity) -> Result<BleHandles> {
    if let Ok(addr) = std::env::var("SMARTCONNECT_BLE_ADDRESS") {
        let trimmed = addr.trim().replace('-', ":").to_uppercase();
        if trimmed.len() == 17 {
            info!(address = %trimmed, "BLE address supplied by host app");
            return Ok(BleHandles { address: trimmed });
        }
    }

    let address = detect_macos_bt_address()
        .await
        .context("detecting macOS Bluetooth MAC address")?;
    info!(%address, "BLE adapter ready (macOS)");
    Ok(BleHandles { address })
}

async fn detect_macos_bt_address() -> Result<String> {
    let out = tokio::process::Command::new("system_profiler")
        .args(["SPBluetoothDataType", "-json"])
        .output()
        .await
        .context("running system_profiler SPBluetoothDataType")?;
    if !out.status.success() {
        anyhow::bail!("system_profiler exited with {}", out.status);
    }
    let val: serde_json::Value = serde_json::from_slice(&out.stdout)?;
    if let Some(arr) = val.get("SPBluetoothDataType").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(addr) = item
                .pointer("/controller_properties/controller_address")
                .and_then(|v| v.as_str())
            {
                let normalized = addr.trim().replace('-', ":").to_uppercase();
                if normalized.len() == 17 {
                    return Ok(normalized);
                }
            }
        }
    }
    anyhow::bail!("no Bluetooth controller address found in system_profiler output")
}
