//! Mediathek titles in the user's own lists: what they started, put on My list or follow (owner decision).
//!
//! The lists themselves are the ones every title uses: `resume`, `watched`, `watchlist` and `followed` hold only a key
//! (`mediathek:<source>:<series|video>:<id>`), so resuming, finishing, syncing and removing need no second set of
//! rules. What a Mediathek title lacks is a row in `items`, so what its tile shows (a [Show]) is kept in `kept_shows`
//! under the same key and travels with the user data. A search saved as a row is a follow too ([Follow::Search]).
//!
//! Following a series ([Library::check_follows]) works for the provider's series as well: `known_episodes` holds the
//! episodes this device saw at its last look; what a later look finds besides them is new. The first look only notes.
//!
//! Debug hints: a title missing from a row although its key is in `resume` or `watchlist` has no `kept_shows` row (a
//! device or host on an older gerdTV doesn't pass them on). No notification: look for "follows:" in the log.

use crate::catalogue::{self, Bases, Show};
use crate::db::Follow;
use crate::library::{Library, Result};
use rusqlite::{Connection, OptionalExtension, params};

/// In front of a catalogue key: a Mediathek title among the other items' keys.
pub const PREFIX: &str = "mediathek:";

/// Which of the user's lists.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum KeptList {
    /// Started and unfinished, last watched first.
    Started,
    /// My list, newest first.
    Watchlist,
    /// Followed series, by name.
    Followed,
}

/// A kept title with where it was left (seconds; 0 and 0: not started).
#[derive(Debug, Clone, PartialEq)]
pub struct Kept {
    pub show: Show,
    pub position: u32,
    pub duration: u32,
}

/// What a look at a followed series found.
#[derive(Debug, Clone, PartialEq)]
pub struct NewEpisodes {
    /// The series' item key.
    pub series_key: String,
    pub series: String,
    /// The newest one's title.
    pub episode: String,
    pub count: usize,
}

/// A shown title is kept this long after it left every list, so a film taken off and put back keeps its tile.
const KEEP_SECS: i64 = 30 * 86_400;

/// Notes what `show`'s tile shows, and lets go of old titles no list names any more.
fn keep(conn: &Connection, show: &Show, now: i64) -> rusqlite::Result<()> {
    let data = serde_json::to_string(show).expect("a show is plain data");
    conn.execute(
        "INSERT INTO kept_shows (key, data, updated_at) VALUES (?1, ?2, ?3)
         ON CONFLICT (key) DO UPDATE SET data = ?2, updated_at = ?3",
        params![format!("{PREFIX}{}", show.key), data, now],
    )?;
    conn.execute(
        "DELETE FROM kept_shows WHERE updated_at < ?1
            AND key NOT IN (SELECT key FROM resume) AND key NOT IN (SELECT key FROM watchlist)
            AND key NOT IN (SELECT key FROM downloads)
            AND key NOT IN (SELECT name FROM followed WHERE kind = ?2)",
        params![now - KEEP_SECS, Follow::Series.code()],
    )?;
    Ok(())
}

fn kept(conn: &Connection, list: KeptList) -> rusqlite::Result<Vec<Kept>> {
    let from = match list {
        KeptList::Started => "resume l JOIN kept_shows k ON k.key = l.key",
        KeptList::Watchlist => "watchlist l JOIN kept_shows k ON k.key = l.key",
        // Kind 3 is Follow::Series.
        KeptList::Followed => "followed l JOIN kept_shows k ON k.key = l.name AND l.kind = 3",
    };
    let mut st = conn.prepare_cached(&format!(
        "SELECT k.data, coalesce(r.position, 0), coalesce(r.duration, 0) FROM {from}
         LEFT JOIN resume r ON r.key = k.key ORDER BY l.updated_at DESC, l.rowid DESC"
    ))?;
    let rows = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get(1)?, r.get(2)?)))?;
    let mut out = Vec::new();
    for row in rows {
        let (data, position, duration) = row?;
        // Written by a newer gerdTV in a form this one can't read: left out, not an error for the whole row.
        if let Ok(show) = serde_json::from_str(&data) {
            out.push(Kept {
                show,
                position,
                duration,
            });
        }
    }
    if list == KeptList::Followed {
        out.sort_by_cached_key(|k| crate::db::fold(&k.show.title));
    }
    Ok(out)
}

