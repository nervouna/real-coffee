use crate::error::CoreError;
use url::{Host, Url};

pub fn normalize_rp_id(rp_id: &str) -> Result<String, CoreError> {
    let trimmed = rp_id.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput("RP ID cannot be empty".to_owned()));
    }
    let stripped = trimmed.strip_suffix('.').unwrap_or(trimmed);
    if stripped.is_empty()
        || stripped.starts_with('.')
        || stripped.contains("..")
        || stripped.bytes().any(|b| b.is_ascii_whitespace())
    {
        return Err(CoreError::InvalidInput("invalid RP ID".to_owned()));
    }
    match Host::parse(stripped) {
        Ok(Host::Domain(domain)) => Ok(domain),
        _ => Err(CoreError::InvalidInput(
            "RP ID must be a valid domain name".to_owned(),
        )),
    }
}

#[must_use]
pub fn is_registrable_domain_suffix(candidate_rp_id: &str, host: &str) -> bool {
    if candidate_rp_id == host {
        return true;
    }
    let Some(prefix) = host.strip_suffix(candidate_rp_id) else {
        return false;
    };
    if !prefix.ends_with('.') {
        return false;
    }
    psl::domain_str(candidate_rp_id).is_some()
}

#[must_use]
pub fn rp_id_matches(stored_rp_id: &str, query_rp_id: &str) -> bool {
    let (Ok(stored), Ok(query)) = (normalize_rp_id(stored_rp_id), normalize_rp_id(query_rp_id))
    else {
        return false;
    };
    is_registrable_domain_suffix(&stored, &query)
}

pub fn validate_rp_id_for_origin(rp_id: &str, origin: &str) -> Result<String, CoreError> {
    let norm_rp_id = normalize_rp_id(rp_id)?;
    let trimmed_origin = origin.trim();
    if trimmed_origin.is_empty() {
        return Err(CoreError::InvalidInput("origin cannot be empty".to_owned()));
    }
    let url = Url::parse(trimmed_origin)
        .map_err(|_| CoreError::InvalidInput("invalid WebAuthn origin".to_owned()))?;
    let host = url
        .host_str()
        .ok_or_else(|| CoreError::InvalidInput("origin missing host".to_owned()))?;
    let norm_host = normalize_rp_id(host)?;
    let scheme = url.scheme();
    let scheme_allowed = scheme.eq_ignore_ascii_case("https")
        || (scheme.eq_ignore_ascii_case("http") && norm_host == "localhost");
    if !scheme_allowed {
        return Err(CoreError::InvalidInput(
            "origin must use https or http://localhost".to_owned(),
        ));
    }
    if !is_registrable_domain_suffix(&norm_rp_id, &norm_host) {
        return Err(CoreError::InvalidInput(
            "RP ID is not a valid registrable domain suffix of origin".to_owned(),
        ));
    }
    Ok(norm_rp_id)
}
