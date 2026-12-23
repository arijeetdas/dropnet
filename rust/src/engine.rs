use crate::crypto::{self, IdentityMaterial};
use crate::discovery::{self, DiscoveryRegistry};
use crate::model::{now_ms, DeviceInfo, EngineConfig, EngineEvent};
use crate::transfer::{self, TransferCoordinator};
use crate::EventCallback;
use once_cell::sync::Lazy;
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::CString;
use std::path::PathBuf;
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::sync::{watch, Mutex, RwLock};
use uuid::Uuid;

static EVENT_CB: Lazy<StdMutex<Option<EventCallback>>> = Lazy::new(|| StdMutex::new(None));

static ENGINE: Lazy<StdMutex<Option<EngineHandle>>> = Lazy::new(|| StdMutex::new(None));

static TOKIO_RT: Lazy<Runtime> = Lazy::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .expect("Failed creating DropNet Tokio runtime")
});

pub fn set_event_callback(cb: Option<EventCallback>) {
    if let Ok(mut guard) = EVENT_CB.lock() {
        *guard = cb;
    }
}

fn emit_event(event: EngineEvent) {
    let cb = EVENT_CB.lock().ok().and_then(|g| *g);
    let Some(callback) = cb else {
        return;
    };
    if let Ok(json) = serde_json::to_string(&event) {
        if let Ok(cstr) = CString::new(json) {
            callback(cstr.into_raw());
        }
    }
}

