//! smartconnect-display: native macOS Wireless Second Display (Smart Connect service 202).
//!
//! Captures the Mac display with AVFoundation (`avfvideosrc capture-screen=true`), encodes H.264
//! with Apple VideoToolbox (`vtenc_h264_hw` / `vtenc_h264`), streams over WebRTC (`webrtcbin`)
//! to the Motorola phone, and injects touch/mouse/keyboard packets from `touchDataChannel` via
//! CoreGraphics (`CGEvent`).

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow};
use gst::glib;
use gst::prelude::*;
use serde_json::{Value, json};

const SERVICE_DISPLAY: i64 = 202;
static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn macos_create_virtual_display(width: u32, height: u32, fps: u32) -> std::ffi::c_int;
    fn macos_destroy_virtual_display();
    fn macos_display_bounds(out_x: *mut f64, out_y: *mut f64, out_w: *mut f64, out_h: *mut f64);
    fn macos_inject_mouse_abs(x: f64, y: f64, kind: std::ffi::c_int, button: std::ffi::c_int);
    fn macos_inject_mouse_rel(dx: f64, dy: f64, kind: std::ffi::c_int, button: std::ffi::c_int);
    fn macos_inject_scroll(delta_y: f64);
    fn macos_inject_key(mac_keycode: u16, down: std::ffi::c_int);
}

fn runtime_dir() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir)
}

fn daemon_socket() -> PathBuf {
    runtime_dir().join("smartconnectd.sock")
}

fn pid_file() -> PathBuf {
    runtime_dir().join("smartconnect-display.pid")
}

struct Daemon {
    cmd: Mutex<UnixStream>,
}

impl Daemon {
    fn connect() -> Result<Arc<Self>> {
        let cmd = UnixStream::connect(daemon_socket()).context("is smartconnectd running?")?;
        let drain = cmd.try_clone()?;
        std::thread::spawn(move || {
            for line in BufReader::new(drain).lines().map_while(Result::ok) {
                if line.contains("\"ok\":false") {
                    eprintln!("daemon: {line}");
                }
            }
        });
        Ok(Arc::new(Daemon { cmd: Mutex::new(cmd) }))
    }

    fn send202(&self, cmd: i64, session_id: i64, data: Value) {
        let payload = json!({
            "ver": "1",
            "cmd": cmd,
            "data": data,
            "sessionId": session_id,
        });
        let line = json!({ "cmd": "send", "service": SERVICE_DISPLAY, "data": payload }).to_string() + "\n";
        if let Err(e) = self.cmd.lock().unwrap().write_all(line.as_bytes()) {
            eprintln!("display: daemon write failed: {e}");
        }
    }
}

fn daemon_pc_address() -> Option<String> {
    let mut s = UnixStream::connect(daemon_socket()).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    s.write_all(b"status\n").ok()?;
    let mut line = String::new();
    BufReader::new(s).read_line(&mut line).ok()?;
    let v: Value = serde_json::from_str(&line).ok()?;
    v.get("pcAddress").and_then(Value::as_str).map(str::to_owned)
}

fn parse_inner(msg: &Value) -> Value {
    match msg.get("data") {
        Some(Value::String(s)) => serde_json::from_str(s).unwrap_or(Value::String(s.clone())),
        Some(v) => v.clone(),
        None => Value::Null,
    }
}

fn pick_encoder(bitrate_kbps: u32) -> String {
    // x264enc zerolatency/ultrafast supports exact H.264 `constrained-baseline` / `main` profiles
    // required by Motorola's WebRTC decoder (vtenc_h264_hw fails caps negotiation on constrained-baseline)
    // and encodes 1080p60 in ~2ms on Apple Silicon.
    if gst::ElementFactory::find("x264enc").is_some() {
        return format!(
            "x264enc tune=zerolatency speed-preset=ultrafast key-int-max=30 bitrate={bitrate_kbps}"
        );
    }
    if gst::ElementFactory::find("vtenc_h264_hw").is_some() {
        return format!(
            "vtenc_h264_hw realtime=true allow-frame-reordering=false max-keyframe-interval=30 bitrate={bitrate_kbps}"
        );
    }
    format!(
        "vtenc_h264 realtime=true allow-frame-reordering=false max-keyframe-interval=30 bitrate={bitrate_kbps}"
    )
}

