//! Native installation for iPadn.
//!
//! Talks to this device's own installation service, the one desktop tools
//! reach over USB, through a loopback VPN and a remote pairing file. Unlike a
//! manifest (`itms-services`) install, the system keeps the package's App
//! Store purchase record and replaces an App Store copy in place.
//!
//! On iOS 27 and later the pairing file itself can be made on the device; see
//! [`pairing`].
//!
//! Every entry point takes a JSON request and returns a JSON reply the caller
//! frees with `iPadnNativeFree`; nothing here aborts or unwinds into Swift.

use std::ffi::{CStr, CString, c_char, c_void};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use idevice::Idevice;
use idevice::afc::{AfcClient, opcode::AfcFopenMode};
use idevice::installation_proxy::InstallationProxyClient;
use idevice::pairing_file::PairingFile;
use idevice::remote_pairing::{
    RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::services::heartbeat::HeartbeatClient;
use idevice::services::lockdown::LockdownClient;
use idevice::services::misagent::MisagentClient;
use idevice::services::springboardservices::SpringBoardServicesClient;
use idevice::tcp::{adapter::Adapter, handle::AdapterHandle};
use idevice::{IdeviceError, RsdService};
use serde::Deserialize;
use serde_json::{Value as Json, json};
use tokio::io::AsyncReadExt;

mod pairing;

const STAGING_DIRECTORY: &str = "PublicStaging";
const STAGED_PACKAGE: &str = "PublicStaging/ipadn-native.ipa";
const UPLOAD_CHUNK: usize = 1024 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(12);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(45);
const UNINSTALL_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_REPLY: u32 = 64 * 1024 * 1024;

pub const PHASE_CONNECT: i32 = 0;
pub const PHASE_UPLOAD: i32 = 1;
pub const PHASE_INSTALL: i32 = 2;

static CANCELLED: AtomicBool = AtomicBool::new(false);
static CANCEL_NOTIFY: tokio::sync::Notify = tokio::sync::Notify::const_new();

async fn wait_cancelled() {
    while !CANCELLED.load(Ordering::SeqCst) {
        CANCEL_NOTIFY.notified().await;
    }
}

async fn cancellable<T, Fut>(fut: Fut) -> Result<T, Failure>
where
    Fut: std::future::Future<Output = Result<T, Failure>>,
{
    if CANCELLED.load(Ordering::SeqCst) {
        return Err(failure("cancelled", "cancelled"));
    }
    tokio::select! {
        biased;
        _ = wait_cancelled() => Err(failure("cancelled", "cancelled")),
        result = fut => result,
    }
}

pub type ProgressCallback = extern "C" fn(context: *mut c_void, phase: i32, done: u64, total: u64);

#[derive(Clone, Copy)]
struct Progress {
    callback: Option<ProgressCallback>,
    context: *mut c_void,
}
// The caller guarantees `context` outlives the call and may be used from any thread.
unsafe impl Send for Progress {}
unsafe impl Sync for Progress {}

impl Progress {
    fn report(&self, phase: i32, done: u64, total: u64) {
        if let Some(callback) = self.callback {
            callback(self.context, phase, done, total);
        }
    }
}

#[derive(Deserialize)]
pub(crate) struct Request {
    /// Path of the pairing file (RPPairing for `"rsd"`, classic lockdown for `"lockdown"`).
    pairing_file: String,
    /// Target address (`10.7.0.1` for loopback `"rsd"`/`"lockdown"`, `::ffff:<en0_ipv4>` for Wi-Fi direct `"lockdown"`).
    host: String,
    /// Port of `_remotepairing._tcp` (`"rsd"`) or `62078` (`"lockdown"`).
    port: u16,
    bundle_id: String,
    /// `"rsd"` (iOS 17.4+ loopback, default) or `"lockdown"` (Wi-Fi `::ffff:<en0_ipv4>:62078` direct or iOS 16.0–17.3 `10.7.0.1:62078` loopback).
    #[serde(default)]
    transport: Option<String>,
    #[serde(default)]
    ipa: Option<String>,
    #[serde(default)]
    hostname: Option<String>,
    /// A replacement purchase record (iTunesMetadata.plist, base64). The
    /// system keeps it instead of the package's own; iPadn uses it to mark
    /// the installed version as the newest so the App Store offers no update.
    #[serde(default)]
    metadata: Option<String>,
    #[serde(default)]
    bundle_ids: Option<Vec<String>>,
    #[serde(default)]
    output_dir: Option<String>,
    #[serde(default)]
    profile_id: Option<String>,
}

/// A failure tagged with the step it happened in, so the app can explain it.
pub(crate) struct Failure {
    stage: &'static str,
    message: String,
}

pub(crate) fn fail<E: std::fmt::Debug>(stage: &'static str) -> impl FnOnce(E) -> Failure {
    move |error| Failure { stage, message: format!("{error:?}") }
}

pub(crate) fn failure(stage: &'static str, message: impl Into<String>) -> Failure {
    Failure { stage, message: message.into() }
}

enum Session {
    Rsd {
        adapter: AdapterHandle,
        handshake: RsdHandshake,
    },
    Lockdown {
        ip: IpAddr,
        hostname: String,
        lockdown: LockdownClient,
        pairing: PairingFile,
        legacy: bool,
        heartbeat: Option<tokio::task::JoinHandle<()>>,
    },
}

impl Drop for Session {
    fn drop(&mut self) {
        if let Session::Lockdown { heartbeat: Some(handle), .. } = self {
            handle.abort();
        }
    }
}

impl Session {
    async fn open_installation_proxy(&mut self) -> Result<InstallationProxyClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake } => {
                InstallationProxyClient::connect_rsd(adapter, handshake).await
            }
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.mobile.installation_proxy",
                )
                .await?;
                Ok(InstallationProxyClient::new(idev))
            }
        }
    }

    async fn open_afc(&mut self) -> Result<AfcClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake } => AfcClient::connect_rsd(adapter, handshake).await,
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.afc",
                )
                .await?;
                Ok(AfcClient::new(idev))
            }
        }
    }
    async fn open_springboard_services(
        &mut self,
    ) -> Result<SpringBoardServicesClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake } => {
                SpringBoardServicesClient::connect_rsd(adapter, handshake).await
            }
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.springboardservices",
                )
                .await?;
                Ok(SpringBoardServicesClient::new(idev))
            }
        }
    }

    async fn open_misagent(&mut self) -> Result<MisagentClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake } => {
                MisagentClient::connect_rsd(adapter, handshake).await
            }
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.misagent",
                )
                .await?;
                Ok(MisagentClient::new(idev))
            }
        }
    }
}

