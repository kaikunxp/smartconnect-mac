//! Phone notifications → macOS desktop notifications (bridged via local_events to the SwiftUI app).
//!
//! Keeps all protocol parsing, coalescing, deduplication, and per-app mute list (`notif-mute.json`)
//! from smartconnect-Linux, and emits structured local events on `SERVICE_LOCAL_EVENTS` so the
//! native macOS app delivers real `UNUserNotificationCenter` banners with inline Quick Reply and
//! action buttons.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::Result;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde_json::{Value, json};
use tokio::sync::broadcast;
use tracing::{debug, info};

use crate::proto::SERVICE_LOCAL_EVENTS;
use crate::status::runtime_dir;

pub const SERVICE_NOTIFY: i64 = 5;
pub const SERVICE_NOTIFY_WIDGET: i64 = 37;
const TYPE_CUSTOM_VIEW: i64 = 7;
const BODY_MAX_CHARS: usize = 600;
const UPDATE_MIN_INTERVAL: Duration = Duration::from_millis(1000);

/// A message for the phone: (serviceId, data).
pub type PhoneCommand = (i64, Value);

pub struct Notifier {
    app_icon_cache: Mutex<IconDirCache>,
    image_hashes: Mutex<HashMap<String, ([u8; 32], String)>>,
    #[allow(dead_code)]
    to_phone: broadcast::Sender<PhoneCommand>,
    last: Mutex<HashMap<String, (u64, Instant)>>,
    pending: Mutex<HashMap<String, (i64, Value)>>,
    local_events: broadcast::Sender<PhoneCommand>,
}

#[derive(Default)]
struct IconDirCache {
    mtime: Option<std::time::SystemTime>,
    by_pkg: HashMap<String, Option<String>>,
}

impl Notifier {
    pub async fn new(
        to_phone: broadcast::Sender<PhoneCommand>,
        local_events: broadcast::Sender<PhoneCommand>,
    ) -> Result<Arc<Self>> {
        Ok(Arc::new(Self {
            app_icon_cache: Mutex::default(),
            image_hashes: Mutex::default(),
            to_phone,
            last: Mutex::default(),
            pending: Mutex::default(),
            local_events,
        }))
    }

    fn cached_app_icon_for(&self, pkg: &str) -> Option<String> {
        let dir = smartconnect_fex::icons::default_cache_dir();
        let mtime = std::fs::metadata(&dir).ok().and_then(|m| m.modified().ok());
        {
            let cache = self.app_icon_cache.lock().unwrap();
            if cache.mtime == mtime {
                if let Some(hit) = cache.by_pkg.get(pkg) {
                    return hit.clone();
                }
            }
        }
        let found = cached_app_icon(&dir, pkg);
        let mut cache = self.app_icon_cache.lock().unwrap();
        if cache.mtime != mtime {
            cache.mtime = mtime;
            cache.by_pkg.clear();
        }
        cache.by_pkg.insert(pkg.to_owned(), found.clone());
        found
    }

    fn save_image_cached(&self, name: &str, field: Option<&Value>) -> Option<String> {
        use sha2::{Digest, Sha256};
        let raw = field?.as_str()?;
        if raw.trim().is_empty() {
            return None;
        }
        let sha: [u8; 32] = Sha256::digest(raw.as_bytes()).into();
        if let Some((prev, path)) = self.image_hashes.lock().unwrap().get(name) {
            if *prev == sha && std::path::Path::new(path).exists() {
                return Some(path.clone());
            }
        }
        let path = save_image(name, field)?;
        self.image_hashes.lock().unwrap().insert(name.to_owned(), (sha, path.clone()));
        Some(path)
    }

    /// Shows a plain notification from the daemon itself (forwarded to the macOS app).
    pub async fn notify_local(&self, summary: &str, body: &str) {
        let _ = self.local_events.send((
            SERVICE_LOCAL_EVENTS,
            json!({
                "event": "local_notification",
                "summary": summary,
                "body": body,
            }),
        ));
    }

