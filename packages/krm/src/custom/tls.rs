//! TLS handshakes for checks: the certificate is read and judged separately, so an expired or untrusted one still
//! reports its days left and issuer.

use std::sync::{Arc, Mutex};

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, verify_tls12_signature, verify_tls13_signature};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{CertificateError, ClientConfig, DigitallySignedStruct, SignatureScheme};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

use crate::scheduler::{lock, now_ms};
use crate::transport::client::install_crypto;

/// The system's trust store plus an optional CA file.
pub struct Trust {
    provider: Arc<CryptoProvider>,
    verifier: Result<Arc<rustls_platform_verifier::Verifier>, String>,
}

#[derive(Debug)]
pub struct Certificate {
    pub days_left: f64,
    pub issuer: String,
    /// Why the chain is not trusted for the name.
    pub trust: Result<(), String>,
}

impl Trust {
    pub fn load(ca_file: Option<&str>) -> Result<Self, String> {
        install_crypto();
        let provider = CryptoProvider::get_default().cloned().ok_or("no TLS provider")?;
        let mut extra = Vec::new();
        if let Some(p) = ca_file {
            for c in CertificateDer::pem_file_iter(p).map_err(|e| format!("ca_file {p}: {e}"))? {
                extra.push(c.map_err(|e| format!("ca_file {p}: {e}"))?);
            }
        }
        let verifier = rustls_platform_verifier::Verifier::new_with_extra_roots(extra, provider.clone())
            .map(Arc::new)
            .map_err(|e| format!("no trusted CAs on this machine ({e}); install ca-certificates or set ca_file"));
        Ok(Self { provider, verifier })
    }

    /// Connects with `sni` as the server name. The handshake succeeds with any certificate; the caller decides on
    /// [`Certificate::trust`].
    pub async fn handshake(&self, tcp: TcpStream, sni: &str) -> Result<(TlsStream<TcpStream>, Certificate), String> {
        let name = ServerName::try_from(sni.to_string()).map_err(|_| format!("{sni:?} is not a server name"))?;
        let judge = Arc::new(Judge {
            provider: self.provider.clone(),
            verifier: self.verifier.clone(),
            verdict: Mutex::new(Err("the server sent no certificate".into())),
        });
        let config = ClientConfig::builder_with_provider(self.provider.clone())
            .with_safe_default_protocol_versions()
            .map_err(|e| e.to_string())?
            .dangerous()
            .with_custom_certificate_verifier(judge.clone())
            .with_no_client_auth();
        let stream =
            TlsConnector::from(Arc::new(config)).connect(name, tcp).await.map_err(|e| format!("TLS handshake: {e}"))?;
        let leaf = stream.get_ref().1.peer_certificates().and_then(|c| c.first()).ok_or("no server certificate")?;
        let (days_left, issuer) = read_certificate(leaf)?;
        let trust = lock(&judge.verdict).clone().map_err(|e| {
            if days_left < 0.0 {
                format!("the certificate expired {:.0} days ago; renew it", -days_left.floor())
            } else {
                e
            }
        });
        Ok((stream, Certificate { days_left, issuer, trust }))
    }
}

/// Days until it expires, and the issuer's organization or common name.
fn read_certificate(der: &[u8]) -> Result<(f64, String), String> {
    let (_, cert) = x509_parser::parse_x509_certificate(der).map_err(|e| format!("unreadable certificate: {e}"))?;
    let left = cert.validity().not_after.timestamp() as f64 - now_ms() as f64 / 1000.0;
    let i = cert.issuer();
    let name = i.iter_common_name().chain(i.iter_organization()).find_map(|a| a.as_str().ok()).unwrap_or("unknown");
    Ok((left / 86_400.0, name.chars().take(128).collect()))
}

/// Records what the platform thinks of the chain and lets the handshake go on; signatures are always checked.
#[derive(Debug)]
struct Judge {
    provider: Arc<CryptoProvider>,
    verifier: Result<Arc<rustls_platform_verifier::Verifier>, String>,
    verdict: Mutex<Result<(), String>>,
}

impl ServerCertVerifier for Judge {
    fn verify_server_cert(
        &self,
        leaf: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        name: &ServerName<'_>,
        ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let verdict = match &self.verifier {
            Ok(v) => v.verify_server_cert(leaf, intermediates, name, ocsp, now).map(|_| ()).map_err(|e| match e {
                rustls::Error::InvalidCertificate(CertificateError::UnknownIssuer) => {
                    "the certificate's issuer is not trusted here; set ca_file to its CA, or send the whole chain"
                        .into()
                }
                e => e.to_string(),
            }),
            Err(e) => Err(e.clone()),
        };
        *lock(&self.verdict) = verdict;
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}