struct EngineHandle {
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    registry: Arc<Mutex<DiscoveryRegistry>>,
    coord: Arc<TransferCoordinator>,
    shutdown_tx: watch::Sender<bool>,
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Command {
    Start {
        config: EngineConfig,
    },
    Stop,
    Configure {
        config: EngineConfig,
    },
    Refresh,
    ScanSubnet,
    OnAppResumed,
    CheckDirectDevice {
        ip: String,
        port: u16,
        #[serde(default = "default_true")]
        user_initiated_direct_ip: bool,
    },
    AddManualDevice {
        device: DeviceInfo,
    },
    RemoveManualDevice {
        device_id: String,
    },
    ClearManualDevices,
    InjectMdnsPeer {
        device: DeviceInfo,
    },
    RemoveMdnsPeer {
        device_id: String,
    },
    SendFiles {
        target: DeviceInfo,
        file_paths: Vec<String>,
        pairing_code: Option<String>,
    },
    SendFilesParallel {
        targets: Vec<DeviceInfo>,
        file_paths: Vec<String>,
        pairing_code: Option<String>,
    },
    ApproveIncoming {
        id: String,
    },
    RejectIncoming {
        id: String,
    },
    CancelTransfer {
        id: String,
    },
    CancelSession {
        session_id: String,
    },
    CancelByRecipient {
        id: String,
    },
    RequestPairing {
        target: DeviceInfo,
        pairing_code: String,
    },
    RespondPairing {
        id: String,
        approved: bool,
    },
    RequestUnpair {
        target: DeviceInfo,
    },
    RequestManualConnect {
        target: DeviceInfo,
    },
    RequestManualDisconnect {
        target: DeviceInfo,
    },
    RespondManualConnect {
        id: String,
        approved: bool,
    },
    GetIdentity,
    GetLocalIps,
}

fn default_true() -> bool {
    true
}

pub fn dispatch_json(raw: &str) -> String {
    let parsed: Command = match serde_json::from_str(raw) {
        Ok(c) => c,
        Err(e) => {
            return json!({ "ok": false, "error": format!("Invalid command JSON: {e}") }).to_string();
        }
    };

    match dispatch_command(parsed) {
        Ok(data) => json!({ "ok": true, "data": data }).to_string(),
        Err(err) => json!({ "ok": false, "error": err }).to_string(),
    }
}

fn start_services_for_handle(handle: &EngineHandle) {
    let emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(emit_event);
    let shut_udp = handle.shutdown_tx.subscribe();
    let shut_tcp = handle.shutdown_tx.subscribe();

    TOKIO_RT.spawn(discovery::run_udp_discovery_loop(
        Arc::clone(&handle.cfg),
        Arc::clone(&handle.identity),
        Arc::clone(&handle.registry),
        Arc::clone(&emit),
        shut_udp,
    ));

    let cfg_tcp = Arc::clone(&handle.cfg);
    let id_tcp = Arc::clone(&handle.identity);
    let coord_tcp = Arc::clone(&handle.coord);
    let emit_tcp = Arc::clone(&emit);
    TOKIO_RT.spawn(async move {
        let _ = transfer::run_tcp_receiver_loop(cfg_tcp, id_tcp, coord_tcp, emit_tcp, shut_tcp).await;
    });
}

fn dispatch_command(cmd: Command) -> Result<Value, String> {
    match cmd {
        Command::Start { config } => {
            let mut guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
            if let Some(old) = guard.take() {
                let _ = old.shutdown_tx.send(true);
            }
            let identity = Arc::new(crypto::load_or_create_identity(&PathBuf::from(
                &config.support_dir,
            ))?);
            let fp = identity.sha256_fingerprint.clone();
            let dev_id = config.device_id.clone();

            let (shutdown_tx, _) = watch::channel(false);
            let handle = EngineHandle {
                cfg: Arc::new(RwLock::new(config)),
                identity,
                registry: Arc::new(Mutex::new(DiscoveryRegistry::new())),
                coord: Arc::new(TransferCoordinator::new()),
                shutdown_tx,
            };
            start_services_for_handle(&handle);
            *guard = Some(handle);
            emit_event(EngineEvent::IdentityReady {
                device_id: dev_id.clone(),
                tls_certificate_sha256: fp.clone(),
            });
            Ok(json!({ "deviceId": dev_id, "tlsCertificateSha256": fp }))
        }
        Command::Stop => {
            let mut guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
            if let Some(old) = guard.take() {
                let _ = old.shutdown_tx.send(true);
            }
            Ok(json!({ "stopped": true }))
        }
        Command::Configure { config } => {
            let mut guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
            if let Some(old) = guard.as_mut() {
                let old_ports = TOKIO_RT.block_on(async {
                    let c = old.cfg.read().await;
                    (c.discovery_port, c.listening_port, c.full_private_mode, c.pairing_mode_enabled)
                });
                let needs_rebind = old_ports.0 != config.discovery_port
                    || old_ports.1 != config.listening_port;
                let mode_changed = old_ports.2 != config.full_private_mode
                    || old_ports.3 != config.pairing_mode_enabled;

                TOKIO_RT.block_on(async {
                    *old.cfg.write().await = config.clone();
                    if mode_changed {
                        let mut reg = old.registry.lock().await;
                        reg.devices.clear();
                        reg.probed_ids.clear();
                        if !config.manual_connect_enabled {
                            reg.manual_ids.clear();
                        }
                        emit_event(EngineEvent::DevicesUpdated {
                            devices: reg.snapshot_devices(),
                        });
                    }
                });

                if needs_rebind {
                    let _ = old.shutdown_tx.send(true);
                    let (new_tx, _) = watch::channel(false);
                    old.shutdown_tx = new_tx;
                    start_services_for_handle(old);
                }
                Ok(json!({ "rebound": needs_rebind }))
            } else {
                Err("Engine not started".to_string())
            }
        }
        Command::Refresh | Command::ScanSubnet => {
            let (cfg, identity, registry) = clone_engine_parts()?;
            let emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(emit_event);
            TOKIO_RT.spawn(discovery::scan_local_subnet(cfg, identity, registry, emit));
            Ok(json!({ "scheduled": true }))
        }
        Command::OnAppResumed => {
            let mut guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
            if let Some(handle) = guard.as_mut() {
                let _ = handle.shutdown_tx.send(true);
                let (new_tx, _) = watch::channel(false);
                handle.shutdown_tx = new_tx;
                start_services_for_handle(handle);
                Ok(json!({ "rebound": true }))
            } else {
                Ok(json!({ "rebound": false }))
            }
        }
        Command::CheckDirectDevice {
            ip,
            port,
            user_initiated_direct_ip,
        } => {
            let (cfg, identity, registry) = clone_engine_parts()?;
            let dev = TOKIO_RT.block_on(transfer::check_direct_device(
                &ip,
                port,
                Duration::from_secs(8),
                user_initiated_direct_ip,
            ))?;
            let current_cfg = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            let is_self = TOKIO_RT.block_on(async {
                registry.lock().await.is_self_peer(
                    &current_cfg.device_id,
                    &identity.sha256_fingerprint,
                    &dev.device_id,
                    &dev.tls_certificate_sha256,
                    &dev.ip_address,
                )
            });
            if is_self {
                return Err("Cannot connect to this same device.".to_string());
            }
            serde_json::to_value(dev).map_err(|e| e.to_string())
        }
        Command::AddManualDevice { device } => {
            let (cfg, identity, registry) = clone_engine_parts()?;
            TOKIO_RT.block_on(async {
                let c = cfg.read().await.clone();
                let mut reg = registry.lock().await;
                let key = device.device_id.clone();
                if reg.upsert_device(
                    &c.device_id,
                    &identity.sha256_fingerprint,
                    c.discovery_port,
                    &key,
                    device,
                    false,
                    true,
                    false,
                ) {
                    emit_event(EngineEvent::DevicesUpdated {
                        devices: reg.snapshot_devices(),
                    });
                }
            });
            Ok(json!({ "ok": true }))
        }
        Command::RemoveManualDevice { device_id } => {
            let (_, _, registry) = clone_engine_parts()?;
            TOKIO_RT.block_on(async {
                let mut reg = registry.lock().await;
                if reg.remove_manual(&device_id) {
                    emit_event(EngineEvent::DevicesUpdated {
                        devices: reg.snapshot_devices(),
                    });
                }
            });
            Ok(json!({ "ok": true }))
        }
        Command::ClearManualDevices => {
            let (_, _, registry) = clone_engine_parts()?;
            TOKIO_RT.block_on(async {
                let mut reg = registry.lock().await;
                if reg.clear_manual_devices() {
                    emit_event(EngineEvent::DevicesUpdated {
                        devices: reg.snapshot_devices(),
                    });
                }
            });
            Ok(json!({ "ok": true }))
        }
        Command::InjectMdnsPeer { device } => {
            let (cfg, identity, registry) = clone_engine_parts()?;
            TOKIO_RT.block_on(async {
                let c = cfg.read().await.clone();
                let mut reg = registry.lock().await;
                let key = device.device_id.clone();
                if reg.upsert_device(
                    &c.device_id,
                    &identity.sha256_fingerprint,
                    c.discovery_port,
                    &key,
                    device,
                    false,
                    false,
                    false,
                ) {
                    emit_event(EngineEvent::DevicesUpdated {
                        devices: reg.snapshot_devices(),
                    });
                }
            });
            Ok(json!({ "ok": true }))
        }
        Command::RemoveMdnsPeer { device_id } => {
            let (_, _, registry) = clone_engine_parts()?;
            TOKIO_RT.block_on(async {
                let mut reg = registry.lock().await;
                if reg.remove_non_manual(&device_id) {
                    emit_event(EngineEvent::DevicesUpdated {
                        devices: reg.snapshot_devices(),
                    });
                }
            });
            Ok(json!({ "ok": true }))
        }
        Command::SendFiles {
            target,
            file_paths,
            pairing_code,
        } => {
            let (cfg, identity, coord) = clone_transfer_parts()?;
            let emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(emit_event);
            TOKIO_RT.spawn(transfer::send_files_session(
                target,
                file_paths,
                pairing_code,
                cfg,
                identity,
                coord,
                emit,
            ));
            Ok(json!({ "started": true }))
        }
        Command::SendFilesParallel {
            targets,
            file_paths,
            pairing_code,
        } => {
            let (cfg, identity, coord) = clone_transfer_parts()?;
            let emit: Arc<dyn Fn(EngineEvent) + Send + Sync> = Arc::new(emit_event);
            for target in targets {
                TOKIO_RT.spawn(transfer::send_files_session(
                    target,
                    file_paths.clone(),
                    pairing_code.clone(),
                    Arc::clone(&cfg),
                    Arc::clone(&identity),
                    Arc::clone(&coord),
                    Arc::clone(&emit),
                ));
            }
            Ok(json!({ "started": true }))
        }
        Command::ApproveIncoming { id } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.resolve_incoming(&id, true));
            Ok(json!({ "ok": true }))
        }
        Command::RejectIncoming { id } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.resolve_incoming(&id, false));
            Ok(json!({ "ok": true }))
        }
        Command::CancelTransfer { id } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.cancel_transfer(&id));
            Ok(json!({ "ok": true }))
        }
        Command::CancelSession { session_id } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.cancel_session(&session_id));
            Ok(json!({ "ok": true }))
        }
        Command::CancelByRecipient { id } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.cancel_by_recipient(&id));
            Ok(json!({ "ok": true }))
        }
        Command::RequestPairing {
            target,
            pairing_code,
        } => {
            let (cfg, identity, _) = clone_transfer_parts()?;
            let c = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            let payload = json!({
                "kind": "dropnet_pairing_request",
                "requestId": Uuid::new_v4().to_string(),
                "fromDeviceName": c.tagged_device_name(),
                "fromDeviceId": c.device_id,
                "fromTlsCertificateSha256": identity.sha256_fingerprint,
                "pairingCode": pairing_code,
            });
            let (resp, fp) = TOKIO_RT.block_on(transfer::send_control_request(
                &target,
                payload,
                Duration::from_secs(120),
            ))?;
            Ok(json!({
                "accepted": resp.get("accepted").and_then(|v| v.as_bool()).unwrap_or(false),
                "peerFingerprint": fp,
            }))
        }
        Command::RespondPairing { id, approved } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.resolve_pairing(&id, approved));
            Ok(json!({ "ok": true }))
        }
        Command::RequestUnpair { target } => {
            let (cfg, identity, _) = clone_transfer_parts()?;
            let c = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            let payload = json!({
                "kind": "dropnet_unpair",
                "requestId": Uuid::new_v4().to_string(),
                "fromDeviceName": c.tagged_device_name(),
                "fromDeviceId": c.device_id,
                "fromTlsCertificateSha256": identity.sha256_fingerprint,
                "timestampMs": now_ms(),
            });
            let (resp, _) = TOKIO_RT.block_on(transfer::send_control_request(
                &target,
                payload,
                Duration::from_secs(15),
            ))?;
            Ok(json!({
                "accepted": resp.get("accepted").and_then(|v| v.as_bool()).unwrap_or(false),
            }))
        }
        Command::RequestManualConnect { target } => {
            let (cfg, identity, _) = clone_transfer_parts()?;
            let c = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            let payload = json!({
                "kind": "dropnet_manual_connect",
                "requestId": Uuid::new_v4().to_string(),
                "fromDeviceName": c.tagged_device_name(),
                "fromDeviceId": c.device_id,
                "fromDevicePlatform": c.platform_tag,
                "fromDeviceType": c.device_type,
                "fromTlsCertificateSha256": identity.sha256_fingerprint,
                "fromPort": c.listening_port,
            });
            let (resp, _) = TOKIO_RT.block_on(transfer::send_control_request(
                &target,
                payload,
                Duration::from_secs(120),
            ))?;
            Ok(json!({
                "accepted": resp.get("accepted").and_then(|v| v.as_bool()).unwrap_or(false),
            }))
        }
        Command::RequestManualDisconnect { target } => {
            let (cfg, identity, _) = clone_transfer_parts()?;
            let c = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            let payload = json!({
                "kind": "dropnet_manual_disconnect",
                "requestId": Uuid::new_v4().to_string(),
                "fromDeviceName": c.tagged_device_name(),
                "fromDeviceId": c.device_id,
                "fromTlsCertificateSha256": identity.sha256_fingerprint,
                "timestampMs": now_ms(),
            });
            let (resp, _) = TOKIO_RT.block_on(transfer::send_control_request(
                &target,
                payload,
                Duration::from_secs(10),
            ))?;
            Ok(json!({
                "accepted": resp.get("accepted").and_then(|v| v.as_bool()).unwrap_or(false),
            }))
        }
        Command::RespondManualConnect { id, approved } => {
            let (_, _, coord) = clone_transfer_parts()?;
            TOKIO_RT.block_on(coord.resolve_manual_connect(&id, approved));
            Ok(json!({ "ok": true }))
        }
        Command::GetIdentity => {
            let (cfg, identity, _) = clone_transfer_parts()?;
            let c = TOKIO_RT.block_on(async { cfg.read().await.clone() });
            Ok(json!({
                "deviceId": c.device_id,
                "tlsCertificateSha256": identity.sha256_fingerprint,
            }))
        }
        Command::GetLocalIps => {
            let ips = discovery::list_local_ipv4s();
            let primary = ips.first().cloned().unwrap_or_default();
            Ok(json!({ "primaryIp": primary, "allIps": ips }))
        }
    }
}

