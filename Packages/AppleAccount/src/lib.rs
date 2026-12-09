//! Free Apple ID signing for Ferry.
//!
//! Signs in with an Apple ID (no paid developer account needed), then does what Xcode's
//! automatic signing does: gets a development certificate, registers the device, creates an
//! App ID for every bundle and downloads their provisioning profiles. The result is the same
//! pair Ferry already signs with: a `.p12` plus `.mobileprovision` files.
//!
//! The Apple protocol work is done by [`isideload`] (MIT). Used by the `ferry-appleid` command
//! (Ferry's install page workflow) and by the app through the C bridge in `Packages/ATVBridge`.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, Once};

use isideload::anisette::remote_v3::RemoteV3AnisetteProvider;
use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::app_ids::AppIdsApi;
use isideload::dev::certificates::DevelopmentCertificate;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::devices::DevicesApi;
use isideload::dev::teams::{DeveloperTeam, TeamsApi};
use isideload::sideload::builder::MaxCertsBehavior;
use isideload::sideload::cert_identity::CertificateIdentity;
use isideload::util::callbacks::MaxCertsCallbackFuture;
use isideload::util::storage::SideloadingStorage;
use serde::{Deserialize, Serialize};

/// Certificates Ferry creates are named this, so it only ever replaces its own.
pub const MACHINE_NAME: &str = "Ferry";

/// The anisette server used when none is given. Anisette is the device information Apple
/// requires with every sign-in; iOS doesn't let apps produce it. Users can run their own.
pub const DEFAULT_ANISETTE_URL: &str = "https://ani.iloader.app";

