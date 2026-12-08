//! The guide import budget at full scale (docs/SPEC.md budgets): 2,000 channels × 7 days ≈ 300 MB of XMLTV imported
//! in under 60 s. Ignored by default (it writes ~300 MB through SQLite); `just test-epg-budget` and the nightly run it.
use gerdtv_core::{db, epg};
use std::time::{Duration, Instant};

#[test]
#[ignore = "slow: just test-epg-budget"]
fn import_2000_channels_7_days_under_60s() {
    let now = 1_763_683_200 + 86_400;
    let mut xml = Vec::new();
    gerdtv_testkit::generate::write_xmltv(&mut xml, 2000, 7, now - 86_400, 1).unwrap();
    let dir = std::env::temp_dir().join(format!("gerdtv-epg-budget-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut conn = db::open(&dir.join("p.db")).unwrap();
    let t = Instant::now();
    let stats = epg::import(&mut conn, 1, xml.as_slice(), now, 2, 7, 0).unwrap();
    let took = t.elapsed();
    println!(
        "epg import: {} MB, {} programmes in {:.1} s",
        xml.len() / 1_000_000,
        stats.programmes,
        took.as_secs_f64()
    );
    // The refresh's last step holds the app's database lock in one piece (Library::refresh_guide): prune, then
    // matching the catalogue's 20,000 live entries to the guide. A UI-thread call waits for all of it, so it must
    // stay short: 0.5 s on the dev machine, a few times that on a TV box (logged there as a slow hold).
    let mut m3u = Vec::new();
    gerdtv_testkit::generate::write_m3u(&mut m3u, 200_000, 1).unwrap();
    db::import_m3u(&mut conn, m3u.as_slice(), &[]).unwrap();
    let t = Instant::now();
    epg::prune(&conn, now, 2).unwrap();
    let matched = epg::rebuild_matches(&mut conn, now).unwrap();
    let held = t.elapsed();
    println!(
        "guide refresh's last step: {matched} matches in {:.2} s",
        held.as_secs_f64()
    );
    drop(conn);
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(took < Duration::from_secs(60), "{took:?}");
    assert!(held < Duration::from_secs(2), "{held:?}");
}