/// The episodes in `now` (key and title, oldest first) that weren't there at the last look; notes them. None at the
/// first look, and none when the source answers with nothing (an outage must not make every episode new later).
fn news(
    conn: &Connection,
    series: &str,
    now: &[(String, String)],
) -> rusqlite::Result<Vec<String>> {
    if now.is_empty() {
        return Ok(Vec::new());
    }
    let known: Option<String> = conn
        .query_row(
            "SELECT episodes FROM known_episodes WHERE series = ?1",
            [series],
            |r| r.get(0),
        )
        .optional()?;
    let known: Option<std::collections::HashSet<String>> =
        known.and_then(|k| serde_json::from_str(&k).ok());
    let fresh = match &known {
        None => Vec::new(),
        Some(known) => now
            .iter()
            .filter(|(k, _)| !known.contains(k))
            .map(|(_, title)| title.clone())
            .collect(),
    };
    // The old ones stay known: one that is missing for a day and comes back is not new.
    let mut all = known.unwrap_or_default();
    all.extend(now.iter().map(|(k, _)| k.clone()));
    conn.execute(
        "INSERT INTO known_episodes (series, episodes) VALUES (?1, ?2)
         ON CONFLICT (series) DO UPDATE SET episodes = ?2",
        params![
            series,
            serde_json::to_string(&all).expect("keys are plain text")
        ],
    )?;
    Ok(fresh)
}

impl Library {
    /// Keeps what `show`'s tile shows: called before it goes on a list or starts playing.
    pub fn keep_show(&self, show: &Show) -> Result<()> {
        Ok(keep(&self.conn.lock(), show, crate::db::unix_now())?)
    }

    pub fn kept_shows(&self, list: KeptList) -> Result<Vec<Kept>> {
        Ok(kept(&self.conn.read(), list)?)
    }

    /// The episode after a Mediathek title (an item key) in its series, named with the series and kept, so it can
    /// play and be left like one started from the series' page. None after the last, and for a title that was not
    /// started from a series. A magazine or the news goes on to the next newer one.
    pub async fn next_show(&self, bases: &Bases, key: &str) -> Result<Option<Show>> {
        let data: Option<String> = self
            .conn
            .read()
            .query_row("SELECT data FROM kept_shows WHERE key = ?1", [key], |r| {
                r.get(0)
            })
            .optional()?;
        let Some(this) = data.and_then(|d| serde_json::from_str::<Show>(&d).ok()) else {
            return Ok(None);
        };
        if this.part_of.is_empty() {
            return Ok(None);
        }
        let page = catalogue::series(bases, &this.part_of).await?;
        let mut episodes = page.seasons.into_iter().flat_map(|s| s.episodes);
        // One that has expired meanwhile is no longer listed: what follows it is unknown then.
        let Some(mut next) = episodes
            .find(|e| e.key == this.key)
            .and_then(|_| episodes.next())
        else {
            return Ok(None);
        };
        next.title = format!("{}: {}", page.show.title, next.title);
        self.keep_show(&next)?;
        Ok(Some(next))
    }

    /// The names followed as `kind`: item keys of series, texts of searches.
    pub fn follows_of(&self, kind: Follow) -> Result<Vec<String>> {
        Ok(crate::db::followed(&self.conn.read())?
            .into_iter()
            .filter(|(k, _)| *k == kind)
            .map(|(_, name)| name)
            .collect())
    }

    /// Looks at every followed series for episodes that weren't there at this device's last look. A series whose
    /// source doesn't answer is skipped until the next look.
    pub async fn check_follows(&self, bases: &Bases) -> Result<Vec<NewEpisodes>> {
        let follows = self.follows_of(Follow::Series)?;
        {
            // Unfollowed ones start afresh when followed again.
            let gone = serde_json::to_string(&follows).expect("keys are plain text");
            self.conn.lock().execute(
                "DELETE FROM known_episodes WHERE series NOT IN (SELECT value FROM json_each(?1))",
                [gone],
            )?;
        }
        let mut out = Vec::new();
        for series_key in follows {
            let found = match series_key.strip_prefix(PREFIX) {
                Some(key) => catalogue::series(bases, key)
                    .await
                    .map(|page| {
                        let episodes = page
                            .seasons
                            .into_iter()
                            .flat_map(|s| s.episodes)
                            .map(|e| (e.key, e.title))
                            .collect::<Vec<_>>();
                        (page.show.title, episodes)
                    })
                    .map_err(|e| e.to_string()),
                None => self.provider_episodes(&series_key).await,
            };
            let (series, episodes) = match found {
                Ok(f) => f,
                Err(e) => {
                    tracing::warn!("follows: {series_key}: {e}");
                    continue;
                }
            };
            let fresh = {
                let conn = self.conn.lock();
                // Unfollowed while its source answered: nothing to tell or note.
                if !crate::db::follows(&conn, Follow::Series, &series_key)? {
                    continue;
                }
                news(&conn, &series_key, &episodes)?
            };
            if let Some(episode) = fresh.last() {
                out.push(NewEpisodes {
                    series_key,
                    series,
                    episode: episode.clone(),
                    count: fresh.len(),
                });
            }
        }
        Ok(out)
    }

