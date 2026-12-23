use crate::crypto::{self, IdentityMaterial};
use crate::model::{now_ms, DeviceInfo, EngineConfig, EngineEvent};
use serde_json::{json, Value};
use socket2::{Domain, Protocol, Socket, Type};
use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::UdpSocket;
use tokio::sync::{Mutex, RwLock, Semaphore};
use uuid::Uuid;

const PRESENCE_MAX_CLOCK_SKEW_MS: i64 = 45_000;
const NONCE_RETENTION_MS: i64 = 180_000;
const STALE_DEVICE_THRESHOLD_MS: i64 = 12_000;
const KNOWN_PEER_RETENTION_MS: i64 = 300_000;
const ANNOUNCE_INTERVAL_MS: u64 = 1500;
const MAX_NONCES: usize = 4096;

#[derive(Debug, Clone)]
pub struct KnownPeerEndpoint {
    pub ip: String,
    pub discovery_port: u16,
    pub listening_port: u16,
    pub at_ms: i64,
}

#[derive(Debug, Clone)]
struct UdpConfirmedAddr {
    ip: String,
    at_ms: i64,
}

pub struct DiscoveryRegistry {
    pub devices: HashMap<String, DeviceInfo>,
    pub manual_ids: HashSet<String>,
    pub probed_ids: HashSet<String>,
    pub known_endpoints: HashMap<String, KnownPeerEndpoint>,
    udp_confirmed: HashMap<String, UdpConfirmedAddr>,
    recent_nonces: HashMap<String, i64>,
    cached_local_ips: Vec<String>,
    cached_local_ips_at_ms: i64,
}

impl DiscoveryRegistry {
    pub fn new() -> Self {
        Self {
            devices: HashMap::new(),
            manual_ids: HashSet::new(),
            probed_ids: HashSet::new(),
            known_endpoints: HashMap::new(),
            udp_confirmed: HashMap::new(),
            recent_nonces: HashMap::new(),
            cached_local_ips: Vec::new(),
            cached_local_ips_at_ms: 0,
        }
    }

    pub fn refresh_local_ips(&mut self) -> Vec<String> {
        let ips = list_local_ipv4s();
        self.cached_local_ips = ips.clone();
        self.cached_local_ips_at_ms = now_ms();
        ips
    }

    pub fn local_ips_cached(&mut self) -> Vec<String> {
        let now = now_ms();
        if self.cached_local_ips.is_empty() || now - self.cached_local_ips_at_ms > 5_000 {
            return self.refresh_local_ips();
        }
        self.cached_local_ips.clone()
    }

    /// Unified, fool-proof self-discovery filter: rejects a candidate peer if
    /// ANY of its deviceId, TLS SHA-256 fingerprint, or IP address matches this
    /// host (across all active local interfaces + loopback).
    pub fn is_self_peer(
        &mut self,
        local_device_id: &str,
        local_tls_sha256: &str,
        candidate_device_id: &str,
        candidate_tls_sha256: &str,
        candidate_ip: &str,
    ) -> bool {
        let cid = candidate_device_id.trim();
        let lid = local_device_id.trim();
        if !cid.is_empty() && !lid.is_empty() && cid.eq_ignore_ascii_case(lid) {
            return true;
        }

        let cfp = candidate_tls_sha256.trim().to_lowercase();
        let lfp = local_tls_sha256.trim().to_lowercase();
        if !cfp.is_empty() && !lfp.is_empty() && crypto::constant_time_eq(&cfp, &lfp) {
            return true;
        }

        let cip = candidate_ip.trim();
        if !cip.is_empty() {
            if let Ok(ip) = cip.parse::<Ipv4Addr>() {
                if ip.is_loopback() || ip.is_unspecified() {
                    return true;
                }
            }
            let own_ips = self.local_ips_cached();
            if own_ips.iter().any(|own| own == cip) {
                return true;
            }
        }
        false
    }

    pub fn snapshot_devices(&self) -> Vec<DeviceInfo> {
        let mut list: Vec<DeviceInfo> = self
            .devices
            .iter()
            .map(|(k, d)| {
                let mut copy = d.clone();
                copy.is_manual = self.manual_ids.contains(k);
                copy.is_probed = self.probed_ids.contains(k);
                copy
            })
            .collect();
        list.sort_by(|a, b| a.device_name.to_lowercase().cmp(&b.device_name.to_lowercase()));
        list
    }

