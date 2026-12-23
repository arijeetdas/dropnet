use crate::crypto::{self, IdentityMaterial};
use crate::discovery::is_misleading_direct_label;
use crate::model::{
    now_ms, DeviceInfo, EngineConfig, EngineEvent, IncomingManualConnectReq, IncomingPairingReq,
    IncomingTransferReq, RemoteManualDisconnectNotice, RemoteUnpairNotice, TransferSnapshot,
};
use base64::engine::general_purpose::STANDARD as B64_STD;
use base64::Engine;
use rustls::pki_types::ServerName;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use socket2::SockRef;
use std::collections::{HashMap, HashSet};
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::fs::File;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot, Mutex, Notify, RwLock};
use tokio_rustls::{TlsAcceptor, TlsConnector};
use uuid::Uuid;

pub const PROTOCOL_VERSION: u32 = 4;
const DEFAULT_CHUNK_SIZE: usize = 2 * 1024 * 1024; // 2 MB
const FRAME_TAG_CHUNK: u8 = 0x01;
const FRAME_TAG_TRAILER: u8 = 0x02;
const FRAME_TAG_RAW_CHUNK: u8 = 0x03;
const MAX_INCOMING_FRAME_BYTES: usize = 16 * 1024 * 1024;
const ACK_BYTES_THRESHOLD: u64 = 4 * 1024 * 1024;
const MAX_UNACKED_IN_FLIGHT: u64 = 32 * 1024 * 1024;
const SOCKET_BUFFER_BYTES: usize = 4 * 1024 * 1024;
const TLS_READ_BUFFER_BYTES: usize = 2 * 1024 * 1024;
const TLS_WRITE_BUFFER_BYTES: usize = 2 * 1024 * 1024;
const DISK_WRITE_BUFFER_BYTES: usize = 4 * 1024 * 1024;
const PIPELINE_CHANNEL_DEPTH: usize = 12;

fn tune_tcp_stream(stream: &TcpStream) {
    let _ = stream.set_nodelay(true);
    let sock_ref = SockRef::from(stream);
    let _ = sock_ref.set_send_buffer_size(SOCKET_BUFFER_BYTES);
    let _ = sock_ref.set_recv_buffer_size(SOCKET_BUFFER_BYTES);
}
const MAX_CONCURRENT_SESSION_FILES: usize = 3;
const SESSION_DECISION_TTL_MS: i64 = 12 * 60 * 1000;
const INCOMING_DECISION_TIMEOUT_SECS: u64 = 120;
const SENDER_ACCEPT_TIMEOUT_SECS: u64 = 135;
const PROGRESS_EMIT_INTERVAL_MS: u64 = 150;

pub struct TransferCoordinator {
    pub active: Mutex<HashMap<String, TransferSnapshot>>,
    pub incoming_requests: Mutex<HashMap<String, IncomingTransferReq>>,
    pub incoming_decisions: Mutex<HashMap<String, oneshot::Sender<bool>>>,
    pub incoming_pairing_requests: Mutex<HashMap<String, IncomingPairingReq>>,
    pub incoming_pairing_decisions: Mutex<HashMap<String, oneshot::Sender<bool>>>,
    pub incoming_manual_requests: Mutex<HashMap<String, IncomingManualConnectReq>>,
    pub incoming_manual_decisions: Mutex<HashMap<String, oneshot::Sender<bool>>>,
    pub session_decisions: Mutex<HashMap<String, (bool, i64)>>,
    pub canceled_transfers: Mutex<HashSet<String>>,
    pub canceled_sessions: Mutex<HashSet<String>>,
    pub canceled_by_recipient: Mutex<HashSet<String>>,
    pub cancel_notify: Notify,
}

impl TransferCoordinator {
    pub fn new() -> Self {
        Self {
            active: Mutex::new(HashMap::new()),
            incoming_requests: Mutex::new(HashMap::new()),
            incoming_decisions: Mutex::new(HashMap::new()),
            incoming_pairing_requests: Mutex::new(HashMap::new()),
            incoming_pairing_decisions: Mutex::new(HashMap::new()),
            incoming_manual_requests: Mutex::new(HashMap::new()),
            incoming_manual_decisions: Mutex::new(HashMap::new()),
            session_decisions: Mutex::new(HashMap::new()),
            canceled_transfers: Mutex::new(HashSet::new()),
            canceled_sessions: Mutex::new(HashSet::new()),
            canceled_by_recipient: Mutex::new(HashSet::new()),
            cancel_notify: Notify::new(),
        }
    }

    pub async fn is_canceled(&self, transfer_id: &str, session_id: &str) -> bool {
        if self.canceled_transfers.lock().await.contains(transfer_id) {
            return true;
        }
        !session_id.is_empty() && self.canceled_sessions.lock().await.contains(session_id)
    }

    pub async fn cancel_transfer(&self, id: &str) {
        self.canceled_transfers.lock().await.insert(id.to_string());
        self.cancel_notify.notify_waiters();
    }

    pub async fn cancel_session(&self, session_id: &str) {
        self.canceled_sessions
            .lock()
            .await
            .insert(session_id.to_string());
        self.cancel_notify.notify_waiters();
    }

    pub async fn cancel_by_recipient(&self, id: &str) {
        self.canceled_by_recipient
            .lock()
            .await
            .insert(id.to_string());
        self.canceled_transfers.lock().await.insert(id.to_string());
        self.cancel_notify.notify_waiters();
    }

    pub async fn resolve_incoming(&self, id: &str, approved: bool) {
        if let Some(tx) = self.incoming_decisions.lock().await.remove(id) {
            let _ = tx.send(approved);
        }
    }

    pub async fn resolve_pairing(&self, id: &str, approved: bool) {
        if let Some(tx) = self.incoming_pairing_decisions.lock().await.remove(id) {
            let _ = tx.send(approved);
        }
    }

    pub async fn resolve_manual_connect(&self, id: &str, approved: bool) {
        if let Some(tx) = self.incoming_manual_decisions.lock().await.remove(id) {
            let _ = tx.send(approved);
        }
    }

    async fn emit_active(&self, emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>) {
        let mut transfers: Vec<TransferSnapshot> =
            self.active.lock().await.values().cloned().collect();
        transfers.sort_by_key(|t| t.started_at_ms.unwrap_or(i64::MAX));
        emit(EngineEvent::ActiveTransfersUpdated { transfers });
    }

    async fn archive_transfer(
        &self,
        id: &str,
        emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
    ) {
        let removed = self.active.lock().await.remove(id);
        self.emit_active(emit).await;
        if let Some(mut t) = removed {
            let done_ms = t.completed_at_ms.unwrap_or_else(now_ms);
            t.completed_at_ms = Some(done_ms);
            let duration_ms = t
                .started_at_ms
                .map(|s| (done_ms - s).max(0))
                .unwrap_or(0);
            emit(EngineEvent::TransferCompleted {
                transfer: t,
                duration_ms,
            });
        }
    }
}

fn server_name_for_ip(ip: &str) -> ServerName<'static> {
    if let Ok(addr) = ip.parse::<IpAddr>() {
        ServerName::IpAddress(addr.into())
    } else {
        ServerName::try_from("localhost".to_string()).unwrap()
    }
}

/// Probes a peer at `ip:port` via TLS `dropnet_info_request`.
pub async fn check_direct_device(
    ip: &str,
    port: u16,
    timeout: Duration,
    user_initiated_direct_ip: bool,
) -> Result<DeviceInfo, String> {
    let tcp = tokio::time::timeout(timeout, TcpStream::connect((ip, port)))
        .await
        .map_err(|_| "Connection timed out".to_string())?
        .map_err(|e| format!("TCP connect failed: {e}"))?;
    tune_tcp_stream(&tcp);

    let (tls_cfg, observed_fp) = crypto::build_tls_client_config(None);
    let connector = TlsConnector::from(tls_cfg);
    let mut tls = tokio::time::timeout(timeout, connector.connect(server_name_for_ip(ip), tcp))
        .await
        .map_err(|_| "TLS handshake timed out".to_string())?
        .map_err(|e| format!("TLS handshake failed: {e}"))?;

    let req = format!("{}\n", json!({ "kind": "dropnet_info_request" }));
    tls.write_all(req.as_bytes())
        .await
        .map_err(|e| format!("Write failed: {e}"))?;
    tls.flush().await.map_err(|e| format!("Flush failed: {e}"))?;

    let mut reader = BufReader::with_capacity(TLS_READ_BUFFER_BYTES, tls);
    let mut line = String::new();
    tokio::time::timeout(timeout, reader.read_line(&mut line))
        .await
        .map_err(|_| "Info response timed out".to_string())?
        .map_err(|e| format!("Read failed: {e}"))?;

    let resp: Value =
        serde_json::from_str(line.trim()).map_err(|e| format!("Invalid info JSON: {e}"))?;
    if resp.get("ok").and_then(|v| v.as_bool()) != Some(true) {
        return Err("Invalid response from target device.".to_string());
    }

    let peer_fp = observed_fp
        .lock()
        .ok()
        .and_then(|g| g.clone())
        .unwrap_or_default();
    let advertised_fp = resp
        .get("tls")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let raw_mfg = resp
        .get("manufacturer")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let manufacturer = if user_initiated_direct_ip {
        "Direct IP Connection".to_string()
    } else if is_misleading_direct_label(raw_mfg) {
        String::new()
    } else {
        raw_mfg.to_string()
    };

    Ok(DeviceInfo {
        device_id: resp
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or(&format!("manual_{}", now_ms()))
            .trim()
            .to_string(),
        device_name: resp
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("Manual Peer")
            .trim()
            .to_string(),
        manufacturer,
        platform: resp
            .get("platform")
            .and_then(|v| v.as_str())
            .unwrap_or("other")
            .trim()
            .to_string(),
        ip_address: ip.trim().to_string(),
        device_type: resp
            .get("type")
            .and_then(|v| v.as_str())
            .unwrap_or("other")
            .trim()
            .to_string(),
        is_online: true,
        last_seen_ms: now_ms(),
        tls_certificate_sha256: if !advertised_fp.is_empty() {
            advertised_fp
        } else {
            peer_fp
        },
        port,
        is_manual: user_initiated_direct_ip,
        is_probed: !user_initiated_direct_ip,
    })
}

