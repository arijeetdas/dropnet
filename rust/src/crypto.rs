use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use base64::engine::general_purpose::{STANDARD as B64_STD, URL_SAFE as B64_URL};
use base64::Engine;
use hkdf::Hkdf;
use p256::ecdh::EphemeralSecret;
use p256::pkcs8::{DecodePublicKey, EncodePublicKey};
use p256::PublicKey as P256PublicKey;
use rand::rngs::OsRng;
use rand::RngCore;
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SanType};
use rsa::pkcs1v15::Pkcs1v15Sign;
use rsa::pkcs8::{DecodePrivateKey, EncodePrivateKey, LineEnding};
use rsa::RsaPrivateKey;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, Error as TlsError, ServerConfig, SignatureScheme};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use x509_parser::prelude::FromDer;

type Aes256CbcEnc = cbc::Encryptor<aes::Aes256>;
type Aes256CbcDec = cbc::Decryptor<aes::Aes256>;

const SECURITY_DIR: &str = "security";
const CERT_FILE: &str = "dropnet_local_cert.pem";
const KEY_FILE: &str = "dropnet_local_key.pem";
const META_FILE: &str = "dropnet_local_cert_meta.json";
const LEGACY_BOOTSTRAP_SECRET: &str = "dropnet-bootstrap-key-v1";
const HKDF_INFO_V3: &[u8] = b"dropnet-ecdh-keywrap-v3";

#[derive(Debug, Clone)]
pub struct IdentityMaterial {
    pub cert_pem: String,
    pub key_pem: String,
    pub sha256_fingerprint: String,
}

/// Ensures the process-wide Rustls ring CryptoProvider is installed once.
pub fn ensure_crypto_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// Computes DropNet's canonical certificate SHA-256 fingerprint from PEM text
/// (matching Dart's `pem.replaceAll(RegExp(r'\s+'), '')` -> SHA-256 lowercase hex).
pub fn sha256_fingerprint_from_pem(pem: &str) -> String {
    let normalized: String = pem.chars().filter(|c| !c.is_whitespace()).collect();
    let digest = Sha256::digest(normalized.as_bytes());
    hex::encode(digest)
}

/// Converts a DER-encoded X.509 certificate into canonical PEM and computes
/// DropNet's PEM SHA-256 fingerprint (matches Dart `X509Certificate.pem` hashing).
pub fn sha256_fingerprint_from_der(der: &[u8]) -> String {
    let b64 = B64_STD.encode(der);
    let mut pem = String::with_capacity(b64.len() + 64);
    pem.push_str("-----BEGIN CERTIFICATE-----\n");
    for chunk in b64.as_bytes().chunks(64) {
        if let Ok(line) = std::str::from_utf8(chunk) {
            pem.push_str(line);
            pem.push('\n');
        }
    }
    pem.push_str("-----END CERTIFICATE-----\n");
    sha256_fingerprint_from_pem(&pem)
}

pub fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Loads existing `security/dropnet_local_cert.pem` + `dropnet_local_key.pem` so
/// existing device pairings survive the Dart -> Rust upgrade seamlessly, or
/// generates a fresh 2048-bit RSA self-signed certificate if missing/corrupt.
pub fn load_or_create_identity(support_dir: &Path) -> Result<IdentityMaterial, String> {
    let sec_dir = support_dir.join(SECURITY_DIR);
    fs::create_dir_all(&sec_dir).map_err(|e| format!("Failed creating security dir: {e}"))?;

    let cert_path = sec_dir.join(CERT_FILE);
    let key_path = sec_dir.join(KEY_FILE);
    let meta_path = sec_dir.join(META_FILE);

    if let (Ok(cert_pem), Ok(key_pem)) = (fs::read_to_string(&cert_path), fs::read_to_string(&key_path)) {
        if validate_pem_pair(&cert_pem, &key_pem) {
            let fp = sha256_fingerprint_from_pem(&cert_pem);
            return Ok(IdentityMaterial {
                cert_pem,
                key_pem,
                sha256_fingerprint: fp,
            });
        }
    }

    let generated = generate_rsa_identity()?;
    write_atomic(&cert_path, generated.cert_pem.as_bytes())?;
    write_atomic(&key_path, generated.key_pem.as_bytes())?;
    let meta_json = serde_json::json!({
        "commonName": "DropNet Local",
        "sans": ["localhost", "127.0.0.1"],
        "sha256": generated.sha256_fingerprint,
    })
    .to_string();
    let _ = write_atomic(&meta_path, meta_json.as_bytes());
    Ok(generated)
}

