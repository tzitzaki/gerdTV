//! New, because nothing owns the web player's server: login links (or their typed 6-digit code) work once and for 10
//! minutes, 5 wrong codes in a row drop the open ones, sessions last 3 h and extend by 3 h while valid, the API needs
//! a session, nothing it sends carries the provider login, the stream redirect hands over the provider's own target,
//! and only paired apps' fresh requests are answered. Against the testkit's mock panel; requests go straight to
//! `handle` (the socket layer is the Playwright smoke's, `just test-web`).

mod common;

use common::host;
use gerdtv_core::pairing::{self, AppRequest};
use gerdtv_host::{Auth, Host, LINK_TTL, Request, SESSION_TTL, handle};
use gerdtv_testkit::mock_xc::{MockXc, PASS};
use std::collections::HashMap;

const FRONT: &str = "https://front.example.invalid";
const PLAYER: &str = "http://player.example.invalid";

fn req(method: &str, host: &str, path: &str, cookie: Option<&str>, body: &[u8]) -> Request {
    let (path, query) = path.split_once('?').unwrap_or((path, ""));
    let mut headers = HashMap::from([("host".to_string(), host.to_string())]);
    if let Some(c) = cookie {
        headers.insert("cookie".into(), format!("gs={c}"));
    }
    Request {
        method: method.into(),
        path: path.into(),
        query: query
            .split('&')
            .filter_map(|kv| kv.split_once('='))
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect(),
        headers,
        body: body.to_vec(),
        peer: Some("127.0.0.1".parse().unwrap()),
    }
}

/// The app's sealed request through the front door; the opened answer.
async fn app(h: &Host, key: &str, op: &str, ts: i64) -> (u16, serde_json::Value) {
    let r = AppRequest {
        ts,
        op: op.into(),
        id: String::new(),
    };
    let (env, nonce) = pairing::seal_app_request("phone", key, &r).unwrap();
    let res = handle(
        h,
        req(
            "POST",
            "front.example.invalid",
            "/app",
            None,
            &serde_json::to_vec(&env).unwrap(),
        ),
    )
    .await;
    if res.status != 200 {
        return (res.status, serde_json::Value::Null);
    }
    let body: serde_json::Value = serde_json::from_slice(&res.body).unwrap();
    // Opened the way the app does (pairing.rs app_request).
    let answer = pairing::open_app_answer(key, &nonce, body["sealed"].as_str().unwrap()).unwrap();
    (200, answer)
}

fn location(r: &gerdtv_host::Response) -> String {
    r.headers
        .iter()
        .find(|(k, _)| k == "location")
        .map(|(_, v)| v.clone())
        .unwrap_or_default()
}