/// Starts the TLS 1.3 receiver TCP listener on `cfg.listening_port`.
pub async fn run_tcp_receiver_loop(
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    coord: Arc<TransferCoordinator>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) -> Result<(), String> {
    let port = cfg.read().await.listening_port;
    let listener = TcpListener::bind(("0.0.0.0", port))
        .await
        .map_err(|e| format!("TCP bind 0.0.0.0:{port} failed: {e}"))?;
    let tls_cfg = crypto::build_tls_server_config(&identity)?;
    let acceptor = TlsAcceptor::from(tls_cfg);

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    break;
                }
            }
            accepted = listener.accept() => {
                let Ok((stream, remote_addr)) = accepted else {
                    continue;
                };
                let _ = stream.set_nodelay(true);
                let acceptor = acceptor.clone();
                let cfg = Arc::clone(&cfg);
                let identity = Arc::clone(&identity);
                let coord = Arc::clone(&coord);
                let emit = Arc::clone(&emit);
                tokio::spawn(async move {
                    tune_tcp_stream(&stream);
                    let Ok(tls) = acceptor.accept(stream).await else {
                        return;
                    };
                    handle_incoming_tls_connection(
                        tls,
                        remote_addr.ip().to_string(),
                        cfg,
                        identity,
                        coord,
                        emit,
                    )
                    .await;
                });
            }
        }
    }
    Ok(())
}

