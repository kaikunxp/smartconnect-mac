//! Native macOS mount for the phone's NFSv3-over-mTLS export using a local loopback
//! TCP-to-mTLS proxy + macOS's built-in `mount_nfs` (no macFUSE or kernel extensions required).

use std::net::SocketAddr;
use std::path::Path;
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use anyhow::{Context, Result, bail};
use rustls::pki_types::ServerName;
use tokio::io::copy_bidirectional;
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::TlsConnector;
use tracing::{debug, info, warn};

use crate::cert::Identity;
use crate::nfs::MountTarget;
use crate::tls::client_config;

static STOP_REQUESTED: AtomicBool = AtomicBool::new(false);

pub enum Source {
    Daemon,
    Fixed(MountTarget),
}

pub fn install_signal_handler() {
    extern "C" fn on_signal(_sig: libc::c_int) {
        STOP_REQUESTED.store(true, Ordering::SeqCst);
    }
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGHUP, on_signal as *const () as libc::sighandler_t);
    }
}

pub fn prepare_mountpoint(dir: &Path) -> Result<()> {
    if dir.exists() {
        // Attempt a harmless unmount in case a previous run left a stale mount.
        let _ = Command::new("/sbin/umount").arg("-f").arg(dir).output();
    } else {
        std::fs::create_dir_all(dir)
            .with_context(|| format!("creating mountpoint {}", dir.display()))?;
    }
    Ok(())
}

pub fn mount(id: Identity, _source: Source, target: &MountTarget, mountpoint: &Path) -> Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .context("creating tokio runtime for NFS proxy")?;
    rt.block_on(mount_async(id, target.clone(), mountpoint.to_path_buf()))
}

async fn mount_async(id: Identity, target: MountTarget, mountpoint: std::path::PathBuf) -> Result<()> {
    let tls_cfg = client_config(&id, &target.fingerprint)
        .context("building mTLS config for phone NFS server")?;
    let connector = TlsConnector::from(tls_cfg);

    let mount_listener = TcpListener::bind("127.0.0.1:0")
        .await
        .context("binding local loopback MOUNT proxy")?;
    let nfs_listener = TcpListener::bind("127.0.0.1:0")
        .await
        .context("binding local loopback NFS proxy")?;

    let local_mount_port = mount_listener.local_addr()?.port();
    let local_nfs_port = nfs_listener.local_addr()?.port();

    let remote_ip: std::net::IpAddr = target
        .ip
        .parse()
        .with_context(|| format!("invalid phone IP {}", target.ip))?;
    let remote_mount = SocketAddr::new(remote_ip, target.mount_port);
    let remote_nfs = SocketAddr::new(remote_ip, target.nfs_port);

    info!(
        local_mount_port,
        local_nfs_port,
        %remote_mount,
        %remote_nfs,
        path = %target.path,
        mountpoint = %mountpoint.display(),
        "starting loopback NFSv3-to-mTLS proxy"
    );

    let mount_task = tokio::spawn(proxy_loop(mount_listener, remote_mount, connector.clone()));
    let nfs_task = tokio::spawn(proxy_loop(nfs_listener, remote_nfs, connector));

    let opts = format!(
        "vers=3,tcp,port={local_nfs_port},mountport={local_mount_port},nolocks,locallocks,ro,soft,intr,deadtimeout=5,rsize=32768,wsize=32768"
    );
    let remote_spec = format!("127.0.0.1:{}", target.path);

    let mp_clone = mountpoint.clone();
    let out = tokio::task::spawn_blocking(move || {
        Command::new("/sbin/mount_nfs")
            .args(["-o", &opts, &remote_spec])
            .arg(&mp_clone)
            .output()
    })
    .await
    .context("joining /sbin/mount_nfs task")?
    .context("running /sbin/mount_nfs")?;

    if !out.status.success() {
        mount_task.abort();
        nfs_task.abort();
        let stderr = String::from_utf8_lossy(&out.stderr);
        bail!("mount_nfs failed ({}): {}", out.status, stderr.trim());
    }

    info!(mountpoint = %mountpoint.display(), "phone storage mounted natively via NFSv3");

    // Wait until signaled to stop.
    while !STOP_REQUESTED.load(Ordering::SeqCst) {
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    }

    info!(mountpoint = %mountpoint.display(), "unmounting phone storage");
    let umount_ok = Command::new("/sbin/umount")
        .arg(&mountpoint)
        .status()
        .is_ok_and(|s| s.success());
    if !umount_ok {
        let force_ok = Command::new("/sbin/umount")
            .arg("-f")
            .arg(&mountpoint)
            .status()
            .is_ok_and(|s| s.success());
        if !force_ok {
            let _ = Command::new("/usr/sbin/diskutil")
                .args(["unmount", "force"])
                .arg(&mountpoint)
                .status();
        }
    }

    mount_task.abort();
    nfs_task.abort();
    Ok(())
}

async fn proxy_loop(listener: TcpListener, remote: SocketAddr, connector: TlsConnector) {
    loop {
        let (mut local, peer) = match listener.accept().await {
            Ok(v) => v,
            Err(e) => {
                warn!("loopback NFS proxy accept error: {e}");
                continue;
            }
        };
        let connector = connector.clone();
        tokio::spawn(async move {
            debug!(%peer, %remote, "proxying local NFS connection over mTLS");
            let tcp = match TcpStream::connect(remote).await {
                Ok(s) => s,
                Err(e) => {
                    warn!(%remote, "connect to phone NFS port failed: {e}");
                    return;
                }
            };
            let _ = tcp.set_nodelay(true);
            let _ = local.set_nodelay(true);
            let server_name = ServerName::IpAddress(remote.ip().into());
            let mut tls = match connector.connect(server_name, tcp).await {
                Ok(s) => s,
                Err(e) => {
                    warn!(%remote, "mTLS handshake to phone NFS port failed: {e}");
                    return;
                }
            };
            if let Err(e) = copy_bidirectional(&mut local, &mut tls).await {
                debug!(%remote, "proxy stream closed: {e}");
            }
        });
    }
}
