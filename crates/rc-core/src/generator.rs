use crate::error::CoreError;
use crate::secret::SecretString;
use std::sync::LazyLock;
use zeroize::Zeroizing;

const UPPERCASE_ALL: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const UPPERCASE_UNAMBIGUOUS: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ";
const LOWERCASE_ALL: &[u8] = b"abcdefghijklmnopqrstuvwxyz";
const LOWERCASE_UNAMBIGUOUS: &[u8] = b"abcdefghijkmnopqrstuvwxyz";
const DIGITS_ALL: &[u8] = b"0123456789";
const DIGITS_UNAMBIGUOUS: &[u8] = b"23456789";
const SYMBOLS_POOL: &[u8] = b"!@#$%^&*";

static EFF_WORDS: LazyLock<Vec<&'static str>> = LazyLock::new(|| {
    include_str!("eff_large_wordlist.txt")
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect()
});

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CharClassRule {
    pub enabled: bool,
    pub min_count: usize,
}

impl CharClassRule {
    #[must_use]
    pub const fn new(enabled: bool, min_count: usize) -> Self {
        Self { enabled, min_count }
    }

    #[must_use]
    pub const fn optional() -> Self {
        Self {
            enabled: true,
            min_count: 0,
        }
    }

    #[must_use]
    pub const fn at_least(min_count: usize) -> Self {
        Self {
            enabled: true,
            min_count,
        }
    }