async fn handle_incoming_tls_connection(
    tls: tokio_rustls::server::TlsStream<TcpStream>,
    remote_ip: String,
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    coord: Arc<TransferCoordinator>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
) {
    let mut reader = BufReader::with_capacity(TLS_READ_BUFFER_BYTES, tls);
    let mut header_line = String::new();
    let read_res = tokio::time::timeout(Duration::from_secs(15), reader.read_line(&mut header_line)).await;
    let Ok(Ok(n)) = read_res else {
        return;
    };
    if n == 0 {
        return;
    }
    let Ok(header) = serde_json::from_str::<Value>(header_line.trim()) else {
        return;
    };

    let kind = header.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "dropnet_info_request" => {
            let current = cfg.read().await.clone();
            let resp = json!({
                "ok": true,
                "id": current.device_id,
                "name": current.device_name(),
                "manufacturer": current.manufacturer_tag,
                "platform": current.platform_tag,
                "type": current.device_type,
                "tls": identity.sha256_fingerprint,
                "port": current.listening_port,
            });
            let _ = reader.get_mut().write_all(format!("{resp}\n").as_bytes()).await;
            let _ = reader.get_mut().flush().await;
        }
        "dropnet_pairing_request" => {
            let req_id = header
                .get("requestId")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let req = IncomingPairingReq {
                id: req_id.clone(),
                from_address: remote_ip,
                from_device_name: header
                    .get("fromDeviceName")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Unknown")
                    .to_string(),
                from_device_id: header
                    .get("fromDeviceId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                from_tls_certificate_sha256: header
                    .get("fromTlsCertificateSha256")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_lowercase(),
                pairing_code: header
                    .get("pairingCode")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                requested_at_ms: now_ms(),
            };
            let (tx, rx) = oneshot::channel();
            coord
                .incoming_pairing_requests
                .lock()
                .await
                .insert(req_id.clone(), req);
            coord
                .incoming_pairing_decisions
                .lock()
                .await
                .insert(req_id.clone(), tx);
            emit(EngineEvent::IncomingPairingRequestsUpdated {
                requests: coord
                    .incoming_pairing_requests
                    .lock()
                    .await
                    .values()
                    .cloned()
                    .collect(),
            });
            let accepted = tokio::time::timeout(Duration::from_secs(INCOMING_DECISION_TIMEOUT_SECS), rx)
                .await
                .ok()
                .and_then(|r| r.ok())
                .unwrap_or(false);
            coord.incoming_pairing_requests.lock().await.remove(&req_id);
            coord.incoming_pairing_decisions.lock().await.remove(&req_id);
            emit(EngineEvent::IncomingPairingRequestsUpdated {
                requests: coord
                    .incoming_pairing_requests
                    .lock()
                    .await
                    .values()
                    .cloned()
                    .collect(),
            });
            let resp = json!({ "accepted": accepted });
            let _ = reader.get_mut().write_all(format!("{resp}\n").as_bytes()).await;
            let _ = reader.get_mut().flush().await;
        }
        "dropnet_unpair" => {
            let notice = RemoteUnpairNotice {
                id: Uuid::new_v4().to_string(),
                from_device_id: header
                    .get("fromDeviceId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                from_device_name: header
                    .get("fromDeviceName")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Peer")
                    .to_string(),
                from_tls_certificate_sha256: header
                    .get("fromTlsCertificateSha256")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_lowercase(),
                at_ms: now_ms(),
            };
            emit(EngineEvent::RemoteUnpairNotice { notice });
            let _ = reader
                .get_mut()
                .write_all(format!("{}\n", json!({ "accepted": true })).as_bytes())
                .await;
            let _ = reader.get_mut().flush().await;
        }
        "dropnet_manual_connect" => {
            let manual_enabled = cfg.read().await.manual_connect_enabled;
            if !manual_enabled {
                let _ = reader
                    .get_mut()
                    .write_all(format!("{}\n", json!({ "accepted": false })).as_bytes())
                    .await;
                let _ = reader.get_mut().flush().await;
                return;
            }
            let req_id = header
                .get("requestId")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let req = IncomingManualConnectReq {
                id: req_id.clone(),
                from_address: remote_ip,
                from_device_name: header
                    .get("fromDeviceName")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Manual Peer")
                    .to_string(),
                from_device_id: header
                    .get("fromDeviceId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                from_device_platform: header
                    .get("fromDevicePlatform")
                    .and_then(|v| v.as_str())
                    .unwrap_or("other")
                    .to_string(),
                from_device_type: header
                    .get("fromDeviceType")
                    .and_then(|v| v.as_str())
                    .unwrap_or("other")
                    .to_string(),
                from_tls_certificate_sha256: header
                    .get("fromTlsCertificateSha256")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_lowercase(),
                requested_at_ms: now_ms(),
                from_port: header.get("fromPort").and_then(|v| v.as_u64()).map(|p| p as u16),
            };
            let (tx, rx) = oneshot::channel();
            coord
                .incoming_manual_requests
                .lock()
                .await
                .insert(req_id.clone(), req);
            coord
                .incoming_manual_decisions
                .lock()
                .await
                .insert(req_id.clone(), tx);
            emit(EngineEvent::IncomingManualConnectRequestsUpdated {
                requests: coord
                    .incoming_manual_requests
                    .lock()
                    .await
                    .values()
                    .cloned()
                    .collect(),
            });
            let accepted = tokio::time::timeout(Duration::from_secs(INCOMING_DECISION_TIMEOUT_SECS), rx)
                .await
                .ok()
                .and_then(|r| r.ok())
                .unwrap_or(false);
            coord.incoming_manual_requests.lock().await.remove(&req_id);
            coord.incoming_manual_decisions.lock().await.remove(&req_id);
            emit(EngineEvent::IncomingManualConnectRequestsUpdated {
                requests: coord
                    .incoming_manual_requests
                    .lock()
                    .await
                    .values()
                    .cloned()
                    .collect(),
            });
            let _ = reader
                .get_mut()
                .write_all(format!("{}\n", json!({ "accepted": accepted })).as_bytes())
                .await;
            let _ = reader.get_mut().flush().await;
        }
        "dropnet_manual_disconnect" => {
            let notice = RemoteManualDisconnectNotice {
                id: Uuid::new_v4().to_string(),
                from_device_id: header
                    .get("fromDeviceId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                from_device_name: header
                    .get("fromDeviceName")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Peer")
                    .to_string(),
                from_tls_certificate_sha256: header
                    .get("fromTlsCertificateSha256")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_lowercase(),
                at_ms: now_ms(),
            };
            emit(EngineEvent::RemoteManualDisconnectNotice { notice });
            let _ = reader
                .get_mut()
                .write_all(format!("{}\n", json!({ "accepted": true })).as_bytes())
                .await;
            let _ = reader.get_mut().flush().await;
        }
        "dropnet_transfer" => {
            handle_incoming_file_transfer(reader, remote_ip, header, cfg, coord, emit).await;
        }
        _ => {}
    }
}

async fn handle_incoming_file_transfer(
    mut reader: BufReader<tokio_rustls::server::TlsStream<TcpStream>>,
    remote_ip: String,
    header: Value,
    cfg: Arc<RwLock<EngineConfig>>,
    coord: Arc<TransferCoordinator>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
) {
    let transfer_id = header
        .get("transferId")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let file_name = header
        .get("fileName")
        .and_then(|v| v.as_str())
        .unwrap_or("file.bin")
        .to_string();
    let expected_size = header.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
    let from_device_name = header
        .get("fromDeviceName")
        .and_then(|v| v.as_str())
        .unwrap_or(&remote_ip)
        .to_string();
    let from_device_id = header
        .get("fromDeviceId")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let from_fp = header
        .get("fromTlsCertificateSha256")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let session_id = header
        .get("sessionId")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let session_file_count = header
        .get("sessionFileCount")
        .and_then(|v| v.as_u64())
        .map(|n| n as u32);
    let session_file_index = header
        .get("sessionFileIndex")
        .and_then(|v| v.as_u64())
        .map(|n| n as u32);
    let session_total_bytes = header.get("sessionTotalBytes").and_then(|v| v.as_u64());
    let protocol_version = header
        .get("protocolVersion")
        .and_then(|v| v.as_u64())
        .unwrap_or(2) as u32;
    let tls_native = protocol_version >= 4
        && header.get("tlsNative").and_then(|v| v.as_bool()) == Some(true);
    let sender_eph_pub = header
        .get("senderEphemeralPub")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();

    // Enforce Require Pairing Code on untrusted peers.
    let current_cfg = cfg.read().await.clone();
    if current_cfg.pairing_mode_enabled {
        let is_trusted = current_cfg.trusted_peers.iter().any(|p| {
            p.device_id.trim().eq_ignore_ascii_case(&from_device_id)
                && crypto::constant_time_eq(
                    &p.tls_certificate_sha256.trim().to_lowercase(),
                    &from_fp,
                )
        });
        if !is_trusted {
            let _ = reader
                .get_mut()
                .write_all(format!("{}\n", json!({ "accepted": false })).as_bytes())
                .await;
            let _ = reader.get_mut().flush().await;
            return;
        }
    }

    let decision_key = if !session_id.is_empty() {
        format!("{from_device_id}|{remote_ip}|{session_id}")
    } else {
        String::new()
    };

    let mut decided_explicitly = true;
    let accepted = if !decision_key.is_empty() {
        let cached = {
            let mut map = coord.session_decisions.lock().await;
            let now = now_ms();
            map.retain(|_, (_, at)| now - *at <= SESSION_DECISION_TTL_MS);
            map.get(&decision_key).map(|(a, _)| *a)
        };
        if let Some(a) = cached {
            a
        } else {
            await_user_incoming_decision(
                &coord,
                &emit,
                IncomingTransferReq {
                    id: transfer_id.clone(),
                    file_name: file_name.clone(),
                    size: expected_size,
                    from_address: remote_ip.clone(),
                    from_device_name: from_device_name.clone(),
                    requested_at_ms: now_ms(),
                    from_device_id: if from_device_id.is_empty() {
                        None
                    } else {
                        Some(from_device_id.clone())
                    },
                    from_tls_certificate_sha256: if from_fp.is_empty() {
                        None
                    } else {
                        Some(from_fp.clone())
                    },
                    batch_id: Some(session_id.clone()),
                    batch_file_count: session_file_count,
                    batch_index: session_file_index,
                    batch_total_bytes: session_total_bytes,
                    pairing_code: header
                        .get("pairingCode")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string()),
                },
                &mut decided_explicitly,
            )
            .await
        }
    } else {
        await_user_incoming_decision(
            &coord,
            &emit,
            IncomingTransferReq {
                id: transfer_id.clone(),
                file_name: file_name.clone(),
                size: expected_size,
                from_address: remote_ip.clone(),
                from_device_name: from_device_name.clone(),
                requested_at_ms: now_ms(),
                from_device_id: if from_device_id.is_empty() {
                    None
                } else {
                    Some(from_device_id.clone())
                },
                from_tls_certificate_sha256: if from_fp.is_empty() {
                    None
                } else {
                    Some(from_fp.clone())
                },
                batch_id: None,
                batch_file_count: session_file_count,
                batch_index: session_file_index,
                batch_total_bytes: session_total_bytes,
                pairing_code: header
                    .get("pairingCode")
                    .and_then(|v| v.as_str())
                    .map(|s| s.to_string()),
            },
            &mut decided_explicitly,
        )
        .await
    };

    if !decision_key.is_empty() && decided_explicitly {
        coord
            .session_decisions
            .lock()
            .await
            .insert(decision_key.clone(), (accepted, now_ms()));
    }

    if !accepted {
        let _ = reader
            .get_mut()
            .write_all(format!("{}\n", json!({ "accepted": false })).as_bytes())
            .await;
        let _ = reader.get_mut().flush().await;
        return;
    }

    // Negotiate session key for v3/v2 if not using v4 native TLS 1.3 streaming.
    let session_key: Option<[u8; 32]> = if tls_native {
        let resp = json!({
            "accepted": true,
            "protocolVersion": PROTOCOL_VERSION,
            "tlsNative": true,
        });
        if reader
            .get_mut()
            .write_all(format!("{resp}\n").as_bytes())
            .await
            .is_err()
        {
            return;
        }
        let _ = reader.get_mut().flush().await;
        None
    } else if !sender_eph_pub.is_empty() && protocol_version >= 3 {
        let Ok(recv_eph) = crypto::generate_ephemeral_ecdh() else {
            return;
        };
        let Ok(wrapping_key) = crypto::derive_ecdh_wrapping_key(
            recv_eph.secret,
            &sender_eph_pub,
            &format!("{transfer_id}|{from_device_id}"),
        ) else {
            return;
        };
        let resp = json!({
            "accepted": true,
            "protocolVersion": 3,
            "receiverEphemeralPub": recv_eph.public_spki_b64,
        });
        if reader
            .get_mut()
            .write_all(format!("{resp}\n").as_bytes())
            .await
            .is_err()
        {
            return;
        }
        let _ = reader.get_mut().flush().await;

        let mut kx_line = String::new();
        if tokio::time::timeout(Duration::from_secs(15), reader.read_line(&mut kx_line))
            .await
            .ok()
            .and_then(|r| r.ok())
            .unwrap_or(0)
            == 0
        {
            return;
        }
        let Ok(kx) = serde_json::from_str::<Value>(kx_line.trim()) else {
            return;
        };
        let wk = kx.get("wrappedKey").and_then(|v| v.as_str()).unwrap_or("");
        let wiv = kx.get("wrappedIv").and_then(|v| v.as_str()).unwrap_or("");
        let Ok(ct) = B64_STD.decode(wk.trim()) else {
            return;
        };
        let Ok(iv_v) = B64_STD.decode(wiv.trim()) else {
            return;
        };
        if iv_v.len() != 16 {
            return;
        }
        let mut iv = [0u8; 16];
        iv.copy_from_slice(&iv_v);
        let Ok(pt) = crypto::aes_cbc_decrypt(&ct, &wrapping_key, &iv) else {
            return;
        };
        if pt.len() != 32 {
            return;
        }
        let mut sk = [0u8; 32];
        sk.copy_from_slice(&pt);
        Some(sk)
    } else {
        let wk = header.get("wrappedKey").and_then(|v| v.as_str()).unwrap_or("");
        let wiv = header.get("wrappedIv").and_then(|v| v.as_str()).unwrap_or("");
        let Ok(sk) = crypto::unwrap_legacy_v2_session_key(wk, wiv) else {
            let _ = reader
                .get_mut()
                .write_all(format!("{}\n", json!({ "accepted": false })).as_bytes())
                .await;
            return;
        };
        let _ = reader
            .get_mut()
            .write_all(format!("{}\n", json!({ "accepted": true })).as_bytes())
            .await;
        let _ = reader.get_mut().flush().await;
        Some(sk)
    };

    let save_path = resolve_save_path(
        Path::new(&current_cfg.download_dir),
        &file_name,
        current_cfg.categorize_files,
    );
    if let Some(parent) = save_path.parent() {
        let _ = tokio::fs::create_dir_all(parent).await;
    }
    let Ok(out_file) = File::create(&save_path).await else {
        let _ = reader
            .get_mut()
            .write_all(
                format!("{}\n", json!({ "ok": false, "error": "Failed creating destination file." }))
                    .as_bytes(),
            )
            .await;
        return;
    };

    // Stamp actual transfer start NOW (after approval & key exchange).
    let transfer_start_ms = now_ms();
    let start_instant = Instant::now();
    coord.active.lock().await.insert(
        transfer_id.clone(),
        TransferSnapshot {
            id: transfer_id.clone(),
            file_name: file_name.clone(),
            size: expected_size,
            progress: 0.0,
            speed: 0.0,
            status: "transferring".to_string(),
            device_name: from_device_name.clone(),
            started_at_ms: Some(transfer_start_ms),
            completed_at_ms: None,
            eta_seconds: None,
            direction: "received".to_string(),
            local_path: Some(save_path.to_string_lossy().to_string()),
            sha256: None,
            verified: false,
            error_message: None,
            session_id: if session_id.is_empty() {
                None
            } else {
                Some(session_id.clone())
            },
            session_file_count,
            session_file_index,
            session_total_bytes,
        },
    );
    coord.emit_active(&emit).await;

    // Pipeline network reads with buffered disk writes + SHA-256 hashing so
    // Wi-Fi/LAN reads never stall waiting for flash storage writes.
    let (disk_tx, mut disk_rx) = mpsc::channel::<Vec<u8>>(PIPELINE_CHANNEL_DEPTH);
    let disk_writer_handle = tokio::spawn(async move {
        let mut writer = BufWriter::with_capacity(DISK_WRITE_BUFFER_BYTES, out_file);
        let mut hasher = Sha256::new();
        while let Some(chunk) = disk_rx.recv().await {
            hasher.update(&chunk);
            if let Err(e) = writer.write_all(&chunk).await {
                return Err(format!("Disk write error: {e}"));
            }
        }
        if let Err(e) = writer.flush().await {
            return Err(format!("Disk flush failed: {e}"));
        }
        Ok(hex::encode(hasher.finalize()))
    });

    let mut written: u64 = 0;
    let mut last_acked: u64 = 0;
    let mut last_emit = Instant::now();
    let mut expected_trailer_sha: Option<String> = None;
    let mut error_msg: Option<String> = None;
    let mut was_canceled = false;

    loop {
        if coord.is_canceled(&transfer_id, &session_id).await {
            was_canceled = true;
            let _ = reader
                .get_mut()
                .write_all(
                    format!("{}\n", json!({ "ok": false, "error": "cancelled_by_recipient" }))
                        .as_bytes(),
                )
                .await;
            let _ = reader.get_mut().flush().await;
            break;
        }

        let mut hdr = [0u8; 5];
        match reader.read_exact(&mut hdr).await {
            Ok(_) => {}
            Err(e) => {
                error_msg = Some(format!("Stream read error: {e}"));
                break;
            }
        }
        let tag = hdr[0];
        let len = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
        if len > MAX_INCOMING_FRAME_BYTES {
            error_msg = Some("Incoming frame exceeds maximum size.".to_string());
            break;
        }
        let mut body = vec![0u8; len];
        if let Err(e) = reader.read_exact(&mut body).await {
            error_msg = Some(format!("Frame body read error: {e}"));
            break;
        }

        match tag {
            FRAME_TAG_RAW_CHUNK => {
                let chunk_len = body.len() as u64;
                if disk_tx.send(body).await.is_err() {
                    error_msg = Some("Disk writer terminated unexpectedly.".to_string());
                    break;
                }
                written += chunk_len;
            }
            FRAME_TAG_CHUNK => {
                let Some(sk) = session_key else {
                    error_msg = Some("Missing session key for encrypted chunk.".to_string());
                    break;
                };
                if body.len() < 48 {
                    error_msg = Some("Malformed encrypted chunk.".to_string());
                    break;
                }
                let mut iv = [0u8; 16];
                iv.copy_from_slice(&body[..16]);
                let expected_chunk_sha = &body[16..48];
                let cipher = &body[48..];
                let Ok(plain) = crypto::aes_cbc_decrypt(cipher, &sk, &iv) else {
                    error_msg = Some("Chunk decryption failed.".to_string());
                    break;
                };
                let actual_chunk_sha = Sha256::digest(&plain);
                if actual_chunk_sha.as_slice() != expected_chunk_sha {
                    error_msg = Some("Chunk integrity check failed.".to_string());
                    break;
                }
                let chunk_len = plain.len() as u64;
                if disk_tx.send(plain).await.is_err() {
                    error_msg = Some("Disk writer terminated unexpectedly.".to_string());
                    break;
                }
                written += chunk_len;
            }
            FRAME_TAG_TRAILER => {
                if let Ok(trailer) = serde_json::from_slice::<Value>(&body) {
                    expected_trailer_sha = trailer
                        .get("sha256")
                        .and_then(|v| v.as_str())
                        .map(|s| s.trim().to_lowercase());
                }
                break;
            }
            _ => {
                error_msg = Some(format!("Unknown frame tag: {tag}"));
                break;
            }
        }

        if written - last_acked >= ACK_BYTES_THRESHOLD {
            last_acked = written;
            let ack = json!({ "kind": "progress_ack", "written": written });
            let _ = reader.get_mut().write_all(format!("{ack}\n").as_bytes()).await;
            let _ = reader.get_mut().flush().await;
        }

        if last_emit.elapsed() >= Duration::from_millis(PROGRESS_EMIT_INTERVAL_MS) {
            last_emit = Instant::now();
            let elapsed_s = start_instant.elapsed().as_secs_f64().max(0.001);
            let speed = written as f64 / elapsed_s;
            let remaining = expected_size.saturating_sub(written) as f64;
            let eta_seconds = if speed > 1.0 {
                Some((remaining / speed).round() as i64)
            } else {
                None
            };
            let progress = if expected_size == 0 {
                0.99
            } else {
                (written as f64 / expected_size as f64).clamp(0.0, 0.99)
            };
            if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
                entry.progress = progress;
                entry.speed = speed;
                entry.eta_seconds = eta_seconds;
            }
            coord.emit_active(&emit).await;
        }
    }

    // Close pipeline channel and wait for buffered disk writer to flush & finalize SHA-256.
    drop(disk_tx);
    let disk_result = disk_writer_handle.await;

    if was_canceled {
        let _ = tokio::fs::remove_file(&save_path).await;
        if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
            entry.status = "canceled".to_string();
            entry.completed_at_ms = Some(now_ms());
            entry.error_message = Some("Cancelled by recipient.".to_string());
        }
        coord.archive_transfer(&transfer_id, &emit).await;
        return;
    }

    let actual_sha = match disk_result {
        Ok(Ok(sha)) => sha,
        Ok(Err(e)) => {
            if error_msg.is_none() {
                error_msg = Some(e);
            }
            String::new()
        }
        Err(e) => {
            if error_msg.is_none() {
                error_msg = Some(format!("Disk writer join error: {e}"));
            }
            String::new()
        }
    };
    if error_msg.is_none() {
        if let Some(ref exp) = expected_trailer_sha {
            if !crypto::constant_time_eq(exp, &actual_sha) {
                error_msg = Some("Whole-file SHA-256 verification failed.".to_string());
            }
        }
    }

    if let Some(err) = error_msg {
        let _ = tokio::fs::remove_file(&save_path).await;
        let _ = reader
            .get_mut()
            .write_all(format!("{}\n", json!({ "ok": false, "error": err })).as_bytes())
            .await;
        let _ = reader.get_mut().flush().await;
        if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
            entry.status = "failed".to_string();
            entry.completed_at_ms = Some(now_ms());
            entry.error_message = Some(err);
        }
        coord.archive_transfer(&transfer_id, &emit).await;
        return;
    }

    let _ = reader
        .get_mut()
        .write_all(format!("{}\n", json!({ "ok": true })).as_bytes())
        .await;
    let _ = reader.get_mut().flush().await;

    if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
        entry.progress = 1.0;
        entry.status = "completed".to_string();
        entry.completed_at_ms = Some(now_ms());
        entry.sha256 = Some(actual_sha);
        entry.verified = true;
    }
    coord.archive_transfer(&transfer_id, &emit).await;
}