async fn open_lockdown_service(
    lockdown: &mut LockdownClient,
    pairing: &PairingFile,
    legacy: bool,
    ip: IpAddr,
    hostname: &str,
    service_name: &str,
) -> Result<Idevice, IdeviceError> {
    let (port, enable_ssl) = tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        lockdown.start_service(service_name),
    )
    .await
    .map_err(|_| IdeviceError::InternalError(format!("{service_name}: StartService timed out")))??;

    let address = SocketAddr::new(ip, port);
    let stream = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(address))
        .await
        .map_err(|_| IdeviceError::InternalError(format!("{service_name}: connect timed out")))??;

    let mut idev = Idevice::new(Box::new(stream), hostname.to_string());
    if enable_ssl {
        tokio::time::timeout(HANDSHAKE_TIMEOUT, idev.start_session(pairing, legacy))
            .await
            .map_err(|_| IdeviceError::InternalError(format!("{service_name}: TLS timed out")))??;
    }
    Ok(idev)
}

async fn connect(request: &Request) -> Result<Session, Failure> {
    if request.transport.as_deref() == Some("lockdown") {
        Box::pin(connect_lockdown(request)).await
    } else {
        Box::pin(connect_rsd(request)).await
    }
}

async fn connect_lockdown(request: &Request) -> Result<Session, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let port = if request.port == 0 { 62078 } else { request.port };
    let address = SocketAddr::new(ip, port);
    let pairing = PairingFile::read_from_file(&request.pairing_file)
        .map_err(fail("pairing_file"))?;
    let hostname = request.hostname.as_deref().unwrap_or("iPadn").to_string();

    let stream = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(address))
        .await
        .map_err(|_| failure("connect", "timed out"))?
        .map_err(fail("connect"))?;
    let mut lockdown = LockdownClient::new(Idevice::new(Box::new(stream), hostname.clone()));
    let legacy = tokio::time::timeout(HANDSHAKE_TIMEOUT, lockdown.start_session(&pairing))
        .await
        .map_err(|_| failure("pairing", "timed out"))?
        .map_err(fail("pairing"))?;

    // Network-origin lockdown clients must keep a live heartbeat service
    // answering Marco with Polo so subsequent services stay open during AFC/install.
    let heartbeat = match tokio::time::timeout(
        Duration::from_secs(6),
        open_lockdown_service(&mut lockdown, &pairing, legacy, ip, &hostname, "com.apple.mobile.heartbeat"),
    )
    .await
    {
        Ok(Ok(idev)) => {
            let mut hb = HeartbeatClient::new(idev);
            Some(tokio::spawn(async move {
                let mut interval = 15u64;
                loop {
                    match hb.get_marco(interval + 5).await {
                        Ok(next) => {
                            interval = next.clamp(5, 60);
                            if hb.send_polo().await.is_err() {
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
            }))
        }
        _ => None,
    };

    Ok(Session::Lockdown { ip, hostname, lockdown, pairing, legacy, heartbeat })
}

async fn connect_rsd(request: &Request) -> Result<Session, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let address = SocketAddr::new(ip, request.port);
    let mut pairing = RpPairingFile::read_from_file(&request.pairing_file)
        .await
        .map_err(fail("pairing_file"))?;
    let hostname = request.hostname.as_deref().unwrap_or("iPadn");

    let stream = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(address))
        .await
        .map_err(|_| failure("connect", "timed out"))?
        .map_err(fail("connect"))?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), hostname);

    // Verify only. A rejected file must not start a new pairing: that would
    // raise a trust prompt and silently replace the user's file.
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        client.attempt_pair_verify().await?;
        client.validate_pairing(&mut pairing).await
    })
    .await
    .map_err(|_| failure("pairing", "timed out"))?
    .map_err(fail("pairing"))?;

    tokio::time::timeout(HANDSHAKE_TIMEOUT, Box::pin(open_tunnel(&mut client, address)))
        .await
        .map_err(|_| failure("tunnel", "timed out"))?
        .map_err(fail("tunnel"))
}

