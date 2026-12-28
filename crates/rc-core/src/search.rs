use crate::dotenv::{self, DocumentKind};
use crate::model::{CipherType, VaultFolder, VaultItem};
use crate::uri::{self, UriMatchMode, UriMatchStrength};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FrecencyEntry {
    pub use_count: u32,
    pub last_used_unix_secs: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MatchedField {
    DomainContext,
    Name,
    Username,
    UriHost,
    Folder,
    CustomField,
    Notes,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchHit<'a> {
    pub item: &'a VaultItem,
    pub score: i64,
    pub domain_matched: bool,
    pub matched_fields: Vec<MatchedField>,
}

#[derive(Debug, Clone, Default)]
pub struct SearchQuery<'a> {
    pub query: &'a str,
    pub context_url: Option<&'a str>,
    pub folders: &'a [VaultFolder],
    pub frecency: Option<&'a BTreeMap<String, FrecencyEntry>>,
    pub now_unix_secs: Option<i64>,
    pub default_uri_match_mode: UriMatchMode,
    pub include_deleted: bool,
}

fn is_separator(ch: char) -> bool {
    matches!(ch, ' ' | '-' | '_' | '.' | '/' | ':' | '@')
}

fn fuzzy_score(token_lower: &str, candidate: &str) -> Option<i64> {
    if token_lower.is_empty() || candidate.is_empty() {
        return None;
    }
    let cand_lower = candidate.to_lowercase();
    let cand_len_penalty = i64::try_from(cand_lower.chars().count())
        .unwrap_or(200)
        .min(200);

    if cand_lower == token_lower {
        return Some(1000 - cand_len_penalty);
    }
    if cand_lower.starts_with(token_lower) {
        return Some(750 - cand_len_penalty);
    }
    if let Some(byte_pos) = cand_lower.find(token_lower) {
        let boundary_bonus = if byte_pos == 0
            || cand_lower[..byte_pos]
                .chars()
                .next_back()
                .is_some_and(is_separator)
        {
            120
        } else {
            0
        };
        return Some(520 + boundary_bonus - cand_len_penalty);
    }

    let token_chars: Vec<char> = token_lower.chars().collect();
    let cand_chars: Vec<char> = cand_lower.chars().collect();
    let orig_chars: Vec<char> = candidate.chars().collect();

    let mut t_idx = 0_usize;
    let mut score = 120_i64;
    let mut last_match: Option<usize> = None;

    for (c_idx, &ch) in cand_chars.iter().enumerate() {
        if t_idx < token_chars.len() && ch == token_chars[t_idx] {
            if let Some(prev) = last_match {
                let gap = c_idx.saturating_sub(prev + 1);
                if gap == 0 {
                    score += 24;
                } else {
                    let penalty = i64::try_from(gap).unwrap_or(10).min(10) * 3;
                    score -= penalty;
                }
            }
            let at_boundary = c_idx == 0
                || cand_chars
                    .get(c_idx.saturating_sub(1))
                    .is_some_and(|prev| is_separator(*prev))
                || orig_chars.get(c_idx).is_some_and(|orig| {
                    orig.is_uppercase()
                        && orig_chars
                            .get(c_idx.saturating_sub(1))
                            .is_some_and(|p| p.is_lowercase())
                });
            if at_boundary {
                score += 22;
            }
            last_match = Some(c_idx);
            t_idx += 1;
        }
    }

    if t_idx == token_chars.len() {
        Some((score - cand_len_penalty / 2).max(1))
    } else {
        None
    }
}

fn substring_score(token_lower: &str, candidate: &str) -> Option<i64> {
    if token_lower.is_empty() || candidate.is_empty() {
        return None;
    }
    let cand_lower = candidate.to_lowercase();
    let pos = cand_lower.find(token_lower)?;
    let pos_penalty = i64::try_from(pos).unwrap_or(80).min(80);
    Some((300 - pos_penalty).max(50))
}

fn domain_boost(strength: UriMatchStrength) -> i64 {
    match strength {
        UriMatchStrength::Exact => 150_000,
        UriMatchStrength::Host => 140_000,
        UriMatchStrength::StartsWith => 130_000,
        UriMatchStrength::BaseDomain => 120_000,
        UriMatchStrength::RegularExpression => 100_000,
    }
}

