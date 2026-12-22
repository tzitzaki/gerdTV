//! The core's performance budgets (docs/SPEC.md, "Performance budgets"), measured on the synthetic fixtures.
//! `just bench` runs this and fails on a regression of more than 20 % against the saved baseline.
use criterion::{Criterion, criterion_group, criterion_main};
use gerdtv_core::db;
use gerdtv_testkit::generate::write_m3u;
use std::path::Path;
use std::time::Duration;

fn playlist(n: usize) -> Vec<u8> {
    let mut v = Vec::new();
    write_m3u(&mut v, n, 1).unwrap();
    v
}

fn budgets(c: &mut Criterion) {
    let pl = playlist(150_000);
    let mut g = c.benchmark_group("budgets");
    g.sample_size(10).measurement_time(Duration::from_secs(20));
    // Budget: ≥ 100k entries/s parse; 150k parse + import < 5 s.
    g.bench_function("m3u_parse_150k", |b| {
        b.iter(|| gerdtv_core::m3u::parse(pl.as_slice(), drop).unwrap())
    });
    g.bench_function("m3u_import_150k", |b| {
        b.iter(|| {
            let mut conn = db::open(Path::new(":memory:")).unwrap();
            db::import_m3u(&mut conn, pl.as_slice(), &["testuser", "testpass"]).unwrap()
        })
    });
    g.finish();

    // Budget: search < 50 ms p95 on the full catalogue (EPG and TMDB rows join in Phase 4).
    let mut conn = db::open(Path::new(":memory:")).unwrap();
    db::import_m3u(&mut conn, pl.as_slice(), &["testuser", "testpass"]).unwrap();
    let mut g = c.benchmark_group("search");
    // "port": mid-word (trigram) hits; "spotr", "munchne": typo lookups in the vocabulary.
    for q in [
        "s",
        "sport",
        "sport mu",
        "munchen kino",
        "de | reise",
        "12",
        "port",
        "spotr",
        "munchne",
    ] {
        g.bench_function(format!("search_{q}"), |b| {
            b.iter(|| db::search(&conn, q, &[], None, 50, 0).unwrap())
        });
    }
    g.bench_function("counts_sport", |b| {
        b.iter(|| db::search_counts(&conn, "sport").unwrap())
    });
    g.bench_function("groups_sport", |b| {
        b.iter(|| db::search_groups(&conn, "sport", &[db::Kind::Live], 5).unwrap())
    });
    g.finish();
}

/// The guide: import of 200 channels × 7 days (the full 2,000-channel budget is a timed test, `epg_budget.rs`),
/// the grid's window query (50 channels × 3 h; budget < 20 ms), now/next for 100 channels (budget < 5 ms) and
/// Home's "on now" row across all 600 live channels, filtered by genre (budget < 5 ms).
fn guide(c: &mut Criterion) {
    use gerdtv_core::epg;
    let now = 1_763_683_200 + 86_400; // inside the generated guide's first days
    let mut xml = Vec::new();
    gerdtv_testkit::generate::write_xmltv(&mut xml, 200, 7, now - 86_400, 1).unwrap();
    let mut pl = Vec::new();
    write_m3u(&mut pl, 2000, 1).unwrap(); // 600 live channels, epg ids ch0, ch10 … match the guide's channels
    let mut g = c.benchmark_group("guide");
    g.sample_size(10);
    g.bench_function("import_200ch_7d", |b| {
        b.iter(|| {
            let mut conn = db::open(Path::new(":memory:")).unwrap();
            epg::import(&mut conn, 1, xml.as_slice(), now, 2, 7, 0).unwrap()
        })
    });
    let mut conn = db::open(Path::new(":memory:")).unwrap();
    db::import_m3u(&mut conn, pl.as_slice(), &[]).unwrap();
    epg::import(&mut conn, 1, xml.as_slice(), now, 2, 7, 0).unwrap();
    epg::rebuild_matches(&mut conn, now).unwrap();
    let keys: Vec<String> = {
        let mut st = conn
            .prepare("SELECT item_key FROM item_epg LIMIT 100")
            .unwrap();
        st.query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    };
    g.bench_function("now_next_100", |b| {
        b.iter(|| epg::now_next(&conn, &keys, now).unwrap())
    });
    g.bench_function("on_now_600", |b| {
        b.iter(|| epg::on_at(&conn, now, Some(epg::Genre::Sport), 20).unwrap())
    });
    g.bench_function("window_50ch_3h", |b| {
        b.iter(|| epg::window(&conn, &keys[..50], now, now + 3 * 3600).unwrap())
    });
    // One letter: in nearly every title and channel name, the search's worst case.
    g.bench_function("search_s", |b| {
        b.iter(|| epg::search(&conn, "s", now, 50, epg::When::Upcoming, None).unwrap())
    });
    g.finish();
}

/// What opening the app asks of a whole library (50k entries, as the app opens it): a sync that brings nothing new,
/// Home's rows and banner, the groups and a genre's list.
fn home(c: &mut Criterion) {
    use gerdtv_core::db::{Kind, Sort};
    use gerdtv_core::library::{Library, Profile, SourceKind, save_profile};
    let dir = std::env::temp_dir().join(format!("gerdtv-bench-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let list = dir.join("p.m3u");
    std::fs::write(&list, playlist(50_000)).unwrap();
    let profile = Profile {
        id: "p".into(),
        name: "p".into(),
        source: SourceKind::M3uFile,
        server: list.to_string_lossy().into(),
        user_agent: String::new(),
        max_connections: None,
        updated_at: 0,
        account: String::new(),
        removed_at: 0,
    };
    save_profile(&dir, profile).unwrap();
    let lib = Library::open(&dir, "p", vec![]).unwrap();
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(lib.sync()).unwrap();
    // What only Xtream Codes lists bring: dates and ratings (spread evenly, the same in every run).
    let conn = db::open(&dir.join("profiles/p.db")).unwrap();
    conn.execute_batch(
        "UPDATE items SET added = 1700000000 + position * 7919 % 9000000, rating = position % 100 / 10.0 WHERE kind = 1",
    )
    .unwrap();
    lib.set_preferred_languages(vec!["de".into(), "en".into()]);
    let mut g = c.benchmark_group("home");
    g.sample_size(10).measurement_time(Duration::from_secs(4));
    g.bench_function("recently_added", |b| {
        b.iter(|| lib.recently_added(Kind::Movie, 20).unwrap())
    });
    g.bench_function("spotlight", |b| b.iter(|| lib.spotlight(1).unwrap()));
    g.bench_function("groups", |b| {
        b.iter(|| lib.categories(Kind::Movie, Sort::Provider).unwrap())
    });
    let genres = lib.genres(Kind::Movie).unwrap();
    let genre = &genres.iter().max_by_key(|g| g.count).unwrap().id;
    g.bench_function("genre_page", |b| {
        b.iter(|| {
            lib.items(Kind::Movie, genre, Sort::Provider, 200, 0)
                .unwrap()
        })
    });
    g.bench_function("resync_50k", |b| {
        b.iter(|| rt.block_on(lib.sync()).unwrap())
    });
    g.finish();
    let _ = std::fs::remove_dir_all(&dir);
}

criterion_group!(benches, budgets, guide, home);
criterion_main!(benches);