#[derive(Debug, Clone, Deserialize)]
pub struct BundleRequest {
    /// The bundle ID to register (for example `com.you.app` or `com.you.app.widget`).
    pub identifier: String,
    /// Shown in Apple's developer portal.
    pub name: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ProvisionRequest {
    pub email: String,
    pub password: String,
    /// Anisette v3 server. Default: [`DEFAULT_ANISETTE_URL`].
    pub anisette_url: Option<String>,
    /// Where anisette state and the certificate's private key are kept between runs. Keeping
    /// them means fewer 2FA prompts and re-using the same certificate.
    pub storage_dir: PathBuf,
    /// Devices to register (UDID → name). Empty: register nothing.
    #[serde(default)]
    pub devices: Vec<(String, String)>,
    pub bundles: Vec<BundleRequest>,
    /// Password for the returned `.p12`.
    pub p12_password: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProvisionedProfile {
    pub bundle_identifier: String,
    /// The `.mobileprovision` file, base64.
    pub profile: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProvisionResult {
    pub team_id: String,
    pub team_name: Option<String>,
    /// Whether this is a free (personal) team: 7-day profiles, 3 apps, 10 App IDs a week.
    pub free: bool,
    /// The certificate and private key, PKCS#12, base64.
    pub p12: String,
    pub profiles: Vec<ProvisionedProfile>,
}

/// What to do when Apple asks for a two-factor code. Return the code, or `None` to give up.
/// Called again with `last_error` set if a code was wrong.
pub trait CodeProvider: Fn(CodeRequest) -> Option<String> + Send + Sync + 'static {}
impl<T: Fn(CodeRequest) -> Option<String> + Send + Sync + 'static> CodeProvider for T {}

#[derive(Debug, Clone, Serialize)]
pub struct CodeRequest {
    /// The previous code was rejected.
    pub last_error: Option<String>,
    /// The code went by text message to this number (last digits) rather than to devices.
    pub sms_number: Option<String>,
}

/// Signs in and provisions every requested bundle. Blocks until done.
pub fn provision(
    request: ProvisionRequest,
    code: impl CodeProvider,
) -> Result<ProvisionResult, String> {
    install_crypto();
    let _ = isideload::init();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("Couldn't start. {}", summarize(&e.to_string())))?;
    runtime.block_on(provision_async(request, Arc::new(code)))
}

async fn provision_async(
    request: ProvisionRequest,
    code: Arc<dyn CodeProvider>,
) -> Result<ProvisionResult, String> {
    std::fs::create_dir_all(&request.storage_dir).map_err(|e| {
        format!(
            "Couldn't create the storage folder. {}",
            summarize(&e.to_string())
        )
    })?;
    let storage = FileStorage::open(request.storage_dir.join("state.json"));

    // Sign in.
    let anisette_url = request
        .anisette_url
        .clone()
        .unwrap_or_else(|| DEFAULT_ANISETTE_URL.to_string());
    let anisette =
        RemoteV3AnisetteProvider::new(&anisette_url, Box::new(storage.clone()), "0".to_string())
            .map_err(|e| {
                format!(
                    "Couldn't use the anisette server {anisette_url}. {}",
                    summarize(&e.to_string())
                )
            })?;
    let mut account = AppleAccount::builder(&request.email)
        .anisette_provider(anisette)
        .build()
        .await
        .map_err(|e| format!("Couldn't reach Apple. {}", summarize(&e.to_string())))?;

    let ask = code.clone();
    account
        .login(&request.password, move |params: TwoFactorCallbackParams| {
            let ask = ask.clone();
            async move {
                let sms_number = if params.sms {
                    params
                        .numbers
                        .iter()
                        .find(|n| Some(n.id) == params.selected_number_id)
                        .or(params.numbers.first())
                        .map(|n| n.last_two_digits.clone())
                } else {
                    None
                };
                let request = CodeRequest {
                    last_error: params.last_error.clone(),
                    sms_number,
                };
                // The code provider may block (waiting for a person), so keep it off the runtime.
                let answer = tokio::task::spawn_blocking(move || ask(request))
                    .await
                    .ok()
                    .flatten();
                Ok(match answer {
                    Some(code) if !code.trim().is_empty() => {
                        TwoFactorCallbackResponse::SubmitCode(code.trim().to_string())
                    }
                    _ => TwoFactorCallbackResponse::Abort,
                })
            }
        })
        .await
        .map_err(|e| sign_in_error(&e.to_string()))?;

    let mut session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| {
            format!(
                "Signed in, but couldn't open the developer service. {}",
                summarize(&e.to_string())
            )
        })?;

    // Team: free accounts have exactly one personal team.
    let teams = session
        .list_teams()
        .await
        .map_err(|e| format!("Couldn't list your teams. {}", summarize(&e.to_string())))?;
    let team = pick_team(&teams).ok_or("This Apple ID has no developer team. Open developer.apple.com once and accept the agreement.")?;
    let free = team
        .r#type
        .as_deref()
        .map(|t| t.eq_ignore_ascii_case("Individual") || t.contains("Free"))
        .unwrap_or(true);

    // Devices.
    for (udid, name) in &request.devices {
        session
            .ensure_device_registered(&team, name, udid, None)
            .await
            .map_err(|e| format!("Couldn't register {name}. {}", summarize(&e.to_string())))?;
    }

    // Certificate: re-use Ferry's if the private key is still here, otherwise make a new one,
    // replacing only certificates Ferry made before.
    let identity = CertificateIdentity::retrieve(
        MACHINE_NAME,
        &request.email,
        &mut session,
        &team,
        &storage,
        &MaxCertsBehavior::Prompt(revoke_only_ferry),
    )
    .await
    .map_err(|e| certificate_error(&e.to_string()))?;
    let p12 = identity.as_p12(&request.p12_password).await.map_err(|e| {
        format!(
            "Couldn't export the certificate. {}",
            summarize(&e.to_string())
        )
    })?;

    // App IDs and profiles.
    let existing = session
        .list_app_ids(&team, None)
        .await
        .map_err(|e| format!("Couldn't list your App IDs. {}", summarize(&e.to_string())))?;
    let mut profiles = Vec::new();
    for bundle in &request.bundles {
        let identifier = bundle.identifier.replace("{team}", &team.team_id);
        let app_id = match existing.app_ids.iter().find(|a| a.identifier == identifier) {
            Some(app_id) => app_id.clone(),
            None => session
                .add_app_id(&team, &bundle.name, &identifier, None)
                .await
                .map_err(|e| app_id_error(&identifier, &e.to_string()))?,
        };
        let profile = session
            .download_team_provisioning_profile(&team, &app_id, None)
            .await
            .map_err(|e| {
                format!(
                    "Couldn't get a profile for {}. {}",
                    identifier,
                    summarize(&e.to_string())
                )
            })?;
        profiles.push(ProvisionedProfile {
            bundle_identifier: identifier.clone(),
            profile: base64(profile.encoded_profile.as_ref()),
        });
    }

    Ok(ProvisionResult {
        team_id: team.team_id.clone(),
        team_name: team.name.clone(),
        free,
        p12: base64(&p12),
        profiles,
    })
}

fn pick_team(teams: &[DeveloperTeam]) -> Option<DeveloperTeam> {
    teams
        .iter()
        .find(|t| {
            t.status
                .as_deref()
                .map(|s| s.eq_ignore_ascii_case("active"))
                .unwrap_or(true)
        })
        .or(teams.first())
        .cloned()
}

/// When the account has no room for another certificate, revoke ones Ferry made (never a
/// certificate from Xcode, AltStore, SideStore or another tool).
fn revoke_only_ferry(certificates: Vec<DevelopmentCertificate>) -> MaxCertsCallbackFuture {
    Box::pin(async move {
        let ours: Vec<String> = certificates
            .iter()
            .filter(|c| c.machine_name.as_deref() == Some(MACHINE_NAME))
            .filter_map(|c| c.serial_number.clone())
            .collect();
        if ours.is_empty() {
            return Err(rootcause::report!(
                "Your Apple ID already has the most development certificates it can have, all made by other apps. \
                 Revoke one at developer.apple.com (Certificates), or in the app that made it, then try again."
            )
            .into_dynamic());
        }
        Ok(Some(ours))
    })
}

/// isideload's reports list every layer with source locations. Keep the messages only, and
/// only the last two layers, which say what actually went wrong.
fn summarize(detail: &str) -> String {
    let messages: Vec<&str> = detail
        .lines()
        .filter_map(|line| line.trim_start().strip_prefix("● "))
        .map(str::trim)
        .filter(|m| !m.is_empty())
        .collect();
    if messages.is_empty() {
        return detail.trim().to_string();
    }
    let start = messages.len().saturating_sub(2);
    messages[start..].join(": ")
}

fn sign_in_error(detail: &str) -> String {
    let lower = detail.to_lowercase();
    if lower.contains("-20101") || lower.contains("incorrect") || lower.contains("password") {
        "The Apple ID or password is wrong.".into()
    } else if lower.contains("abort") || lower.contains("cancel") {
        "Sign-in was cancelled: no two-factor code was entered.".into()
    } else if lower.contains("locked") || lower.contains("-20209") {
        "This Apple ID is locked. Unlock it at iforgot.apple.com, then try again.".into()
    } else {
        format!("Couldn't sign in to Apple. {}", summarize(detail))
    }
}

fn certificate_error(detail: &str) -> String {
    format!(
        "Couldn't get a development certificate. {}",
        summarize(detail)
    )
}

fn app_id_error(identifier: &str, detail: &str) -> String {
    let lower = detail.to_lowercase();
    if lower.contains("maximum") || lower.contains("9401") {
        "This Apple ID has made its 10 App IDs for this week. Free accounts get 10 every 7 days, and each app \
         extension needs one. Try again later, or remove extensions you don't need."
            .into()
    } else if lower.contains("not available") || lower.contains("9400") {
        format!("The bundle ID {identifier} is taken by another account. Choose a different one.")
    } else {
        format!("Couldn't register {identifier}. {}", summarize(detail))
    }
}

fn install_crypto() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        // isideload's HTTP client needs a process-wide TLS provider. ring builds for iOS without
        // extra tooling; its only "deprecation" is the lack of post-quantum key exchange.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

fn base64(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16
            | (*chunk.get(1).unwrap_or(&0) as u32) << 8
            | *chunk.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(TABLE[(n >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Keeps isideload's state (anisette provisioning, the certificate's private key) in one JSON
/// file, so a later run is the same "device" to Apple and can re-use the certificate.
#[derive(Clone)]
struct FileStorage {
    path: PathBuf,
    values: Arc<Mutex<HashMap<String, String>>>,
}

impl FileStorage {
    fn open(path: PathBuf) -> Self {
        let values = std::fs::read(&path)
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok())
            .unwrap_or_default();
        FileStorage {
            path,
            values: Arc::new(Mutex::new(values)),
        }
    }
}

impl SideloadingStorage for FileStorage {
    fn store(&self, key: &str, value: &str) -> Result<(), rootcause::Report> {
        let mut values = self.values.lock().unwrap_or_else(|e| e.into_inner());
        if value.is_empty() {
            values.remove(key);
        } else {
            values.insert(key.to_string(), value.to_string());
        }
        let data = serde_json::to_vec(&*values).unwrap_or_default();
        let _ = std::fs::write(&self.path, data);
        Ok(())
    }

    fn retrieve(&self, key: &str) -> Result<Option<String>, rootcause::Report> {
        Ok(self
            .values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(key)
            .cloned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_matches_standard() {
        assert_eq!(base64(b""), "");
        assert_eq!(base64(b"f"), "Zg==");
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(base64(b"foo"), "Zm9v");
        assert_eq!(base64(b"foobar"), "Zm9vYmFy");
    }

    #[test]
    fn storage_persists_and_deletes() {
        let dir = std::env::temp_dir().join(format!("appleaccount-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.json");
        let storage = FileStorage::open(path.clone());
        storage.store("a", "1").unwrap();
        storage.store_data("key", &[1, 2, 3]).unwrap();
        let reopened = FileStorage::open(path.clone());
        assert_eq!(reopened.retrieve("a").unwrap().as_deref(), Some("1"));
        assert_eq!(reopened.retrieve_data("key").unwrap(), Some(vec![1, 2, 3]));
        reopened.delete("a").unwrap();
        assert_eq!(FileStorage::open(path).retrieve("a").unwrap(), None);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn summarizes_reports() {
        let report = " ● Failed to log in\n ├ src/a.rs:1\n │\n ● Failed to provision\n ├ src/b.rs:2\n ● Timed out. Try a different anisette server.\n ╰ src/c.rs:3\n";
        assert_eq!(
            summarize(report),
            "Failed to provision: Timed out. Try a different anisette server."
        );
        assert_eq!(summarize("plain"), "plain");
    }

    #[test]
    fn friendly_errors() {
        assert!(sign_in_error("-20101 Your Apple ID or password was incorrect").contains("wrong"));
        assert!(app_id_error("com.a.b", "error 9401: maximum App ID limit").contains("10 App IDs"));
        assert!(
            app_id_error("com.a.b", "9400 An App ID with Identifier is not available")
                .contains("taken")
        );
    }
}