async fn await_user_incoming_decision(
    coord: &Arc<TransferCoordinator>,
    emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
    req: IncomingTransferReq,
    decided_explicitly: &mut bool,
) -> bool {
    let id = req.id.clone();
    let (tx, rx) = oneshot::channel();
    coord
        .incoming_requests
        .lock()
        .await
        .insert(id.clone(), req);
    coord
        .incoming_decisions
        .lock()
        .await
        .insert(id.clone(), tx);
    emit(EngineEvent::IncomingRequestsUpdated {
        requests: coord
            .incoming_requests
            .lock()
            .await
            .values()
            .cloned()
            .collect(),
    });
    let accepted = match tokio::time::timeout(
        Duration::from_secs(INCOMING_DECISION_TIMEOUT_SECS),
        rx,
    )
    .await
    {
        Ok(Ok(val)) => val,
        _ => {
            *decided_explicitly = false;
            false
        }
    };
    coord.incoming_requests.lock().await.remove(&id);
    coord.incoming_decisions.lock().await.remove(&id);
    emit(EngineEvent::IncomingRequestsUpdated {
        requests: coord
            .incoming_requests
            .lock()
            .await
            .values()
            .cloned()
            .collect(),
    });
    accepted
}

#[derive(Debug, PartialEq, Eq)]
enum SendOutcome {
    Finished,
    Rejected,
    Canceled,
    RetryNetwork,
}

/// Sends a batch of files to a single target device: sends file 0 first (one
/// approval prompt), then fans out remaining files up to `MAX_CONCURRENT_SESSION_FILES`.
pub async fn send_files_session(
    target: DeviceInfo,
    file_paths: Vec<String>,
    pairing_code: Option<String>,
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    coord: Arc<TransferCoordinator>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
) {
    let mut candidates = Vec::new();
    let mut total_bytes: u64 = 0;
    for p in file_paths {
        if let Ok(meta) = tokio::fs::metadata(&p).await {
            if meta.is_file() {
                total_bytes += meta.len();
                candidates.push((p, meta.len()));
            }
        }
    }
    if candidates.is_empty() {
        return;
    }

    let session_id = Uuid::new_v4().to_string();
    let total_count = candidates.len() as u32;

    let (first_path, first_size) = candidates[0].clone();
    let first_outcome = send_single_file_with_retry(
        &target,
        &first_path,
        first_size,
        &session_id,
        total_count,
        0,
        total_bytes,
        pairing_code.as_deref(),
        &cfg,
        &identity,
        &coord,
        &emit,
    )
    .await;

    if candidates.len() > 1
        && first_outcome != SendOutcome::Rejected
        && first_outcome != SendOutcome::Canceled
        && !coord.canceled_sessions.lock().await.contains(&session_id)
    {
        let remaining = Arc::new(Mutex::new(
            candidates
                .into_iter()
                .enumerate()
                .skip(1)
                .collect::<Vec<_>>(),
        ));
        let worker_count = MAX_CONCURRENT_SESSION_FILES.min(total_count as usize - 1);
        let mut workers = Vec::with_capacity(worker_count);
        for _ in 0..worker_count {
            let rem = Arc::clone(&remaining);
            let target = target.clone();
            let session_id = session_id.clone();
            let pairing_code = pairing_code.clone();
            let cfg = Arc::clone(&cfg);
            let identity = Arc::clone(&identity);
            let coord = Arc::clone(&coord);
            let emit = Arc::clone(&emit);
            workers.push(tokio::spawn(async move {
                loop {
                    if coord.canceled_sessions.lock().await.contains(&session_id) {
                        return;
                    }
                    let next_item = {
                        let mut q = rem.lock().await;
                        if q.is_empty() {
                            None
                        } else {
                            Some(q.remove(0))
                        }
                    };
                    let Some((idx, (path, size))) = next_item else {
                        return;
                    };
                    let outcome = send_single_file_with_retry(
                        &target,
                        &path,
                        size,
                        &session_id,
                        total_count,
                        idx as u32,
                        total_bytes,
                        pairing_code.as_deref(),
                        &cfg,
                        &identity,
                        &coord,
                        &emit,
                    )
                    .await;
                    if outcome == SendOutcome::Rejected || outcome == SendOutcome::Canceled {
                        coord.cancel_session(&session_id).await;
                        return;
                    }
                }
            }));
        }
        for w in workers {
            let _ = w.await;
        }
    }
    coord.canceled_sessions.lock().await.remove(&session_id);
}

#[allow(clippy::too_many_arguments)]
async fn send_single_file_with_retry(
    target: &DeviceInfo,
    file_path: &str,
    total_size: u64,
    session_id: &str,
    session_file_count: u32,
    session_file_index: u32,
    session_total_bytes: u64,
    pairing_code: Option<&str>,
    cfg: &Arc<RwLock<EngineConfig>>,
    identity: &Arc<IdentityMaterial>,
    coord: &Arc<TransferCoordinator>,
    emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
) -> SendOutcome {
    const MAX_ATTEMPTS: usize = 2;
    for attempt in 1..=MAX_ATTEMPTS {
        let outcome = send_single_file_attempt(
            target,
            file_path,
            total_size,
            session_id,
            session_file_count,
            session_file_index,
            session_total_bytes,
            pairing_code,
            attempt,
            MAX_ATTEMPTS,
            cfg,
            identity,
            coord,
            emit,
        )
        .await;
        match outcome {
            SendOutcome::RetryNetwork if attempt < MAX_ATTEMPTS => {
                tokio::time::sleep(Duration::from_millis(250)).await;
                continue;
            }
            other => return other,
        }
    }
    SendOutcome::Finished
}

