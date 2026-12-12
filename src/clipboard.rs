//! Clipboard service (serviceId 9) and the macOS clipboard (`pbcopy` / `pbpaste` / `osascript`).
//!
//! Protocol is identical to smartconnect-Linux: NEGO/CONFIRM handshake, inline text via
//! UPDATE_NOTIFY, and image clips via fex (service 2).

use std::net::IpAddr;
use std::process::Stdio;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::sync::broadcast;
use tracing::{info, warn};

pub const SERVICE_CLIPBOARD: i64 = 9;

const CLIP_NEGO: i64 = 1;
const CLIP_CONFIRM: i64 = 2;
const CLIP_UPDATE_NOTIFY: i64 = 3;
const CLIP_PULL: i64 = 4;
const CLIP_PULL_RESPONSE: i64 = 5;
const CLIP_CLOSE: i64 = 7;
pub const SERVICE_FILE_EX: i64 = 2;
const MAX_IMAGE_BYTES: usize = 10 * 1024 * 1024;
const CLIP_VERSION: i64 = 1;
const MAX_TEXT_CHARS: usize = 100_000;
const FEX_CMD_DOWNLOAD_FROM_PC: i64 = 1;

#[derive(Clone, Debug)]
pub struct LocalClip {
    pub id: i64,
    pub text: String,
    pub image: Option<Arc<ClipImage>>,
}

#[derive(Debug)]
pub struct ClipImage {
    pub name: String,
    pub mime: String,
    pub data: Arc<[u8]>,
}

fn image_ext(mime: &str) -> &'static str {
    match mime {
        "image/jpeg" => "jpg",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "image/bmp" => "bmp",
        _ => "png",
    }
}

#[derive(Default)]
pub struct Session {
    negotiated: bool,
}

impl Session {
    pub fn handle(&mut self, data: &Value, local: &LocalClipboard) -> Option<(i64, Value)> {
        self.handle_clipboard(data, local).map(|d| (SERVICE_CLIPBOARD, d)).or_else(|| {
            (data.get("msgId").and_then(Value::as_i64) == Some(CLIP_PULL))
                .then(|| data.pointer("/data/clipId").and_then(Value::as_i64))
                .flatten()
                .and_then(|clip_id| local.offer_current_image(clip_id))
                .map(|d| (SERVICE_FILE_EX, d))
        })
    }

    fn handle_clipboard(&mut self, data: &Value, local: &LocalClipboard) -> Option<Value> {
        match data.get("msgId").and_then(Value::as_i64)? {
            CLIP_NEGO => {
                let version = data.pointer("/data/version").and_then(Value::as_i64).unwrap_or(CLIP_VERSION);
                let version = version.min(CLIP_VERSION);
                self.negotiated = version > 0;
                Some(json!({ "msgId": CLIP_CONFIRM, "data": { "version": version } }))
            }
            CLIP_CONFIRM => {
                self.negotiated = data.pointer("/data/version").and_then(Value::as_i64).unwrap_or(0) > 0;
                None
            }
            CLIP_UPDATE_NOTIFY => {
                let Some(inner) = data.get("data") else { return None };
                if let Some(text) = inner.get("text").and_then(Value::as_str) {
                    if !text.is_empty() {
                        local.set_from_phone(text);
                    }
                    return None;
                }
                if let Some(clip_id) = pullable_image_clip(inner) {
                    info!(clip_id, "clipboard: phone copied an image; requesting it via fex");
                    return Some(json!({ "msgId": CLIP_PULL, "data": { "clipId": clip_id } }));
                }
                describe_file_clip(inner);
                None
            }
            CLIP_PULL | CLIP_PULL_RESPONSE => None,
            CLIP_CLOSE => {
                self.negotiated = false;
                None
            }
            _ => None,
        }
    }

    pub fn outgoing(&self, clip: &LocalClip) -> Option<Value> {
        if !self.negotiated {
            return None;
        }
        if let Some(img) = &clip.image {
            return Some(json!({
                "msgId": CLIP_UPDATE_NOTIFY,
                "data": {
                    "clipId": clip.id,
                    "storage": "",
                    "filelist": [{
                        "attr": 128,
                        "name": img.name,
                        "path": "",
                        "size": img.data.len() as i64,
                    }],
                }
            }));
        }
        let text: String = clip.text.chars().take(MAX_TEXT_CHARS).collect();
        Some(json!({
            "msgId": CLIP_UPDATE_NOTIFY,
            "data": { "clipId": clip.id, "text": text }
        }))
    }
}