/// Picks the phone's offered H.264 payload type: prefers packetization-mode=1 + constrained baseline.
fn pick_h264(sdp: &str) -> Option<(u32, String)> {
    let mut cands: Vec<(u32, String, bool)> = Vec::new();
    for l in sdp.lines() {
        if let Some(r) = l.strip_prefix("a=rtpmap:") {
            if r.contains(" H264/90000") {
                if let Some(pt) = r.split(' ').next().and_then(|p| p.parse().ok()) {
                    cands.push((pt, String::new(), false));
                }
            }
        }
    }
    for l in sdp.lines() {
        if let Some(r) = l.strip_prefix("a=fmtp:") {
            let (pt, params) = r.split_once(' ').unwrap_or((r, ""));
            if let Some(c) = cands.iter_mut().find(|c| c.0.to_string() == pt) {
                c.2 = params.contains("packetization-mode=1");
                c.1 = params
                    .split(';')
                    .find_map(|p| p.trim().strip_prefix("profile-level-id="))
                    .unwrap_or("")
                    .to_owned();
            }
        }
    }
    let cb = |c: &&(u32, String, bool)| c.2 && (c.1.starts_with("42e0") || c.1.starts_with("42c0"));
    cands
        .iter()
        .find(cb)
        .or_else(|| cands.iter().find(|c| c.2))
        .or_else(|| cands.first())
        .map(|c| (c.0, c.1.clone()))
}

/// Keeps only payload type `keep` in the video m-line so webrtcbin negotiates H.264 cleanly.
fn video_only_pt(sdp: &str, keep: u32) -> String {
    let lines: Vec<&str> = sdp.split("\r\n").flat_map(|l| l.split('\n')).collect();
    let pt_of = |l: &str| -> Option<String> {
        ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"]
            .iter()
            .find_map(|p| l.strip_prefix(p))
            .and_then(|r| r.split(' ').next())
            .map(str::to_owned)
    };
    let keep_s = keep.to_string();
    let mut out = Vec::new();
    let mut in_video = false;
    for l in lines {
        if l.starts_with("m=") {
            in_video = l.starts_with("m=video");
            if in_video {
                let parts: Vec<&str> = l.split(' ').collect();
                if parts.len() >= 3 {
                    out.push(format!("{} {}", parts[..3].join(" "), keep_s));
                    continue;
                }
            }
        } else if in_video {
            if l.starts_with("a=extmap:") && l.contains("video-orientation") {
                continue;
            }
            if pt_of(l).is_some_and(|pt| pt != keep_s) {
                continue;
            }
        }
        out.push(l.to_owned());
    }
    out.join("\r\n")
}

/// Requests a webrtcbin sink pad WITH caps and marks its transceiver sendonly so it matches the
/// phone's recvonly video m-line instead of negotiating `a=inactive`.
fn sendonly_pad(webrtc: &gst::Element, caps: &gst::Caps) -> Result<gst::Pad> {
    let templ = webrtc.pad_template("sink_%u").context("no sink_%u template")?;
    let pad = webrtc.request_pad(&templ, None, Some(caps)).context("webrtcbin refused a sink pad")?;
    let trans = pad.property::<gst_webrtc::WebRTCRTPTransceiver>("transceiver");
    trans.set_property("direction", gst_webrtc::WebRTCRTPTransceiverDirection::Sendonly);
    trans.set_property("codec-preferences", caps);
    Ok(pad)
}

/// Taps raw SCTP payloads on `sctpdec` because Motorola phones send binary input packets with
/// SCTP PPID 51 (STRING), which webrtcbin's `on-message-string` truncates at the first NUL byte.
fn tap_sctp(webrtc: &gst::Element) {
    let Some(bin) = webrtc.downcast_ref::<gst::Bin>() else { return };
    bin.connect_element_added(move |_, el| {
        if el.factory().is_none_or(|f| f.name() != "sctpdec") {
            return;
        }
        el.connect_pad_added(move |_, pad| {
            if pad.direction() != gst::PadDirection::Src {
                return;
            }
            pad.add_probe(gst::PadProbeType::BUFFER, move |_, info| {
                if let Some(map) = info.buffer().and_then(|b| b.map_readable().ok()) {
                    let b = map.as_slice();
                    let dcep_open = b.first() == Some(&3) && b.windows(16).any(|w| w == b"touchDataChannel");
                    if !dcep_open {
                        handle_input_packet(b);
                    }
                }
                gst::PadProbeReturn::Ok
            });
        });
    });
}