#[allow(clippy::too_many_arguments)]
async fn send_single_file_attempt(
    target: &DeviceInfo,
    file_path: &str,
    total_size: u64,
    session_id: &str,
    session_file_count: u32,
    session_file_index: u32,
    session_total_bytes: u64,
    pairing_code: Option<&str>,
    attempt: usize,
    max_attempts: usize,
    cfg: &Arc<RwLock<EngineConfig>>,
    identity: &Arc<IdentityMaterial>,
    coord: &Arc<TransferCoordinator>,
    emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
) -> SendOutcome {
    let transfer_id = Uuid::new_v4().to_string();
    let file_name = Path::new(file_path)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file.bin")
        .to_string();

    // Insert in `connecting` state with `started_at_ms: None` so the session timer
    // does NOT start counting until receiver accepts and data streaming begins!
    coord.active.lock().await.insert(
        transfer_id.clone(),
        TransferSnapshot {
            id: transfer_id.clone(),
            file_name: file_name.clone(),
            size: total_size,
            progress: 0.0,
            speed: 0.0,
            status: "connecting".to_string(),
            device_name: target.device_name.clone(),
            started_at_ms: None,
            completed_at_ms: None,
            eta_seconds: None,
            direction: "sent".to_string(),
            local_path: Some(file_path.to_string()),
            sha256: None,
            verified: false,
            error_message: None,
            session_id: Some(session_id.to_string()),
            session_file_count: Some(session_file_count),
            session_file_index: Some(session_file_index),
            session_total_bytes: Some(session_total_bytes),
        },
    );
    coord.emit_active(emit).await;

    if coord.is_canceled(&transfer_id, session_id).await {
        return finish_canceled_send(&transfer_id, false, coord, emit).await;
    }

    let expected_fp = target.tls_certificate_sha256.trim().to_lowercase();
    if expected_fp.is_empty() {
        return finish_failed_send(
            &transfer_id,
            "Target does not advertise a TLS certificate fingerprint.",
            false,
            coord,
            emit,
        )
        .await;
    }

    let tcp = match tokio::time::timeout(
        Duration::from_secs(12),
        TcpStream::connect((target.ip_address.as_str(), target.port)),
    )
    .await
    {
        Ok(Ok(s)) => s,
        _ => {
            if coord.is_canceled(&transfer_id, session_id).await {
                return finish_canceled_send(&transfer_id, false, coord, emit).await;
            }
            if attempt < max_attempts {
                coord.active.lock().await.remove(&transfer_id);
                coord.emit_active(emit).await;
                return SendOutcome::RetryNetwork;
            }
            return finish_failed_send(&transfer_id, "Unable to connect to peer.", false, coord, emit)
                .await;
        }
    };
    tune_tcp_stream(&tcp);

    let (tls_cfg, _) = crypto::build_tls_client_config(Some(expected_fp));
    let connector = TlsConnector::from(tls_cfg);
    let tls = match tokio::time::timeout(
        Duration::from_secs(12),
        connector.connect(server_name_for_ip(&target.ip_address), tcp),
    )
    .await
    {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => {
            return finish_failed_send(
                &transfer_id,
                &format!("Secure channel verification failed: {e}"),
                false,
                coord,
                emit,
            )
            .await;
        }
        Err(_) => {
            return finish_failed_send(&transfer_id, "TLS handshake timed out.", false, coord, emit)
                .await;
        }
    };

    let (read_half, mut write_half) = tokio::io::split(tls);
    let mut line_reader = BufReader::new(read_half);

    let current_cfg = cfg.read().await.clone();
    let eph = match crypto::generate_ephemeral_ecdh() {
        Ok(e) => e,
        Err(e) => return finish_failed_send(&transfer_id, &e, false, coord, emit).await,
    };

    let mut header = json!({
        "kind": "dropnet_transfer",
        "transferId": transfer_id,
        "fileName": file_name,
        "size": total_size,
        "fromDeviceName": current_cfg.tagged_device_name(),
        "fromDeviceId": current_cfg.device_id,
        "fromTlsCertificateSha256": identity.sha256_fingerprint,
        "sessionId": session_id,
        "sessionFileCount": session_file_count,
        "sessionFileIndex": session_file_index,
        "sessionTotalBytes": session_total_bytes,
        "wrappedKey": "",
        "wrappedIv": "",
        "senderEphemeralPub": eph.public_spki_b64,
        "tlsNative": true,
        "protocolVersion": PROTOCOL_VERSION,
    });
    if let Some(code) = pairing_code {
        header["pairingCode"] = Value::String(code.to_string());
    }
    if write_half
        .write_all(format!("{header}\n").as_bytes())
        .await
        .is_err()
    {
        if attempt < max_attempts {
            coord.active.lock().await.remove(&transfer_id);
            coord.emit_active(emit).await;
            return SendOutcome::RetryNetwork;
        }
        return finish_failed_send(&transfer_id, "Failed writing transfer header.", false, coord, emit)
            .await;
    }
    let _ = write_half.flush().await;

    let mut resp_line = String::new();
    let accept_wait = tokio::select! {
        res = tokio::time::timeout(Duration::from_secs(SENDER_ACCEPT_TIMEOUT_SECS), line_reader.read_line(&mut resp_line)) => res,
        _ = async {
            loop {
                if coord.is_canceled(&transfer_id, session_id).await {
                    break;
                }
                coord.cancel_notify.notified().await;
            }
        } => {
            return finish_canceled_send(&transfer_id, false, coord, emit).await;
        }
    };

    let Ok(Ok(n)) = accept_wait else {
        if coord.is_canceled(&transfer_id, session_id).await {
            return finish_canceled_send(&transfer_id, false, coord, emit).await;
        }
        if attempt < max_attempts {
            coord.active.lock().await.remove(&transfer_id);
            coord.emit_active(emit).await;
            return SendOutcome::RetryNetwork;
        }
        return finish_failed_send(&transfer_id, "Timed out waiting for receiver response.", false, coord, emit)
            .await;
    };
    if n == 0 {
        return finish_failed_send(&transfer_id, "Connection closed by receiver.", false, coord, emit)
            .await;
    }

    let Ok(resp) = serde_json::from_str::<Value>(resp_line.trim()) else {
        return finish_failed_send(&transfer_id, "Invalid receiver response.", false, coord, emit)
            .await;
    };
    let accepted = resp.get("accepted").and_then(|v| v.as_bool()).unwrap_or(false);
    if !accepted {
        if coord.is_canceled(&transfer_id, session_id).await {
            return finish_canceled_send(&transfer_id, false, coord, emit).await;
        }
        if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
            entry.status = "canceled".to_string();
            entry.completed_at_ms = Some(now_ms());
            entry.error_message = Some("Rejected by receiver.".to_string());
        }
        coord.archive_transfer(&transfer_id, emit).await;
        return SendOutcome::Rejected;
    }

    let peer_ver = resp
        .get("protocolVersion")
        .and_then(|v| v.as_u64())
        .unwrap_or(3) as u32;
    let use_v4 = peer_ver >= 4 && resp.get("tlsNative").and_then(|v| v.as_bool()) == Some(true);

    let v3_session_key: Option<[u8; 32]> = if use_v4 {
        None
    } else {
        let Some(recv_pub) = resp.get("receiverEphemeralPub").and_then(|v| v.as_str()) else {
            return finish_failed_send(&transfer_id, "Missing receiver ECDH key.", false, coord, emit)
                .await;
        };
        let Ok(wrapping_key) = crypto::derive_ecdh_wrapping_key(
            eph.secret,
            recv_pub,
            &format!("{transfer_id}|{}", current_cfg.device_id),
        ) else {
            return finish_failed_send(&transfer_id, "ECDH derivation failed.", false, coord, emit)
                .await;
        };
        let sk = crypto::random_bytes::<32>();
        let iv = crypto::random_bytes::<16>();
        let ct = crypto::aes_cbc_encrypt(&sk, &wrapping_key, &iv);
        let kx = json!({
            "kind": "dropnet_key_exchange",
            "wrappedKey": B64_STD.encode(ct),
            "wrappedIv": B64_STD.encode(iv),
        });
        if write_half
            .write_all(format!("{kx}\n").as_bytes())
            .await
            .is_err()
        {
            return finish_failed_send(&transfer_id, "Key exchange write failed.", false, coord, emit)
                .await;
        }
        let _ = write_half.flush().await;
        Some(sk)
    };

    // Receiver accepted! Stamp actual transfer start NOW so sender & receiver timers agree!
    let actual_start_ms = now_ms();
    let start_instant = Instant::now();
    if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
        entry.status = "transferring".to_string();
        entry.started_at_ms = Some(actual_start_ms);
    }
    coord.emit_active(emit).await;

    // Background reader for receiver `progress_ack` & final `{"ok": ...}` response.
    let confirmed_written = Arc::new(Mutex::new(0u64));
    let ack_notify = Arc::new(Notify::new());
    let (final_tx, mut final_rx) = oneshot::channel::<Value>();
    {
        let confirmed_written = Arc::clone(&confirmed_written);
        let ack_notify = Arc::clone(&ack_notify);
        let coord_c = Arc::clone(coord);
        let emit_c = Arc::clone(emit);
        let tid = transfer_id.clone();
        tokio::spawn(async move {
            let mut last_emit = Instant::now();
            loop {
                let mut line = String::new();
                match line_reader.read_line(&mut line).await {
                    Ok(0) => {
                        let _ = final_tx.send(json!({ "ok": false, "error": "Connection closed by peer." }));
                        ack_notify.notify_waiters();
                        return;
                    }
                    Ok(_) => {
                        let Ok(map) = serde_json::from_str::<Value>(line.trim()) else {
                            continue;
                        };
                        if map.get("kind").and_then(|v| v.as_str()) == Some("progress_ack") {
                            let w = map.get("written").and_then(|v| v.as_u64()).unwrap_or(0);
                            {
                                let mut cw = confirmed_written.lock().await;
                                if w > *cw {
                                    *cw = w;
                                }
                            }
                            ack_notify.notify_waiters();
                            if last_emit.elapsed() >= Duration::from_millis(PROGRESS_EMIT_INTERVAL_MS) {
                                last_emit = Instant::now();
                                let elapsed_s = start_instant.elapsed().as_secs_f64().max(0.001);
                                let speed = w as f64 / elapsed_s;
                                let rem = total_size.saturating_sub(w) as f64;
                                let eta = if speed > 1.0 {
                                    Some((rem / speed).round() as i64)
                                } else {
                                    None
                                };
                                let progress = if total_size == 0 {
                                    0.99
                                } else {
                                    (w as f64 / total_size as f64).clamp(0.0, 0.99)
                                };
                                if let Some(entry) = coord_c.active.lock().await.get_mut(&tid) {
                                    entry.progress = progress;
                                    entry.speed = speed;
                                    entry.eta_seconds = eta;
                                }
                                coord_c.emit_active(&emit_c).await;
                            }
                            continue;
                        }
                        let _ = final_tx.send(map);
                        ack_notify.notify_waiters();
                        return;
                    }
                    Err(e) => {
                        let _ = final_tx.send(json!({ "ok": false, "error": e.to_string() }));
                        ack_notify.notify_waiters();
                        return;
                    }
                }
            }
        });
    }

    let Ok(mut in_file) = File::open(file_path).await else {
        return finish_failed_send(&transfer_id, "Failed opening source file.", false, coord, emit)
            .await;
    };

    // Pipeline disk reads + SHA-256 hashing with buffered TLS writes so
    // network transmission never stalls waiting for flash/disk reads.
    let (read_tx, mut read_rx) = mpsc::channel::<Result<Vec<u8>, String>>(PIPELINE_CHANNEL_DEPTH);
    let reader_handle = tokio::spawn(async move {
        let mut hasher = Sha256::new();
        loop {
            let mut chunk = vec![0u8; DEFAULT_CHUNK_SIZE];
            let mut filled = 0usize;
            while filled < DEFAULT_CHUNK_SIZE {
                match in_file.read(&mut chunk[filled..]).await {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(e) => {
                        let _ = read_tx.send(Err(format!("File read error: {e}"))).await;
                        return Err(format!("File read error: {e}"));
                    }
                }
            }
            if filled == 0 {
                break;
            }
            chunk.truncate(filled);
            hasher.update(&chunk);
            if read_tx.send(Ok(chunk)).await.is_err() {
                return Err("Send loop canceled.".to_string());
            }
        }
        Ok(hex::encode(hasher.finalize()))
    });

    let mut tls_writer = BufWriter::with_capacity(TLS_WRITE_BUFFER_BYTES, write_half);
    let mut sent: u64 = 0;
    let speed_limit = current_cfg.speed_limit_bytes_per_sec;

    while let Some(chunk_res) = read_rx.recv().await {
        if coord.is_canceled(&transfer_id, session_id).await {
            drop(read_rx);
            return finish_canceled_send(&transfer_id, false, coord, emit).await;
        }
        if let Ok(early) = final_rx.try_recv() {
            drop(read_rx);
            let err = early.get("error").and_then(|v| v.as_str()).unwrap_or("");
            if err.contains("cancelled_by_recipient") {
                return finish_canceled_send(&transfer_id, true, coord, emit).await;
            }
            return finish_failed_send(&transfer_id, err, false, coord, emit).await;
        }

        let plain = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                return finish_failed_send(&transfer_id, &e, false, coord, emit).await;
            }
        };
        let n = plain.len();

        let write_result = if use_v4 {
            let mut frame_hdr = [0u8; 5];
            frame_hdr[0] = FRAME_TAG_RAW_CHUNK;
            frame_hdr[1..5].copy_from_slice(&(n as u32).to_be_bytes());
            match tls_writer.write_all(&frame_hdr).await {
                Ok(_) => tls_writer.write_all(&plain).await,
                Err(e) => Err(e),
            }
        } else {
            let sk = v3_session_key.unwrap();
            let iv = crypto::random_bytes::<16>();
            let chunk_sha = Sha256::digest(&plain);
            let ct = crypto::aes_cbc_encrypt(&plain, &sk, &iv);
            let body_len = 16 + 32 + ct.len();
            let mut frame_hdr = [0u8; 5];
            frame_hdr[0] = FRAME_TAG_CHUNK;
            frame_hdr[1..5].copy_from_slice(&(body_len as u32).to_be_bytes());
            let mut frame = Vec::with_capacity(5 + body_len);
            frame.extend_from_slice(&frame_hdr);
            frame.extend_from_slice(&iv);
            frame.extend_from_slice(chunk_sha.as_slice());
            frame.extend_from_slice(&ct);
            tls_writer.write_all(&frame).await
        };

        if let Err(e) = write_result {
            drop(read_rx);
            if coord.is_canceled(&transfer_id, session_id).await {
                return finish_canceled_send(&transfer_id, false, coord, emit).await;
            }
            if attempt < max_attempts {
                coord.active.lock().await.remove(&transfer_id);
                coord.emit_active(emit).await;
                return SendOutcome::RetryNetwork;
            }
            return finish_failed_send(&transfer_id, &format!("Socket write error: {e}"), false, coord, emit)
                .await;
        }
        sent += n as u64;

        // Sliding-window backpressure synced with receiver's `progress_ack`.
        while sent.saturating_sub(*confirmed_written.lock().await) >= MAX_UNACKED_IN_FLIGHT
            && !coord.is_canceled(&transfer_id, session_id).await
        {
            let _ = tls_writer.flush().await;
            let _ = tokio::time::timeout(Duration::from_millis(500), ack_notify.notified()).await;
            break;
        }

        if speed_limit > 0 {
            let wait_ms = ((n as f64 / speed_limit as f64) * 1000.0).round() as u64;
            if wait_ms > 1 {
                let _ = tls_writer.flush().await;
                tokio::time::sleep(Duration::from_millis(wait_ms)).await;
            }
        }
    }

    let checksum = match reader_handle.await {
        Ok(Ok(sha)) => sha,
        Ok(Err(e)) => {
            return finish_failed_send(&transfer_id, &e, false, coord, emit).await;
        }
        Err(e) => {
            return finish_failed_send(&transfer_id, &format!("Reader task error: {e}"), false, coord, emit)
                .await;
        }
    };
    let trailer = json!({ "sha256": checksum }).to_string();
    let mut tr_hdr = [0u8; 5];
    tr_hdr[0] = FRAME_TAG_TRAILER;
    tr_hdr[1..5].copy_from_slice(&(trailer.len() as u32).to_be_bytes());
    let _ = tls_writer.write_all(&tr_hdr).await;
    let _ = tls_writer.write_all(trailer.as_bytes()).await;
    let _ = tls_writer.flush().await;

    let completion = tokio::time::timeout(Duration::from_secs(30), final_rx)
        .await
        .ok()
        .and_then(|r| r.ok())
        .unwrap_or_else(|| json!({ "ok": false, "error": "Timeout waiting for receiver confirmation." }));

    if completion.get("ok").and_then(|v| v.as_bool()) == Some(true) {
        if let Some(entry) = coord.active.lock().await.get_mut(&transfer_id) {
            entry.progress = 1.0;
            entry.status = "completed".to_string();
            entry.completed_at_ms = Some(now_ms());
            entry.sha256 = Some(checksum);
            entry.verified = true;
        }
        coord.archive_transfer(&transfer_id, emit).await;
        SendOutcome::Finished
    } else {
        let reason = completion
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("Receiver reported transfer failure.");
        if reason.contains("cancelled_by_recipient") {
            return finish_canceled_send(&transfer_id, true, coord, emit).await;
        }
        if coord.is_canceled(&transfer_id, session_id).await {
            return finish_canceled_send(&transfer_id, false, coord, emit).await;
        }
        if attempt < max_attempts {
            coord.active.lock().await.remove(&transfer_id);
            coord.emit_active(emit).await;
            return SendOutcome::RetryNetwork;
        }
        finish_failed_send(&transfer_id, reason, false, coord, emit).await
    }
}