    pub fn upsert_device(
        &mut self,
        local_device_id: &str,
        local_tls_sha256: &str,
        discovery_port: u16,
        key: &str,
        mut device: DeviceInfo,
        from_udp: bool,
        mark_manual: bool,
        mark_probed: bool,
    ) -> bool {
        if self.is_self_peer(
            local_device_id,
            local_tls_sha256,
            &device.device_id,
            &device.tls_certificate_sha256,
            &device.ip_address,
        ) {
            return false;
        }

        let norm_key = if key.trim().is_empty() {
            device.ip_address.trim().to_string()
        } else {
            key.trim().to_string()
        };
        if norm_key.is_empty() {
            return false;
        }

        let now = now_ms();
        self.udp_confirmed
            .retain(|_, v| now - v.at_ms <= STALE_DEVICE_THRESHOLD_MS * 3);

        if mark_manual {
            self.manual_ids.insert(norm_key.clone());
            self.probed_ids.remove(&norm_key);
        } else if mark_probed {
            if !self.manual_ids.contains(&norm_key) {
                self.probed_ids.insert(norm_key.clone());
            }
        } else {
            self.probed_ids.remove(&norm_key);
        }

        if !self.manual_ids.contains(&norm_key) && is_misleading_direct_label(&device.manufacturer) {
            device.manufacturer.clear();
        }

        if from_udp {
            self.udp_confirmed.insert(
                norm_key.clone(),
                UdpConfirmedAddr {
                    ip: device.ip_address.clone(),
                    at_ms: now,
                },
            );
        } else if let Some(confirmed) = self.udp_confirmed.get(&norm_key) {
            if confirmed.ip != device.ip_address && now - confirmed.at_ms < STALE_DEVICE_THRESHOLD_MS * 3 {
                device.ip_address = confirmed.ip.clone();
            }
        }

        if is_usable_ipv4(&device.ip_address) {
            self.known_endpoints.insert(
                norm_key.clone(),
                KnownPeerEndpoint {
                    ip: device.ip_address.clone(),
                    discovery_port,
                    listening_port: device.port,
                    at_ms: now,
                },
            );
        }

        // Deduplicate any stale entry sharing the exact same IP under a different key.
        let dup_keys: Vec<String> = self
            .devices
            .iter()
            .filter(|(k, v)| k.as_str() != norm_key.as_str() && v.ip_address == device.ip_address)
            .map(|(k, _)| k.clone())
            .collect();
        for dup in dup_keys {
            self.devices.remove(&dup);
            self.probed_ids.remove(&dup);
        }

        device.is_manual = self.manual_ids.contains(&norm_key);
        device.is_probed = self.probed_ids.contains(&norm_key);
        self.devices.insert(norm_key, device);
        true
    }

    pub fn remove_non_manual(&mut self, key: &str) -> bool {
        let norm = key.trim();
        if norm.is_empty() || self.manual_ids.contains(norm) {
            return false;
        }
        self.probed_ids.remove(norm);
        self.devices.remove(norm).is_some()
    }

    pub fn remove_manual(&mut self, key: &str) -> bool {
        let norm = key.trim();
        self.manual_ids.remove(norm);
        self.probed_ids.remove(norm);
        self.devices.remove(norm).is_some()
    }

    pub fn clear_manual_devices(&mut self) -> bool {
        if self.manual_ids.is_empty() {
            return false;
        }
        let ids: Vec<String> = self.manual_ids.drain().collect();
        for id in ids {
            if let Some(dev) = self.devices.get_mut(&id) {
                dev.is_manual = false;
                if is_misleading_direct_label(&dev.manufacturer) {
                    dev.manufacturer.clear();
                }
            }
        }
        true
    }

    pub fn prune_stale(&mut self) -> bool {
        let now = now_ms();
        self.known_endpoints
            .retain(|_, e| now - e.at_ms <= KNOWN_PEER_RETENTION_MS);
        let stale: Vec<String> = self
            .devices
            .iter()
            .filter(|(k, v)| {
                !self.manual_ids.contains(*k)
                    && !self.probed_ids.contains(*k)
                    && (now - v.last_seen_ms) > STALE_DEVICE_THRESHOLD_MS
            })
            .map(|(k, _)| k.clone())
            .collect();
        let changed = !stale.is_empty();
        for k in stale {
            self.devices.remove(&k);
        }
        changed
    }