#[tokio::test]
async fn a_link_logs_in_once_and_the_session_serves_the_catalogue_without_the_login() {
    let mock = MockXc::start(300, 3).await;
    let key = pairing::hex(&pairing::random::<32>());
    let h = host(&mock, &key, FRONT, PLAYER, "127.0.0.1:0").await;
    let now = pairing::unix_now();

    // The paired app gets a link; the front door turns it into a hand-over to the player.
    let (status, link) = app(&h, &key, "link", now).await;
    assert_eq!(status, 200);
    let url = link["url"].as_str().unwrap();
    assert!(url.starts_with(&format!("{FRONT}/l/")));
    let path = &url[FRONT.len()..];
    // Short enough to type: /l/ and 6 digits; typed on the front page as the app shows it ("123 456", which the
    // form sends as "123+456"), the space (or a dash) doesn't matter.
    let code = &path[3..];
    assert!(
        code.len() == 6 && code.bytes().all(|b| b.is_ascii_digit()),
        "{code}"
    );
    let typed = format!("{}+{}", &code[..3], &code[3..]);
    let opened = handle(
        &h,
        req(
            "GET",
            "front.example.invalid",
            &format!("/go?c={typed}"),
            None,
            b"",
        ),
    )
    .await;
    assert_eq!(opened.status, 302);
    let to = location(&opened);
    assert!(to.starts_with(&format!("{PLAYER}/h/")), "{to}");
    // Once only.
    assert_eq!(
        handle(&h, req("GET", "front.example.invalid", path, None, b""))
            .await
            .status,
        410
    );

    // Without the hand-over's cookie the API refuses; with it, it answers.
    assert_eq!(
        handle(
            &h,
            req("GET", "player.example.invalid", "/api/session", None, b"")
        )
        .await
        .status,
        401
    );
    let set = handle(
        &h,
        req(
            "GET",
            "player.example.invalid",
            &to[PLAYER.len()..],
            None,
            b"",
        ),
    )
    .await;
    let cookie = set
        .headers
        .iter()
        .find(|(k, _)| k == "set-cookie")
        .unwrap()
        .1
        .clone();
    assert!(cookie.contains("HttpOnly") && cookie.contains("SameSite=Lax"));
    let sid = cookie
        .trim_start_matches("gs=")
        .split(';')
        .next()
        .unwrap()
        .to_string();
    let get = |path: &str| req("GET", "player.example.invalid", path, Some(&sid), b"");
    let mut seen = String::new();
    for path in [
        "/api/session",
        "/api/categories?kind=live",
        "/api/categories?kind=movie",
        "/api/search?kind=live&q=a",
        "/api/listkeys",
    ] {
        let r = handle(&h, get(path)).await;
        assert_eq!(
            r.status,
            200,
            "{path}: {}",
            String::from_utf8_lossy(&r.body)
        );
        seen.push_str(&String::from_utf8_lossy(&r.body));
    }
    let cats: serde_json::Value =
        serde_json::from_slice(&handle(&h, get("/api/categories?kind=live")).await.body).unwrap();
    let cat = cats[0]["id"].as_str().unwrap();
    let items = handle(&h, get(&format!("/api/items?kind=live&category={cat}"))).await;
    seen.push_str(&String::from_utf8_lossy(&items.body));
    let items: serde_json::Value = serde_json::from_slice(&items.body).unwrap();
    assert!(
        !seen.contains(PASS),
        "no response carries the provider's password"
    );

    // The stream redirect hands over the panel's own target (its streaming node), not the login.
    let key0 = items[0]["key"].as_str().unwrap();
    let s = handle(&h, get(&format!("/s/{key0}"))).await;
    assert_eq!(s.status, 302);
    assert!(!location(&s).contains(PASS), "{}", location(&s));
    assert!(
        location(&s).starts_with("http://127.0.0.1"),
        "the mock's streaming node: {}",
        location(&s)
    );

    // A stream that won't play: the page asks whether the account's connections are all in use.
    let busy = |r: gerdtv_host::Response| -> serde_json::Value {
        serde_json::from_slice(&r.body).unwrap()
    };
    assert_eq!(busy(handle(&h, get("/api/busy")).await)["busy"], false);
    mock.set_active_connections(2); // the mock allows 2
    let b = busy(handle(&h, get("/api/busy")).await);
    assert_eq!(
        (b["busy"].clone(), b["active"].clone(), b["max"].clone()),
        (true.into(), 2.into(), 2.into())
    );
    mock.set_active_connections(0);

    // Favourites, My list and positions write into the host's profile; a list leads the groups once it has items,
    // My list only where it belongs (movies and series), and an unknown list is refused.
    let mark = |list: &str, key: &str| {
        req(
            "POST",
            "player.example.invalid",
            "/api/list",
            Some(&sid),
            format!(r#"{{"list":"{list}","key":"{key}","on":true}}"#).as_bytes(),
        )
    };
    assert_eq!(handle(&h, mark("favourites", key0)).await.status, 200);
    let mcats: serde_json::Value =
        serde_json::from_slice(&handle(&h, get("/api/categories?kind=movie")).await.body).unwrap();
    let mcat = mcats[0]["id"].as_str().unwrap();
    let movies: serde_json::Value = serde_json::from_slice(
        &handle(&h, get(&format!("/api/items?kind=movie&category={mcat}")))
            .await
            .body,
    )
    .unwrap();
    let movie0 = movies[0]["key"].as_str().unwrap();
    assert_eq!(handle(&h, mark("watchlist", movie0)).await.status, 200);
    assert_ne!(handle(&h, mark("nonsense", movie0)).await.status, 200);
    let keys: serde_json::Value =
        serde_json::from_slice(&handle(&h, get("/api/listkeys")).await.body).unwrap();
    assert_eq!(keys["favourites"], serde_json::json!([key0]));
    assert_eq!(keys["watchlist"], serde_json::json!([movie0]));
    let live_cats: serde_json::Value =
        serde_json::from_slice(&handle(&h, get("/api/categories?kind=live")).await.body).unwrap();
    assert_eq!(live_cats[0]["list"], "favourites");
    assert!(!live_cats.to_string().contains("watchlist"));
    let movie_cats: serde_json::Value =
        serde_json::from_slice(&handle(&h, get("/api/categories?kind=movie")).await.body).unwrap();
    assert_eq!(movie_cats[0]["list"], "watchlist");
    let listed: serde_json::Value = serde_json::from_slice(
        &handle(&h, get("/api/items?kind=movie&list=watchlist"))
            .await
            .body,
    )
    .unwrap();
    assert_eq!(listed[0]["key"], movie0);

    // The app lists the session and ends it; the API refuses it then.
    let (_, list) = app(&h, &key, "sessions", now).await;
    assert_eq!(list["sessions"].as_array().unwrap().len(), 1);
    let r = AppRequest {
        ts: now,
        op: "end".into(),
        id: sid.clone(),
    };
    let (env, _) = pairing::seal_app_request("phone", &key, &r).unwrap();
    handle(
        &h,
        req(
            "POST",
            "front.example.invalid",
            "/app",
            None,
            &serde_json::to_vec(&env).unwrap(),
        ),
    )
    .await;
    assert_eq!(handle(&h, get("/api/session")).await.status, 401);

    // Another host name is nobody's.
    assert_eq!(
        handle(&h, req("GET", "other.example.invalid", "/", None, b""))
            .await
            .status,
        404
    );
}

#[tokio::test]
async fn only_fresh_requests_from_paired_apps_are_answered() {
    let mock = MockXc::start(10, 1).await;
    let key = pairing::hex(&pairing::random::<32>());
    let h = host(&mock, &key, FRONT, PLAYER, "127.0.0.1:0").await;
    let now = pairing::unix_now();
    // A stranger's key, a stale request, garbage: refused.
    assert_eq!(
        app(&h, &pairing::hex(&pairing::random::<32>()), "link", now)
            .await
            .0,
        400
    );
    assert_eq!(app(&h, &key, "link", now - 3600).await.0, 400);
    assert_eq!(
        handle(
            &h,
            req("POST", "front.example.invalid", "/app", None, b"{}")
        )
        .await
        .status,
        400
    );
    // The same sealed request twice: only once.
    let r = AppRequest {
        ts: now,
        op: "link".into(),
        id: String::new(),
    };
    let (env, _) = pairing::seal_app_request("phone", &key, &r).unwrap();
    let body = serde_json::to_vec(&env).unwrap();
    assert_eq!(
        handle(
            &h,
            req("POST", "front.example.invalid", "/app", None, &body)
        )
        .await
        .status,
        200
    );
    // Not again with the nonce spelled differently (upper-case hex): one value has one spelling.
    let mut recased = env.clone();
    recased.nonce = recased.nonce.to_uppercase();
    let recased = serde_json::to_vec(&recased).unwrap();
    let r = handle(
        &h,
        req("POST", "front.example.invalid", "/app", None, &recased),
    )
    .await;
    assert_eq!(r.status, 400);
    assert_eq!(
        handle(
            &h,
            req("POST", "front.example.invalid", "/app", None, &body)
        )
        .await
        .status,
        400
    );
    // After ten failures the address waits.
    for _ in 0..10 {
        handle(
            &h,
            req("GET", "front.example.invalid", "/l/nothing", None, b""),
        )
        .await;
    }
    assert_eq!(app(&h, &key, "link", now).await.0, 429);
}

#[test]
fn links_run_out_after_10_minutes_and_sessions_after_3_hours_unless_extended() {
    let mut a = Auth::default();
    let t = a.new_link(1000);
    assert!(
        a.open_link(&t, "ua", 1000 + LINK_TTL + 1).is_none(),
        "too old"
    );
    let t = a.new_link(1000);
    let code = a.open_link(&t, "ua", 1000).unwrap();
    let sid = a.take_handoff(&code, 1001).unwrap();
    assert!(
        a.take_handoff(&code, 1001).is_none(),
        "the hand-over works once"
    );
    assert!(a.session(&sid, 1000 + SESSION_TTL - 1).is_some());
    // Extended while valid: 3 h from then.
    assert_eq!(
        a.extend(&sid, 1000 + SESSION_TTL - 1),
        Some(1000 + 2 * SESSION_TTL - 1)
    );
    assert!(a.session(&sid, 1000 + 2 * SESSION_TTL - 2).is_some());
    assert!(a.session(&sid, 1000 + 2 * SESSION_TTL).is_none());
    // Over: no extension.
    assert_eq!(a.extend(&sid, 1000 + 2 * SESSION_TTL), None);
}

#[test]
fn five_wrong_codes_in_a_row_drop_the_open_ones() {
    // 6 digits are a million codes: a guesser gets 5 tries at the open ones, then they are gone (the owner makes a
    // new one in the app). A right code in between starts the count again, so a typo now and then never locks anyone out.
    // Wrong tries that can never be an open code (letters), so the test can't hit one by chance.
    let wrong = |a: &mut Auth, now: i64| {
        for t in 1..=4 {
            assert!(a.open_link(&format!("{t}wrong"), "ua", now).is_none());
        }
    };
    let mut a = Auth::default();
    let first = a.new_link(1000);
    wrong(&mut a, 1000);
    assert!(
        a.open_link(&first, "ua", 1000).is_some(),
        "4 wrong tries keep it"
    );
    let kept = a.new_link(1000);
    let dropped = a.new_link(1000);
    wrong(&mut a, 1000);
    assert!(
        a.open_link(&kept, "ua", 1000).is_some(),
        "the count started again"
    );
    wrong(&mut a, 1000);
    assert!(a.open_link("5wrong", "ua", 1000).is_none(), "the fifth");
    assert!(
        a.open_link(&dropped, "ua", 1000).is_none(),
        "dropped after 5 in a row"
    );
    // A new one works again.
    let fresh = a.new_link(1000);
    assert!(a.open_link(&fresh, "ua", 1000).is_some());
    // The 5 tries are per code made: tries at an older code don't eat into a new one's, so stale noise (a crawler,
    // a used link reopened by Back, a chat app's link preview) can't make the owner's first typo drop a fresh code.
    a.new_link(2000);
    wrong(&mut a, 2000);
    let next = a.new_link(2000);
    assert!(a.open_link("1wrong", "ua", 2000).is_none());
    assert!(
        a.open_link(&next, "ua", 2000).is_some(),
        "a new code starts its own count"
    );
    // With no code open nothing counts (there is nothing to guess): the one left from 2000 is too old by 3000.
    wrong(&mut a, 3000);
    let later = a.new_link(3000);
    assert!(a.open_link("1wrong", "ua", 3000).is_none());
    assert!(
        a.open_link(&later, "ua", 3000).is_some(),
        "tries while none was open don't count"
    );
}

#[test]
fn what_a_sync_brings_is_kept_with_one_profile_per_account() {
    use gerdtv_core::library::{Profile, SourceKind};
    use gerdtv_core::pairing::{Applied, AppliedProfile, Device};
    let device = Device {
        id: "phone".into(),
        name: "Phone".into(),
        platform: "android".into(),
    };
    let profile = |id: &str| Profile {
        id: id.into(),
        name: id.into(),
        source: SourceKind::Xtream,
        server: "http://xc.example.invalid".into(),
        user_agent: String::new(),
        max_connections: None,
        updated_at: 1,
        account: String::new(),
        removed_at: 0,
    };
    let applied = |id: &str, login: Option<&str>, key: Option<&str>| Applied {
        peer: device.clone(),
        peer_addr: Some("192.0.2.4:4100".into()),
        peer_web: None,
        new_key: key.map(String::from),
        app_keys: Some(([("tmdb".to_string(), "t".to_string())].into(), 7)),
        profile: Some(AppliedProfile {
            profile: profile(id),
            login: login.map(|l| vec![l.to_string()]),
            incoming_login: vec![format!("came-{id}")],
            services: [("trakt".to_string(), "x".to_string())].into(),
            services_updated_at: [("trakt".to_string(), 5)].into(),
            added: true,
            folded: vec![],
        }),
        removed: vec![],
        app_settings: false,
    };
    let mut f = gerdtv_host::HostFile::default();
    assert!(
        f.store(&applied("p1", Some("one"), Some("k"))),
        "a new profile opens"
    );
    assert_eq!(f.peers.len(), 1);
    assert_eq!(f.peers[0].addr, "192.0.2.4:4100");
    assert_eq!(
        f.secrets.app_keys.get("tmdb").map(String::as_str),
        Some("t")
    );
    assert_eq!(f.secrets.keys_updated_at, 7);
    // The same profile again without a new login keeps it; a remembered peer isn't duplicated.
    assert!(!f.store(&applied("p1", None, None)), "nothing to reopen");
    let p = f.secrets.profile.clone().unwrap();
    assert_eq!((p.id.as_str(), p.login[0].as_str()), ("p1", "one"));
    assert_eq!(f.peers.len(), 1);
    // Another profile replaces it: the host keeps one.
    f.store(&applied("p2", Some("two"), None));
    let p = f.secrets.profile.clone().unwrap();
    assert_eq!((p.id.as_str(), p.login[0].as_str()), ("p2", "two"));
    // Back to p1, which came older (no login to store for an app): the host takes the login that came.
    f.store(&applied("p1", None, None));
    let p = f.secrets.profile.clone().unwrap();
    assert_eq!((p.id.as_str(), p.login[0].as_str()), ("p1", "came-p1"));
    // The same account under another id (an app set it up itself): the host keeps one id per account, the smaller
    // one the sync chose (pairing.rs folded the host's p1 into p0), and its own login, not a flip to whatever came last.
    let mut p0 = applied("p0", None, None);
    p0.profile.as_mut().unwrap().folded = vec!["p1".into()];
    assert!(f.store(&p0), "another id");
    let p = f.secrets.profile.clone().unwrap();
    assert_eq!((p.id.as_str(), p.login[0].as_str()), ("p0", "came-p1"));
    // A service unlinked there later goes here too, with its time.
    let mut unlinked = applied("p0", None, None);
    let up = unlinked.profile.as_mut().unwrap();
    up.services = [("trakt".to_string(), String::new())].into();
    up.services_updated_at = [("trakt".to_string(), 9)].into();
    assert!(!f.store(&unlinked), "a service changed, not the profile");
    let p = f.secrets.profile.clone().unwrap();
    assert!(p.services.is_empty());
    assert_eq!(p.services_updated_at.get("trakt"), Some(&9));
    // Removed on the app later: the host has no profile left to serve.
    let gone = Applied {
        profile: None,
        removed: vec!["p0".into()],
        ..applied("p0", None, None)
    };
    assert!(f.store(&gone));
    assert!(f.secrets.profile.is_none());
    // A provider added again on an app reaches the host with that app's next sync.
    assert!(f.store(&applied("p5", Some("five"), None)));
    assert_eq!(f.secrets.profile.clone().unwrap().id, "p5");
}

/// Bug: the host reopened its profile only for another id or login, but the open library keeps the profile's settings
/// from profiles.json (server, User-Agent), so one edited on an app was ignored until a restart. Bug: a profile that
/// reached a host waiting without one opened with an empty catalogue until the 12-hourly sync: `store` hands the
/// library it opened to `serve`, which syncs it at once.
#[tokio::test]
async fn a_profile_that_reaches_the_host_opens_with_its_settings_and_catalogue() {
    use gerdtv_core::db::{Kind, Sort};
    use gerdtv_core::library::{self, Profile, SourceKind};
    use gerdtv_core::pairing::{Applied, AppliedProfile, Device};
    use gerdtv_testkit::mock_xc::USER;
    let mock = MockXc::start(10, 1).await;
    let h = host(&mock, "00", FRONT, PLAYER, "127.0.0.1:0").await;
    let applied = |p: Profile| Applied {
        peer: Device {
            id: "phone".into(),
            name: "Phone".into(),
            platform: "android".into(),
        },
        peer_addr: None,
        peer_web: None,
        new_key: None,
        app_keys: None,
        profile: Some(AppliedProfile {
            profile: p,
            login: None,
            incoming_login: vec![USER.into(), PASS.into()],
            services: Default::default(),
            services_updated_at: Default::default(),
            added: false,
            folded: vec![],
        }),
        removed: vec![],
        app_settings: false,
    };
    // The same profile again (an app's 2-minute pull): nothing reopens.
    let open = h.lib().unwrap().profile().clone();
    assert!(h.store(&applied(open.clone())).is_none());
    // Edited on an app (pairing.rs wrote the newer one to profiles.json before the host stores the sync).
    let edited = Profile {
        user_agent: "Edited/1".into(),
        updated_at: open.updated_at + 1,
        ..open.clone()
    };
    library::put_profile(&h.cfg.dir, &edited).unwrap();
    let lib = h
        .store(&applied(edited))
        .expect("an edited profile opens again");
    assert_eq!(lib.profile().user_agent, "Edited/1");
    // A host waiting without a profile: the one that comes opens and is handed over for its first catalogue sync.
    let dir = std::env::temp_dir().join(format!("gerdtv-host-new-{}", pairing::new_device_id()));
    let p = library::save_profile(
        &dir,
        Profile {
            id: String::new(),
            name: "Mock".into(),
            source: SourceKind::Xtream,
            server: mock.base(),
            user_agent: String::new(),
            max_connections: None,
            updated_at: 0,
            account: String::new(),
            removed_at: 0,
        },
    )
    .unwrap();
    let waiting = Host::new(
        gerdtv_host::Config {
            dir: dir.clone(),
            ..h.cfg.clone()
        },
        gerdtv_host::HostFile::default(),
    );
    assert!(waiting.lib().is_none());
    let lib = waiting
        .store(&applied(p))
        .expect("the profile that came opens");
    assert!(
        lib.categories(Kind::Live, Sort::Provider)
            .unwrap()
            .is_empty()
    );
    gerdtv_host::refresh(&lib, true).await;
    assert!(
        !lib.categories(Kind::Live, Sort::Provider)
            .unwrap()
            .is_empty()
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Bug: a removal that reached the host left it without a profile, and `serve` refused to start without one, so the
/// next restart (the nightly update, a reboot) became a crash loop and a provider added again never reached the host.
/// With a paired app it waits for that app's next sync instead; without any it still says to pair first.
#[test]
fn serve_without_a_profile_waits_for_a_paired_app() {
    use std::io::BufRead;
    let dir = std::env::temp_dir().join(format!("gerdtv-host-wait-{}", pairing::new_device_id()));
    let mut f = gerdtv_host::HostFile::default();
    f.peers.push(pairing::Peer {
        device: pairing::Device {
            id: "phone".into(),
            name: "Phone".into(),
            platform: "android".into(),
        },
        key: "00".repeat(32),
        addr: String::new(),
        web: String::new(),
    });
    std::fs::create_dir_all(&dir).unwrap();
    f.save(&dir).unwrap();
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_gerdtv-host"))
        .args(["serve", "--dir", dir.to_str().unwrap(), "--pair-port", "0"])
        .args([
            "--listen",
            "127.0.0.1:0",
            "--front",
            "http://front.example.invalid",
        ])
        .args(["--player", "http://player.example.invalid"])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    // Read its log until it says it waits, or until it exits (the bug: "run `gerdtv-host pair` first", exit 1).
    let log = std::io::BufReader::new(child.stderr.take().unwrap());
    let waits = log
        .lines()
        .map_while(Result::ok)
        .any(|l| l.contains("waiting for a paired app"));
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(&dir);
    assert!(waits, "serve exited without a profile");
}

/// Bug: `pair` without `--front` paired with an empty web address, so the app hid its Web player entry until a later
/// Sync now. Pairing is the first sync and must carry the address: without `--front` it refuses (usage, exit 2).
#[test]
fn pairing_without_the_front_address_is_refused() {
    let dir = std::env::temp_dir().join(format!("gerdtv-host-pair-{}", pairing::new_device_id()));
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_gerdtv-host"))
        .args(["pair", "--dir", dir.to_str().unwrap(), "--pair-port", "0"])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    // A refusal exits at once; the bug was a pairing that started (and waited for an app).
    let mut code = None;
    for _ in 0..50 {
        if let Some(status) = child.try_wait().unwrap() {
            code = status.code();
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    if code.is_none() {
        let _ = child.kill();
        let _ = child.wait();
    }
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(code, Some(2), "pair started without --front");
}