    /// Handles one svc 5/37 frame from the phone.
    pub async fn handle(self: &Arc<Self>, service_id: i64, n: &Value) {
        let Some(key) = n.get("key").and_then(Value::as_str) else { return };
        match n.get("event").and_then(Value::as_i64) {
            Some(0 | 1) => {
                if n.get("type").and_then(Value::as_i64) == Some(TYPE_CUSTOM_VIEW) {
                    return;
                }
                let pkg = n.pointer("/data/package_name").and_then(Value::as_str).unwrap_or_default();
                if is_muted(pkg) {
                    debug!(%pkg, "notifications: muted app");
                    return;
                }
                let fp = fingerprint(n);
                let since = {
                    let last = self.last.lock().unwrap();
                    match last.get(key) {
                        Some((f, _)) if *f == fp => return,
                        Some((_, at)) => Some(at.elapsed()),
                        None => None,
                    }
                };
                match since {
                    Some(elapsed) if elapsed < UPDATE_MIN_INTERVAL => {
                        let first = self.pending.lock().unwrap().insert(key.to_owned(), (service_id, n.clone())).is_none();
                        if first {
                            let (me, key) = (self.clone(), key.to_owned());
                            tokio::spawn(async move {
                                tokio::time::sleep(UPDATE_MIN_INTERVAL - elapsed).await;
                                let next = me.pending.lock().unwrap().remove(&key);
                                if let Some((svc, frame)) = next {
                                    me.show_now(svc, &key, &frame).await;
                                }
                            });
                        }
                    }
                    _ => self.show_now(service_id, key, n).await,
                }
            }
            Some(2) => {
                self.pending.lock().unwrap().remove(key);
                self.last.lock().unwrap().remove(key);
                let _ = self.local_events.send((
                    SERVICE_LOCAL_EVENTS,
                    json!({
                        "event": "notification_removed",
                        "key": key,
                    }),
                ));
            }
            _ => {}
        }
    }

    async fn show_now(&self, service_id: i64, key: &str, n: &Value) {
        self.last.lock().unwrap().insert(key.to_owned(), (fingerprint(n), Instant::now()));
        let d = n.get("data").cloned().unwrap_or(Value::Null);
        let s = |k: &str| d.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
        let app = s("apk_name");
        let pkg = s("package_name");
        let title = first_non_empty(&[s("conversation_title"), s("title"), app.clone()]);
        let mut body = body_text(&d);
        if body.chars().count() > BODY_MAX_CHARS {
            body = body.chars().take(BODY_MAX_CHARS).collect::<String>() + "…";
        }
        let replyable = n
            .get("actions")
            .and_then(Value::as_array)
            .is_some_and(|a| a.iter().any(|a| a.get("remote_input").and_then(Value::as_bool) == Some(true)));
        let actions: Vec<Value> = n
            .get("actions")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter(|a| a.get("remote_input").and_then(Value::as_bool) != Some(true))
            .filter_map(|a| {
                let id = a.get("action_id").and_then(Value::as_i64)?;
                let label = a
                    .get("action_name")
                    .or_else(|| a.get("title"))
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .trim();
                if label.is_empty() {
                    return None;
                }
                Some(json!({ "id": id, "title": label }))
            })
            .collect();

        let safe_key = sanitize_name(key);
        let icon_path = self
            .save_image_cached(&format!("avatar-{safe_key}"), sender_avatar(n))
            .or_else(|| self.cached_app_icon_for(&pkg))
            .or_else(|| self.save_image_cached(&format!("app-{pkg}"), d.get("apk_icon").or_else(|| d.get("app_icon"))));
        let image_path = self.save_image_cached(&format!("pic-{safe_key}"), d.get("picture"));
        let is_update = n.get("event").and_then(Value::as_i64) == Some(1);
        let kind = n.get("type").and_then(Value::as_i64).unwrap_or(0);

        info!(%app, %title, replyable, is_update, kind, "notifications: forwarding to macOS Notification Center");
        let _ = self.local_events.send((
            SERVICE_LOCAL_EVENTS,
            json!({
                "event": "notification",
                "key": key,
                "service": service_id,
                "app": app,
                "pkg": pkg,
                "title": title,
                "body": body,
                "kind": kind,
                "isUpdate": is_update,
                "replyable": replyable,
                "actions": actions,
                "iconPath": icon_path,
                "imagePath": image_path,
            }),
        ));
    }
}