fn write_atomic(path: &PathBuf, bytes: &[u8]) -> Result<(), String> {
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, bytes).map_err(|e| format!("Failed writing temp file: {e}"))?;
    if path.exists() {
        let _ = fs::remove_file(path);
    }
    fs::rename(&tmp, path).map_err(|e| format!("Failed renaming temp file: {e}"))
}

fn validate_pem_pair(cert_pem: &str, key_pem: &str) -> bool {
    let mut cert_reader = std::io::Cursor::new(cert_pem.as_bytes());
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut cert_reader)
        .filter_map(|c| c.ok())
        .collect();
    if certs.is_empty() {
        return false;
    }
    let mut key_reader = std::io::Cursor::new(key_pem.as_bytes());
    let key = rustls_pemfile::private_key(&mut key_reader).ok().flatten();
    key.is_some()
}

pub fn generate_rsa_identity() -> Result<IdentityMaterial, String> {
    let rsa_key = RsaPrivateKey::new(&mut OsRng, 2048)
        .map_err(|e| format!("RSA keygen failed: {e}"))?;
    let key_pem = rsa_key
        .to_pkcs8_pem(LineEnding::LF)
        .map_err(|e| format!("RSA PKCS8 encode failed: {e}"))?
        .to_string();

    let key_pair = KeyPair::from_pem(&key_pem)
        .map_err(|e| format!("rcgen KeyPair from PEM failed: {e}"))?;

    let mut params = CertificateParams::default();
    let mut dn = DistinguishedName::new();
    dn.push(DnType::CommonName, "DropNet Local");
    params.distinguished_name = dn;
    params.subject_alt_names = vec![
        SanType::DnsName("localhost".try_into().map_err(|e| format!("SAN error: {e}"))?),
        SanType::IpAddress("127.0.0.1".parse().unwrap()),
    ];

    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| format!("Self-signed cert generation failed: {e}"))?;
    let cert_pem = cert.pem();
    let sha256_fingerprint = sha256_fingerprint_from_pem(&cert_pem);
    Ok(IdentityMaterial {
        cert_pem,
        key_pem,
        sha256_fingerprint,
    })
}

pub fn sign_payload_sha256_base64url(payload: &str, key_pem: &str) -> Result<String, String> {
    let private_key = RsaPrivateKey::from_pkcs8_pem(key_pem)
        .or_else(|_| {
            use rsa::pkcs1::DecodeRsaPrivateKey;
            RsaPrivateKey::from_pkcs1_pem(key_pem)
        })
        .map_err(|e| format!("Invalid RSA private key PEM: {e}"))?;
    let digest = Sha256::digest(payload.as_bytes());
    let signature = private_key
        .sign(Pkcs1v15Sign::new::<Sha256>(), &digest)
        .map_err(|e| format!("RSA sign failed: {e}"))?;
    Ok(B64_URL.encode(signature))
}