#[derive(Default)]
struct SigState {
    answered: bool,
    mids: Vec<String>,
    pending_local: Vec<(u32, String)>,
    held_udp: Vec<(u32, String)>,
    offered: usize,
}

fn send_local_candidate(d: &Daemon, sid: i64, mids: &[String], mline: u32, cand: &str) {
    let mid = mids.get(mline as usize).cloned().unwrap_or_else(|| mline.to_string());
    let nested = json!({
        "id": mid,
        "label": mline,
        "candidate": cand,
    })
    .to_string();
    d.send202(2, sid, json!({ "candidate": nested, "messageType": "candidate" }));
}

fn android_to_mac_keycode(android: i32) -> Option<u16> {
    // Common Android KEYCODE_* → macOS virtual keycodes (Carbon/HIToolbox).
    let code = match android {
        29 => 0x00, // A
        30 => 0x0B, // B
        31 => 0x08, // C
        32 => 0x02, // D
        33 => 0x0E, // E
        34 => 0x03, // F
        35 => 0x05, // G
        36 => 0x04, // H
        37 => 0x22, // I
        38 => 0x26, // J
        39 => 0x28, // K
        40 => 0x25, // L
        41 => 0x2E, // M
        42 => 0x2D, // N
        43 => 0x1F, // O
        44 => 0x23, // P
        45 => 0x0C, // Q
        46 => 0x0F, // R
        47 => 0x01, // S
        48 => 0x11, // T
        49 => 0x20, // U
        50 => 0x09, // V
        51 => 0x0D, // W
        52 => 0x07, // X
        53 => 0x10, // Y
        54 => 0x06, // Z
        7 => 0x1D,  // 0
        8 => 0x12,  // 1
        9 => 0x13,  // 2
        10 => 0x14, // 3
        11 => 0x15, // 4
        12 => 0x17, // 5
        13 => 0x16, // 6
        14 => 0x1A, // 7
        15 => 0x1C, // 8
        16 => 0x19, // 9
        66 => 0x24, // Return
        67 => 0x33, // BackSpace
        61 => 0x30, // Tab
        62 => 0x31, // Space
        111 => 0x35,// Escape
        19 => 0x7E, // Up
        20 => 0x7D, // Down
        21 => 0x7B, // Left
        22 => 0x7C, // Right
        55 => 0x2B, // Comma
        56 => 0x2F, // Period
        76 => 0x2C, // Slash
        69 => 0x1B, // Minus
        70 => 0x18, // Equals
        59 => 0x38, // Shift_L
        60 => 0x3C, // Shift_R
        113 => 0x3B,// Ctrl_L
        57 => 0x3A, // Alt_L
        _ => return None,
    };
    Some(code)
}

#[cfg(target_os = "macos")]
fn handle_input_packet(bytes: &[u8]) {
    if bytes.len() < 8 {
        return;
    }
    let u32_le = |off: usize| u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap());
    let i32_le = |off: usize| i32::from_le_bytes(bytes[off..off + 4].try_into().unwrap());
    let u16_le = |off: usize| u16::from_le_bytes(bytes[off..off + 2].try_into().unwrap());
    let f32_le = |off: usize| f32::from_le_bytes(bytes[off..off + 4].try_into().unwrap());

    let pkt_type = u32_le(0);
    match pkt_type {
        // TOUCH (0)
        0 if bytes.len() >= 28 => {
            let x = i32_le(8) as f64;
            let y = i32_le(12) as f64;
            let res_x = (i32_le(16).max(1)) as f64;
            let res_y = (i32_le(20).max(1)) as f64;
            let flags = u16_le(24);
            let (mut bx, mut by, mut bw, mut bh) = (0.0, 0.0, 1440.0, 900.0);
            unsafe { macos_display_bounds(&mut bx, &mut by, &mut bw, &mut bh) };
            let mx = bx + (x / res_x).clamp(0.0, 1.0) * bw;
            let my = by + (y / res_y).clamp(0.0, 1.0) * bh;
            let kind = match flags {
                1 => 1,     // down
                3 => 3,     // drag
                5 | 4 => 2, // up / cancel
                _ => 0,     // move
            };
            unsafe { macos_inject_mouse_abs(mx, my, kind, 0) };
        }
        // KEYBOARD (1)
        1 if bytes.len() >= 20 => {
            let android_code = i32_le(8);
            let flags = i32_le(16);
            if let Some(mac_code) = android_to_mac_keycode(android_code) {
                let down = if flags == 0 { 1 } else { 0 };
                unsafe { macos_inject_key(mac_code, down) };
            }
        }
        // MOUSE (2)
        2 if bytes.len() >= 32 => {
            let dx = f32_le(8) as f64;
            let dy = f32_le(12) as f64;
            let flags = i32_le(24);
            let wheel = f32_le(28) as f64;
            if (flags & 2048) != 0 && wheel != 0.0 {
                unsafe { macos_inject_scroll(wheel) };
            }
            if (flags & 2) != 0 {
                unsafe { macos_inject_mouse_rel(dx, dy, 1, 0) };
            } else if (flags & 4) != 0 {
                unsafe { macos_inject_mouse_rel(dx, dy, 2, 0) };
            } else if (flags & 8) != 0 {
                unsafe { macos_inject_mouse_rel(dx, dy, 1, 1) };
            } else if (flags & 16) != 0 {
                unsafe { macos_inject_mouse_rel(dx, dy, 2, 1) };
            } else if (flags & 1) != 0 || dx != 0.0 || dy != 0.0 {
                unsafe { macos_inject_mouse_rel(dx, dy, 0, 0) };
            }
        }
        _ => {}
    }
}