fn sanitize_name(s: &str) -> String {
    use sha2::{Digest, Sha256};
    let h = Sha256::digest(s.as_bytes());
    hex::encode(&h[..8])
}

fn save_image(name: &str, field: Option<&Value>) -> Option<String> {
    let raw = field?.as_str()?.trim();
    if raw.is_empty() {
        return None;
    }
    let bytes = B64.decode(raw).ok()?;
    let ext = if bytes.starts_with(&[0x89, b'P', b'N', b'G']) { "png" } else { "jpg" };
    let path = runtime_dir().join(format!("notif-{name}.{ext}"));
    std::fs::write(&path, &bytes).ok()?;
    Some(path.display().to_string())
}

pub fn click_event(service: i64, cmd: &Value) -> Option<Value> {
    if !matches!(service, SERVICE_NOTIFY | SERVICE_NOTIFY_WIDGET) || cmd.get("cmd").and_then(Value::as_i64) != Some(0) {
        return None;
    }
    let kind = match cmd.get("event").and_then(Value::as_i64) {
        Some(1) => "action",
        Some(2) => "open",
        _ => return None,
    };
    let key = cmd.get("key").and_then(Value::as_str)?;
    let action_id = cmd.pointer("/data/action_id").cloned().unwrap_or(Value::Null);
    Some(json!({
        "event": "notification_action", "kind": kind, "pkg": key_package(key)?, "key": key,
        "actionId": action_id, "service": service,
    }))
}

pub fn key_package(key: &str) -> Option<String> {
    let pkg = key.split('|').nth(1)?.trim();
    (!pkg.is_empty()).then(|| pkg.to_owned())
}

pub fn reply_command(key: &str, text: &str) -> Value {
    json!({ "cmd": 0, "event": 0, "key": key, "version": "1.0",
            "data": { "reply_content": text, "smart_reply": false } })
}

pub fn body_text(d: &Value) -> String {
    let s = |k: &str| d.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
    let strings = |k: &str| -> Vec<String> {
        d.get(k).and_then(Value::as_array).into_iter().flatten().filter_map(|v| v.as_str().map(str::to_owned)).collect()
    };
    let messages = strings("messages");
    if !messages.is_empty() {
        let persons = strings("message_persons");
        let conversation = !s("conversation_title").is_empty();
        return messages
            .iter()
            .enumerate()
            .rev()
            .take(4)
            .rev()
            .map(|(i, m)| match persons.get(i) {
                Some(p) if conversation && !p.is_empty() => format!("{p}: {m}"),
                _ => m.clone(),
            })
            .collect::<Vec<_>>()
            .join("\n");
    }
    let lines = strings("line_text");
    if !lines.is_empty() {
        return lines.join("\n");
    }
    first_non_empty(&[s("big_text"), s("content"), s("expand_summary")])
}

fn hash_value<H: std::hash::Hasher>(v: Option<&Value>, h: &mut H) {
    use std::hash::Hash;
    match v {
        None => 0u8.hash(h),
        Some(Value::Null) => 1u8.hash(h),
        Some(Value::Bool(b)) => {
            2u8.hash(h);
            b.hash(h);
        }
        Some(Value::Number(n)) => {
            3u8.hash(h);
            if let Some(i) = n.as_i64() {
                i.hash(h);
            } else if let Some(u) = n.as_u64() {
                u.hash(h);
            } else if let Some(f) = n.as_f64() {
                f.to_bits().hash(h);
            }
        }
        Some(Value::String(s)) => {
            4u8.hash(h);
            s.hash(h);
        }
        Some(Value::Array(a)) => {
            5u8.hash(h);
            a.len().hash(h);
            for item in a {
                hash_value(Some(item), h);
            }
        }
        Some(Value::Object(m)) => {
            6u8.hash(h);
            m.len().hash(h);
            for (k, val) in m {
                k.hash(h);
                hash_value(Some(val), h);
            }
        }
    }
}