async fn open_tunnel(
    client: &mut RemotePairingClient<RpPairingSocket<tokio::net::TcpStream>>,
    mut address: SocketAddr,
) -> Result<Session, IdeviceError> {
    address.set_port(client.create_tcp_listener().await?);
    let stream = tokio::net::TcpStream::connect(address).await?;
    let tunnel = Box::pin(connect_tls_psk_tunnel_native(stream, client.encryption_key())).await?;

    let invalid = |what: &str| IdeviceError::InternalError(format!("invalid tunnel {what}"));
    let client_ip: IpAddr =
        tunnel.info.client_address.parse().map_err(|_| invalid("client address"))?;
    let server_ip: IpAddr =
        tunnel.info.server_address.parse().map_err(|_| invalid("server address"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.clamp(576, 8192) - 60);
    let mut adapter = adapter.to_async_handle();
    let stream = Box::pin(adapter.connect(rsd_port)).await?;
    let handshake = Box::pin(RsdHandshake::new(stream)).await?;
    Ok(Session::Rsd { adapter, handshake })
}

/// installation_proxy frames each plist with a big-endian length. The crate
/// keeps its plist helpers private and its lookup cannot ask for attributes.
async fn exchange(
    client: &mut InstallationProxyClient,
    message: &plist::Value,
) -> Result<plist::Dictionary, IdeviceError> {
    let mut body = Vec::new();
    plist::to_writer_xml(&mut body, message)
        .map_err(|error| IdeviceError::InternalError(error.to_string()))?;
    let mut frame = (body.len() as u32).to_be_bytes().to_vec();
    frame.extend(body);
    client.idevice.send_raw(&frame).await?;

    let header = client.idevice.read_raw(4).await?;
    let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]);
    if length > MAX_REPLY {
        return Err(IdeviceError::UnexpectedResponse("oversized reply".into()));
    }
    let reply = client.idevice.read_raw(length as usize).await?;
    plist::from_bytes(&reply).map_err(|error| IdeviceError::UnexpectedResponse(error.to_string()))
}

async fn lookup(session: &mut Session, bundle_id: &str) -> Result<Json, IdeviceError> {
    let mut client = session.open_installation_proxy().await?;
    let attributes = [
        "CFBundleIdentifier",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "SignerIdentity",
        "IsPlaceholder",
        "IsDemotedApp",
        "StaticDiskUsage",
        "DynamicDiskUsage",
        "iTunesMetadata",
    ];
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), "Any".into());
    options.insert("ShowPlaceholders".into(), true.into());
    options.insert("BundleIDs".into(), plist::Value::Array(vec![bundle_id.into()]));
    options.insert(
        "ReturnAttributes".into(),
        plist::Value::Array(attributes.into_iter().map(Into::into).collect()),
    );
    let mut message = plist::Dictionary::new();
    message.insert("Command".into(), "Lookup".into());
    message.insert("ClientOptions".into(), plist::Value::Dictionary(options));

    let mut reply = exchange(&mut client, &plist::Value::Dictionary(message)).await?;
    if let Some(error) = reply.get("Error").and_then(|value| value.as_string()) {
        return Err(IdeviceError::UnexpectedResponse(error.to_string()));
    }
    // An unreadable inventory must never be reported as "not installed".
    let Some(plist::Value::Dictionary(mut result)) = reply.remove("LookupResult") else {
        return Err(IdeviceError::UnexpectedResponse("missing LookupResult".into()));
    };
    let Some(plist::Value::Dictionary(app)) = result.remove(bundle_id) else {
        return Ok(json!({ "installed": false }));
    };
    Ok(describe(&app))
}