async fn finish_canceled_send(
    transfer_id: &str,
    by_recipient: bool,
    coord: &Arc<TransferCoordinator>,
    emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
) -> SendOutcome {
    coord.canceled_transfers.lock().await.remove(transfer_id);
    if let Some(entry) = coord.active.lock().await.get_mut(transfer_id) {
        entry.status = "canceled".to_string();
        entry.completed_at_ms = Some(now_ms());
        entry.error_message = Some(if by_recipient {
            "Cancelled by recipient.".to_string()
        } else {
            "Canceled by sender.".to_string()
        });
    }
    coord.archive_transfer(transfer_id, emit).await;
    SendOutcome::Canceled
}

async fn finish_failed_send(
    transfer_id: &str,
    reason: &str,
    _retryable: bool,
    coord: &Arc<TransferCoordinator>,
    emit: &Arc<dyn Fn(EngineEvent) + Send + Sync>,
) -> SendOutcome {
    if let Some(entry) = coord.active.lock().await.get_mut(transfer_id) {
        entry.status = "failed".to_string();
        entry.completed_at_ms = Some(now_ms());
        entry.error_message = Some(reason.to_string());
    }
    coord.archive_transfer(transfer_id, emit).await;
    SendOutcome::Finished
}

pub async fn send_control_request(
    target: &DeviceInfo,
    payload: Value,
    timeout: Duration,
) -> Result<(Value, String), String> {
    let tcp = tokio::time::timeout(Duration::from_secs(12), TcpStream::connect((target.ip_address.as_str(), target.port)))
        .await
        .map_err(|_| "Control connect timed out".to_string())?
        .map_err(|e| format!("Control TCP connect failed: {e}"))?;
    tune_tcp_stream(&tcp);

    let expected = if target.tls_certificate_sha256.trim().is_empty() {
        None
    } else {
        Some(target.tls_certificate_sha256.trim().to_lowercase())
    };
    let (tls_cfg, observed_fp) = crypto::build_tls_client_config(expected);
    let connector = TlsConnector::from(tls_cfg);
    let mut tls = tokio::time::timeout(
        Duration::from_secs(12),
        connector.connect(server_name_for_ip(&target.ip_address), tcp),
    )
    .await
    .map_err(|_| "Control TLS handshake timed out".to_string())?
    .map_err(|e| format!("Control TLS handshake failed: {e}"))?;

    tls.write_all(format!("{payload}\n").as_bytes())
        .await
        .map_err(|e| format!("Control write failed: {e}"))?;
    tls.flush().await.map_err(|e| format!("Control flush failed: {e}"))?;

    let mut reader = BufReader::with_capacity(TLS_READ_BUFFER_BYTES, tls);
    let mut line = String::new();
    tokio::time::timeout(timeout, reader.read_line(&mut line))
        .await
        .map_err(|_| "Control response timed out".to_string())?
        .map_err(|e| format!("Control read failed: {e}"))?;
    let val: Value =
        serde_json::from_str(line.trim()).map_err(|e| format!("Invalid control JSON: {e}"))?;
    let fp = observed_fp
        .lock()
        .ok()
        .and_then(|g| g.clone())
        .unwrap_or_default();
    Ok((val, fp))
}