fn frecency_boost(entry: FrecencyEntry, now_unix_secs: Option<i64>) -> i64 {
    let freq = i64::from(entry.use_count.min(100)) * 50;
    let recency = match now_unix_secs {
        Some(now) if now >= entry.last_used_unix_secs => {
            let age = now - entry.last_used_unix_secs;
            if age <= 3_600 {
                3_000
            } else if age <= 86_400 {
                2_000
            } else if age <= 604_800 {
                1_200
            } else if age <= 2_592_000 {
                600
            } else {
                200
            }
        }
        _ => 200,
    };
    freq + recency
}

fn resolve_folder_name<'a>(
    item: &VaultItem,
    folder_names: &BTreeMap<&'a str, &'a str>,
) -> Option<&'a str> {
    let folder_id = item.folder_id.as_deref()?;
    folder_names.get(folder_id).copied()
}

fn searchable_note_parts(item: &VaultItem) -> Vec<&str> {
    if item.reprompt.unwrap_or(0) != 0 {
        return Vec::new();
    }
    let Some(notes) = &item.notes else {
        return Vec::new();
    };
    let source = notes.expose_secret();
    if item.cipher_type != CipherType::SECURE_NOTE {
        return vec![source];
    }
    let analysis = dotenv::analyze(source);
    match analysis.kind {
        DocumentKind::Ordinary => vec![source],
        DocumentKind::Invalid => Vec::new(),
        DocumentKind::Complete => analysis
            .occurrences
            .into_iter()
            .filter_map(|row| source.get(row.name))
            .collect(),
    }
}

fn best_token_match(
    token: &str,
    item: &VaultItem,
    folder_name: Option<&str>,
    uri_hosts: &[String],
    note_parts: &[&str],
) -> Option<(i64, MatchedField)> {
    let mut best: Option<(i64, MatchedField)> = None;

    let mut consider = |field: MatchedField, weight: i64, raw_score: Option<i64>| {
        if let Some(s) = raw_score {
            let weighted = s * weight;
            best = Some(best.map_or((weighted, field), |(cur_s, cur_f)| {
                if weighted > cur_s {
                    (weighted, field)
                } else {
                    (cur_s, cur_f)
                }
            }));
        }
    };

    consider(MatchedField::Name, 50, fuzzy_score(token, &item.name));

    if let Some(username) = item
        .login
        .as_ref()
        .and_then(|l| l.username.as_deref())
        .or_else(|| item.identity.as_ref().and_then(|id| id.username.as_deref()))
        .or_else(|| item.identity.as_ref().and_then(|id| id.email.as_deref()))
    {
        consider(MatchedField::Username, 28, fuzzy_score(token, username));
    }

    for host in uri_hosts {
        consider(MatchedField::UriHost, 16, fuzzy_score(token, host));
    }

    if let Some(folder) = folder_name {
        consider(MatchedField::Folder, 8, fuzzy_score(token, folder));
    }

    for field in &item.fields {
        if let Some(name) = field.name.as_deref() {
            consider(MatchedField::CustomField, 4, fuzzy_score(token, name));
        }
    }

    for part in note_parts {
        consider(MatchedField::Notes, 1, substring_score(token, part));
    }

    best
}