/// What iPadn reports about one installed app.
fn describe(app: &plist::Dictionary) -> Json {
    let text = |key: &str| app.get(key).and_then(|value| value.as_string()).map(str::to_string);
    let metadata = match app.get("iTunesMetadata") {
        Some(plist::Value::Data(data)) => plist::from_bytes::<plist::Dictionary>(data).ok(),
        Some(plist::Value::Dictionary(dictionary)) => Some(dictionary.clone()),
        _ => None,
    }
    .unwrap_or_default();
    let number = |key: &str| {
        metadata.get(key).and_then(|value| {
            value
                .as_unsigned_integer()
                .map(|number| number.to_string())
                .or_else(|| value.as_signed_integer().map(|number| number.to_string()))
                .or_else(|| value.as_string().map(str::to_string))
        })
    };
    let disk_usage = |key: &str| {
        app.get(key).and_then(|value| {
            value
                .as_unsigned_integer()
                .or_else(|| value.as_signed_integer().and_then(|n| u64::try_from(n).ok()))
        })
    };
    json!({
        "installed": true,
        "bundle_id": text("CFBundleIdentifier"),
        "name": text("CFBundleDisplayName").or_else(|| text("CFBundleName")),
        "version": text("CFBundleShortVersionString"),
        "build": text("CFBundleVersion"),
        "signer": text("SignerIdentity"),
        "placeholder": app.get("IsPlaceholder").and_then(|value| value.as_boolean()).unwrap_or(false),
        "demoted": app.get("IsDemotedApp").and_then(|value| value.as_boolean()).unwrap_or(false),
        "static_disk_usage": disk_usage("StaticDiskUsage"),
        "dynamic_disk_usage": disk_usage("DynamicDiskUsage"),
        "store_item_id": number("itemId"),
        "store_version_id": number("softwareVersionExternalIdentifier"),
        "has_purchase_record": metadata.contains_key("com.apple.iTunesStore.downloadInfo"),
        "manifest_install": metadata.contains_key("enterpriseInstallURL"),
    })
}

/// Every app the user installed, with the same details as `lookup`.
async fn list(session: &mut Session) -> Result<Json, IdeviceError> {
    let mut client = session.open_installation_proxy().await?;
    let attributes = [
        "CFBundleIdentifier",
        "CFBundleDisplayName",
        "CFBundleName",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "SignerIdentity",
        "IsPlaceholder",
        "StaticDiskUsage",
        "iTunesMetadata",
    ];
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), "User".into());
    options.insert(
        "ReturnAttributes".into(),
        plist::Value::Array(attributes.into_iter().map(Into::into).collect()),
    );
    let mut message = plist::Dictionary::new();
    message.insert("Command".into(), "Lookup".into());
    message.insert("ClientOptions".into(), plist::Value::Dictionary(options));

    let mut reply = exchange(&mut client, &plist::Value::Dictionary(message)).await?;
    if let Some(error) = reply.get("Error").and_then(|value| value.as_string()) {
        return Err(IdeviceError::UnexpectedResponse(error.to_string()));
    }
    let Some(plist::Value::Dictionary(result)) = reply.remove("LookupResult") else {
        return Err(IdeviceError::UnexpectedResponse("missing LookupResult".into()));
    };
    let apps: Vec<Json> = result
        .iter()
        .filter_map(|(bundle_id, value)| {
            let plist::Value::Dictionary(app) = value else { return None };
            let mut entry = describe(app);
            if entry["bundle_id"].is_null() {
                entry["bundle_id"] = json!(bundle_id);
            }
            Some(entry)
        })
        .collect();
    Ok(json!(apps))
}