fn pullable_image_clip(data: &Value) -> Option<i64> {
    let clip_id = data.get("clipId").and_then(Value::as_i64).filter(|id| *id > 0)?;
    let list = data.get("filelist").or_else(|| data.get("fileList")).and_then(Value::as_array)?;
    if list.len() != 1 {
        return None;
    }
    let f = &list[0];
    if f.get("attr").and_then(Value::as_i64) == Some(16) {
        return None;
    }
    let size = f.get("size").and_then(Value::as_i64).unwrap_or(0);
    if size <= 0 || size as usize > MAX_IMAGE_BYTES {
        return None;
    }
    let name = f.get("name").and_then(Value::as_str)?;
    is_image_name(name).then_some(clip_id)
}

pub struct LocalClipboard {
    next_id: AtomicI64,
    last_synced: Mutex<Option<String>>,
    last_image: Mutex<Option<[u8; 32]>>,
    current_image: Mutex<Option<(i64, Arc<ClipImage>)>>,
    changes: broadcast::Sender<LocalClip>,
    fex: smartconnect_fex::server::Registry,
    fex_endpoint: OnceLock<(u16, String)>,
}

impl LocalClipboard {
    pub fn new() -> Arc<Self> {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(1, |d| d.as_secs() as i64);
        Arc::new(Self {
            next_id: AtomicI64::new(now.max(1)),
            last_synced: Mutex::new(None),
            last_image: Mutex::new(None),
            current_image: Mutex::new(None),
            changes: broadcast::channel(16).0,
            fex: smartconnect_fex::server::Registry::default(),
            fex_endpoint: OnceLock::new(),
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<LocalClip> {
        self.changes.subscribe()
    }

    pub fn fex(&self) -> &smartconnect_fex::server::Registry {
        &self.fex
    }

    pub fn set_fex_endpoint(&self, port: u16, fingerprint: String) {
        let _ = self.fex_endpoint.set((port, fingerprint));
    }

    fn offer_current_image(&self, clip_id: i64) -> Option<Value> {
        let image = match &*self.current_image.lock().unwrap() {
            Some((id, img)) if *id == clip_id => img.clone(),
            _ => {
                warn!(clip_id, "clipboard: the phone pulled a clip that isn't our current image");
                return None;
            }
        };
        let Some((port, fingerprint)) = self.fex_endpoint.get() else {
            warn!("clipboard: no fex endpoint configured; can't send the image");
            return None;
        };
        let file = smartconnect_fex::server::OutFile {
            name: image.name.clone(),
            mime_type: image.mime.clone(),
            data: image.data.clone(),
        };
        let offer = self.fex.offer(&[file], "", "");
        info!(clip_id, bytes = image.data.len(), "clipboard: offering image over fex");
        Some(json!({
            "ver": "1.0",
            "cmd": FEX_CMD_DOWNLOAD_FROM_PC,
            "serviceId": SERVICE_CLIPBOARD,
            "requestId": offer.task_id,
            "port": port,
            "fingerprint": fingerprint,
            "token": offer.token,
            "fexId": 0,
            "autoDownload": false,
        }))
    }

    #[allow(dead_code)]
    fn local_image_changed(&self, mime: String, data: Vec<u8>) {
        if data.is_empty() || data.len() > MAX_IMAGE_BYTES {
            return;
        }
        {
            let hash = digest(&data);
            let mut last = self.last_image.lock().unwrap();
            if *last == Some(hash) {
                return;
            }
            *last = Some(hash);
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let name = format!("clipboard_{id}.{}", image_ext(&mime));
        let image = Arc::new(ClipImage { name, mime, data: data.into() });
        *self.current_image.lock().unwrap() = Some((id, image.clone()));
        info!(clip_id = id, bytes = image.data.len(), mime = %image.mime, "clipboard: macOS → phone (image)");
        let _ = self.changes.send(LocalClip { id, text: String::new(), image: Some(image) });
    }

    async fn set_image_from_phone(&self, name: &str, bytes: Vec<u8>) {
        let mime = image_mime(name);
        *self.last_image.lock().unwrap() = Some(digest(&bytes));
        match macos_copy_image(&bytes, name).await {
            Ok(()) => info!(bytes = bytes.len(), mime, "clipboard: phone → macOS (image)"),
            Err(e) => warn!("clipboard: copying image to macOS pasteboard failed: {e:#}"),
        }
    }

    fn set_from_phone(&self, text: &str) {
        *self.last_synced.lock().unwrap() = Some(text.to_owned());
        let text = text.to_owned();
        tokio::spawn(async move {
            match pbcopy(&text).await {
                Ok(()) => info!(chars = text.chars().count(), "clipboard: phone → macOS"),
                Err(e) => warn!("clipboard: pbcopy failed: {e:#}"),
            }
        });
    }

    /// Accepts a clipboard text update directly from the native macOS Swift app (`NSPasteboard`),
    /// avoiding periodic `pbpaste` subprocess polling.
    pub fn push_text(&self, text: String) {
        self.local_changed(text);
    }

    /// Accepts a clipboard image directly from the native macOS Swift app (`NSPasteboard`).
    pub fn push_image(&self, mime: String, data: Vec<u8>) {
        self.local_image_changed(mime, data);
    }

    /// Offers arbitrary files to the phone over `fex` (Share Hub / Send Files) and returns the
    /// `svc 2` (`SERVICE_FILE_EX`) offer frame to send to the phone.
    pub fn offer_files(
        &self,
        files: &[smartconnect_fex::server::OutFile],
        sender_id: &str,
        sender_name: &str,
    ) -> Option<Value> {
        let (port, fingerprint) = self.fex_endpoint.get()?;
        let offer = self.fex.offer(files, sender_id, sender_name);
        let total_bytes: usize = files.iter().map(|f| f.data.len()).sum();
        info!(files = files.len(), bytes = total_bytes, "fex: offering Share Hub files to phone");
        Some(json!({
            "ver": "1.0",
            "cmd": FEX_CMD_DOWNLOAD_FROM_PC,
            "serviceId": SERVICE_FILE_EX,
            "requestId": offer.task_id,
            "port": port,
            "fingerprint": fingerprint,
            "token": offer.token,
            "fexId": 0,
            "autoDownload": true,
        }))
    }

    fn local_changed(&self, text: String) {
        if text.is_empty() {
            return;
        }
        {
            let mut last = self.last_synced.lock().unwrap();
            if last.as_deref() == Some(text.as_str()) {
                return;
            }
            *last = Some(text.clone());
        }
        let clip = LocalClip { id: self.next_id.fetch_add(1, Ordering::Relaxed), text, image: None };
        info!(clip_id = clip.id, chars = clip.text.chars().count(), "clipboard: macOS → phone");
        let _ = self.changes.send(clip);
    }

    /// Follows the macOS pasteboard via `pbpaste` polling.
    pub async fn watch(self: Arc<Self>) -> Result<()> {
        // Seed initial clipboard so we don't blast existing content on daemon startup.
        if let Ok(initial) = pbpaste().await {
            if !initial.is_empty() {
                *self.last_synced.lock().unwrap() = Some(initial);
            }
        }
        let mut tick = tokio::time::interval(Duration::from_millis(500));
        loop {
            tick.tick().await;
            if let Ok(text) = pbpaste().await {
                if !text.is_empty() {
                    self.local_changed(text);
                }
            }
        }
    }
}

async fn pbpaste() -> Result<String> {
    let out = Command::new("pbpaste")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .await
        .context("running pbpaste")?;
    if !out.status.success() {
        anyhow::bail!("pbpaste exited with {}", out.status);
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

async fn pbcopy(text: &str) -> Result<()> {
    let mut child = Command::new("pbcopy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting pbcopy")?;
    let mut stdin = child.stdin.take().context("pbcopy stdin")?;
    stdin.write_all(text.as_bytes()).await?;
    drop(stdin);
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "pbcopy exited with {status}");
    Ok(())
}

async fn macos_copy_image(bytes: &[u8], name: &str) -> Result<()> {
    let ext = name.rsplit('.').next().unwrap_or("png").to_ascii_lowercase();
    let path = crate::status::runtime_dir().join(format!("clipboard-in.{ext}"));
    tokio::fs::write(&path, bytes).await?;
    let class = match ext.as_str() {
        "jpg" | "jpeg" => "JPEG picture",
        _ => "«class PNGf»",
    };
    let script = format!("set the clipboard to (read (POSIX file \"{}\") as {class})", path.display());
    let status = Command::new("osascript")
        .args(["-e", &script])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .await
        .context("running osascript to copy image")?;
    anyhow::ensure!(status.success(), "osascript exited with {status}");
    Ok(())
}

fn image_mime(name: &str) -> &'static str {
    match name.rsplit('.').next().map(str::to_ascii_lowercase).as_deref() {
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        Some("bmp") => "image/bmp",
        Some("heic" | "heif") => "image/heic",
        Some("tif" | "tiff") => "image/tiff",
        _ => "image/jpeg",
    }
}

pub fn on_file_ex(phone: IpAddr, data: &Value, local: Arc<LocalClipboard>) {
    if data.get("serviceId").and_then(Value::as_i64) != Some(SERVICE_CLIPBOARD) {
        return;
    }
    let port = data.get("port").and_then(Value::as_u64).and_then(|p| u16::try_from(p).ok()).filter(|p| *p > 0);
    let fingerprint = data.get("fingerprint").and_then(Value::as_str).filter(|f| !f.is_empty());
    let (Some(port), Some(fingerprint)) = (port, fingerprint) else {
        warn!("clipboard: the phone's image offer has no port or fingerprint");
        return;
    };
    let offer = smartconnect_fex::client::Offer {
        host: phone,
        port,
        fingerprint: fingerprint.to_owned(),
        token: data.get("token").and_then(Value::as_str).unwrap_or_default().to_owned(),
    };
    tokio::spawn(async move {
        match fetch_image(&offer).await {
            Ok((name, bytes)) => local.set_image_from_phone(&name, bytes).await,
            Err(e) => warn!("clipboard: fetching the phone's image failed: {e:#}"),
        }
    });
}

async fn fetch_image(offer: &smartconnect_fex::client::Offer) -> Result<(String, Vec<u8>)> {
    let pulled = smartconnect_fex::client::pull(offer, MAX_IMAGE_BYTES + 1024 * 1024).await?;
    let entries = smartconnect_fex::zip::read_all(&pulled.archive)?;
    let entry = entries.into_iter().find(|e| is_image_name(&e.name)).context("the transfer holds no image")?;
    Ok((entry.name, entry.data))
}

fn describe_file_clip(data: &Value) {
    let list = data.get("filelist").or_else(|| data.get("fileList")).and_then(Value::as_array);
    let Some(list) = list else {
        return;
    };
    info!(files = list.len(), "clipboard: phone copied non-image files (ignored)");
}

fn is_image_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    [".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".heic", ".heif", ".tif", ".tiff"]
        .iter()
        .any(|ext| lower.ends_with(ext))
}

fn digest(bytes: &[u8]) -> [u8; 32] {
    use sha2::Digest;
    sha2::Sha256::digest(bytes).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nego_is_confirmed_and_enables_sending() {
        let local = LocalClipboard::new();
        let mut s = Session::default();
        let clip = LocalClip { id: 5, text: "hi".into(), image: None };
        assert!(s.outgoing(&clip).is_none());
        let confirm = s.handle(&json!({ "msgId": 1, "data": { "version": 1 } }), &local).unwrap();
        assert_eq!(confirm, (9, json!({ "msgId": 2, "data": { "version": 1 } })));
        assert_eq!(s.outgoing(&clip).unwrap(), json!({ "msgId": 3, "data": { "clipId": 5, "text": "hi" } }));
        assert!(s.handle(&json!({ "msgId": 7, "data": { "code": 0, "reason": "" } }), &local).is_none());
        assert!(s.outgoing(&clip).is_none());
    }

    #[test]
    fn own_copies_are_not_echoed() {
        let local = LocalClipboard::new();
        let mut rx = local.subscribe();
        *local.last_synced.lock().unwrap() = Some("from phone".into());
        local.local_changed("from phone".into());
        assert!(rx.try_recv().is_err());
        local.local_changed("typed on mac".into());
        assert_eq!(rx.try_recv().unwrap().text, "typed on mac");
    }

    #[test]
    fn an_image_is_announced_then_offered_on_pull() {
        let local = LocalClipboard::new();
        local.set_fex_endpoint(52020, "ab".repeat(32));
        let mut rx = local.subscribe();
        local.local_image_changed("image/png".into(), b"\x89PNG fake".to_vec());
        let clip = rx.try_recv().unwrap();
        let img = clip.image.clone().expect("an image clip");
        let mut s = Session { negotiated: true };
        let out = s.outgoing(&clip).unwrap();
        assert_eq!(out["data"]["filelist"][0], json!({ "attr": 128, "name": img.name, "path": "", "size": 9 }));
        let pull = json!({ "msgId": 4, "data": { "clipId": clip.id } });
        let (svc, fex) = s.handle(&pull, &local).expect("an offer");
        assert_eq!(svc, 2);
        assert_eq!(fex["fingerprint"], "ab".repeat(32));
    }

    #[test]
    fn image_mime_types() {
        assert_eq!(image_mime("Screenshot_2026.PNG"), "image/png");
        assert_eq!(image_mime("IMG_1.jpg"), "image/jpeg");
        assert_eq!(image_mime("x.webp"), "image/webp");
        assert_eq!(image_mime("noext"), "image/jpeg");
    }

    #[test]
    fn long_text_is_truncated_to_the_phone_limit() {
        let s = Session { negotiated: true };
        let clip = LocalClip { id: 1, text: "é".repeat(MAX_TEXT_CHARS + 10), image: None };
        let out = s.outgoing(&clip).unwrap();
        assert_eq!(out["data"]["text"].as_str().unwrap().chars().count(), MAX_TEXT_CHARS);
    }
}