#[cfg(not(target_os = "macos"))]
fn handle_input_packet(_bytes: &[u8]) {}

fn stop_running() -> Result<i32> {
    if let Ok(s) = std::fs::read_to_string(pid_file()) {
        if let Ok(pid) = s.trim().parse::<i32>() {
            unsafe { libc::kill(pid, libc::SIGTERM) };
            println!("sent SIGTERM to smartconnect-display (pid {pid})");
        }
    }
    Ok(0)
}

fn main() -> Result<()> {
    #[cfg(target_os = "macos")]
    if std::env::var_os("GST_REGISTRY_FORK").is_none() {
        unsafe { std::env::set_var("GST_REGISTRY_FORK", "no") };
    }

    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--stop") {
        std::process::exit(stop_running()?);
    }
    if args.iter().any(|a| a == "-h" || a == "--help") {
        println!("usage: smartconnect-display [--mirror | --extend | --answer | --stop] [--fps 60] [--bitrate 8000]");
        return Ok(());
    }

    #[cfg(target_os = "macos")]
    {
        // Run inside gst_macos_main_simple so AVFoundation screen capture (`avfvideosrc`)
        // and CGVirtualDisplay have a live Cocoa main runloop on Thread 0.
        unsafe extern "C" {
            fn gst_macos_main_simple(
                main_func: Option<extern "C" fn(glib::ffi::gpointer) -> std::ffi::c_int>,
                user_data: glib::ffi::gpointer,
            ) -> std::ffi::c_int;
        }
        extern "C" fn macos_entry(user_data: glib::ffi::gpointer) -> std::ffi::c_int {
            let args = unsafe { Box::from_raw(user_data as *mut Vec<String>) };
            let rc = match run_display(*args) {
                Ok(()) => 0,
                Err(e) => {
                    eprintln!("smartconnect-display: {e:#}");
                    1
                }
            };
            std::process::exit(rc);
        }
        let boxed = Box::into_raw(Box::new(args));
        let rc = unsafe { gst_macos_main_simple(Some(macos_entry), boxed as glib::ffi::gpointer) };
        if rc != 0 {
            anyhow::bail!("smartconnect-display exited with status {rc}");
        }
        Ok(())
    }

    #[cfg(not(target_os = "macos"))]
    {
        run_display(args)
    }
}