fn fingerprint(n: &Value) -> u64 {
    use std::hash::Hasher;
    let d = n.get("data");
    let mut h = std::collections::hash_map::DefaultHasher::new();
    for k in ["title", "conversation_title", "content", "big_text", "expand_summary", "priority"] {
        hash_value(d.and_then(|v| v.get(k)), &mut h);
    }
    for k in ["messages", "message_persons", "line_text", "progress"] {
        hash_value(d.and_then(|v| v.get(k)), &mut h);
    }
    hash_value(n.get("actions"), &mut h);
    h.finish()
}

pub fn sender_avatar(n: &Value) -> Option<&Value> {
    let d = n.get("data")?;
    let icon = d.get("person_icon").filter(|v| v.as_str().is_some_and(|s| !s.trim().is_empty()))?;
    let messaging = n.get("type").and_then(Value::as_i64) == Some(3) || d.get("messages").is_some();
    if !messaging {
        return Some(icon);
    }
    let text = |k: &str| d.get(k).and_then(Value::as_str).unwrap_or_default().trim();
    let person = text("person_name");
    (!person.is_empty() && person == text("title")).then_some(icon)
}

fn cached_app_icon(dir: &std::path::Path, pkg: &str) -> Option<String> {
    if pkg.is_empty() || !pkg.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-')) {
        return None;
    }
    let exact = dir.join(format!("{pkg}.png"));
    if exact.is_file() {
        return Some(exact.display().to_string());
    }
    let prefix = format!("{pkg}_");
    let mut found: Vec<(bool, String)> = std::fs::read_dir(dir)
        .ok()?
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .filter_map(|name| {
            let stem = name.strip_suffix(".png")?;
            let (other_user, rest) = match stem.split_once('_') {
                Some((user, rest)) if !user.is_empty() && user.chars().all(|c| c.is_ascii_digit()) => (true, rest),
                _ => (false, stem),
            };
            let activity = rest.strip_prefix(&prefix)?;
            let first = activity.split('.').next().unwrap_or_default();
            (activity.contains('.') && !first.contains('_')).then_some((other_user, name))
        })
        .collect();
    found.sort();
    found.into_iter().next().map(|(_, name)| dir.join(name).display().to_string())
}

fn mute_file() -> PathBuf {
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME").map(|h| PathBuf::from(h).join("Library/Application Support"))
        })
        .unwrap_or_else(|| PathBuf::from("."));
    base.join("SmartConnect").join("notif-mute.json")
}

fn muted() -> &'static Mutex<HashSet<String>> {
    static MUTED: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    MUTED.get_or_init(|| {
        let set = std::fs::read(mute_file())
            .ok()
            .and_then(|b| serde_json::from_slice::<Vec<String>>(&b).ok())
            .unwrap_or_default();
        Mutex::new(set.into_iter().collect())
    })
}

pub fn is_muted(pkg: &str) -> bool {
    !pkg.is_empty() && muted().lock().unwrap().contains(pkg)
}

pub fn mute_command(v: &Value) -> Value {
    let pkg = v.get("pkg").and_then(Value::as_str).unwrap_or_default().trim();
    let mut set = muted().lock().unwrap();
    if !pkg.is_empty() {
        if v.get("mute").and_then(Value::as_bool).unwrap_or(true) {
            set.insert(pkg.to_owned());
        } else {
            set.remove(pkg);
        }
        let mut list: Vec<&String> = set.iter().collect();
        list.sort();
        let path = mute_file();
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Err(e) = std::fs::write(&path, serde_json::to_vec_pretty(&list).unwrap_or_default()) {
            return json!({ "ok": false, "message": format!("saving {}: {e}", path.display()) });
        }
    }
    let mut list: Vec<&String> = set.iter().collect();
    list.sort();
    json!({ "ok": true, "muted": list })
}

fn first_non_empty(options: &[String]) -> String {
    options.iter().find(|s| !s.trim().is_empty()).cloned().unwrap_or_default()
}