fn resolve_save_path(base_dir: &Path, raw_name: &str, categorize: bool) -> PathBuf {
    let safe_name: String = Path::new(raw_name)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file.bin")
        .chars()
        .map(|c| match c {
            '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*' => '_',
            _ => c,
        })
        .collect();
    let dir = if categorize {
        let ext = Path::new(&safe_name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();
        let sub = match ext.as_str() {
            "jpg" | "jpeg" | "png" | "gif" | "webp" | "bmp" | "heic" | "svg" => "Images",
            "mp4" | "mkv" | "mov" | "avi" | "webm" | "m4v" => "Videos",
            "mp3" | "wav" | "flac" | "aac" | "ogg" | "m4a" => "Audio",
            "pdf" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "txt" | "md" | "csv" => {
                "Documents"
            }
            "apk" | "exe" | "msi" | "dmg" | "deb" | "appimage" | "ipa" => "Apps",
            "zip" | "tar" | "gz" | "rar" | "7z" => "Archives",
            _ => "Others",
        };
        base_dir.join(sub)
    } else {
        base_dir.to_path_buf()
    };

    let candidate = dir.join(&safe_name);
    if !candidate.exists() {
        return candidate;
    }
    let stem = Path::new(&safe_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let ext = Path::new(&safe_name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("");
    for i in 1..10_000 {
        let numbered = if ext.is_empty() {
            format!("{stem} ({i})")
        } else {
            format!("{stem} ({i}).{ext}")
        };
        let next = dir.join(numbered);
        if !next.exists() {
            return next;
        }
    }
    candidate
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::watch;

    #[tokio::test]
    async fn v4_loopback_transfer_verifies_sha256_and_synchronizes_timer_after_approval() {
        let sender_dir = tempfile::tempdir().unwrap();
        let recv_dir = tempfile::tempdir().unwrap();
        let recv_dl = recv_dir.path().join("downloads");
        std::fs::create_dir_all(&recv_dl).unwrap();

        let src_file = sender_dir.path().join("sample.bin");
        let payload: Vec<u8> = (0..(2 * 1024 * 1024 + 123)).map(|i| (i % 251) as u8).collect();
        std::fs::write(&src_file, &payload).unwrap();

        let sender_id = Arc::new(crypto::load_or_create_identity(sender_dir.path()).unwrap());
        let recv_id = Arc::new(crypto::load_or_create_identity(recv_dir.path()).unwrap());

        let port = 45791u16;
        let recv_cfg = Arc::new(RwLock::new(EngineConfig {
            support_dir: recv_dir.path().to_string_lossy().to_string(),
            download_dir: recv_dl.to_string_lossy().to_string(),
            device_base_name: "Receiver".into(),
            device_number: 2222,
            manufacturer_tag: "".into(),
            platform_tag: "Windows".into(),
            device_type: "desktop".into(),
            device_id: "recv-dev".into(),
            discovery_port: 45790,
            listening_port: port,
            broadcasting_enabled: false,
            full_private_mode: false,
            pairing_mode_enabled: false,
            manual_connect_enabled: true,
            categorize_files: false,
            speed_limit_bytes_per_sec: 0,
            trusted_peers: vec![],
        }));
        let sender_cfg = Arc::new(RwLock::new(EngineConfig {
            support_dir: sender_dir.path().to_string_lossy().to_string(),
            download_dir: sender_dir.path().to_string_lossy().to_string(),
            device_base_name: "Sender".into(),
            device_number: 1111,
            manufacturer_tag: "".into(),
            platform_tag: "Windows".into(),
            device_type: "laptop".into(),
            device_id: "send-dev".into(),
            discovery_port: 45790,
            listening_port: 45792,
            broadcasting_enabled: false,
            full_private_mode: false,
            pairing_mode_enabled: false,
            manual_connect_enabled: true,
            categorize_files: false,
            speed_limit_bytes_per_sec: 0,
            trusted_peers: vec![],
        }));

        let recv_coord = Arc::new(TransferCoordinator::new());
        let send_coord = Arc::new(TransferCoordinator::new());

        let recv_durations = Arc::new(Mutex::new(Vec::<i64>::new()));
        let send_durations = Arc::new(Mutex::new(Vec::<i64>::new()));

        let rc_for_cb = Arc::clone(&recv_coord);
        let rd_for_cb = Arc::clone(&recv_durations);
        let recv_emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(move |ev| {
            match ev {
                EngineEvent::IncomingRequestsUpdated { requests } => {
                    for r in requests {
                        let c = Arc::clone(&rc_for_cb);
                        // Simulate a 400ms human delay tapping Accept!
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_millis(400)).await;
                            c.resolve_incoming(&r.id, true).await;
                        });
                    }
                }
                EngineEvent::TransferCompleted { duration_ms, .. } => {
                    let d = Arc::clone(&rd_for_cb);
                    tokio::spawn(async move {
                        d.lock().await.push(duration_ms);
                    });
                }
                _ => {}
            }
        });

        let sd_for_cb = Arc::clone(&send_durations);
        let send_emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(move |ev| {
            if let EngineEvent::TransferCompleted { duration_ms, .. } = ev {
                let d = Arc::clone(&sd_for_cb);
                tokio::spawn(async move {
                    d.lock().await.push(duration_ms);
                });
            }
        });

        let (shut_tx, shut_rx) = watch::channel(false);
        let server_handle = tokio::spawn(run_tcp_receiver_loop(
            Arc::clone(&recv_cfg),
            Arc::clone(&recv_id),
            Arc::clone(&recv_coord),
            Arc::clone(&recv_emit),
            shut_rx,
        ));
        tokio::time::sleep(Duration::from_millis(120)).await;

        let target = DeviceInfo {
            device_id: "recv-dev".into(),
            device_name: "Receiver #2222".into(),
            manufacturer: "".into(),
            platform: "Windows".into(),
            ip_address: "127.0.0.1".into(),
            device_type: "desktop".into(),
            is_online: true,
            last_seen_ms: now_ms(),
            tls_certificate_sha256: recv_id.sha256_fingerprint.clone(),
            port,
            is_manual: false,
            is_probed: false,
        };

        send_files_session(
            target,
            vec![src_file.to_string_lossy().to_string()],
            None,
            sender_cfg,
            sender_id,
            send_coord,
            send_emit,
        )
        .await;

        tokio::time::sleep(Duration::from_millis(100)).await;
        let _ = shut_tx.send(true);
        let _ = server_handle.await;

        let received = std::fs::read(recv_dl.join("sample.bin")).unwrap();
        assert_eq!(received, payload);

        let s_dur = *send_durations.lock().await.first().unwrap();
        let r_dur = *recv_durations.lock().await.first().unwrap();
        // Neither sender nor receiver should include the 400ms approval wait!
        assert!(
            s_dur < 350 && r_dur < 350,
            "Expected actual transfer duration (<350ms) excluding 400ms approval wait; got sender={s_dur}ms receiver={r_dur}ms"
        );
    }

    fn make_test_cfg(
        dir: &Path,
        dl: &Path,
        name: &str,
        num: u16,
        dev_id: &str,
        port: u16,
    ) -> EngineConfig {
        EngineConfig {
            support_dir: dir.to_string_lossy().to_string(),
            download_dir: dl.to_string_lossy().to_string(),
            device_base_name: name.into(),
            device_number: num,
            manufacturer_tag: "".into(),
            platform_tag: "Windows".into(),
            device_type: "desktop".into(),
            device_id: dev_id.into(),
            discovery_port: port.saturating_sub(1),
            listening_port: port,
            broadcasting_enabled: false,
            full_private_mode: false,
            pairing_mode_enabled: false,
            manual_connect_enabled: true,
            categorize_files: false,
            speed_limit_bytes_per_sec: 0,
            trusted_peers: vec![],
        }
    }

    #[tokio::test]
    async fn receiver_reject_causes_zero_retries_and_canceled_status() {
        let sender_dir = tempfile::tempdir().unwrap();
        let recv_dir = tempfile::tempdir().unwrap();
        let recv_dl = recv_dir.path().join("downloads");
        std::fs::create_dir_all(&recv_dl).unwrap();

        let src_file = sender_dir.path().join("reject_me.txt");
        std::fs::write(&src_file, b"hello reject").unwrap();

        let sender_id = Arc::new(crypto::load_or_create_identity(sender_dir.path()).unwrap());
        let recv_id = Arc::new(crypto::load_or_create_identity(recv_dir.path()).unwrap());

        let port = 45795u16;
        let recv_cfg = Arc::new(RwLock::new(make_test_cfg(
            recv_dir.path(),
            &recv_dl,
            "RejectRecv",
            2222,
            "reject-recv",
            port,
        )));
        let sender_cfg = Arc::new(RwLock::new(make_test_cfg(
            sender_dir.path(),
            sender_dir.path(),
            "RejectSend",
            1111,
            "reject-send",
            45796,
        )));

        let recv_coord = Arc::new(TransferCoordinator::new());
        let send_coord = Arc::new(TransferCoordinator::new());
        let incoming_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let send_completed = Arc::new(Mutex::new(Vec::<TransferSnapshot>::new()));

        let rc = Arc::clone(&recv_coord);
        let ic = Arc::clone(&incoming_count);
        let recv_emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(move |ev| {
            if let EngineEvent::IncomingRequestsUpdated { requests } = ev {
                for r in requests {
                    ic.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let c = Arc::clone(&rc);
                    tokio::spawn(async move {
                        c.resolve_incoming(&r.id, false).await;
                    });
                }
            }
        });

        let sc_list = Arc::clone(&send_completed);
        let send_emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(move |ev| {
            if let EngineEvent::TransferCompleted { transfer, .. } = ev {
                let l = Arc::clone(&sc_list);
                tokio::spawn(async move {
                    l.lock().await.push(transfer);
                });
            }
        });

        let (shut_tx, shut_rx) = watch::channel(false);
        let server_handle = tokio::spawn(run_tcp_receiver_loop(
            Arc::clone(&recv_cfg),
            Arc::clone(&recv_id),
            Arc::clone(&recv_coord),
            Arc::clone(&recv_emit),
            shut_rx,
        ));
        tokio::time::sleep(Duration::from_millis(120)).await;

        let target = DeviceInfo {
            device_id: "reject-recv".into(),
            device_name: "RejectRecv #2222".into(),
            manufacturer: "".into(),
            platform: "Windows".into(),
            ip_address: "127.0.0.1".into(),
            device_type: "desktop".into(),
            is_online: true,
            last_seen_ms: now_ms(),
            tls_certificate_sha256: recv_id.sha256_fingerprint.clone(),
            port,
            is_manual: false,
            is_probed: false,
        };

        send_files_session(
            target,
            vec![src_file.to_string_lossy().to_string()],
            None,
            sender_cfg,
            sender_id,
            send_coord,
            send_emit,
        )
        .await;

        tokio::time::sleep(Duration::from_millis(100)).await;
        let _ = shut_tx.send(true);
        let _ = server_handle.await;

        assert_eq!(
            incoming_count.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "Rejected transfer must NOT be retried"
        );
        let results = send_completed.lock().await;
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].status, "canceled");
        assert!(results[0].started_at_ms.is_none());
    }

    #[tokio::test]
    async fn parallel_sending_to_two_receivers_simultaneously_verifies_both() {
        let sender_dir = tempfile::tempdir().unwrap();
        let recv1_dir = tempfile::tempdir().unwrap();
        let recv2_dir = tempfile::tempdir().unwrap();
        let dl1 = recv1_dir.path().join("dl");
        let dl2 = recv2_dir.path().join("dl");
        std::fs::create_dir_all(&dl1).unwrap();
        std::fs::create_dir_all(&dl2).unwrap();

        let src_file = sender_dir.path().join("parallel.dat");
        let payload: Vec<u8> = (0..(512 * 1024 + 77)).map(|i| (i % 199) as u8).collect();
        std::fs::write(&src_file, &payload).unwrap();

        let sender_id = Arc::new(crypto::load_or_create_identity(sender_dir.path()).unwrap());
        let recv1_id = Arc::new(crypto::load_or_create_identity(recv1_dir.path()).unwrap());
        let recv2_id = Arc::new(crypto::load_or_create_identity(recv2_dir.path()).unwrap());

        let port1 = 45801u16;
        let port2 = 45803u16;
        let cfg1 = Arc::new(RwLock::new(make_test_cfg(
            recv1_dir.path(),
            &dl1,
            "RecvOne",
            1001,
            "recv-1",
            port1,
        )));
        let cfg2 = Arc::new(RwLock::new(make_test_cfg(
            recv2_dir.path(),
            &dl2,
            "RecvTwo",
            1002,
            "recv-2",
            port2,
        )));
        let sender_cfg = Arc::new(RwLock::new(make_test_cfg(
            sender_dir.path(),
            sender_dir.path(),
            "ParallelSend",
            1000,
            "send-p",
            45805,
        )));

        let coord1 = Arc::new(TransferCoordinator::new());
        let coord2 = Arc::new(TransferCoordinator::new());
        let send_coord = Arc::new(TransferCoordinator::new());

        let mk_auto_accept = |c: Arc<TransferCoordinator>| -> Arc<dyn Fn(EngineEvent) + Send + Sync> {
            Arc::new(move |ev| {
                if let EngineEvent::IncomingRequestsUpdated { requests } = ev {
                    for r in requests {
                        let cc = Arc::clone(&c);
                        tokio::spawn(async move {
                            cc.resolve_incoming(&r.id, true).await;
                        });
                    }
                }
            })
        };

        let (shut1_tx, shut1_rx) = watch::channel(false);
        let (shut2_tx, shut2_rx) = watch::channel(false);
        let h1 = tokio::spawn(run_tcp_receiver_loop(
            Arc::clone(&cfg1),
            Arc::clone(&recv1_id),
            Arc::clone(&coord1),
            mk_auto_accept(Arc::clone(&coord1)),
            shut1_rx,
        ));
        let h2 = tokio::spawn(run_tcp_receiver_loop(
            Arc::clone(&cfg2),
            Arc::clone(&recv2_id),
            Arc::clone(&coord2),
            mk_auto_accept(Arc::clone(&coord2)),
            shut2_rx,
        ));
        tokio::time::sleep(Duration::from_millis(120)).await;

        let t1 = DeviceInfo {
            device_id: "recv-1".into(),
            device_name: "RecvOne #1001".into(),
            manufacturer: "".into(),
            platform: "Windows".into(),
            ip_address: "127.0.0.1".into(),
            device_type: "desktop".into(),
            is_online: true,
            last_seen_ms: now_ms(),
            tls_certificate_sha256: recv1_id.sha256_fingerprint.clone(),
            port: port1,
            is_manual: false,
            is_probed: false,
        };
        let t2 = DeviceInfo {
            device_id: "recv-2".into(),
            device_name: "RecvTwo #1002".into(),
            manufacturer: "".into(),
            platform: "Windows".into(),
            ip_address: "127.0.0.1".into(),
            device_type: "desktop".into(),
            is_online: true,
            last_seen_ms: now_ms(),
            tls_certificate_sha256: recv2_id.sha256_fingerprint.clone(),
            port: port2,
            is_manual: false,
            is_probed: false,
        };

        let noop_emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(|_| {});
        let f1 = send_files_session(
            t1,
            vec![src_file.to_string_lossy().to_string()],
            None,
            Arc::clone(&sender_cfg),
            Arc::clone(&sender_id),
            Arc::clone(&send_coord),
            Arc::clone(&noop_emit),
        );
        let f2 = send_files_session(
            t2,
            vec![src_file.to_string_lossy().to_string()],
            None,
            Arc::clone(&sender_cfg),
            Arc::clone(&sender_id),
            Arc::clone(&send_coord),
            Arc::clone(&noop_emit),
        );
        tokio::join!(f1, f2);

        tokio::time::sleep(Duration::from_millis(100)).await;
        let _ = shut1_tx.send(true);
        let _ = shut2_tx.send(true);
        let _ = h1.await;
        let _ = h2.await;

        assert_eq!(std::fs::read(dl1.join("parallel.dat")).unwrap(), payload);
        assert_eq!(std::fs::read(dl2.join("parallel.dat")).unwrap(), payload);
    }

    #[tokio::test]
    async fn check_direct_device_and_manual_connect_and_pairing_controls() {
        let dir = tempfile::tempdir().unwrap();
        let dl = dir.path().join("dl");
        std::fs::create_dir_all(&dl).unwrap();

        let id = Arc::new(crypto::load_or_create_identity(dir.path()).unwrap());
        let port = 45811u16;
        let mut cfg_val = make_test_cfg(dir.path(), &dl, "ControlHost", 3333, "ctrl-host", port);
        cfg_val.manual_connect_enabled = false;
        let cfg = Arc::new(RwLock::new(cfg_val));
        let coord = Arc::new(TransferCoordinator::new());

        let cc = Arc::clone(&coord);
        let emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(move |ev| match ev {
            EngineEvent::IncomingManualConnectRequestsUpdated { requests } => {
                for r in requests {
                    let c = Arc::clone(&cc);
                    tokio::spawn(async move {
                        c.resolve_manual_connect(&r.id, true).await;
                    });
                }
            }
            EngineEvent::IncomingPairingRequestsUpdated { requests } => {
                for r in requests {
                    let c = Arc::clone(&cc);
                    tokio::spawn(async move {
                        c.resolve_pairing(&r.id, true).await;
                    });
                }
            }
            _ => {}
        });

        let (shut_tx, shut_rx) = watch::channel(false);
        let handle = tokio::spawn(run_tcp_receiver_loop(
            Arc::clone(&cfg),
            Arc::clone(&id),
            Arc::clone(&coord),
            emit,
            shut_rx,
        ));
        tokio::time::sleep(Duration::from_millis(120)).await;

        // 1) Info probe with user_initiated_direct_ip = false must NOT set "Direct IP Connection"
        let non_manual = check_direct_device("127.0.0.1", port, Duration::from_secs(3), false)
            .await
            .unwrap();
        assert_eq!(non_manual.device_id, "ctrl-host");
        assert!(non_manual.manufacturer.is_empty());

        // 2) Info probe with user_initiated_direct_ip = true sets "Direct IP Connection"
        let manual_info = check_direct_device("127.0.0.1", port, Duration::from_secs(3), true)
            .await
            .unwrap();
        assert_eq!(manual_info.manufacturer, "Direct IP Connection");

        // 3) Manual connect rejected when manual_connect_enabled == false
        let mc_payload = json!({
            "kind": "dropnet_manual_connect",
            "requestId": "mc-1",
            "fromDeviceName": "Peer #1",
            "fromDeviceId": "peer-1",
            "fromDevicePlatform": "Windows",
            "fromDeviceType": "laptop",
            "fromTlsCertificateSha256": "abcd",
            "fromPort": 45455,
        });
        let (resp1, _) = send_control_request(&manual_info, mc_payload.clone(), Duration::from_secs(3))
            .await
            .unwrap();
        assert_eq!(resp1.get("accepted").and_then(|v| v.as_bool()), Some(false));

        // 4) Enable manual_connect_enabled -> accepted
        cfg.write().await.manual_connect_enabled = true;
        let (resp2, _) = send_control_request(&manual_info, mc_payload, Duration::from_secs(3))
            .await
            .unwrap();
        assert_eq!(resp2.get("accepted").and_then(|v| v.as_bool()), Some(true));

        // 5) Pairing request accepted and returns peer fingerprint
        let pair_payload = json!({
            "kind": "dropnet_pairing_request",
            "requestId": "pair-1",
            "fromDeviceName": "Peer #1",
            "fromDeviceId": "peer-1",
            "fromTlsCertificateSha256": "abcd",
            "pairingCode": "123456",
        });
        let (pair_resp, fp) = send_control_request(&manual_info, pair_payload, Duration::from_secs(3))
            .await
            .unwrap();
        assert_eq!(pair_resp.get("accepted").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(fp, id.sha256_fingerprint);

        let _ = shut_tx.send(true);
        let _ = handle.await;
    }
}