pub fn verify_payload_sha256_from_pem(
    payload: &str,
    signature_b64url: &str,
    cert_pem: &str,
) -> bool {
    let sig_bytes = match B64_URL.decode(signature_b64url.trim()) {
        Ok(b) => b,
        Err(_) => return false,
    };
    let mut cert_reader = std::io::Cursor::new(cert_pem.as_bytes());
    let cert_der = match rustls_pemfile::certs(&mut cert_reader).next() {
        Some(Ok(c)) => c,
        _ => return false,
    };
    let (_, x509) = match x509_parser::certificate::X509Certificate::from_der(cert_der.as_ref()) {
        Ok(parsed) => parsed,
        Err(_) => return false,
    };
    let spki_der = x509.public_key().raw;
    let public_key = match rsa::RsaPublicKey::from_public_key_der(spki_der) {
        Ok(pk) => pk,
        Err(_) => return false,
    };
    let digest = Sha256::digest(payload.as_bytes());
    public_key
        .verify(Pkcs1v15Sign::new::<Sha256>(), &digest, &sig_bytes)
        .is_ok()
}

pub fn build_tls_server_config(identity: &IdentityMaterial) -> Result<Arc<ServerConfig>, String> {
    ensure_crypto_provider();
    let mut cert_reader = std::io::Cursor::new(identity.cert_pem.as_bytes());
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut cert_reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("Cert parse failed: {e}"))?;
    let mut key_reader = std::io::Cursor::new(identity.key_pem.as_bytes());
    let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_reader)
        .map_err(|e| format!("Key parse failed: {e}"))?
        .ok_or_else(|| "No private key found in PEM".to_string())?;

    let cfg = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("TLS ServerConfig failed: {e}"))?;
    Ok(Arc::new(cfg))
}

#[derive(Debug)]
struct PinnedFingerprintVerifier {
    expected_sha256: Option<String>,
    observed_sha256: Arc<Mutex<Option<String>>>,
}

impl ServerCertVerifier for PinnedFingerprintVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let actual = sha256_fingerprint_from_der(end_entity.as_ref());
        if let Ok(mut guard) = self.observed_sha256.lock() {
            *guard = Some(actual.clone());
        }
        if let Some(expected) = &self.expected_sha256 {
            let expected_norm = expected.trim().to_lowercase();
            if !expected_norm.is_empty() && !constant_time_eq(&actual, &expected_norm) {
                return Err(TlsError::General(
                    "Peer certificate fingerprint mismatch.".to_string(),
                ));
            }
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

pub fn build_tls_client_config(
    expected_sha256: Option<String>,
) -> (Arc<ClientConfig>, Arc<Mutex<Option<String>>>) {
    ensure_crypto_provider();
    let observed = Arc::new(Mutex::new(None));
    let verifier = Arc::new(PinnedFingerprintVerifier {
        expected_sha256,
        observed_sha256: Arc::clone(&observed),
    });
    let cfg = ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    (Arc::new(cfg), observed)
}

// ── Protocol v3 / v2 Backwards-Compatibility Crypto (ECDH P-256 + AES-CBC) ──

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    OsRng.fill_bytes(&mut out);
    out
}

pub struct EphemeralEcdh {
    pub secret: EphemeralSecret,
    pub public_spki_b64: String,
}

pub fn generate_ephemeral_ecdh() -> Result<EphemeralEcdh, String> {
    let secret = EphemeralSecret::random(&mut OsRng);
    let public = secret.public_key();
    let spki = public
        .to_public_key_der()
        .map_err(|e| format!("SPKI encode failed: {e}"))?;
    Ok(EphemeralEcdh {
        secret,
        public_spki_b64: B64_STD.encode(spki.as_bytes()),
    })
}

pub fn derive_ecdh_wrapping_key(
    secret: EphemeralSecret,
    peer_pub_b64: &str,
    salt_context: &str,
) -> Result<[u8; 32], String> {
    let peer_bytes = B64_STD
        .decode(peer_pub_b64.trim())
        .map_err(|e| format!("Invalid peer ECDH public key base64: {e}"))?;
    let peer_pub = P256PublicKey::from_public_key_der(&peer_bytes)
        .map_err(|e| format!("Invalid peer P-256 SPKI: {e}"))?;
    let shared = secret.diffie_hellman(&peer_pub);
    let hk = Hkdf::<Sha256>::new(Some(salt_context.as_bytes()), shared.raw_secret_bytes());
    let mut okm = [0u8; 32];
    hk.expand(HKDF_INFO_V3, &mut okm)
        .map_err(|e| format!("HKDF expand failed: {e}"))?;
    Ok(okm)
}

