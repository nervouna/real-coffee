use crate::error::CoreError;
use std::fmt;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::str::FromStr;
use url::{Host, Url};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ServerUrl(Url);

impl ServerUrl {
    pub fn parse(raw: &str) -> Result<Self, CoreError> {
        Self::parse_with_policy(raw, false)
    }

    pub fn parse_loopback_http(raw: &str) -> Result<Self, CoreError> {
        Self::parse_with_policy(raw, true)
    }

    fn parse_with_policy(raw: &str, allow_loopback_http: bool) -> Result<Self, CoreError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(CoreError::InvalidInput(
                "server URL cannot be empty".to_owned(),
            ));
        }

        let url = Url::parse(trimmed)
            .map_err(|err| CoreError::InvalidInput(format!("invalid server URL: {err}")))?;

        if url.cannot_be_a_base() || !url.has_host() {
            return Err(CoreError::InvalidInput(
                "server URL must include a valid host".to_owned(),
            ));
        }

        if !url.username().is_empty() || url.password().is_some() {
            return Err(CoreError::InvalidInput(
                "server URL must not contain embedded credentials".to_owned(),
            ));
        }

        if url.query().is_some() || url.fragment().is_some() {
            return Err(CoreError::InvalidInput(
                "server URL must not contain a query or fragment".to_owned(),
            ));
        }

        match url.scheme() {
            "https" => Ok(Self(url)),
            "http" => {
                if allow_loopback_http && is_loopback_host(url.host().as_ref()) {
                    Ok(Self(url))
                } else if allow_loopback_http {
                    Err(CoreError::InvalidInput(
                        "HTTP server URL is only permitted for loopback hosts (127.0.0.1, localhost, [::1])".to_owned(),
                    ))
                } else {
                    Err(CoreError::InvalidInput(
                        "server URL must use HTTPS".to_owned(),
                    ))
                }
            }
            other => Err(CoreError::InvalidInput(format!(
                "unsupported server URL scheme: {other}"
            ))),
        }
    }

    #[must_use]
    pub fn is_https(&self) -> bool {
        self.0.scheme() == "https"
    }

    #[must_use]
    pub fn is_loopback_http(&self) -> bool {
        self.0.scheme() == "http" && is_loopback_host(self.0.host().as_ref())
    }

    #[must_use]
    pub fn as_url(&self) -> &Url {
        &self.0
    }

    #[must_use]
    pub fn as_str(&self) -> &str {
        self.0.as_str()
    }

    pub fn endpoint(&self, segments: &[&str]) -> Result<Url, CoreError> {
        let mut url = self.0.clone();
        {
            let mut path_segments = url.path_segments_mut().map_err(|()| {
                CoreError::InvalidInput("server URL cannot be used as a base".to_owned())
            })?;
            path_segments.pop_if_empty();
            for segment in segments {
                path_segments.push(segment);
            }
        }
        Ok(url)
    }
}

fn is_loopback_host(host: Option<&Host<&str>>) -> bool {
    match host {
        Some(Host::Ipv4(ip)) => *ip == Ipv4Addr::LOCALHOST,
        Some(Host::Ipv6(ip)) => *ip == Ipv6Addr::LOCALHOST,
        Some(Host::Domain(domain)) => domain.eq_ignore_ascii_case("localhost"),
        None => false,
    }
}

impl fmt::Display for ServerUrl {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.0.as_str())
    }
}

impl FromStr for ServerUrl {
    type Err = CoreError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::parse(s)
    }
}