fn run_display(args: Vec<String>) -> Result<()> {
    let mut share_type = "mirror".to_owned();
    let mut use_native: Option<bool> = None;
    let mut fps: u32 = 60;
    let mut bitrate_kbps: u32 = 12000;

    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--mirror" => share_type = "mirror".into(),
            "--extend" => share_type = "extend".into(),
            "--answer" => share_type = "mirror".into(),
            "--native" => use_native = Some(true),
            "--1080p" => use_native = Some(false),
            "--fps" => {
                if let Some(v) = it.next() {
                    fps = v.parse().unwrap_or(60).clamp(15, 60);
                }
            }
            "--bitrate" => {
                if let Some(v) = it.next() {
                    bitrate_kbps = v.parse().unwrap_or(12000).clamp(1000, 25000);
                }
            }
            _ => {}
        }
    }
    let prefer_native = use_native.unwrap_or(share_type == "extend");

    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as usize);
        libc::signal(libc::SIGTERM, on_signal as *const () as usize);
    }
    let _ = std::fs::write(pid_file(), std::process::id().to_string());

    gst::init()?;
    let daemon = Daemon::connect()?;
    let session_id = (SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as i64) & 0x7FFF_FFFF;

    // Subscribe to svc 202 frames from the phone.
    let watch = UnixStream::connect(daemon_socket()).context("connecting watch socket")?;
    (&watch).write_all(format!("{}\n", json!({ "cmd": "watch", "services": [SERVICE_DISPLAY] })).as_bytes())?;
    let mut watch_lines = BufReader::new(watch).lines();

    println!("display: starting svc 202 session {session_id} (mode={share_type}, {fps}fps, {bitrate_kbps}kbps)");
    daemon.send202(
        0,
        session_id,
        json!({
            "shareType": share_type,
            "setAudio": false,
            "setScale": 200,
            "key_pc_ss_version": "pc_ss_ver_2Dot5",
            "sessionId": session_id,
            "logLevel": 2,
            "collectStats": false,
        }),
    );

    let pc_addr = daemon_pc_address();
    let pipeline_slot: Arc<Mutex<Option<(gst::Pipeline, gst::Element)>>> = Arc::new(Mutex::new(None));
    let pending_remote_ice: Arc<Mutex<Vec<(u32, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let answer_sent = Arc::new(AtomicBool::new(false));

    let main_loop = glib::MainLoop::new(None, false);
    let ml_quit = main_loop.clone();

    // Signal watcher thread
    let d_stop = daemon.clone();
    let pipe_stop = pipeline_slot.clone();
    glib::timeout_add_local(Duration::from_millis(200), move || {
        if STOP.load(Ordering::SeqCst) {
            d_stop.send202(26, session_id, json!({}));
            if let Some((pipe, _)) = pipe_stop.lock().unwrap().take() {
                let _ = pipe.set_state(gst::State::Null);
            }
            #[cfg(target_os = "macos")]
            unsafe { macos_destroy_virtual_display() };
            ml_quit.quit();
            return glib::ControlFlow::Break;
        }
        glib::ControlFlow::Continue
    });

    // Reader thread for svc 202 frames
    let d_rx = daemon.clone();
    let pipe_rx = pipeline_slot.clone();
    let ice_rx = pending_remote_ice.clone();
    let ans_rx = answer_sent.clone();
    let ml_rx = main_loop.clone();
    std::thread::spawn(move || {
        for line in watch_lines.by_ref().map_while(Result::ok) {
            if STOP.load(Ordering::SeqCst) {
                break;
            }
            let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
            if v.get("service").and_then(Value::as_i64) != Some(SERVICE_DISPLAY) {
                continue;
            }
            let msg = &v["data"];
            let cmd = msg.get("cmd").and_then(Value::as_i64).unwrap_or(-1);
            let inner = parse_inner(msg);
            match cmd {
                // cmd 5: Phone WebRTC SDP Offer
                5 => {
                    let Some(sdp_text) = inner.get("sdpOffer").and_then(Value::as_str) else {
                        eprintln!("display: cmd 5 missing sdpOffer");
                        continue;
                    };
                    let res_obj: Value = inner
                        .get("resolution")
                        .and_then(Value::as_str)
                        .and_then(|s| serde_json::from_str(s).ok())
                        .unwrap_or(Value::Null);
                    let panel_w = res_obj.get("width").and_then(Value::as_i64).unwrap_or(0);
                    let panel_h = res_obj.get("height").and_then(Value::as_i64).unwrap_or(0);
                    let default_w = res_obj.get("widthReq").and_then(Value::as_i64).unwrap_or(1920);
                    let default_h = res_obj.get("heightReq").and_then(Value::as_i64).unwrap_or(1080);
                    let (raw_w, raw_h) = if prefer_native && panel_w > 0 && panel_h > 0 {
                        // Match the phone's full native panel aspect ratio (landscape) with zero black bars.
                        if panel_w >= panel_h { (panel_w, panel_h) } else { (panel_h, panel_w) }
                    } else {
                        (default_w, default_h)
                    };
                    // Clamp to H.264-safe bounds and round down to even pixels for I420.
                    let req_w = (raw_w.clamp(640, 3840)) & !1;
                    let req_h = (raw_h.clamp(360, 2880)) & !1;
                    let req_fps = res_obj.get("fps").and_then(Value::as_i64).unwrap_or(i64::from(fps)).clamp(15, 60);
                    println!(
                        "display: phone offered panel={panel_w}x{panel_h} req={default_w}x{default_h} -> streaming {req_w}x{req_h} @ {req_fps}fps"
                    );

                    let Some((pt, plid)) = pick_h264(sdp_text) else {
                        eprintln!("display: phone SDP offer has no H.264 codec");
                        continue;
                    };
                    let profile = if plid.starts_with("42") { "constrained-baseline" } else { "main" };
                    let filtered_offer = video_only_pt(sdp_text, pt);
                    let mids: Vec<String> = filtered_offer
                        .lines()
                        .filter_map(|l| l.strip_prefix("a=mid:"))
                        .map(|m| m.trim().to_owned())
                        .collect();

                    let enc = pick_encoder(bitrate_kbps);
                    println!(
                        "display: phone offered {req_w}x{req_h}@{req_fps}fps — sending H.264 pt={pt} ({profile}) via {}",
                        enc.split(' ').next().unwrap_or("")
                    );
                    #[cfg(target_os = "macos")]
                    let src_props = if share_type == "extend" {
                        let idx = unsafe { macos_create_virtual_display(req_w as u32, req_h as u32, req_fps as u32) };
                        if idx >= 0 {
                            println!("display: created native macOS virtual second display (device-index={idx})");
                            format!("capture-screen=true capture-screen-cursor=true device-index={idx}")
                        } else {
                            eprintln!("display: CGVirtualDisplay unavailable; falling back to primary display mirror");
                            "capture-screen=true capture-screen-cursor=true".to_owned()
                        }
                    } else {
                        "capture-screen=true capture-screen-cursor=true".to_owned()
                    };
                    #[cfg(not(target_os = "macos"))]
                    let src_props = "capture-screen=true capture-screen-cursor=true".to_owned();

                    let rtp_caps_str = format!("application/x-rtp,media=video,encoding-name=H264,clock-rate=90000,payload={pt}");
                    let enc_caps = if enc.starts_with("x264enc") {
                        format!("video/x-h264,profile={profile}")
                    } else {
                        "video/x-h264".to_owned()
                    };
                    let raw_fmt = if enc.starts_with("x264enc") { "I420" } else { "NV12" };
                    let desc = format!(
                        "avfvideosrc {src_props} ! \
                         queue leaky=downstream max-size-buffers=2 ! \
                         videorate drop-only=true max-rate={req_fps} ! \
                         videoconvert n-threads=0 ! videoscale add-borders=true n-threads=0 ! \
                         video/x-raw,format={raw_fmt},width={req_w},height={req_h},pixel-aspect-ratio=1/1 ! \
                         queue leaky=downstream max-size-buffers=1 max-size-bytes=0 max-size-time=0 ! \
                         {enc} ! {enc_caps} ! h264parse config-interval=-1 ! \
                         rtph264pay config-interval=-1 pt={pt} aggregate-mode=zero-latency ! \
                         capsfilter name=rtpcaps caps={rtp_caps_str}"
                    );
                    let pipe = match gst::parse::launch(&desc)
                        .and_then(|e| e.downcast::<gst::Pipeline>().map_err(|_| glib::Error::new(gst::CoreError::Failed, "not a pipeline")))
                    {
                        Ok(p) => p,
                        Err(e) => {
                            eprintln!("display: failed to build capture pipeline: {e}");
                            STOP.store(true, Ordering::SeqCst);
                            break;
                        }
                    };
                    let wb = match gst::ElementFactory::make("webrtcbin")
                        .name("wb")
                        .property_from_str("bundle-policy", "max-bundle")
                        .build()
                    {
                        Ok(e) => e,
                        Err(e) => {
                            eprintln!("display: missing webrtcbin: {e}");
                            STOP.store(true, Ordering::SeqCst);
                            break;
                        }
                    };
                    if let Err(e) = pipe.add(&wb) {
                        eprintln!("display: failed adding webrtcbin: {e}");
                        STOP.store(true, Ordering::SeqCst);
                        break;
                    }
                    let link_res = (|| -> Result<()> {
                        let caps = gst::Caps::from_str(&rtp_caps_str).map_err(|_| anyhow!("bad rtp caps"))?;
                        let sinkpad = sendonly_pad(&wb, &caps)?;
                        let srcpad = pipe
                            .by_name("rtpcaps")
                            .context("missing rtpcaps")?
                            .static_pad("src")
                            .context("missing rtpcaps src")?;
                        let first_pkt = Arc::new(AtomicBool::new(false));
                        srcpad.add_probe(gst::PadProbeType::BUFFER, move |_, info| {
                            if !first_pkt.swap(true, Ordering::SeqCst) {
                                let sz = info.buffer().map_or(0, |b| b.size());
                                println!("display: first RTP H.264 video packet sent ({sz} bytes)");
                            }
                            gst::PadProbeReturn::Ok
                        });
                        srcpad
                            .link(&sinkpad)
                            .map_err(|e| anyhow!("link rtpcaps -> webrtcbin failed: {e:?}"))?;
                        Ok(())
                    })();
                    if let Err(e) = link_res {
                        eprintln!("display: {e:#}");
                        STOP.store(true, Ordering::SeqCst);
                        break;
                    }

                    // Poll GStreamer bus in a dedicated thread so errors always log even from this worker thread.
                    if let Some(bus) = pipe.bus() {
                        std::thread::spawn(move || {
                            while let Some(msg) = bus.timed_pop(gst::ClockTime::from_mseconds(500)) {
                                match msg.view() {
                                    gst::MessageView::Error(e) => {
                                        eprintln!(
                                            "display: GStreamer error from {:?}: {} ({:?})",
                                            e.src().map(|s| s.name()),
                                            e.error(),
                                            e.debug()
                                        );
                                        break;
                                    }
                                    gst::MessageView::Warning(w) => {
                                        eprintln!(
                                            "display: GStreamer warning from {:?}: {}",
                                            w.src().map(|s| s.name()),
                                            w.error()
                                        );
                                    }
                                    _ => {}
                                }
                                if STOP.load(Ordering::SeqCst) {
                                    break;
                                }
                            }
                        });
                    }

                    // Tap raw SCTP input packets (phone sends binary touch/mouse/key packets with PPID 51).
                    tap_sctp(&wb);
                    wb.connect_notify(Some("ice-connection-state"), |wb, _| {
                        let s: gst_webrtc::WebRTCICEConnectionState = wb.property("ice-connection-state");
                        println!("display: ICE state = {s:?}");
                    });
                    wb.connect_notify(Some("connection-state"), |wb, _| {
                        let s: gst_webrtc::WebRTCPeerConnectionState = wb.property("connection-state");
                        println!("display: peer connection = {s:?}");
                    });

                    // Buffer local UDP ICE candidates until AFTER cmd 1 (answer) is sent.
                    let sig = Arc::new(Mutex::new(SigState { mids, ..Default::default() }));
                    let d_ice = d_rx.clone();
                    let pc_filter = pc_addr.clone();
                    let sig_ice = sig.clone();
                    wb.connect("on-ice-candidate", false, move |vals| {
                        let mline = vals[1].get::<u32>().unwrap_or(0);
                        let cand = vals[2].get::<String>().unwrap_or_default();
                        // Phone disables TCP ICE candidates — only offer UDP candidates.
                        if !cand.to_ascii_lowercase().contains(" udp ") {
                            return None;
                        }
                        let mut st = sig_ice.lock().unwrap();
                        let matches_pc = pc_filter.as_ref().is_none_or(|ip| cand.contains(ip.as_str()));
                        if matches_pc {
                            st.offered += 1;
                            if st.answered {
                                send_local_candidate(&d_ice, session_id, &st.mids, mline, &cand);
                            } else {
                                st.pending_local.push((mline, cand));
                            }
                        } else {
                            st.held_udp.push((mline, cand));
                        }
                        None
                    });

                    // Fallback: if gathering completes with 0 matched candidates, send held UDP candidates.
                    let d_fb = d_rx.clone();
                    let sig_fb = sig.clone();
                    wb.connect_notify(Some("ice-gathering-state"), move |wb, _| {
                        let s: gst_webrtc::WebRTCICEGatheringState = wb.property("ice-gathering-state");
                        if s != gst_webrtc::WebRTCICEGatheringState::Complete {
                            return;
                        }
                        let mut st = sig_fb.lock().unwrap();
                        if st.offered > 0 || st.held_udp.is_empty() {
                            return;
                        }
                        let held = std::mem::take(&mut st.held_udp);
                        for (m, c) in held {
                            st.offered += 1;
                            if st.answered {
                                send_local_candidate(&d_fb, session_id, &st.mids, m, &c);
                            } else {
                                st.pending_local.push((m, c));
                            }
                        }
                    });

                    // Keep pipeline in READY until SDP answer is set so real caps don't race set-remote-description!
                    if let Err(e) = pipe.set_state(gst::State::Ready) {
                        eprintln!("display: pipeline Ready failed: {e}");
                        STOP.store(true, Ordering::SeqCst);
                        break;
                    }

                    let Ok(sdp) = gst_sdp::SDPMessage::parse_buffer(filtered_offer.as_bytes()) else {
                        eprintln!("display: invalid SDP offer");
                        continue;
                    };
                    let offer = gst_webrtc::WebRTCSessionDescription::new(gst_webrtc::WebRTCSDPType::Offer, sdp);
                    let wb_ans = wb.clone();
                    let pipe_play = pipe.clone();
                    let d_ans = d_rx.clone();
                    let ice_flush = ice_rx.clone();
                    let ans_flag = ans_rx.clone();
                    let sig_ans = sig.clone();
                    let promise = gst::Promise::with_change_func(move |_| {
                        let wb_inner = wb_ans.clone();
                        let pipe_inner = pipe_play.clone();
                        let d_inner = d_ans.clone();
                        let ice_inner = ice_flush.clone();
                        let ans_inner = ans_flag.clone();
                        let sig_inner = sig_ans.clone();
                        let ans_promise = gst::Promise::with_change_func(move |reply| {
                            let Ok(Some(st)) = reply else {
                                eprintln!("display: create-answer returned empty reply");
                                return;
                            };
                            let Ok(answer) = st.get::<gst_webrtc::WebRTCSessionDescription>("answer") else {
                                eprintln!("display: create-answer missing answer field");
                                return;
                            };
                            wb_inner.emit_by_name::<()>("set-local-description", &[&answer, &None::<gst::Promise>]);
                            let sdp_str = answer.sdp().as_text().unwrap_or_default();
                            let nested = json!({ "type": "answer", "sdp": sdp_str }).to_string();
                            d_inner.send202(1, session_id, json!({ "answer": nested, "messageType": "answer" }));
                            ans_inner.store(true, Ordering::SeqCst);
                            // Flush buffered local candidates now that cmd 1 (answer) has been sent.
                            {
                                let mut s = sig_inner.lock().unwrap();
                                s.answered = true;
                                let pending = std::mem::take(&mut s.pending_local);
                                for (m, c) in pending {
                                    send_local_candidate(&d_inner, session_id, &s.mids, m, &c);
                                }
                            }
                            for (mline, cand) in ice_inner.lock().unwrap().drain(..) {
                                wb_inner.emit_by_name::<()>("add-ice-candidate", &[&mline, &cand]);
                            }
                            if let Err(e) = pipe_inner.set_state(gst::State::Playing) {
                                eprintln!("display: pipeline Playing failed (check macOS Screen Recording permission): {e}");
                            } else {
                                println!("display: WebRTC answer sent — streaming Mac screen to phone!");
                            }
                        });
                        wb_ans.emit_by_name::<()>("create-answer", &[&None::<gst::Structure>, &ans_promise]);
                    });
                    wb.emit_by_name::<()>("set-remote-description", &[&offer, &promise]);
                    *pipe_rx.lock().unwrap() = Some((pipe, wb));
                }
                // cmd 2: Remote ICE candidate
                2 => {
                    let mline = inner.get("label").and_then(Value::as_u64).unwrap_or(0) as u32;
                    if let Some(cand) = inner.get("candidate").and_then(Value::as_str) {
                        if ans_rx.load(Ordering::SeqCst) {
                            if let Some((_, wb)) = pipe_rx.lock().unwrap().as_ref() {
                                wb.emit_by_name::<()>("add-ice-candidate", &[&mline, &cand]);
                            }
                        } else {
                            ice_rx.lock().unwrap().push((mline, cand.to_owned()));
                        }
                    }
                }
                // cmd 26 / 52 / 68: Phone stopped or declined
                26 | 52 | 68 => {
                    println!("display: phone ended session (cmd {cmd})");
                    STOP.store(true, Ordering::SeqCst);
                    break;
                }
                _ => {}
            }
        }
        ml_rx.quit();
    });

    main_loop.run();
    if let Some((pipe, _)) = pipeline_slot.lock().unwrap().take() {
        let _ = pipe.set_state(gst::State::Null);
    }
    let _ = std::fs::remove_file(pid_file());
    Ok(())
}