    pub fn remember_nonce(&mut self, nonce_key: String, now: i64) -> bool {
        self.recent_nonces
            .retain(|_, seen| now - *seen <= NONCE_RETENTION_MS);
        if self.recent_nonces.contains_key(&nonce_key) {
            return false;
        }
        if self.recent_nonces.len() >= MAX_NONCES {
            if let Some(first) = self.recent_nonces.keys().next().cloned() {
                self.recent_nonces.remove(&first);
            }
        }
        self.recent_nonces.insert(nonce_key, now);
        true
    }

    pub fn process_udp_presence(
        &mut self,
        cfg: &EngineConfig,
        local_tls_sha256: &str,
        parsed: &Value,
        sender_ip: &str,
    ) -> (bool, bool) {
        if parsed.get("kind").and_then(|v| v.as_str()) != Some("dropnet_presence") {
            return (false, false);
        }
        let payload = match parsed.get("payload").and_then(|v| v.as_object()) {
            Some(p) => p,
            None => return (false, false),
        };
        let security = match parsed.get("security").and_then(|v| v.as_object()) {
            Some(s) => s,
            None => return (false, false),
        };

        let timestamp_ms = security.get("timestampMs").and_then(|v| v.as_i64()).unwrap_or(0);
        let nonce = security.get("nonce").and_then(|v| v.as_str()).unwrap_or("").trim();
        if timestamp_ms <= 0 || nonce.is_empty() {
            return (false, false);
        }
        let now = now_ms();
        if (now - timestamp_ms).abs() > PRESENCE_MAX_CLOCK_SKEW_MS {
            return (false, false);
        }

        let device_id = payload.get("deviceId").and_then(|v| v.as_str()).unwrap_or("").trim();
        let fp = payload
            .get("tlsCertificateSha256")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if device_id.is_empty() || fp.is_empty() {
            return (false, false);
        }

        // Reject self immediately before caching nonce or mutating registry.
        if self.is_self_peer(&cfg.device_id, local_tls_sha256, device_id, &fp, sender_ip) {
            return (false, false);
        }

        if !self.remember_nonce(format!("{device_id}|{nonce}"), now) {
            return (false, false);
        }

        let cert_pem = security
            .get("certificatePem")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let signature = security
            .get("signature")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();

        if cert_pem.is_empty() || signature.is_empty() {
            // Compact packet: reject unauthenticated fingerprint rotation for known peer.
            if let Some(existing) = self.devices.get(device_id) {
                let pinned = existing.tls_certificate_sha256.trim().to_lowercase();
                if !pinned.is_empty() && !crypto::constant_time_eq(&pinned, &fp) {
                    return (false, false);
                }
            }
        } else {
            let actual_fp = crypto::sha256_fingerprint_from_pem(cert_pem);
            if !crypto::constant_time_eq(&actual_fp, &fp) {
                return (false, false);
            }
            let signed_payload = build_signed_presence_payload(payload, timestamp_ms, nonce);
            if !crypto::verify_payload_sha256_from_pem(&signed_payload, signature, cert_pem) {
                return (false, false);
            }
        }

        let peer_private = parse_boolish(payload.get("fullPrivateModeEnabled"));
        let peer_disc_port = payload.get("discoveryPort").and_then(|v| v.as_u64()).map(|p| p as u16);
        let peer_listen_port = payload
            .get("port")
            .and_then(|v| v.as_u64())
            .map(|p| p as u16)
            .unwrap_or(45455);
        let peer_pairing = parse_boolish(payload.get("pairingModeEnabled"));
        let is_online = payload.get("isOnline").and_then(|v| v.as_bool()).unwrap_or(true);

        if peer_private != cfg.full_private_mode
            || (cfg.full_private_mode
                && (peer_disc_port != Some(cfg.discovery_port) || peer_listen_port != cfg.listening_port))
            || peer_pairing != cfg.pairing_mode_enabled
            || !is_online
        {
            let removed = self.remove_non_manual(device_id);
            return (removed, false);
        }

        let was_new = !self.devices.contains_key(device_id);
        let dev = DeviceInfo {
            device_id: device_id.to_string(),
            device_name: payload
                .get("deviceName")
                .and_then(|v| v.as_str())
                .unwrap_or("DropNet Device")
                .trim()
                .to_string(),
            manufacturer: payload
                .get("manufacturer")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string(),
            platform: payload
                .get("platform")
                .and_then(|v| v.as_str())
                .unwrap_or("Other")
                .trim()
                .to_string(),
            ip_address: sender_ip.to_string(),
            device_type: payload
                .get("deviceType")
                .and_then(|v| v.as_str())
                .unwrap_or("other")
                .trim()
                .to_string(),
            is_online: true,
            last_seen_ms: now,
            tls_certificate_sha256: fp,
            port: peer_listen_port,
            is_manual: false,
            is_probed: false,
        };
        let changed = self.upsert_device(
            &cfg.device_id,
            local_tls_sha256,
            cfg.discovery_port,
            device_id,
            dev,
            true,
            false,
            false,
        );
        let is_broadcast = parsed.get("transport").and_then(|v| v.as_str()) == Some("broadcast");
        (changed, is_broadcast && was_new)
    }
}

