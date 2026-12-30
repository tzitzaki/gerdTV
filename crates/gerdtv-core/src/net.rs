//! The one place that builds HTTP clients and turns their errors into text.
//!
//! TLS: reqwest runs rustls with the ring provider (installed here once per process). Desktop and iOS check
//! certificates with rustls-platform-verifier (the OS trust store). On Android that verifier needs a Kotlin
//! component plus a JNI init from the app, which gerdTV doesn't ship: without them every HTTPS request fails with
//! "error sending request" (guides, TMDB, tracking, updates …). So on Android the client trusts exactly the roots of
//! Android's own system store, read from its folder of PEM files (`tls_certs_only` makes reqwest use the plain
//! webpki verifier with them). Debugging "UnknownIssuer" on Android: the server's root isn't in that folder.
//!
//! Errors: reqwest's own text is only the top line ("error sending request"); the cause (DNS, refused, TLS) sits in
//! its `source()` chain, so `error_text` appends it. The URL is always dropped: it may carry the login.

use std::error::Error as _;

/// Android's system CA folders: the updatable APEX store (Android 14+) first, then the classic one.
#[cfg(target_os = "android")]
const ANDROID_CA_DIRS: [&str; 2] = [
    "/apex/com.android.conscrypt/cacerts",
    "/system/etc/security/cacerts",
];

/// A client builder with TLS set up for this platform. Every HTTP client in gerdTV starts here (a repo rule checks it).
pub fn client_builder() -> reqwest::ClientBuilder {
    static PROVIDER: std::sync::Once = std::sync::Once::new();
    PROVIDER.call_once(|| {
        // reqwest is built without a TLS provider. Err = another one is installed already: fine.
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
    #[allow(unused_mut)]
    let mut b = reqwest::Client::builder();
    #[cfg(target_os = "android")]
    {
        // Read once: about 150 files, a few ms, but clients are built per request in some modules.
        static ROOTS: std::sync::OnceLock<Vec<reqwest::Certificate>> = std::sync::OnceLock::new();
        let roots = ROOTS.get_or_init(|| roots_in(&ANDROID_CA_DIRS.map(std::path::Path::new)));
        b = b.tls_certs_only(roots.iter().cloned());
    }
    b
}

/// A client kept for the whole run in `cell`, so requests shortly after each other share a connection instead of each
/// paying for a new TCP and TLS handshake (a title's page asks TMDB several times). Clones share the connections.
/// Idle ones are dropped after a few seconds: one that died while the device slept would only answer with a timeout.
/// Not for a client whose settings differ per call (a provider's own User-Agent).
pub(crate) fn shared(
    cell: &std::sync::OnceLock<reqwest::Client>,
    settings: impl FnOnce(reqwest::ClientBuilder) -> reqwest::ClientBuilder,
) -> reqwest::Client {
    cell.get_or_init(|| {
        settings(client_builder().pool_idle_timeout(std::time::Duration::from_secs(10)))
            .build()
            .expect("HTTP client")
    })
    .clone()
}

/// The root certificates in the first of `dirs` that has any. Each Android CA file holds one PEM certificate, with a
/// text dump of it around; unreadable files and certificates rustls can't use as a root are skipped, because one
/// bad root would fail building every client.
#[cfg(any(target_os = "android", test))]
fn roots_in(dirs: &[&std::path::Path]) -> Vec<reqwest::Certificate> {
    use rustls::pki_types::{CertificateDer, pem::PemObject};
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        let mut roots = Vec::new();
        for entry in entries.flatten() {
            let Ok(bytes) = std::fs::read(entry.path()) else {
                continue;
            };
            for der in CertificateDer::pem_slice_iter(&bytes).flatten() {
                if rustls::RootCertStore::empty().add(der.clone()).is_ok()
                    && let Ok(cert) = reqwest::Certificate::from_der(&der)
                {
                    roots.push(cert);
                }
            }
        }
        if !roots.is_empty() {
            return roots;
        }
    }
    Vec::new()
}

/// A reqwest error as text for the user: its message plus every cause, never the URL.
/// E.g. "error sending request: client error (Connect): invalid peer certificate: UnknownIssuer".
pub fn error_text(e: reqwest::Error) -> String {
    let e = e.without_url();
    let mut text = e.to_string();
    let mut cause = e.source();
    while let Some(c) = cause {
        let part = c.to_string();
        // hyper repeats its inner error in its own text now and then; skip what's already said.
        if !text.contains(&part) {
            text = format!("{text}: {part}");
        }
        cause = c.source();
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A public root (ISRG Root X2), wrapped like Android's CA files: a comment header and a text dump after it.
    const ANDROID_CA_FILE: &str = concat!(
        "# Android system CA (public root, for the test)\n",
        "-----BEGIN CERTIFICATE-----
MIICGzCCAaGgAwIBAgIQQdKd0XLq7qeAwSxs6S+HUjAKBggqhkjOPQQDAzBPMQsw
CQYDVQQGEwJVUzEpMCcGA1UEChMgSW50ZXJuZXQgU2VjdXJpdHkgUmVzZWFyY2gg
R3JvdXAxFTATBgNVBAMTDElTUkcgUm9vdCBYMjAeFw0yMDA5MDQwMDAwMDBaFw00
MDA5MTcxNjAwMDBaME8xCzAJBgNVBAYTAlVTMSkwJwYDVQQKEyBJbnRlcm5ldCBT
ZWN1cml0eSBSZXNlYXJjaCBHcm91cDEVMBMGA1UEAxMMSVNSRyBSb290IFgyMHYw
EAYHKoZIzj0CAQYFK4EEACIDYgAEzZvVn4CDCuwJSvMWSj5cz3es3mcFDR0HttwW
+1qLFNvicWDEukWVEYmO6gbf9yoWHKS5xcUy4APgHoIYOIvXRdgKam7mAHf7AlF9
ItgKbppbd9/w+kHsOdx1ymgHDB/qo0IwQDAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0T
AQH/BAUwAwEB/zAdBgNVHQ4EFgQUfEKWrt5LSDv6kviejM9ti6lyN5UwCgYIKoZI
zj0EAwMDaAAwZQIwe3lORlCEwkSHRhtFcP9Ymd70/aTSVaYgLXTWNLxBo1BfASdW
tL4ndQavEi51mI38AjEAi/V3bNTIZargCyzuFJ0nN6T5U6VR5CmD1/iQMVtCnwr1
/q4AaOeMSQ+2b1tbFfLn
-----END CERTIFICATE-----\n",
        "Certificate:\n    Data:\n        Version: 3 (0x2)\n"
    );

    #[test]
    fn android_roots_load_from_the_first_folder_that_has_any() {
        let base = std::env::temp_dir().join(format!("gerdtv-net-{}", std::process::id()));
        let (empty, full) = (base.join("apex"), base.join("system"));
        std::fs::create_dir_all(&empty).unwrap();
        std::fs::create_dir_all(&full).unwrap();
        std::fs::write(full.join("0b9bc432.0"), ANDROID_CA_FILE).unwrap();
        std::fs::write(full.join("garbage.0"), "not a certificate").unwrap();

        let roots = roots_in(&[&base.join("missing"), &empty, &full]);
        assert_eq!(
            roots.len(),
            1,
            "the one valid root, the garbage file skipped"
        );
        // The roots must build a client: one bad root would fail every client on Android.
        client_builder().tls_certs_only(roots).build().unwrap();
        assert!(roots_in(&[&base.join("missing"), &empty]).is_empty());
        std::fs::remove_dir_all(&base).unwrap();
    }
}