    #[must_use]
    pub const fn disabled() -> Self {
        Self {
            enabled: false,
            min_count: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasswordOptions {
    pub length: usize,
    pub uppercase: CharClassRule,
    pub lowercase: CharClassRule,
    pub digits: CharClassRule,
    pub symbols: CharClassRule,
    pub exclude_ambiguous: bool,
}

impl Default for PasswordOptions {
    fn default() -> Self {
        Self {
            length: 20,
            uppercase: CharClassRule::optional(),
            lowercase: CharClassRule::optional(),
            digits: CharClassRule::optional(),
            symbols: CharClassRule::optional(),
            exclude_ambiguous: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PassphraseOptions {
    pub word_count: usize,
    pub separator: String,
    pub capitalize: bool,
    pub include_number: bool,
}

impl Default for PassphraseOptions {
    fn default() -> Self {
        Self {
            word_count: 6,
            separator: "-".to_owned(),
            capitalize: false,
            include_number: false,
        }
    }
}

#[must_use]
pub fn eff_wordlist_len() -> usize {
    EFF_WORDS.len()
}

fn uniform_index(bound: usize) -> Result<usize, CoreError> {
    if bound == 0 {
        return Err(CoreError::InvalidInput(
            "random bound must be non-zero".to_owned(),
        ));
    }
    if bound == 1 {
        return Ok(0);
    }
    let bound_u64 = u64::try_from(bound)
        .map_err(|_| CoreError::InvalidInput("random bound overflow".to_owned()))?;
    let limit = u64::MAX - (u64::MAX % bound_u64);
    let mut bytes = [0_u8; 8];
    loop {
        getrandom::fill(&mut bytes)
            .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
        let candidate = u64::from_le_bytes(bytes);
        if candidate < limit {
            return usize::try_from(candidate % bound_u64)
                .map_err(|_| CoreError::InvalidInput("random index overflow".to_owned()));
        }
    }
}

fn pick_byte(pool: &[u8]) -> Result<u8, CoreError> {
    let idx = uniform_index(pool.len())?;
    pool.get(idx)
        .copied()
        .ok_or_else(|| CoreError::Crypto("pool index out of bounds".to_owned()))
}

fn validate_rule(rule: CharClassRule, name: &str) -> Result<usize, CoreError> {
    if !rule.enabled && rule.min_count > 0 {
        return Err(CoreError::InvalidInput(format!(
            "{name} min_count cannot be positive when disabled"
        )));
    }
    Ok(if rule.enabled { rule.min_count } else { 0 })
}

pub fn generate_password(options: &PasswordOptions) -> Result<SecretString, CoreError> {
    if options.length == 0 {
        return Err(CoreError::InvalidInput(
            "password length must be at least 1".to_owned(),
        ));
    }

    let min_upper = validate_rule(options.uppercase, "uppercase")?;
    let min_lower = validate_rule(options.lowercase, "lowercase")?;
    let min_digits = validate_rule(options.digits, "digits")?;
    let min_symbols = validate_rule(options.symbols, "symbols")?;

    let upper_pool = if options.exclude_ambiguous {
        UPPERCASE_UNAMBIGUOUS
    } else {
        UPPERCASE_ALL
    };
    let lower_pool = if options.exclude_ambiguous {
        LOWERCASE_UNAMBIGUOUS
    } else {
        LOWERCASE_ALL
    };
    let digit_pool = if options.exclude_ambiguous {
        DIGITS_UNAMBIGUOUS
    } else {
        DIGITS_ALL
    };

    let active_pools: [(bool, usize, &[u8]); 4] = [
        (options.uppercase.enabled, min_upper, upper_pool),
        (options.lowercase.enabled, min_lower, lower_pool),
        (options.digits.enabled, min_digits, digit_pool),
        (options.symbols.enabled, min_symbols, SYMBOLS_POOL),
    ];

    let mut combined = Vec::new();
    let mut required_total: usize = 0;

    for &(enabled, min_count, pool) in &active_pools {
        if enabled {
            combined.extend_from_slice(pool);
            required_total = required_total
                .checked_add(min_count)
                .ok_or_else(|| CoreError::InvalidInput("min_count sum overflow".to_owned()))?;
        }
    }

    if combined.is_empty() {
        return Err(CoreError::InvalidInput(
            "at least one character class must be enabled".to_owned(),
        ));
    }
    if required_total > options.length {
        return Err(CoreError::InvalidInput(
            "sum of minimum character counts exceeds password length".to_owned(),
        ));
    }

    let mut buf = Zeroizing::new(Vec::with_capacity(options.length));
    for &(enabled, min_count, pool) in &active_pools {
        if enabled {
            for _ in 0..min_count {
                buf.push(pick_byte(pool)?);
            }
        }
    }

    while buf.len() < options.length {
        buf.push(pick_byte(&combined)?);
    }

    for i in (1..buf.len()).rev() {
        let j = uniform_index(i + 1)?;
        buf.swap(i, j);
    }

    let raw = String::from_utf8(buf.to_vec())
        .map_err(|_| CoreError::Crypto("generated password is not valid UTF-8".to_owned()))?;
    Ok(SecretString::from(raw))
}

fn capitalize_ascii(word: &str) -> String {
    let mut chars = word.chars();
    match chars.next() {
        Some(first) => {
            let mut out = String::with_capacity(word.len());
            out.push(first.to_ascii_uppercase());
            out.push_str(chars.as_str());
            out
        }
        None => String::new(),
    }
}

pub fn generate_passphrase(options: &PassphraseOptions) -> Result<SecretString, CoreError> {
    if options.word_count == 0 {
        return Err(CoreError::InvalidInput(
            "passphrase word_count must be at least 1".to_owned(),
        ));
    }

    let words = &*EFF_WORDS;
    if words.is_empty() {
        return Err(CoreError::Crypto("EFF wordlist is empty".to_owned()));
    }

    let mut chosen: Vec<String> = Vec::with_capacity(options.word_count);
    for _ in 0..options.word_count {
        let idx = uniform_index(words.len())?;
        let word = words
            .get(idx)
            .ok_or_else(|| CoreError::Crypto("wordlist index out of bounds".to_owned()))?;
        if options.capitalize {
            chosen.push(capitalize_ascii(word));
        } else {
            chosen.push((*word).to_owned());
        }
    }

    if options.include_number {
        let target_idx = uniform_index(options.word_count)?;
        let digit = u8::try_from(uniform_index(10)?)
            .map_err(|_| CoreError::Crypto("digit conversion overflow".to_owned()))?;
        if let Some(target) = chosen.get_mut(target_idx) {
            target.push(char::from(b'0' + digit));
        }
    }

    let joined = Zeroizing::new(chosen.join(&options.separator));
    for word in &mut chosen {
        zeroize::Zeroize::zeroize(word);
    }

    Ok(SecretString::new(joined.as_str()))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SYMBOLS: &str = "!@#$%^&*";
    const AMBIGUOUS: [char; 5] = ['0', 'O', '1', 'l', 'I'];

    #[test]
    fn eff_wordlist_contains_7776_words() {
        assert_eq!(eff_wordlist_len(), 7777);
    }

    #[test]
    fn password_generator_respects_length_min_counts_and_exclude_ambiguous() {
        let opts = PasswordOptions {
            length: 24,
            uppercase: CharClassRule::at_least(3),
            lowercase: CharClassRule::at_least(4),
            digits: CharClassRule::at_least(3),
            symbols: CharClassRule::at_least(2),
            exclude_ambiguous: true,
        };

        for _ in 0..20 {
            let pw = generate_password(&opts).unwrap();
            let s = pw.expose_secret();
            assert_eq!(s.chars().count(), 24);
            assert!(!s.chars().any(|c| AMBIGUOUS.contains(&c)));

            let upper = s.chars().filter(char::is_ascii_uppercase).count();
            let lower = s.chars().filter(char::is_ascii_lowercase).count();
            let digit = s.chars().filter(char::is_ascii_digit).count();
            let sym = s.chars().filter(|c| SYMBOLS.contains(*c)).count();

            assert!(upper >= 3);
            assert!(lower >= 4);
            assert!(digit >= 3);
            assert!(sym >= 2);
            assert_eq!(upper + lower + digit + sym, 24);
        }
    }

    #[test]
    fn password_generator_rejects_impossible_constraints() {
        let zero_len = PasswordOptions {
            length: 0,
            ..Default::default()
        };
        assert!(matches!(
            generate_password(&zero_len),
            Err(CoreError::InvalidInput(_))
        ));

        let no_classes = PasswordOptions {
            length: 12,
            uppercase: CharClassRule::disabled(),
            lowercase: CharClassRule::disabled(),
            digits: CharClassRule::disabled(),
            symbols: CharClassRule::disabled(),
            exclude_ambiguous: false,
        };
        assert!(matches!(
            generate_password(&no_classes),
            Err(CoreError::InvalidInput(_))
        ));

        let min_exceeds_len = PasswordOptions {
            length: 5,
            uppercase: CharClassRule::at_least(3),
            lowercase: CharClassRule::at_least(3),
            ..Default::default()
        };
        assert!(matches!(
            generate_password(&min_exceeds_len),
            Err(CoreError::InvalidInput(_))
        ));

        let disabled_with_min = PasswordOptions {
            length: 10,
            symbols: CharClassRule::new(false, 1),
            ..Default::default()
        };
        assert!(matches!(
            generate_password(&disabled_with_min),
            Err(CoreError::InvalidInput(_))
        ));
    }

    #[test]
    fn passphrase_generator_respects_word_count_separator_capitalize_and_number() {
        let opts = PassphraseOptions {
            word_count: 5,
            separator: ".".to_owned(),
            capitalize: true,
            include_number: true,
        };

        let phrase = generate_passphrase(&opts).unwrap();
        let raw = phrase.expose_secret();
        let parts: Vec<&str> = raw.split('.').collect();
        assert_eq!(parts.len(), 5);
        for part in &parts {
            let first = part.chars().next().unwrap();
            assert!(first.is_ascii_uppercase());
        }
        let digit_words = parts
            .iter()
            .filter(|w| w.chars().last().is_some_and(|c| c.is_ascii_digit()))
            .count();
        assert_eq!(digit_words, 1);

        let a = generate_passphrase(&PassphraseOptions::default()).unwrap();
        let b = generate_passphrase(&PassphraseOptions::default()).unwrap();
        assert_ne!(a, b);
        let defaults = PassphraseOptions::default();
        assert_eq!(defaults.word_count, 6);
        assert_eq!(defaults.separator, "-");
        let dotted = generate_passphrase(&PassphraseOptions {
            separator: ".".to_owned(),
            ..PassphraseOptions::default()
        })
        .unwrap();
        assert_eq!(dotted.expose_secret().split('.').count(), 6);
    }

    #[test]
    fn passphrase_generator_rejects_zero_words() {
        let opts = PassphraseOptions {
            word_count: 0,
            ..Default::default()
        };
        assert!(matches!(
            generate_passphrase(&opts),
            Err(CoreError::InvalidInput(_))
        ));
    }
}
