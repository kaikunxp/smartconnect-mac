//! smartconnect-display: native macOS Wireless Second Display (Smart Connect service 202).
//!
//! Captures the Mac display with AVFoundation (`avfvideosrc capture-screen=true`), encodes H.264
//! with Apple VideoToolbox (`vtenc_h264_hw` / `vtenc_h264`), streams over WebRTC (`webrtcbin`)
//! to the Motorola phone, and injects touch/mouse/keyboard packets from `touchDataChannel` via
//! CoreGraphics (`CGEvent`).

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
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
    if gst::ElementFactory::find("vtenc_h264_hw").is_some() {
        return format!(
            "vtenc_h264_hw realtime=true allow-frame-reordering=false max-keyframe-interval=60 bitrate={bitrate_kbps}"
        );
    }
    if gst::ElementFactory::find("vtenc_h264").is_some() {
        return format!(
            "vtenc_h264 realtime=true allow-frame-reordering=false max-keyframe-interval=60 bitrate={bitrate_kbps}"
        );
    }
    format!(
        "x264enc tune=zerolatency speed-preset=ultrafast key-int-max=60 bitrate={bitrate_kbps}"
    )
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
    let mut share_type = "mirror".to_owned();
    let mut fps: u32 = 60;
    let mut bitrate_kbps: u32 = 8000;

    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--stop" => std::process::exit(stop_running()?),
            "--mirror" => share_type = "mirror".into(),
            "--extend" => share_type = "extend".into(),
            "--answer" => share_type = "mirror".into(),
            "--fps" => {
                if let Some(v) = it.next() {
                    fps = v.parse().unwrap_or(60).clamp(15, 60);
                }
            }
            "--bitrate" => {
                if let Some(v) = it.next() {
                    bitrate_kbps = v.parse().unwrap_or(8000).clamp(1000, 20000);
                }
            }
            "-h" | "--help" => {
                println!("usage: smartconnect-display [--mirror | --extend | --answer | --stop] [--fps 60] [--bitrate 8000]");
                return Ok(());
            }
            _ => {}
        }
    }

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
            "setScale": 100,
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
                    let req_w = res_obj.get("widthReq").and_then(Value::as_i64).unwrap_or(1920).clamp(640, 2560);
                    let req_h = res_obj.get("heightReq").and_then(Value::as_i64).unwrap_or(1080).clamp(360, 1600);
                    let req_fps = res_obj.get("fps").and_then(Value::as_i64).unwrap_or(i64::from(fps)).clamp(15, 60);
                    println!("display: phone offered WebRTC display ({req_w}x{req_h} @ {req_fps}fps)");

                    let enc = pick_encoder(bitrate_kbps);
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
                    let desc = format!(
                        "avfvideosrc {src_props} ! \
                         videoconvert ! videoscale add-borders=true ! videorate ! \
                         video/x-raw,width={req_w},height={req_h},framerate={req_fps}/1 ! \
                         queue leaky=downstream max-size-buffers=2 ! \
                         {enc} ! h264parse config-interval=-1 ! \
                         rtph264pay config-interval=-1 pt=96 aggregate-mode=zero-latency ! \
                         application/x-rtp,media=video,encoding-name=H264,payload=96 ! \
                         webrtcbin name=wb bundle-policy=max-bundle"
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
                    let Some(wb) = pipe.by_name("wb") else {
                        eprintln!("display: missing webrtcbin");
                        STOP.store(true, Ordering::SeqCst);
                        break;
                    };

                    // ICE candidate signal → send svc 202 cmd 2
                    let d_ice = d_rx.clone();
                    let pc_filter = pc_addr.clone();
                    wb.connect("on-ice-candidate", false, move |vals| {
                        let mline = vals[1].get::<u32>().unwrap_or(0);
                        let cand = vals[2].get::<String>().unwrap_or_default();
                        if let Some(ip) = &pc_filter {
                            if !cand.contains(ip.as_str()) {
                                return None;
                            }
                        }
                        let nested = json!({
                            "id": mline.to_string(),
                            "label": mline,
                            "candidate": cand,
                        })
                        .to_string();
                        d_ice.send202(2, session_id, json!({ "candidate": nested, "messageType": "candidate" }));
                        None
                    });

                    // Data channel for touch/mouse/keyboard back from phone
                    wb.connect("on-data-channel", false, move |vals| {
                        let dc = vals[1].get::<glib::Object>().ok()?;
                        let label: String = dc.property("label");
                        println!("display: data channel opened: {label}");
                        dc.connect("on-message-data", false, move |mvals| {
                            if let Ok(bytes) = mvals[1].get::<glib::Bytes>() {
                                handle_input_packet(bytes.as_ref());
                            }
                            None
                        });
                        None
                    });

                    if let Err(e) = pipe.set_state(gst::State::Playing) {
                        eprintln!("display: pipeline Playing failed (check macOS Screen Recording permission): {e}");
                        STOP.store(true, Ordering::SeqCst);
                        break;
                    }

                    let Ok(sdp) = gst_sdp::SDPMessage::parse_buffer(sdp_text.as_bytes()) else {
                        eprintln!("display: invalid SDP offer");
                        continue;
                    };
                    let offer = gst_webrtc::WebRTCSessionDescription::new(gst_webrtc::WebRTCSDPType::Offer, sdp);
                    let wb_ans = wb.clone();
                    let d_ans = d_rx.clone();
                    let ice_flush = ice_rx.clone();
                    let ans_flag = ans_rx.clone();
                    let promise = gst::Promise::with_change_func(move |_| {
                        let wb_inner = wb_ans.clone();
                        let d_inner = d_ans.clone();
                        let ice_inner = ice_flush.clone();
                        let ans_inner = ans_flag.clone();
                        let ans_promise = gst::Promise::with_change_func(move |reply| {
                            let Ok(Some(st)) = reply else { return };
                            let Ok(answer) = st.get::<gst_webrtc::WebRTCSessionDescription>("answer") else {
                                return;
                            };
                            wb_inner.emit_by_name::<()>("set-local-description", &[&answer, &None::<gst::Promise>]);
                            let sdp_str = answer.sdp().as_text().unwrap_or_default();
                            let nested = json!({ "type": "answer", "sdp": sdp_str }).to_string();
                            d_inner.send202(1, session_id, json!({ "answer": nested, "messageType": "answer" }));
                            ans_inner.store(true, Ordering::SeqCst);
                            for (mline, cand) in ice_inner.lock().unwrap().drain(..) {
                                wb_inner.emit_by_name::<()>("add-ice-candidate", &[&mline, &cand]);
                            }
                            println!("display: WebRTC answer sent — streaming Mac screen to phone!");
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
