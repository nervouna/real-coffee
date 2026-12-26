use std::collections::BTreeSet;
use std::ops::Range;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DocumentKind {
    Ordinary,
    Invalid,
    Complete,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiagnosticKind {
    MissingAssignment,
    InvalidName,
    UnterminatedQuote,
    UnexpectedSuffix,
    DuplicateName,
}

#[derive(Debug)]
pub struct Diagnostic {
    pub line: usize,
    pub kind: DiagnosticKind,
}

#[derive(Debug)]
pub struct Occurrence {
    pub line: usize,
    pub export_prefix: Option<Range<usize>>,
    pub name: Range<usize>,
    pub equals: Range<usize>,
    pub value_token: Range<usize>,
    pub value: Range<usize>,
}

#[derive(Debug)]
pub struct Analysis {
    pub kind: DocumentKind,
    pub occurrences: Vec<Occurrence>,
    pub comments: Vec<Range<usize>>,
    pub diagnostics: Vec<Diagnostic>,
}

const SPACE: [char; 2] = [' ', '\t'];

struct Line<'a> {
    number: usize,
    start: usize,
    text: &'a str,
}

impl Line<'_> {
    fn end(&self) -> usize {
        self.start + self.text.len()
    }
}

fn lines(source: &str) -> impl Iterator<Item = Line<'_>> {
    let content = source.strip_prefix('\u{feff}').unwrap_or(source);
    let mut offset = source.len() - content.len();
    content
        .split_inclusive('\n')
        .enumerate()
        .map(move |(index, raw)| {
            let start = offset;
            offset += raw.len();
            let text = raw
                .strip_suffix("\r\n")
                .or_else(|| raw.strip_suffix('\n'))
                .unwrap_or(raw);
            Line {
                number: index + 1,
                start,
                text,
            }
        })
}

fn valid_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    matches!(bytes.next(), Some(b'A'..=b'Z' | b'a'..=b'z' | b'_'))
        && bytes.all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

fn unescaped(text: &str, delimiter: char) -> Option<usize> {
    let mut chars = text.char_indices();
    while let Some((index, ch)) = chars.next() {
        if ch == delimiter {
            return Some(index);
        }
        if ch == '\\' {
            chars.next();
        }
    }
    None
}

fn value_token<'a>(
    mut line: Line<'a>,
    lines: &mut impl Iterator<Item = Line<'a>>,
    comments: &mut Vec<Range<usize>>,
) -> Result<Range<usize>, Diagnostic> {
    let opening_line = line.number;
    let Some(quote @ ('\'' | '"')) = line.text.chars().next() else {
        let mut value = line.text;
        if let Some(index) = unescaped(value, '#') {
            comments.push(line.start + index..line.end());
            value = &value[..index];
        }
        return Ok(line.start..line.start + value.trim_end_matches(SPACE).len());
    };

    let start = line.start;
    let mut skip = 1;
    loop {
        if let Some(index) = unescaped(&line.text[skip..], quote) {
            let end = skip + index + 1;
            let suffix = line.text[end..].trim_start_matches(SPACE);
            if suffix.starts_with('#') {
                comments.push(line.end() - suffix.len()..line.end());
            } else if !suffix.is_empty() {
                return Err(Diagnostic {
                    line: line.number,
                    kind: DiagnosticKind::UnexpectedSuffix,
                });
            }
            return Ok(start..line.start + end);
        }
        line = lines.next().ok_or(Diagnostic {
            line: opening_line,
            kind: DiagnosticKind::UnterminatedQuote,
        })?;
        skip = 0;
    }
}

fn assignment<'a>(
    line: &Line<'a>,
    lines: &mut impl Iterator<Item = Line<'a>>,
    comments: &mut Vec<Range<usize>>,
) -> Result<Occurrence, Diagnostic> {
    let Some((left, right)) = line
        .text
        .split_once('=')
        .filter(|(left, _)| !left.contains('#'))
    else {
        return Err(Diagnostic {
            line: line.number,
            kind: DiagnosticKind::MissingAssignment,
        });
    };
    let head = left.trim_end_matches(SPACE);
    let name = head
        .strip_prefix("export")
        .filter(|tail| tail.starts_with(SPACE))
        .map_or(head, |tail| tail.trim_start_matches(SPACE));
    if !valid_name(name) {
        return Err(Diagnostic {
            line: line.number,
            kind: DiagnosticKind::InvalidName,
        });
    }

    let text = right.trim_start_matches(SPACE);
    let value_line = Line {
        number: line.number,
        start: line.end() - text.len(),
        text,
    };
    let token = value_token(value_line, lines, comments)?;
    let value = if text.starts_with(['\'', '"']) {
        token.start + 1..token.end - 1
    } else {
        token.clone()
    };
    let equals = line.start + left.len();
    let name_end = line.start + head.len();
    Ok(Occurrence {
        line: line.number,
        export_prefix: (name != head).then_some(line.start..line.start + "export".len()),
        name: name_end - name.len()..name_end,
        equals: equals..equals + 1,
        value_token: token,
        value,
    })
}

#[must_use]
pub fn analyze(source: &str) -> Analysis {
    let mut lines = lines(source);
    let mut occurrences = Vec::new();
    let mut diagnostics = Vec::new();
    let mut comments = Vec::new();
    let mut names = BTreeSet::new();
    let mut candidate = false;
    while let Some(mut line) = lines.next() {
        let text = line.text.trim_start_matches(SPACE);
        if text.is_empty() {
            continue;
        }
        line.start = line.end() - text.len();
        line.text = text;
        if text.starts_with('#') {
            comments.push(line.start..line.end());
            continue;
        }

        match assignment(&line, &mut lines, &mut comments) {
            Ok(row) => {
                candidate = true;
                if !names.insert(&source[row.name.clone()]) {
                    diagnostics.push(Diagnostic {
                        line: line.number,
                        kind: DiagnosticKind::DuplicateName,
                    });
                }
                occurrences.push(row);
            }
            Err(diagnostic) => {
                candidate |= diagnostic.kind != DiagnosticKind::MissingAssignment
                    || text
                        .strip_prefix("export")
                        .is_some_and(|tail| tail.starts_with(SPACE));
                diagnostics.push(diagnostic);
            }
        }
    }

    let kind = if !candidate {
        diagnostics.clear();
        DocumentKind::Ordinary
    } else if diagnostics
        .iter()
        .any(|d| d.kind != DiagnosticKind::DuplicateName)
    {
        DocumentKind::Invalid
    } else {
        DocumentKind::Complete
    };
    Analysis {
        kind,
        occurrences,
        comments,
        diagnostics,
    }
}