async fn upload(session: &mut Session, path: &str, progress: Progress) -> Result<(), Failure> {
    let mut file = tokio::fs::File::open(path).await.map_err(fail("package"))?;
    let total = file.metadata().await.map_err(fail("package"))?.len();
    let mut afc = cancellable(async {
        session.open_afc().await.map_err(fail("upload"))
    })
    .await?;
    cancellable(async {
        if afc.get_file_info(STAGING_DIRECTORY).await.is_err() {
            afc.mk_dir(STAGING_DIRECTORY).await.map_err(fail("upload"))?;
        }
        Ok(())
    })
    .await?;

    let mut buffer = vec![0u8; UPLOAD_CHUNK];
    let mut sent = 0u64;
    progress.report(PHASE_UPLOAD, 0, total);
    let (outcome, closed) = {
        let mut descriptor = cancellable(async {
            afc.open(STAGED_PACKAGE, AfcFopenMode::WrOnly)
                .await
                .map_err(fail("upload"))
        })
        .await?;
        // Streamed in chunks: reading a whole package into memory gets a phone
        // app killed for packages of a few hundred megabytes.
        let outcome: Result<(), Failure> = loop {
            if CANCELLED.load(Ordering::SeqCst) {
                break Err(failure("cancelled", "cancelled"));
            }
            let read = match file.read(&mut buffer).await {
                Ok(0) => break Ok(()),
                Ok(read) => read,
                Err(error) => break Err(fail("package")(error)),
            };
            if let Err(err) = cancellable(async {
                descriptor
                    .write_entire(&buffer[..read])
                    .await
                    .map_err(fail("upload"))
            })
            .await
            {
                break Err(err);
            }
            sent += read as u64;
            progress.report(PHASE_UPLOAD, sent, total);
        };
        // Close even after a failed write, or the device-side descriptor leaks.
        (outcome, descriptor.close().await.map_err(fail("upload")))
    };
    let complete = outcome.is_ok() && closed.is_ok() && sent == total;
    if !complete {
        let _ = afc.remove(STAGED_PACKAGE).await;
    }
    outcome?;
    closed?;
    if sent != total {
        return Err(failure("package", "package changed while uploading"));
    }
    Ok(())
}

async fn remove_staged(session: &mut Session) {
    if let Ok(mut afc) = session.open_afc().await {
        let _ = afc.remove(STAGED_PACKAGE).await;
    }
}

async fn checked_lookup(session: &mut Session, bundle_id: &str) -> Result<Json, Failure> {
    tokio::time::timeout(LOOKUP_TIMEOUT, lookup(session, bundle_id))
        .await
        .map_err(|_| failure("lookup", "timed out"))?
        .map_err(fail("lookup"))
}

async fn checked_list(session: &mut Session) -> Result<Json, Failure> {
    tokio::time::timeout(LOOKUP_TIMEOUT, list(session))
        .await
        .map_err(|_| failure("list", "timed out"))?
        .map_err(fail("list"))
}

fn is_code_46_coordinator_conflict(detail: &str) -> bool {
    let lowered = detail.to_ascii_lowercase();
    lowered.contains("coordinated app install already exists")
        || (lowered.contains("ixerrordomain") && lowered.contains("code=46"))
}

async fn install(request: &Request, progress: Progress) -> Result<Json, Failure> {
    let package = request.ipa.as_deref().ok_or_else(|| failure("request", "missing ipa"))?;
    progress.report(PHASE_CONNECT, 0, 1);
    let mut session = cancellable(Box::pin(connect(request))).await?;
    let before = cancellable(Box::pin(checked_lookup(&mut session, &request.bundle_id))).await?;
    progress.report(PHASE_CONNECT, 1, 1);

    Box::pin(upload(&mut session, package, progress)).await?;
    if CANCELLED.load(Ordering::SeqCst) {
        remove_staged(&mut session).await;
        return Err(failure("cancelled", "cancelled"));
    }

    // Upgrade replaces an installed copy in place and keeps its data; the
    // system reads the purchase record and licence from the package itself.
    // Offloaded/demoted or placeholder bundles must use Install directly.
    let installed = before["installed"] == json!(true);
    let placeholder = before["placeholder"] == json!(true);
    let demoted = before["demoted"] == json!(true);
    let upgrade = installed && !placeholder && !demoted;
    let mut options = plist::Dictionary::new();
    options.insert("CFBundleIdentifier".into(), request.bundle_id.clone().into());
    if let Some(encoded) = request.metadata.as_deref() {
        use base64::Engine;
        let record = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(fail("request"))?;
        options.insert("iTunesMetadata".into(), plist::Value::Data(record));
    }
    let options = Some(plist::Value::Dictionary(options));
    let mut client = match cancellable(async {
        session.open_installation_proxy().await.map_err(fail("install"))
    })
    .await
    {
        Ok(client) => client,
        Err(err) => {
            remove_staged(&mut session).await;
            return Err(err);
        }
    };
    if CANCELLED.load(Ordering::SeqCst) {
        remove_staged(&mut session).await;
        return Err(failure("cancelled", "cancelled"));
    }
    progress.report(PHASE_INSTALL, 0, 100);
    let report = |(percent, progress): (u64, Progress)| async move {
        progress.report(PHASE_INSTALL, percent.min(100), 100);
    };
    let result = if upgrade {
        client
            .upgrade_with_callback(STAGED_PACKAGE, options.clone(), report, progress)
            .await
    } else {
        client
            .install_with_callback(STAGED_PACKAGE, options.clone(), report, progress)
            .await
    };
    let mut fallback: Option<&'static str> = None;
    if let Err(error) = result {
        let primary_detail = error.to_string();
        let before_tag = format!("before: installed={installed} placeholder={placeholder} demoted={demoted}");
        if is_code_46_coordinator_conflict(&primary_detail) && !CANCELLED.load(Ordering::SeqCst) {
            if upgrade {
                // Keep STAGED_PACKAGE uploaded on AFC and retry once with Command="Install",
                // which replaces an existing app in place while requesting a different
                // InstallCoordination intent than Command="Upgrade".
                // Never auto-uninstall here: iOS can also report IsPlaceholder=true during
                // an in-progress App Store update of an installed app with user data.
                progress.report(PHASE_INSTALL, 0, 100);
                let retry_result = match cancellable(async {
                    session.open_installation_proxy().await.map_err(fail("install"))
                })
                .await
                {
                    Ok(mut retry_client) => retry_client
                        .install_with_callback(STAGED_PACKAGE, options, report, progress)
                        .await
                        .map_err(|err| err.to_string()),
                    Err(err) => Err(err.message),
                };
                match retry_result {
                    Ok(()) => {
                        fallback = Some("install_after_code46");
                    }
                    Err(fallback_detail) => {
                        remove_staged(&mut session).await;
                        let combined = format!(
                            "{primary_detail} [{before_tag}; install-fallback: {fallback_detail}]"
                        );
                        return Err(failure("install", combined));
                    }
                }
            } else {
                remove_staged(&mut session).await;
                let combined = format!("{primary_detail} [{before_tag}]");
                return Err(failure("install", combined));
            }
        } else {
            remove_staged(&mut session).await;
            return Err(fail("install")(error));
        }
    }

    let after = checked_lookup(&mut session, &request.bundle_id).await.ok();
    let mut reply = json!({ "ok": true, "upgraded": upgrade, "before": before, "after": after });
    if let Some(tag) = fallback {
        reply["fallback"] = json!(tag);
    }
    Ok(reply)
}