    /// A provider series' clean name and its episodes, asked anew.
    async fn provider_episodes(
        &self,
        key: &str,
    ) -> std::result::Result<(String, Vec<(String, String)>), String> {
        let episodes = self.episodes(key).await.map_err(|e| e.to_string())?;
        let name: Option<String> = self
            .conn
            .read()
            .query_row("SELECT name FROM items WHERE key = ?1", [key], |r| r.get(0))
            .optional()
            .map_err(|e| e.to_string())?;
        let name = name.ok_or("no longer in the catalogue")?;
        Ok((
            crate::tracking::name_parts(&name).title,
            episodes.into_iter().map(|e| (e.key, e.name)).collect(),
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::{self, UserList};

    fn show(key: &str, title: &str) -> Show {
        Show {
            key: key.into(),
            title: title.into(),
            ..Show::default()
        }
    }

    /// A started, a listed and a followed title come back with their tiles; one no list names goes after a month.
    #[test]
    fn titles_are_kept_while_a_list_names_them() {
        let c = db::open(std::path::Path::new(":memory:")).unwrap();
        for (key, title) in [
            ("ard:video:A", "Film"),
            ("arte:video:B", "Doku"),
            ("zdf:series:C", "Serie"),
            ("ard:video:D", "Weg"),
        ] {
            keep(&c, &show(key, title), 1_000).unwrap();
        }
        db::save_progress(&c, "mediathek:ard:video:A", 600, 6000).unwrap();
        db::set_listed(&c, UserList::Watchlist, "mediathek:arte:video:B", true).unwrap();
        db::set_followed(&c, Follow::Series, "mediathek:zdf:series:C", true).unwrap();
        db::set_followed(&c, Follow::Search, "Tatort", true).unwrap();
        // Far later another title is kept: D, on no list, goes; the others stay.
        keep(&c, &show("ard:video:E", "Neu"), 1_000 + KEEP_SECS + 1).unwrap();
        let titles = |list| {
            kept(&c, list)
                .unwrap()
                .into_iter()
                .map(|k| (k.show.title, k.position))
                .collect::<Vec<_>>()
        };
        assert_eq!(titles(KeptList::Started), [("Film".to_string(), 600)]);
        assert_eq!(titles(KeptList::Watchlist), [("Doku".to_string(), 0)]);
        assert_eq!(titles(KeptList::Followed), [("Serie".to_string(), 0)]);
        let left: i64 = c
            .query_row("SELECT count(*) FROM kept_shows", [], |r| r.get(0))
            .unwrap();
        assert_eq!(left, 4, "A, B, C and E");
    }

    /// Only what appears after the first look is new, once; an empty answer or a gap makes nothing new.
    #[test]
    fn new_episodes_are_told_once() {
        let c = db::open(std::path::Path::new(":memory:")).unwrap();
        let eps = |n: usize| -> Vec<(String, String)> {
            (1..=n)
                .map(|i| (format!("e{i}"), format!("Folge {i}")))
                .collect()
        };
        let look = |now: &[(String, String)]| news(&c, "s", now).unwrap();
        assert!(look(&eps(2)).is_empty(), "the first look only notes");
        assert_eq!(look(&eps(4)), ["Folge 3", "Folge 4"]);
        assert!(look(&[]).is_empty());
        assert!(look(&eps(2)).is_empty());
        assert!(look(&eps(4)).is_empty(), "back after a gap is not new");
    }
}