pub fn is_misleading_direct_label(raw: &str) -> bool {
    let lower = raw.trim().to_lowercase();
    lower == "direct ip connection" || lower == "manual connection"
}

fn parse_boolish(val: Option<&Value>) -> bool {
    match val {
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0) != 0,
        Some(Value::String(s)) => {
            matches!(s.trim().to_lowercase().as_str(), "1" | "true" | "yes" | "on")
        }
        _ => false,
    }
}

fn build_signed_presence_payload(
    payload: &serde_json::Map<String, Value>,
    timestamp_ms: i64,
    nonce: &str,
) -> String {
    let str_field = |k: &str| payload.get(k).and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    json!({
        "payload": {
            "deviceId": str_field("deviceId"),
            "deviceName": str_field("deviceName"),
            "manufacturer": str_field("manufacturer"),
            "platform": str_field("platform"),
            "ipAddress": str_field("ipAddress"),
            "deviceType": str_field("deviceType"),
            "pairingModeEnabled": parse_boolish(payload.get("pairingModeEnabled")),
            "tlsCertificateSha256": str_field("tlsCertificateSha256").to_lowercase(),
        },
        "timestampMs": timestamp_ms,
        "nonce": nonce.trim(),
    })
    .to_string()
}

pub fn is_usable_ipv4(raw: &str) -> bool {
    match raw.trim().parse::<Ipv4Addr>() {
        Ok(ip) => !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified() && !ip.is_broadcast(),
        Err(_) => false,
    }
}

fn interface_rank(name: &str, ip: Ipv4Addr) -> (u8, u8) {
    let lower = name.to_lowercase();
    let is_virtual = lower.contains("vethernet")
        || lower.contains("virtual")
        || lower.contains("vmware")
        || lower.contains("vbox")
        || lower.contains("docker")
        || lower.contains("wsl")
        || lower.contains("tailscale")
        || lower.contains("zerotier")
        || lower.contains("tun")
        || lower.contains("tap")
        || lower.contains("p2p")
        || lower.contains("utun");
    let iface_tier = if is_virtual {
        3
    } else if lower.contains("wi-fi")
        || lower.contains("wifi")
        || lower.contains("wlan")
        || lower.starts_with("en0")
        || lower.starts_with("wl")
    {
        0
    } else if lower.contains("eth") || lower.starts_with("en") {
        1
    } else {
        2
    };
    let private_tier = if ip.is_private() { 0 } else { 1 };
    (iface_tier, private_tier)
}

pub fn list_local_ipv4s() -> Vec<String> {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return Vec::new();
    };
    let mut ranked: Vec<((u8, u8), String)> = Vec::new();
    let mut seen = HashSet::new();
    for iface in ifaces {
        if let IpAddr::V4(ip) = iface.ip() {
            if ip.is_loopback() || ip.is_link_local() || ip.is_unspecified() {
                continue;
            }
            let s = ip.to_string();
            if seen.insert(s.clone()) {
                ranked.push((interface_rank(&iface.name, ip), s));
            }
        }
    }
    ranked.sort_by_key(|(rank, _)| *rank);
    ranked.into_iter().map(|(_, ip)| ip).collect()
}

pub fn collect_broadcast_targets() -> Vec<Ipv4Addr> {
    let mut targets = vec![Ipv4Addr::BROADCAST];
    let mut seen = HashSet::new();
    seen.insert(Ipv4Addr::BROADCAST);
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if let if_addrs::IfAddr::V4(v4) = iface.addr {
                if v4.ip.is_loopback() || v4.ip.is_link_local() {
                    continue;
                }
                let bcast = v4.broadcast.unwrap_or_else(|| {
                    let oct = v4.ip.octets();
                    Ipv4Addr::new(oct[0], oct[1], oct[2], 255)
                });
                if seen.insert(bcast) {
                    targets.push(bcast);
                }
            }
        }
    }
    targets
}