pub fn aes_cbc_encrypt(plain: &[u8], key: &[u8; 32], iv: &[u8; 16]) -> Vec<u8> {
    let mut buf = vec![0u8; plain.len() + 16];
    buf[..plain.len()].copy_from_slice(plain);
    let ct = Aes256CbcEnc::new(key.into(), iv.into())
        .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
        .expect("buffer sized for PKCS7");
    ct.to_vec()
}

pub fn aes_cbc_decrypt(cipher: &[u8], key: &[u8; 32], iv: &[u8; 16]) -> Result<Vec<u8>, String> {
    let mut buf = cipher.to_vec();
    let pt = Aes256CbcDec::new(key.into(), iv.into())
        .decrypt_padded_mut::<Pkcs7>(&mut buf)
        .map_err(|_| "AES-CBC decrypt/padding failed".to_string())?;
    Ok(pt.to_vec())
}

pub fn unwrap_legacy_v2_session_key(wrapped_key_b64: &str, wrapped_iv_b64: &str) -> Result<[u8; 32], String> {
    let key_hash = Sha256::digest(LEGACY_BOOTSTRAP_SECRET.as_bytes());
    let mut key = [0u8; 32];
    key.copy_from_slice(&key_hash);
    let cipher = B64_STD
        .decode(wrapped_key_b64.trim())
        .map_err(|e| format!("Bad wrappedKey: {e}"))?;
    let iv_vec = B64_STD
        .decode(wrapped_iv_b64.trim())
        .map_err(|e| format!("Bad wrappedIv: {e}"))?;
    if iv_vec.len() != 16 {
        return Err("Invalid wrappedIv length".to_string());
    }
    let mut iv = [0u8; 16];
    iv.copy_from_slice(&iv_vec);
    let plain = aes_cbc_decrypt(&cipher, &key, &iv)?;
    if plain.len() != 32 {
        return Err("Invalid unwrapped session key length".to_string());
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&plain);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_persists_and_signs_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let id1 = load_or_create_identity(dir.path()).unwrap();
        let id2 = load_or_create_identity(dir.path()).unwrap();
        assert_eq!(id1.sha256_fingerprint, id2.sha256_fingerprint);
        assert_eq!(id1.cert_pem, id2.cert_pem);

        let payload = "dropnet-test-payload";
        let sig = sign_payload_sha256_base64url(payload, &id1.key_pem).unwrap();
        assert!(verify_payload_sha256_from_pem(payload, &sig, &id1.cert_pem));
        assert!(!verify_payload_sha256_from_pem("tampered", &sig, &id1.cert_pem));
    }

    #[test]
    fn ecdh_v3_key_agreement_matches() {
        let a = generate_ephemeral_ecdh().unwrap();
        let b = generate_ephemeral_ecdh().unwrap();
        let a_pub = a.public_spki_b64.clone();
        let b_pub = b.public_spki_b64.clone();
        let ka = derive_ecdh_wrapping_key(a.secret, &b_pub, "t1|devA").unwrap();
        let kb = derive_ecdh_wrapping_key(b.secret, &a_pub, "t1|devA").unwrap();
        assert_eq!(ka, kb);

        let iv = random_bytes::<16>();
        let ct = aes_cbc_encrypt(b"hello dropnet", &ka, &iv);
        let pt = aes_cbc_decrypt(&ct, &kb, &iv).unwrap();
        assert_eq!(pt, b"hello dropnet");
    }
}