fn run<R, F, Fut>(request: *const c_char, work: F) -> *mut c_char
where
    R: serde::de::DeserializeOwned + Send + 'static,
    F: FnOnce(R) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = Result<Json, Failure>> + Send + 'static,
{
    let reply = (|| {
        if request.is_null() {
            return Err(failure("request", "null request"));
        }
        let text = unsafe { CStr::from_ptr(request) }.to_str().map_err(fail("request"))?;
        let request: R = serde_json::from_str(text).map_err(fail("request"))?;
        let execute = move || -> Result<Json, Failure> {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_stack_size(4 * 1024 * 1024)
                .enable_all()
                .build()
                .map_err(fail("runtime"))?;
            let reply = runtime.block_on(Box::pin(work(request)));
            // Tunnel tasks hold sockets; do not wait on them indefinitely.
            runtime.shutdown_timeout(Duration::from_secs(2));
            reply
        };
        // iOS cooperative threads carry ~512 KB stacks, which overflow inside
        // TLS-PSK / userspace TCP tunnel futures. Always execute on a 4 MB thread.
        let handle = std::thread::Builder::new()
            .name("ipadn-native".into())
            .stack_size(4 * 1024 * 1024)
            .spawn(execute)
            .map_err(fail("runtime"))?;
        handle.join().map_err(|_| failure("runtime", "native thread panicked"))?
    })();
    let reply = reply.unwrap_or_else(|failure| {
        json!({ "ok": false, "stage": failure.stage, "message": failure.message })
    });
    CString::new(reply.to_string())
        .unwrap_or_else(|_| {
            CString::new(r#"{"ok":false,"stage":"reply","message":"invalid reply"}"#).unwrap()
        })
        .into_raw()
}

/// Installs or upgrades `ipa`. Blocks until the system finishes.
///
/// # Safety
/// `request` must be a valid NUL-terminated string. `context` must stay valid
/// for the whole call; `progress` may be invoked from another thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeInstall(
    request: *const c_char,
    progress: Option<ProgressCallback>,
    context: *mut c_void,
) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    let progress = Progress { callback: progress, context };
    run(request, move |request: Request| async move { install(&request, progress).await })
}

/// Connects and reports what the system has installed for `bundle_id`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeLookup(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut session = cancellable(connect(&request)).await?;
        let app = cancellable(checked_lookup(&mut session, &request.bundle_id)).await?;
        Ok(json!({ "ok": true, "app": app }))
    })
}

/// Connects and reports every app the user installed.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeList(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut session = cancellable(connect(&request)).await?;
        let apps = cancellable(checked_list(&mut session)).await?;
        Ok(json!({ "ok": true, "apps": apps }))
    })
}

