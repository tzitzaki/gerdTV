//! Language ranking (owner request: "don't rank Polish content high; English and German"): titles in a language the
//! user doesn't speak sink to the end of the rows that rank (Newest, Top rated, Recently added, the spotlight, TMDB's
//! rows matched in the catalogue) and their groups go last; nothing is hidden (Content countries hides).
//!
//! The preferred languages come from the app (the device's languages plus English). A title counts as foreign when
//! its group is named after another language or country ("Series: Poland", "PL | Filme", "Movie: Nordic"), or when
//! its name uses letters only a non-preferred language has ("Piękni i bezrobotni": ę). A group with no language in
//! its name (Netflix, Kids, Other) is neutral; so is a name in plain Latin letters.
//!
//! Debugging: a title that sinks though it shouldn't: check [language_of_group] on its group's name and [LETTERS]
//! against its name; the preferred languages are logged by `Library::set_preferred_languages`.

use std::collections::HashSet;

/// Languages by a word in a group's name (English and German names, lower case) or its country code (group_parts).
/// "nordic" stands for the Scandinavian languages together (sv, no, da, fi).
const WORDS: &[(&str, &[&str])] = &[
    (
        "en",
        &[
            "english", "englisch", "england", "en", "uk", "gb", "us", "usa", "american", "british",
            "ca", "au", "ie",
        ],
    ),
    (
        "de",
        &[
            "german",
            "germany",
            "deutsch",
            "deutschland",
            "de",
            "at",
            "ch",
            "austria",
            "österreich",
            "schweiz",
            "swiss",
        ],
    ),
    (
        "pl",
        &["poland", "polish", "polska", "polen", "polnisch", "pl"],
    ),
    (
        "pt",
        &[
            "portugal",
            "portuguese",
            "portugiesisch",
            "brazil",
            "brasil",
            "pt",
            "br",
        ],
    ),
    (
        "fr",
        &[
            "french",
            "france",
            "français",
            "französisch",
            "frankreich",
            "fr",
        ],
    ),
    (
        "es",
        &[
            "spanish", "spain", "españa", "spanisch", "spanien", "latino", "es", "mx",
        ],
    ),
    (
        "it",
        &["italian", "italy", "italia", "italienisch", "italien", "it"],
    ),
    (
        "nl",
        &[
            "dutch",
            "netherlands",
            "nederland",
            "niederländisch",
            "holland",
            "nl",
        ],
    ),
    (
        "tr",
        &["turkish", "turkey", "türkiye", "türkisch", "türkei", "tr"],
    ),
    (
        "nordic",
        &[
            "nordic",
            "scandinavia",
            "scandinavian",
            "skandinavien",
            "swedish",
            "sweden",
            "schwedisch",
            "norwegian",
            "norway",
            "danish",
            "denmark",
            "finnish",
            "finland",
            "se",
            "no",
            "dk",
            "fi",
        ],
    ),
    ("cs", &["czech", "tschechisch", "cz", "sk", "slovak"]),
    ("hu", &["hungarian", "ungarisch", "hungary", "hu"]),
    ("ro", &["romanian", "rumänisch", "romania", "ro"]),
    ("el", &["greek", "griechisch", "greece", "gr"]),
    ("ru", &["russian", "russisch", "russia", "ru"]),
    ("ar", &["arabic", "arabisch", "arab", "ar"]),
    ("hi", &["hindi", "india", "indian", "bollywood", "in"]),
];

/// Letters only some languages use, so a name holding one is in that language (upper and lower case). Letters several
/// languages share (é, ö, ü, ñ, å) aren't here: they would sink German or English titles too.
const LETTERS: &[(&str, &str)] = &[
    ("pl", "ąęłńśźżĄĘŁŃŚŹŻ"),
    ("cs", "řěůťďňŘĚŮŤĎŇ"),
    ("tr", "ğışĞİŞ"),
    ("nordic", "øæØÆ"),
    ("hu", "őűŐŰ"),
    ("ro", "ășțĂȘȚ"),
];

/// The language a group's name is in, by a word or country code in it, or None (no language named).
pub fn language_of_group(name: &str) -> Option<&'static str> {
    let (title, code) = crate::tracking::group_parts(name);
    let words = std::iter::once(code.to_lowercase()).chain(
        title
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .map(str::to_lowercase),
    );
    for (i, w) in words.enumerate() {
        // Two-letter codes only as the group's own prefix code ("PL | Filme", group_parts), never as a word of the
        // title: "SCI-FI", "MADE IN USA", "NO SUBS" or "Best of it" name no language.
        if let Some((lang, _)) = WORDS
            .iter()
            .find(|(_, ws)| ws.contains(&w.as_str()) && (w.len() > 2 || i == 0))
        {
            return Some(lang);
        }
    }
    None
}

/// Whether `lang` is one the user speaks; "nordic" counts when any Scandinavian language does.
fn preferred(lang: &str, prefer: &[String]) -> bool {
    match lang {
        "nordic" => prefer
            .iter()
            .any(|p| matches!(p.as_str(), "sv" | "no" | "nb" | "nn" | "da" | "fi")),
        // Czech and Slovak share their groups and letters here.
        "cs" => prefer.iter().any(|p| p == "cs" || p == "sk"),
        _ => prefer.iter().any(|p| p == lang),
    }
}