pub fn bind_udp_discovery_socket(port: u16) -> Result<UdpSocket, String> {
    let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))
        .map_err(|e| format!("UDP socket create failed: {e}"))?;
    let _ = socket.set_reuse_address(true);
    #[cfg(all(unix, not(target_os = "solaris"), not(target_os = "illumos")))]
    {
        let _ = socket.set_reuse_port(true);
    }
    let _ = socket.set_broadcast(true);
    socket
        .set_nonblocking(true)
        .map_err(|e| format!("UDP set_nonblocking failed: {e}"))?;
    let addr = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port);
    socket
        .bind(&addr.into())
        .map_err(|e| format!("UDP bind 0.0.0.0:{port} failed: {e}"))?;
    let std_sock: std::net::UdpSocket = socket.into();
    UdpSocket::from_std(std_sock).map_err(|e| format!("Tokio UdpSocket failed: {e}"))
}

pub fn build_presence_bytes(
    cfg: &EngineConfig,
    identity: &IdentityMaterial,
    local_ip: &str,
    transport: &str,
    is_online: bool,
) -> Vec<u8> {
    let timestamp_ms = now_ms();
    let nonce = Uuid::new_v4().to_string();
    json!({
        "kind": "dropnet_presence",
        "transport": transport,
        "payload": {
            "deviceId": cfg.device_id,
            "deviceName": cfg.device_name(),
            "manufacturer": cfg.manufacturer_tag,
            "platform": cfg.platform_tag,
            "ipAddress": local_ip,
            "deviceType": cfg.device_type,
            "isOnline": is_online,
            "lastSeen": chrono_like_iso_now(timestamp_ms),
            "tlsCertificateSha256": identity.sha256_fingerprint,
            "port": cfg.listening_port,
            "pairingModeEnabled": cfg.pairing_mode_enabled,
            "fullPrivateModeEnabled": cfg.full_private_mode,
            "discoveryPort": cfg.discovery_port,
        },
        "security": {
            "version": 1,
            "timestampMs": timestamp_ms,
            "nonce": nonce,
        },
    })
    .to_string()
    .into_bytes()
}

fn chrono_like_iso_now(ms: i64) -> String {
    // Simple RFC3339-compatible epoch-ms fallback accepted by Dart DateTime.tryParse.
    // Dart DeviceModel.fromJson falls back to DateTime.now() if unparsed, and
    // Rust stamps last_seen_ms from local monotonic receipt time.
    format!("{ms}")
}

/// Runs the background UDP discovery loop until `shutdown_rx` signals.
pub async fn run_udp_discovery_loop(
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    registry: Arc<Mutex<DiscoveryRegistry>>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) {
    let port = cfg.read().await.discovery_port;
    let socket = loop {
        match bind_udp_discovery_socket(port) {
            Ok(s) => break Arc::new(s),
            Err(_) => {
                // During screen-lock wake or in-place app update, the OS may
                // briefly hold the previous socket fd; retry cleanly until bound
                // or shutdown is requested.
                tokio::select! {
                    _ = shutdown_rx.changed() => {
                        if *shutdown_rx.borrow() {
                            return;
                        }
                    }
                    _ = tokio::time::sleep(Duration::from_millis(350)) => {}
                }
            }
        }
    };

    // Emit initial local IP list cleanly and track changes across ticks so
    // screen-lock wake, DHCP renewals, and Wi-Fi toggles always recover the IP.
    let mut last_emitted_ips: Vec<String> = {
        let ips = {
            let mut reg = registry.lock().await;
            reg.refresh_local_ips()
        };
        let primary = ips.first().cloned().unwrap_or_default();
        emit(EngineEvent::LocalIpsUpdated {
            primary_ip: primary,
            all_ips: ips.clone(),
        });
        ips
    };

    // Immediate startup announce.
    send_announce(&socket, &cfg, &identity, &registry).await;

    let mut announce_tick = tokio::time::interval(Duration::from_millis(ANNOUNCE_INTERVAL_MS));
    let mut buf = vec![0u8; 8192];

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    send_offline_announce(&socket, &cfg, &identity, &registry).await;
                    break;
                }
            }
            _ = announce_tick.tick() => {
                let current_ips = {
                    let mut reg = registry.lock().await;
                    reg.refresh_local_ips()
                };
                if current_ips != last_emitted_ips {
                    let primary = current_ips.first().cloned().unwrap_or_default();
                    emit(EngineEvent::LocalIpsUpdated {
                        primary_ip: primary,
                        all_ips: current_ips.clone(),
                    });
                    last_emitted_ips = current_ips;
                }
                send_announce(&socket, &cfg, &identity, &registry).await;
                let changed = {
                    let mut reg = registry.lock().await;
                    reg.prune_stale()
                };
                if changed {
                    let devices = registry.lock().await.snapshot_devices();
                    emit(EngineEvent::DevicesUpdated { devices });
                }
            }
            recv = socket.recv_from(&mut buf) => {
                let Ok((len, from_addr)) = recv else {
                    continue;
                };
                let Ok(text) = std::str::from_utf8(&buf[..len]) else {
                    continue;
                };
                let Ok(parsed) = serde_json::from_str::<Value>(text) else {
                    continue;
                };
                let sender_ip = from_addr.ip().to_string();
                let current_cfg = cfg.read().await.clone();
                let (changed, should_reply) = {
                    let mut reg = registry.lock().await;
                    reg.process_udp_presence(
                        &current_cfg,
                        &identity.sha256_fingerprint,
                        &parsed,
                        &sender_ip,
                    )
                };
                if changed {
                    let devices = registry.lock().await.snapshot_devices();
                    emit(EngineEvent::DevicesUpdated { devices });
                }
                if should_reply && current_cfg.broadcasting_enabled {
                    let local_ip = {
                        let mut reg = registry.lock().await;
                        reg.local_ips_cached().first().cloned().unwrap_or_default()
                    };
                    if !local_ip.is_empty() {
                        let reply = build_presence_bytes(
                            &current_cfg,
                            &identity,
                            &local_ip,
                            "reply",
                            true,
                        );
                        let _ = socket.send_to(&reply, from_addr).await;
                    }
                }
            }
        }
    }
}