/// Connects to SpringBoardServices over RSD and saves PNG icons for requested bundle IDs
/// into `output_dir` as `<sanitized_bundle_id>.png`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeIcons(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let bundle_ids = request.bundle_ids.clone().unwrap_or_default();
        let output_dir = request.output_dir.clone().unwrap_or_default();
        if bundle_ids.is_empty() || output_dir.is_empty() {
            return Ok(json!({ "ok": true, "saved": [] }));
        }
        std::fs::create_dir_all(&output_dir).map_err(fail("icons"))?;
        let mut session = cancellable(connect(&request)).await?;
        let mut sb = cancellable(async {
            tokio::time::timeout(LOOKUP_TIMEOUT, session.open_springboard_services())
                .await
                .map_err(|_| failure("icons", "SpringBoardServices timed out"))?
                .map_err(fail("icons"))
        })
        .await?;
        let mut saved: Vec<String> = Vec::new();
        for bid in bundle_ids.into_iter().take(60) {
            if CANCELLED.load(Ordering::SeqCst) {
                break;
            }
            let trimmed = bid.trim();
            if trimmed.is_empty() {
                continue;
            }
            let safe: String = trimmed
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-' { c } else { '_' })
                .collect();
            let path = std::path::Path::new(&output_dir).join(format!("{safe}.png"));
            if let Ok(Ok(png)) = tokio::time::timeout(
                Duration::from_secs(5),
                sb.get_icon_pngdata(trimmed.to_string()),
            )
            .await
            {
                if png.len() >= 64 && png.len() <= 2 * 1024 * 1024 && std::fs::write(&path, &png).is_ok() {
                    saved.push(trimmed.to_string());
                }
            }
        }
        Ok(json!({ "ok": true, "saved": saved }))
    })
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn parse_provisioning_profile(raw: &[u8]) -> Option<Json> {
    let start = find_bytes(raw, b"<?xml").or_else(|| find_bytes(raw, b"<plist"))?;
    let end_tag = b"</plist>";
    let end_rel = find_bytes(&raw[start..], end_tag)?;
    let slice = &raw[start..start + end_rel + end_tag.len()];
    let dict: plist::Dictionary = plist::from_bytes(slice).ok()?;

    let text = |key: &str| dict.get(key).and_then(|v| v.as_string()).map(str::to_string);
    let date_secs = |key: &str| -> Option<f64> {
        let d = dict.get(key)?.as_date()?;
        let st: std::time::SystemTime = d.into();
        st.duration_since(std::time::UNIX_EPOCH).ok().map(|dur| dur.as_secs_f64())
    };
    let team_id = dict
        .get("TeamIdentifier")
        .and_then(|v| v.as_array())
        .and_then(|arr| arr.first())
        .and_then(|v| v.as_string())
        .map(str::to_string);
    let entitlements = dict.get("Entitlements").and_then(|v| v.as_dictionary());
    let app_identifier = entitlements
        .and_then(|e| e.get("application-identifier"))
        .and_then(|v| v.as_string())
        .map(str::to_string);
    let app_groups: Vec<String> = entitlements
        .and_then(|e| e.get("com.apple.security.application-groups"))
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_string().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    let entitlement_count = entitlements.map(|e| e.len()).unwrap_or(0);
    let provisions_all_devices = dict
        .get("ProvisionsAllDevices")
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let is_xcode_managed = dict
        .get("IsXcodeManaged")
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let uuid = text("UUID")?;

    Some(json!({
        "uuid": uuid,
        "name": text("Name").unwrap_or_default(),
        "team_name": text("TeamName").unwrap_or_default(),
        "team_id": team_id.unwrap_or_default(),
        "app_id_name": text("AppIDName").unwrap_or_default(),
        "application_identifier": app_identifier.unwrap_or_default(),
        "creation_date": date_secs("CreationDate"),
        "expiration_date": date_secs("ExpirationDate"),
        "provisions_all_devices": provisions_all_devices,
        "is_xcode_managed": is_xcode_managed,
        "app_groups": app_groups,
        "entitlement_count": entitlement_count,
    }))
}

