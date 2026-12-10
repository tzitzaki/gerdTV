//! Bridge surface for the Mediathek (logic: gerdtv_core::mediathek): the public broadcasters' films from
//! MediathekView's list.

use gerdtv_core::mediathek as core;

/// One film; `url` plays in the player, `website` is its page at the broadcaster.
pub struct MediathekFilm {
    pub id: String,
    pub channel: String,
    pub topic: String,
    pub title: String,
    pub description: String,
    /// Broadcast time, UTC seconds.
    pub timestamp: i64,
    pub duration: u32,
    pub url: String,
    pub website: String,
}

/// Films matching `query` in title or programme (empty: the newest), of one broadcaster when `channel` is set,
/// newest first; `size` films from `offset`.
pub async fn mediathek_search(
    query: String,
    channel: Option<String>,
    offset: u32,
    size: u32,
) -> Result<Vec<MediathekFilm>, String> {
    let films = core::search(core::BASE, &query, channel.as_deref(), offset, size)
        .await
        .map_err(|e| e.to_string())?;
    Ok(films
        .into_iter()
        .map(|f| MediathekFilm {
            id: f.id,
            channel: f.channel,
            topic: f.topic,
            title: f.title,
            description: f.description,
            timestamp: f.timestamp,
            duration: f.duration,
            url: f.url,
            website: f.website,
        })
        .collect())
}
