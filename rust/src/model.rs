use serde::{Deserialize, Serialize};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub device_id: String,
    pub device_name: String,
    pub manufacturer: String,
    pub platform: String,
    pub ip_address: String,
    pub device_type: String,
    pub is_online: bool,
    pub last_seen_ms: i64,
    pub tls_certificate_sha256: String,
    pub port: u16,
    #[serde(default)]
    pub is_manual: bool,
    #[serde(default)]
    pub is_probed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustedPeerRecord {
    pub device_id: String,
    pub tls_certificate_sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EngineConfig {
    pub support_dir: String,
    pub download_dir: String,
    pub device_base_name: String,
    pub device_number: u16,
    pub manufacturer_tag: String,
    pub platform_tag: String,
    pub device_type: String,
    pub device_id: String,
    #[serde(default = "default_discovery_port")]
    pub discovery_port: u16,
    #[serde(default = "default_listening_port")]
    pub listening_port: u16,
    #[serde(default = "default_true")]
    pub broadcasting_enabled: bool,
    #[serde(default)]
    pub full_private_mode: bool,
    #[serde(default)]
    pub pairing_mode_enabled: bool,
    #[serde(default)]
    pub manual_connect_enabled: bool,
    #[serde(default = "default_true")]
    pub categorize_files: bool,
    #[serde(default)]
    pub speed_limit_bytes_per_sec: u64,
    #[serde(default)]
    pub trusted_peers: Vec<TrustedPeerRecord>,
}

fn default_discovery_port() -> u16 {
    45454
}
fn default_listening_port() -> u16 {
    45455
}
fn default_true() -> bool {
    true
}

impl EngineConfig {
    pub fn device_name(&self) -> String {
        format!("{} #{}", self.device_base_name.trim(), self.device_number)
    }

    pub fn tagged_device_name(&self) -> String {
        let mfg = self.manufacturer_tag.trim();
        if mfg.is_empty() {
            self.device_name()
        } else {
            format!("{} • {}", self.device_name(), mfg)
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferSnapshot {
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub progress: f64,
    pub speed: f64,
    pub status: String,
    pub device_name: String,
    /// Stamped ONLY when actual data transfer begins (`transferring`), never while
    /// waiting for receiver approval (`connecting`), keeping sender and receiver
    /// session timers strictly synchronized.
    pub started_at_ms: Option<i64>,
    pub completed_at_ms: Option<i64>,
    pub eta_seconds: Option<i64>,
    pub direction: String,
    pub local_path: Option<String>,
    pub sha256: Option<String>,
    pub verified: bool,
    pub error_message: Option<String>,
    pub session_id: Option<String>,
    pub session_file_count: Option<u32>,
    pub session_file_index: Option<u32>,
    pub session_total_bytes: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingTransferReq {
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub from_address: String,
    pub from_device_name: String,
    pub requested_at_ms: i64,
    pub from_device_id: Option<String>,
    pub from_tls_certificate_sha256: Option<String>,
    pub batch_id: Option<String>,
    pub batch_file_count: Option<u32>,
    pub batch_index: Option<u32>,
    pub batch_total_bytes: Option<u64>,
    pub pairing_code: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingPairingReq {
    pub id: String,
    pub from_address: String,
    pub from_device_name: String,
    pub from_device_id: String,
    pub from_tls_certificate_sha256: String,
    pub pairing_code: String,
    pub requested_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingManualConnectReq {
    pub id: String,
    pub from_address: String,
    pub from_device_name: String,
    pub from_device_id: String,
    pub from_device_platform: String,
    pub from_device_type: String,
    pub from_tls_certificate_sha256: String,
    pub requested_at_ms: i64,
    pub from_port: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteUnpairNotice {
    pub id: String,
    pub from_device_id: String,
    pub from_device_name: String,
    pub from_tls_certificate_sha256: String,
    pub at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteManualDisconnectNotice {
    pub id: String,
    pub from_device_id: String,
    pub from_device_name: String,
    pub from_tls_certificate_sha256: String,
    pub at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum EngineEvent {
    DevicesUpdated {
        devices: Vec<DeviceInfo>,
    },
    ActiveTransfersUpdated {
        transfers: Vec<TransferSnapshot>,
    },
    TransferCompleted {
        transfer: TransferSnapshot,
        duration_ms: i64,
    },
    IncomingRequestsUpdated {
        requests: Vec<IncomingTransferReq>,
    },
    IncomingPairingRequestsUpdated {
        requests: Vec<IncomingPairingReq>,
    },
    IncomingManualConnectRequestsUpdated {
        requests: Vec<IncomingManualConnectReq>,
    },
    RemoteUnpairNotice {
        notice: RemoteUnpairNotice,
    },
    RemoteManualDisconnectNotice {
        notice: RemoteManualDisconnectNotice,
    },
    LocalIpsUpdated {
        primary_ip: String,
        all_ips: Vec<String>,
    },
    IdentityReady {
        device_id: String,
        tls_certificate_sha256: String,
    },
}