fn clone_engine_parts() -> Result<
    (
        Arc<RwLock<EngineConfig>>,
        Arc<IdentityMaterial>,
        Arc<Mutex<DiscoveryRegistry>>,
    ),
    String,
> {
    let guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
    let h = guard
        .as_ref()
        .ok_or_else(|| "DropNet Rust engine is not started.".to_string())?;
    Ok((
        Arc::clone(&h.cfg),
        Arc::clone(&h.identity),
        Arc::clone(&h.registry),
    ))
}

fn clone_transfer_parts() -> Result<
    (
        Arc<RwLock<EngineConfig>>,
        Arc<IdentityMaterial>,
        Arc<TransferCoordinator>,
    ),
    String,
> {
    let guard = ENGINE.lock().map_err(|_| "Engine mutex poisoned".to_string())?;
    let h = guard
        .as_ref()
        .ok_or_else(|| "DropNet Rust engine is not started.".to_string())?;
    Ok((
        Arc::clone(&h.cfg),
        Arc::clone(&h.identity),
        Arc::clone(&h.coord),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::TransferSnapshot;

    #[test]
    fn ffi_command_and_event_json_use_camel_case_fields() {
        let dev = json!({
            "deviceId": "peer-1",
            "deviceName": "Phone #1234",
            "manufacturer": "Google",
            "platform": "Android",
            "ipAddress": "192.168.1.20",
            "deviceType": "phone",
            "isOnline": true,
            "lastSeenMs": 1700000000000i64,
            "tlsCertificateSha256": "aabbcc",
            "port": 45455,
            "isManual": false,
            "isProbed": false
        });

        let send_cmd = json!({
            "cmd": "sendFiles",
            "target": dev,
            "filePaths": ["/tmp/a.txt"],
            "pairingCode": "123456"
        });
        assert!(serde_json::from_value::<Command>(send_cmd).is_ok());

        let par_cmd = json!({
            "cmd": "sendFilesParallel",
            "targets": [dev],
            "filePaths": ["/tmp/a.txt"]
        });
        assert!(serde_json::from_value::<Command>(par_cmd).is_ok());

        let check_cmd = json!({
            "cmd": "checkDirectDevice",
            "ip": "192.168.1.20",
            "port": 45455,
            "userInitiatedDirectIp": false
        });
        assert!(serde_json::from_value::<Command>(check_cmd).is_ok());

        let cancel_cmd = json!({ "cmd": "cancelSession", "sessionId": "sess-1" });
        assert!(serde_json::from_value::<Command>(cancel_cmd).is_ok());

        let remove_cmd = json!({ "cmd": "removeManualDevice", "deviceId": "peer-1" });
        assert!(serde_json::from_value::<Command>(remove_cmd).is_ok());

        let ip_ev = serde_json::to_value(EngineEvent::LocalIpsUpdated {
            primary_ip: "192.168.1.10".into(),
            all_ips: vec!["192.168.1.10".into()],
        })
        .unwrap();
        assert_eq!(ip_ev["type"], "localIpsUpdated");
        assert_eq!(ip_ev["primaryIp"], "192.168.1.10");
        assert_eq!(ip_ev["allIps"][0], "192.168.1.10");

        let done_ev = serde_json::to_value(EngineEvent::TransferCompleted {
            transfer: TransferSnapshot {
                id: "t1".into(),
                file_name: "a.txt".into(),
                size: 10,
                progress: 1.0,
                speed: 10.0,
                status: "completed".into(),
                device_name: "Phone".into(),
                started_at_ms: Some(1000),
                completed_at_ms: Some(2000),
                eta_seconds: None,
                direction: "sent".into(),
                local_path: None,
                sha256: None,
                verified: true,
                error_message: None,
                session_id: None,
                session_file_count: None,
                session_file_index: None,
                session_total_bytes: None,
            },
            duration_ms: 1000,
        })
        .unwrap();
        assert_eq!(done_ev["type"], "transferCompleted");
        assert_eq!(done_ev["durationMs"], 1000);
    }
}