/// Uninstalls one or more apps by bundle ID inside a single device session.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeUninstall(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut targets: Vec<String> = request
            .bundle_ids
            .clone()
            .unwrap_or_default()
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && s != "*")
            .collect();
        if targets.is_empty() {
            let single = request.bundle_id.trim();
            if !single.is_empty() && single != "*" {
                targets.push(single.to_string());
            }
        }
        if targets.is_empty() {
            return Err(failure("request", "missing bundle_id"));
        }
        let mut session = cancellable(connect(&request)).await?;
        let mut removed: Vec<String> = Vec::new();
        let mut failed: Vec<Json> = Vec::new();
        for bid in targets {
            if CANCELLED.load(Ordering::SeqCst) {
                return Err(failure("cancelled", "cancelled"));
            }
            let mut client = match cancellable(async {
                session.open_installation_proxy().await.map_err(fail("uninstall"))
            })
            .await
            {
                Ok(c) => c,
                Err(err) => {
                    failed.push(json!({ "bundle_id": bid, "message": err.message }));
                    continue;
                }
            };
            match tokio::time::timeout(UNINSTALL_TIMEOUT, client.uninstall(bid.clone(), None)).await
            {
                Ok(Ok(())) => removed.push(bid),
                Ok(Err(err)) => failed.push(json!({ "bundle_id": bid, "message": format!("{err:?}") })),
                Err(_) => failed.push(json!({ "bundle_id": bid, "message": "timed out" })),
            }
        }
        Ok(json!({ "ok": true, "removed": removed, "failed": failed }))
    })
}

/// Lists all provisioning profiles installed on this device via `misagent`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeProfiles(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut session = cancellable(connect(&request)).await?;
        let mut misagent = cancellable(async {
            tokio::time::timeout(LOOKUP_TIMEOUT, session.open_misagent())
                .await
                .map_err(|_| failure("profiles", "misagent timed out"))?
                .map_err(fail("profiles"))
        })
        .await?;
        let raw_profiles = cancellable(async {
            tokio::time::timeout(LOOKUP_TIMEOUT, misagent.copy_all())
                .await
                .map_err(|_| failure("profiles", "CopyAll timed out"))?
                .map_err(fail("profiles"))
        })
        .await?;
        let profiles: Vec<Json> = raw_profiles
            .iter()
            .filter_map(|raw| parse_provisioning_profile(raw))
            .collect();
        Ok(json!({ "ok": true, "profiles": profiles }))
    })
}

/// Removes a provisioning profile by UUID via `misagent`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeRemoveProfile(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let uuid = request
            .profile_id
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_string();
        if uuid.is_empty() {
            return Err(failure("request", "missing profile_id"));
        }
        let mut session = cancellable(connect(&request)).await?;
        let mut misagent = cancellable(async {
            tokio::time::timeout(LOOKUP_TIMEOUT, session.open_misagent())
                .await
                .map_err(|_| failure("profiles", "misagent timed out"))?
                .map_err(fail("profiles"))
        })
        .await?;
        tokio::time::timeout(LOOKUP_TIMEOUT, misagent.remove(&uuid))
            .await
            .map_err(|_| failure("profiles", "remove timed out"))?
            .map_err(fail("profiles"))?;
        Ok(json!({ "ok": true }))
    })
}

/// Lets the device pair with this app as if it were a computer (iOS 27 and
/// later). Blocks until pairing completes, fails, times out or is cancelled.
///
/// `events` receives, in order: ready (JSON with the port, the service
/// identifier and the TXT records to advertise), connected, and the PIN the
/// user types on the device. The reply carries the pairing file as base64.
///
/// # Safety
/// `request` must be a valid NUL-terminated string. `context` must stay valid
/// for the whole call; `events` may be invoked from another thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativePair(
    request: *const c_char,
    events: Option<pairing::EventCallback>,
    context: *mut c_void,
) -> *mut c_char {
    let events = pairing::Events { callback: events, context };
    run(request, move |request: pairing::PairRequest| async move { pairing::pair(request, events).await })
}

/// Stops a pairing that is waiting for the device.
#[unsafe(no_mangle)]
pub extern "C" fn iPadnNativePairCancel() {
    pairing::cancel();
}

/// Stops an upload in progress. A started system install cannot be stopped.
#[unsafe(no_mangle)]
pub extern "C" fn iPadnNativeCancel() {
    CANCELLED.store(true, Ordering::SeqCst);
    CANCEL_NOTIFY.notify_waiters();
}

/// Frees a reply returned by this library.
///
/// # Safety
/// `reply` must come from this library and not have been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeFree(reply: *mut c_char) {
    if !reply.is_null() {
        drop(unsafe { CString::from_raw(reply) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_code_46_coordinator_conflicts() {
        assert!(is_code_46_coordinator_conflict(
            r#"UnknownErrorType("APIInternalError (Error Domain=IXErrorDomain Code=46 \"A coordinated app install already exists for [com.deepseek.[REDACTED][system-defined]] with scope IXCoordinatorScopeGlobal\")")"#
        ));
        assert!(is_code_46_coordinator_conflict("IXErrorDomain Code=46"));
        assert!(!is_code_46_coordinator_conflict("ApplicationVerificationFailed"));
        assert!(!is_code_46_coordinator_conflict("IXErrorDomain Code=2"));
    }
}