/// What counts as foreign for one profile: its groups named after a language the user doesn't speak, and the
/// letters of those languages. Empty (nothing sinks) until the app names the preferred languages.
/// Groups are "kind:id" (categories are keyed by both: a panel may number its film and series groups separately).
#[derive(Debug, Default)]
pub struct Foreign {
    groups: HashSet<String>,
    letters: String,
}

impl Foreign {
    /// From the preferred languages and the profile's groups (kind, id, name).
    pub fn new(prefer: &[String], groups: &[(i64, String, String)]) -> Foreign {
        if prefer.is_empty() {
            return Foreign::default();
        }
        Foreign {
            groups: groups
                .iter()
                .filter(|(_, _, name)| {
                    language_of_group(name).is_some_and(|l| !preferred(l, prefer))
                })
                .map(|(kind, id, _)| format!("{kind}:{id}"))
                .collect(),
            letters: LETTERS
                .iter()
                .filter(|(l, _)| !preferred(l, prefer))
                .map(|(_, letters)| *letters)
                .collect(),
        }
    }

    /// Whether a group (by kind and id) is named after a foreign language.
    pub fn group(&self, kind: i64, id: &str) -> bool {
        self.groups.contains(&format!("{kind}:{id}"))
    }

    /// Whether a title (its kind, group id and name) counts as foreign.
    pub fn title(&self, kind: i64, category: &str, name: &str) -> bool {
        self.group(kind, category) || name.chars().any(|c| self.letters.contains(c))
    }

    /// An ORDER BY term that puts foreign titles of the table alias `a` ("i.", or "" for none) last, with its comma;
    /// "" when nothing counts as foreign. The ids and letters go into the SQL text: ids are the provider's (quotes
    /// doubled), the letters are this module's own.
    pub fn order_sql(&self, a: &str) -> String {
        let mut terms = Vec::new();
        if !self.groups.is_empty() {
            let mut ids: Vec<String> = self
                .groups
                .iter()
                .map(|id| format!("'{}'", id.replace('\'', "''")))
                .collect();
            ids.sort(); // one statement text per set, so prepare_cached reuses it
            terms.push(format!(
                "({a}kind || ':' || {a}category) IN ({})",
                ids.join(", ")
            ));
        }
        if !self.letters.is_empty() {
            terms.push(format!("{a}name GLOB '*[{}]*'", self.letters));
        }
        if terms.is_empty() {
            String::new()
        } else {
            format!("({}), ", terms.join(" OR "))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// New, because nothing owns language ranking: groups by word or code in either language, neutral groups, the
    /// letters of non-preferred languages only, and the preferred set deciding.
    #[test]
    fn foreign_titles_are_found_by_group_and_letters() {
        for (group, lang) in [
            ("Series: Poland", Some("pl")),
            ("Movie: German (Kids)", Some("de")),
            ("Series: Germany", Some("de")),
            ("PL | Filme", Some("pl")),
            ("VOD DE | Drama", Some("de")),
            ("Movie: Nordic", Some("nordic")),
            ("Movie: Portugal", Some("pt")),
            ("Movie: English", Some("en")),
            ("Series: Netflix", None),
            ("Movie: Multi Subtitles/Audio", None),
            ("Best of it", None), // "it" as a word, not a code
            ("MOVIES | SCI-FI", None),
            ("MADE IN USA", Some("en")),
            ("EN | SCI-FI", Some("en")),
            ("Series: Other", None),
        ] {
            assert_eq!(language_of_group(group), lang, "{group}");
        }
        let groups: Vec<(i64, String, String)> = [
            (3, "367", "Series: Poland"),
            (3, "366", "Series: Germany"),
            (3, "150", "Series: Netflix"),
            (1, "367", "Movie: Netflix"), // the same id in another kind
        ]
        .iter()
        .map(|(k, i, n)| (*k, i.to_string(), n.to_string()))
        .collect();
        let de_en = Foreign::new(&["de".into(), "en".into()], &groups);
        assert!(de_en.group(3, "367") && !de_en.group(3, "366") && !de_en.group(3, "150"));
        assert!(!de_en.group(1, "367"), "kinds number their groups apart");
        assert!(
            de_en.title(3, "150", "Piękni i bezrobotni"),
            "Polish letters in Netflix"
        );
        assert!(!de_en.title(3, "150", "Dark"));
        assert!(!de_en.title(3, "150", "Über uns"), "German letters stay");
        assert!(
            de_en
                .order_sql("i.")
                .starts_with("((i.kind || ':' || i.category) IN ('3:367') OR i.name GLOB '*[")
        );
        let pl = Foreign::new(&["pl".into()], &groups);
        assert!(!pl.title(3, "367", "Piękni i bezrobotni") && pl.group(3, "366"));
        assert_eq!(
            Foreign::new(&[], &groups).order_sql(""),
            "",
            "no preference yet"
        );
    }
}