async fn send_announce(
    socket: &UdpSocket,
    cfg: &Arc<RwLock<EngineConfig>>,
    identity: &Arc<IdentityMaterial>,
    registry: &Arc<Mutex<DiscoveryRegistry>>,
) {
    let current_cfg = cfg.read().await.clone();
    if !current_cfg.broadcasting_enabled {
        return;
    }
    let (local_ip, known) = {
        let mut reg = registry.lock().await;
        let ip = reg.local_ips_cached().first().cloned().unwrap_or_default();
        let peers: Vec<KnownPeerEndpoint> = reg.known_endpoints.values().cloned().collect();
        (ip, peers)
    };
    if local_ip.is_empty() {
        return;
    }
    let packet = build_presence_bytes(&current_cfg, identity, &local_ip, "broadcast", true);
    for target in collect_broadcast_targets() {
        let _ = socket
            .send_to(&packet, SocketAddr::V4(SocketAddrV4::new(target, current_cfg.discovery_port)))
            .await;
    }
    for peer in known {
        if let Ok(ip) = peer.ip.parse::<Ipv4Addr>() {
            let _ = socket
                .send_to(&packet, SocketAddr::V4(SocketAddrV4::new(ip, peer.discovery_port)))
                .await;
        }
    }
}

async fn send_offline_announce(
    socket: &UdpSocket,
    cfg: &Arc<RwLock<EngineConfig>>,
    identity: &Arc<IdentityMaterial>,
    registry: &Arc<Mutex<DiscoveryRegistry>>,
) {
    let current_cfg = cfg.read().await.clone();
    if !current_cfg.broadcasting_enabled {
        return;
    }
    let local_ip = {
        let mut reg = registry.lock().await;
        reg.local_ips_cached().first().cloned().unwrap_or_default()
    };
    if local_ip.is_empty() {
        return;
    }
    let packet = build_presence_bytes(&current_cfg, identity, &local_ip, "broadcast", false);
    for target in collect_broadcast_targets() {
        let _ = socket
            .send_to(&packet, SocketAddr::V4(SocketAddrV4::new(target, current_cfg.discovery_port)))
            .await;
    }
}