#[must_use]
pub fn search_items<'a>(items: &'a [VaultItem], request: &SearchQuery<'a>) -> Vec<SearchHit<'a>> {
    let tokens: Vec<String> = request
        .query
        .split_whitespace()
        .map(str::to_lowercase)
        .filter(|t| !t.is_empty())
        .collect();

    let folder_names: BTreeMap<&str, &str> = request
        .folders
        .iter()
        .map(|f| (f.id.as_str(), f.name.as_str()))
        .collect();

    let mut hits = Vec::new();

    for item in items {
        if !request.include_deleted && item.deleted_date.is_some() {
            continue;
        }

        let mut matched_fields = Vec::new();
        let mut total_score: i64 = 0;

        let domain_strength = request
            .context_url
            .and_then(|url| uri::uri_match_strength(item, url, request.default_uri_match_mode));
        let domain_matched = domain_strength.is_some();
        if let Some(strength) = domain_strength {
            total_score += domain_boost(strength);
            matched_fields.push(MatchedField::DomainContext);
        }

        if !tokens.is_empty() {
            let folder_name = resolve_folder_name(item, &folder_names);
            let uri_hosts: Vec<String> = item.login.as_ref().map_or_else(Vec::new, |login| {
                login
                    .uris
                    .iter()
                    .filter_map(|u| u.uri.as_deref())
                    .filter_map(|raw| uri::extract_host(raw).or_else(|| Some(raw.to_owned())))
                    .collect()
            });

            let note_parts = searchable_note_parts(item);
            let mut all_tokens_matched = true;
            for token in &tokens {
                if let Some((token_score, field)) =
                    best_token_match(token, item, folder_name, &uri_hosts, &note_parts)
                {
                    total_score += token_score;
                    if !matched_fields.contains(&field) {
                        matched_fields.push(field);
                    }
                } else {
                    all_tokens_matched = false;
                    break;
                }
            }

            if !all_tokens_matched {
                continue;
            }
        }

        if item.favorite {
            total_score += 2_000;
        }

        if let Some(frecency) = request.frecency
            && let Some(&entry) = frecency.get(&item.id)
        {
            total_score += frecency_boost(entry, request.now_unix_secs);
        }

        hits.push(SearchHit {
            item,
            score: total_score,
            domain_matched,
            matched_fields,
        });
    }

    hits.sort_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then_with(|| b.item.favorite.cmp(&a.item.favorite))
            .then_with(|| a.item.name.to_lowercase().cmp(&b.item.name.to_lowercase()))
            .then_with(|| a.item.id.cmp(&b.item.id))
    });

    hits
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{VaultField, VaultLogin, VaultLoginUri, VaultSecureNote};
    use crate::secret::SecretString;

    fn make_item(id: &str, name: &str) -> VaultItem {
        VaultItem {
            id: id.to_owned(),
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::LOGIN,
            name: name.to_owned(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: Some(VaultLogin::default()),
            secure_note: None,
            card: None,
            identity: None,
            ssh_key: None,
            password_history: Vec::new(),
            collection_ids: Vec::new(),
            revision_date: None,
            creation_date: None,
            deleted_date: None,
        }
    }

    #[test]
    fn domain_context_ranks_matching_items_above_non_matching_even_with_empty_query() {
        let mut github = make_item("1", "GitHub");
        if let Some(login) = github.login.as_mut() {
            login.uris.push(VaultLoginUri {
                uri: Some("https://github.com/login".to_owned()),
                match_type: None,
            });
        }

        let mut gitlab = make_item("2", "GitLab");
        gitlab.favorite = true;
        if let Some(login) = gitlab.login.as_mut() {
            login.uris.push(VaultLoginUri {
                uri: Some("https://gitlab.com".to_owned()),
                match_type: None,
            });
        }

        let items = [gitlab, github];
        let hits = search_items(
            &items,
            &SearchQuery {
                query: "",
                context_url: Some("https://gist.github.com/user"),
                ..Default::default()
            },
        );
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].item.id, "1");
        assert!(hits[0].domain_matched);
        assert!(!hits[1].domain_matched);
    }

    #[test]
    fn field_weight_order_prefers_title_over_username_host_folder_field_notes() {
        let folders = [VaultFolder {
            id: "f1".to_owned(),
            name: "stripe".to_owned(),
            creation_date: None,
            revision_date: None,
        }];

        let title_hit = make_item("title", "Stripe Dashboard");

        let mut user_hit = make_item("user", "Work Account");
        if let Some(login) = user_hit.login.as_mut() {
            login.username = Some("stripe@company.com".to_owned());
        }

        let mut host_hit = make_item("host", "Payment Portal");
        if let Some(login) = host_hit.login.as_mut() {
            login.uris.push(VaultLoginUri {
                uri: Some("https://dashboard.stripe.com".to_owned()),
                match_type: None,
            });
        }

        let mut folder_hit = make_item("folder", "Billing Key");
        folder_hit.folder_id = Some("f1".to_owned());

        let mut field_hit = make_item("field", "Webhook");
        field_hit
            .fields
            .push(VaultField::text("stripe_env", "prod"));

        let mut notes_hit = make_item("notes", "Misc Note");
        notes_hit.notes = Some(SecretString::new("backup for stripe billing"));

        let items = [
            notes_hit, field_hit, folder_hit, host_hit, user_hit, title_hit,
        ];
        let hits = search_items(
            &items,
            &SearchQuery {
                query: "stripe",
                folders: &folders,
                ..Default::default()
            },
        );
        let ids: Vec<&str> = hits.iter().map(|h| h.item.id.as_str()).collect();
        assert_eq!(
            ids,
            vec!["title", "user", "host", "folder", "field", "notes"]
        );
    }

    #[test]
    fn fuzzy_subsequence_and_multi_token_matching_work_across_fields() {
        let mut aws_prod = make_item("1", "AWS Console");
        if let Some(login) = aws_prod.login.as_mut() {
            login.username = Some("prod-admin@acme.io".to_owned());
        }
        let mut aws_dev = make_item("2", "AWS Console");
        if let Some(login) = aws_dev.login.as_mut() {
            login.username = Some("dev@acme.io".to_owned());
        }

        let items = [aws_dev, aws_prod];
        let hits = search_items(
            &items,
            &SearchQuery {
                query: "awsc prod",
                ..Default::default()
            },
        );
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].item.id, "1");
    }

    #[test]
    fn favorites_and_frecency_break_ties_and_boost_frequently_used_items() {
        let alpha = make_item("1", "Server Alpha");
        let mut beta = make_item("2", "Server Beta");
        beta.favorite = true;
        let gamma = make_item("3", "Server Gamma");

        let mut frecency = BTreeMap::new();
        frecency.insert(
            "3".to_owned(),
            FrecencyEntry {
                use_count: 50,
                last_used_unix_secs: 1_700_000_000,
            },
        );

        let items = [alpha, beta, gamma];
        let hits = search_items(
            &items,
            &SearchQuery {
                query: "server",
                frecency: Some(&frecency),
                now_unix_secs: Some(1_700_000_100),
                ..Default::default()
            },
        );
        let ids: Vec<&str> = hits.iter().map(|h| h.item.id.as_str()).collect();
        assert_eq!(ids, vec!["3", "2", "1"]);
    }

    #[test]
    fn deleted_items_are_excluded_unless_requested() {
        let mut trashed = make_item("1", "Old GitHub");
        trashed.deleted_date = Some("2026-01-01T00:00:00Z".to_owned());
        let active = make_item("2", "GitHub");

        let items = [trashed, active];
        let default_hits = search_items(
            &items,
            &SearchQuery {
                query: "github",
                ..Default::default()
            },
        );
        assert_eq!(default_hits.len(), 1);
        assert_eq!(default_hits[0].item.id, "2");

        let with_deleted = search_items(
            &items,
            &SearchQuery {
                query: "github",
                include_deleted: true,
                ..Default::default()
            },
        );
        assert_eq!(with_deleted.len(), 2);
    }

    fn noted_item(id: &str, name: &str, reprompt: Option<u8>, notes: Option<&str>) -> VaultItem {
        let mut item = make_item(id, name);
        item.reprompt = reprompt;
        item.notes = notes.map(SecretString::new);
        item
    }

    fn search_by_query<'a>(items: &'a [VaultItem], query: &'a str) -> Vec<SearchHit<'a>> {
        search_items(
            items,
            &SearchQuery {
                query,
                ..Default::default()
            },
        )
    }

    fn secure_note(source: &str) -> VaultItem {
        let mut item = noted_item("note", "Project", None, Some(source));
        item.cipher_type = CipherType::SECURE_NOTE;
        item.login = None;
        item.secure_note = Some(VaultSecureNote::default());
        item
    }

    #[test]
    fn dotenv_search_matches_only_names_across_assignments_and_metadata() {
        let source = "\u{feff}# header\r\nexport ENGINE_HOST='a\nTOKEN=hidden' # tail\nSTAGE_ID=other\nENGINE_HOST=";
        let mut note = secure_note(source);
        note.folder_id = Some("f".to_owned());
        note.fields
            .push(VaultField::text("Label", "not-searchable"));
        let items = [note];
        let folders = [VaultFolder {
            id: "f".to_owned(),
            name: "Backend".to_owned(),
            creation_date: None,
            revision_date: None,
        }];
        let hits = search_items(
            &items,
            &SearchQuery {
                query: "project backend label host stage_id",
                folders: &folders,
                ..Default::default()
            },
        );
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0].matched_fields,
            [
                MatchedField::Name,
                MatchedField::Folder,
                MatchedField::CustomField,
                MatchedField::Notes,
            ]
        );
        assert_eq!(search_by_query(&items, "engine_host").len(), 1);
        for query in [
            "header",
            "tail",
            "other",
            "token",
            "hidden",
            "export",
            "ENGINE_HOST=",
            "project other",
            "engine_host tail",
            "not-searchable",
        ] {
            assert_eq!(search_by_query(&items, query).len(), 0);
        }
    }

    #[test]
    fn dotenv_scores_do_not_depend_on_values_comments_or_name_offsets_in_source() {
        let items = [
            secure_note("FIRST=x\nSECOND=y"),
            secure_note("# SECOND\nFIRST='longer SECOND'\nSECOND=SECOND"),
        ];
        let hits = search_by_query(&items, "second");
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].score, hits[1].score);
        assert_eq!(hits[0].matched_fields, [MatchedField::Notes]);
        assert_eq!(hits[1].matched_fields, [MatchedField::Notes]);
    }

    #[test]
    fn malformed_and_reprompt_dotenv_bodies_contribute_no_matches() {
        let mut guarded = secure_note("ENGINE_HOST=hidden # comment");
        guarded.reprompt = Some(1);
        let items = [
            guarded,
            secure_note("# comment\nBAD-NAME=hidden"),
            secure_note("ENGINE_HOST=hidden\nBROKEN='open"),
            secure_note("preface\nENGINE_HOST=hidden"),
        ];
        for query in [
            "engine_host",
            "hidden",
            "comment",
            "preface",
            "open",
            "project hidden",
        ] {
            assert_eq!(search_by_query(&items, query).len(), 0);
        }
        assert_eq!(search_by_query(&items, "project").len(), items.len());
    }

    #[test]
    fn prose_and_login_notes_keep_their_substring_search() {
        let items = [
            secure_note("An ordinary message\nwritten in prose"),
            noted_item("login", "Login", None, Some("ENGINE_HOST=example # remark")),
        ];
        for (query, id) in [("ordinary prose", "note"), ("example remark", "login")] {
            let hits = search_by_query(&items, query);
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].item.id, id);
            assert_eq!(hits[0].matched_fields, [MatchedField::Notes]);
        }
    }

    #[test]
    fn reprompt_item_is_not_a_hit_when_only_its_notes_contain_the_query() {
        for reprompt in [1, 2, u8::MAX] {
            let items = [noted_item(
                "r",
                "Misc Note",
                Some(reprompt),
                Some("backup for stripe billing"),
            )];
            assert_eq!(search_by_query(&items, "stripe").len(), 0);
        }
    }

    #[test]
    fn reprompt_item_matched_by_name_has_the_same_score_and_fields_whatever_its_notes_contain() {
        let weak_name = ["s", "t", "r", "i", "p", "e"].join(&"x".repeat(10));
        for name in ["Stripe Dashboard", weak_name.as_str()] {
            let without_notes = [noted_item("r", name, Some(1), None)];
            let baseline = search_by_query(&without_notes, "stripe");
            assert_eq!(baseline.len(), 1);
            assert_eq!(baseline[0].matched_fields, vec![MatchedField::Name]);

            for notes in ["unrelated text", "stripe recovery codes"] {
                let items = [noted_item("r", name, Some(1), Some(notes))];
                let hits = search_by_query(&items, "stripe");
                assert_eq!(hits.len(), 1);
                assert_eq!(hits[0].score, baseline[0].score);
                assert_eq!(hits[0].matched_fields, baseline[0].matched_fields);
            }
        }
    }

    #[test]
    fn reprompt_item_is_not_a_hit_when_any_query_token_matches_only_its_notes() {
        let reprompt = [noted_item("r", "GitHub", Some(1), Some("recovery codes"))];
        assert_eq!(search_by_query(&reprompt, "github").len(), 1);
        assert_eq!(search_by_query(&reprompt, "github recovery").len(), 0);
        assert_eq!(search_by_query(&reprompt, "recovery github").len(), 0);
        assert_eq!(search_by_query(&reprompt, "recovery codes").len(), 0);

        let plain = [noted_item("p", "GitHub", Some(0), Some("recovery codes"))];
        assert_eq!(search_by_query(&plain, "github recovery").len(), 1);
        assert_eq!(search_by_query(&plain, "recovery github").len(), 1);
    }

    #[test]
    fn item_without_reprompt_still_matches_by_notes() {
        for reprompt in [None, Some(0)] {
            let items = [noted_item(
                "p",
                "Misc Note",
                reprompt,
                Some("backup for stripe billing"),
            )];
            let hits = search_by_query(&items, "stripe");
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].matched_fields, vec![MatchedField::Notes]);
        }
    }
}