/// Bounded, non-blocking Tokio `/24` + known-endpoint TCP/TLS probe sweep.
/// Skips all local adapter IPs (preventing multi-NIC self-discovery) and already
/// visible peer IPs.
pub async fn scan_local_subnet(
    cfg: Arc<RwLock<EngineConfig>>,
    identity: Arc<IdentityMaterial>,
    registry: Arc<Mutex<DiscoveryRegistry>>,
    emit: Arc<dyn Fn(EngineEvent) + Send + Sync>,
) {
    let current_cfg = cfg.read().await.clone();
    if current_cfg.full_private_mode {
        return;
    }

    let (own_ips, known_ips, remembered) = {
        let mut reg = registry.lock().await;
        let own = reg.refresh_local_ips();
        let known: HashSet<String> = reg
            .devices
            .values()
            .map(|d| d.ip_address.trim().to_string())
            .collect();
        let rem: Vec<KnownPeerEndpoint> = reg
            .known_endpoints
            .values()
            .filter(|e| !known.contains(&e.ip))
            .cloned()
            .collect();
        (own, known, rem)
    };
    let own_set: HashSet<String> = own_ips.iter().cloned().collect();

    let sem = Arc::new(Semaphore::new(12));
    let mut handles = Vec::new();

    // 1) Fast unicast recovery of remembered peers first.
    for peer in remembered {
        if own_set.contains(&peer.ip) {
            continue;
        }
        let sem = Arc::clone(&sem);
        let reg = Arc::clone(&registry);
        let cfg_clone = current_cfg.clone();
        let id_clone = Arc::clone(&identity);
        let emit_clone = Arc::clone(&emit);
        handles.push(tokio::spawn(async move {
            let _permit = sem.acquire_owned().await.ok();
            if let Ok(dev) = crate::transfer::check_direct_device(
                &peer.ip,
                peer.listening_port,
                Duration::from_millis(350),
                false,
            )
            .await
            {
                let changed = {
                    let mut r = reg.lock().await;
                    let key = dev.device_id.clone();
                    r.upsert_device(
                        &cfg_clone.device_id,
                        &id_clone.sha256_fingerprint,
                        cfg_clone.discovery_port,
                        &key,
                        dev,
                        false,
                        false,
                        true,
                    )
                };
                if changed {
                    let devices = reg.lock().await.snapshot_devices();
                    emit_clone(EngineEvent::DevicesUpdated { devices });
                }
            }
        }));
    }
    for h in handles.drain(..) {
        let _ = h.await;
    }

    // 2) Gentle /24 sweep on primary local subnet, skipping ALL local adapter IPs.
    let Some(primary) = own_ips.first() else {
        return;
    };
    let Ok(primary_v4) = primary.parse::<Ipv4Addr>() else {
        return;
    };
    let oct = primary_v4.octets();
    let prefix = format!("{}.{}.{}", oct[0], oct[1], oct[2]);
    let port = current_cfg.listening_port;

    for last in 1u8..=254u8 {
        let ip = format!("{prefix}.{last}");
        if own_set.contains(&ip) || known_ips.contains(&ip) {
            continue;
        }
        let sem = Arc::clone(&sem);
        let reg = Arc::clone(&registry);
        let cfg_clone = current_cfg.clone();
        let id_clone = Arc::clone(&identity);
        let emit_clone = Arc::clone(&emit);
        handles.push(tokio::spawn(async move {
            let _permit = sem.acquire_owned().await.ok();
            if let Ok(dev) = crate::transfer::check_direct_device(
                &ip,
                port,
                Duration::from_millis(350),
                false,
            )
            .await
            {
                let changed = {
                    let mut r = reg.lock().await;
                    let key = dev.device_id.clone();
                    r.upsert_device(
                        &cfg_clone.device_id,
                        &id_clone.sha256_fingerprint,
                        cfg_clone.discovery_port,
                        &key,
                        dev,
                        false,
                        false,
                        true,
                    )
                };
                if changed {
                    let devices = reg.lock().await.snapshot_devices();
                    emit_clone(EngineEvent::DevicesUpdated { devices });
                }
            }
        }));
    }
    for h in handles {
        let _ = h.await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_cfg() -> EngineConfig {
        EngineConfig {
            support_dir: String::new(),
            download_dir: String::new(),
            device_base_name: "MyPhone".into(),
            device_number: 1234,
            manufacturer_tag: "Pixel".into(),
            platform_tag: "Android".into(),
            device_type: "phone".into(),
            device_id: "self-id-1".into(),
            discovery_port: 45454,
            listening_port: 45455,
            broadcasting_enabled: true,
            full_private_mode: false,
            pairing_mode_enabled: false,
            manual_connect_enabled: false,
            categorize_files: true,
            speed_limit_bytes_per_sec: 0,
            trusted_peers: vec![],
        }
    }

    #[test]
    fn self_discovery_rejected_by_id_fingerprint_loopback_and_local_ip() {
        let mut reg = DiscoveryRegistry::new();
        reg.cached_local_ips = vec!["192.168.1.50".into(), "10.0.0.2".into()];
        reg.cached_local_ips_at_ms = now_ms();

        // Same deviceId
        assert!(reg.is_self_peer("self-id-1", "fp-self", "self-id-1", "fp-other", "192.168.1.99"));
        // Different/stale deviceId but same TLS fingerprint
        assert!(reg.is_self_peer("self-id-1", "fp-self", "stale-old-id", "FP-SELF", "192.168.1.99"));
        // Loopback IP
        assert!(reg.is_self_peer("self-id-1", "fp-self", "other-id", "fp-other", "127.0.0.1"));
        // Secondary local adapter IP
        assert!(reg.is_self_peer("self-id-1", "fp-self", "other-id", "fp-other", "10.0.0.2"));
        // Genuine remote peer passes
        assert!(!reg.is_self_peer("self-id-1", "fp-self", "remote-id", "fp-remote", "192.168.1.99"));
    }

    #[test]
    fn misleading_direct_label_stripped_and_clear_manual_works() {
        let mut reg = DiscoveryRegistry::new();
        reg.cached_local_ips = vec!["192.168.1.50".into()];
        reg.cached_local_ips_at_ms = now_ms();

        let probed = DeviceInfo {
            device_id: "peer-1".into(),
            device_name: "Laptop #1111".into(),
            manufacturer: "Direct IP Connection".into(),
            platform: "Windows".into(),
            ip_address: "192.168.1.80".into(),
            device_type: "laptop".into(),
            is_online: true,
            last_seen_ms: now_ms(),
            tls_certificate_sha256: "fp-1".into(),
            port: 45455,
            is_manual: false,
            is_probed: true,
        };
        assert!(reg.upsert_device("self", "fp-self", 45454, "peer-1", probed, false, false, true));
        assert_eq!(reg.devices.get("peer-1").unwrap().manufacturer, "");

        let manual = DeviceInfo {
            manufacturer: "Direct IP Connection".into(),
            ..reg.devices.get("peer-1").unwrap().clone()
        };
        assert!(reg.upsert_device("self", "fp-self", 45454, "peer-1", manual, false, true, false));
        assert_eq!(reg.devices.get("peer-1").unwrap().manufacturer, "Direct IP Connection");
        assert!(reg.clear_manual_devices());
        assert_eq!(reg.devices.get("peer-1").unwrap().manufacturer, "");
        assert!(!reg.devices.get("peer-1").unwrap().is_manual);
    }

    #[test]
    fn udp_presence_enforces_private_mode_pairing_and_nonce_replay() {
        let mut reg = DiscoveryRegistry::new();
        reg.cached_local_ips = vec!["192.168.1.50".into()];
        reg.cached_local_ips_at_ms = now_ms();

        let mut cfg = sample_cfg();
        cfg.full_private_mode = true;
        cfg.discovery_port = 46000;
        cfg.listening_port = 46001;

        let wrong_port_pkt = json!({
            "kind": "dropnet_presence",
            "transport": "broadcast",
            "payload": {
                "deviceId": "peer-2",
                "deviceName": "Peer #2222",
                "ipAddress": "192.168.1.88",
                "tlsCertificateSha256": "fp-peer-2",
                "isOnline": true,
                "fullPrivateModeEnabled": true,
                "discoveryPort": 45454,
                "port": 45455,
                "pairingModeEnabled": false
            },
            "security": { "version": 1, "timestampMs": now_ms(), "nonce": "n-1" }
        });
        reg.process_udp_presence(&cfg, "fp-self", &wrong_port_pkt, "192.168.1.88");
        assert!(reg.devices.is_empty());

        let valid_pkt = json!({
            "kind": "dropnet_presence",
            "transport": "broadcast",
            "payload": {
                "deviceId": "peer-2",
                "deviceName": "Peer #2222",
                "ipAddress": "192.168.1.88",
                "tlsCertificateSha256": "fp-peer-2",
                "isOnline": true,
                "fullPrivateModeEnabled": true,
                "discoveryPort": 46000,
                "port": 46001,
                "pairingModeEnabled": false
            },
            "security": { "version": 1, "timestampMs": now_ms(), "nonce": "n-2" }
        });
        let (changed, _) = reg.process_udp_presence(&cfg, "fp-self", &valid_pkt, "192.168.1.88");
        assert!(changed);
        assert!(reg.devices.contains_key("peer-2"));

        // Replaying exact same nonce must be rejected.
        let (replayed, _) = reg.process_udp_presence(&cfg, "fp-self", &valid_pkt, "192.168.1.88");
        assert!(!replayed);
    }
}
