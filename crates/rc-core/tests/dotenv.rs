use rc_core::dotenv::{DiagnosticKind, DocumentKind, analyze};

#[test]
fn ordinary_notes_have_no_diagnostics() {
    for source in [
        "",
        "  \n\t",
        "# A=B\n  # more",
        "\u{feff}# 你好\r\n",
        "ordinary prose\nnext line",
    ] {
        let result = analyze(source);
        assert_eq!(result.kind, DocumentKind::Ordinary);
        assert!(result.occurrences.is_empty());
        assert!(result.diagnostics.is_empty());
    }
}

#[test]
fn one_assignment_is_sufficient_and_export_can_be_a_name() {
    for key in ["_", "A", "_b9", "export", "exported"] {
        let source = format!(" {key} \t=  # empty");
        let result = analyze(&source);
        assert_eq!(result.kind, DocumentKind::Complete);
        let row = &result.occurrences[0];
        assert!(row.export_prefix.is_none());
        assert_eq!(&source[row.name.clone()], key);
        assert_eq!(&source[row.equals.clone()], "=");
        assert!(row.value.is_empty());
        assert_eq!(row.value_token, row.value);
        assert_eq!(&source[result.comments[0].clone()], "# empty");
    }
}

#[test]
fn invalid_names_and_incomplete_candidates_report_the_offending_line() {
    for name in ["", "0A", "BAD-NAME", "A.B", "T WO", "日本語", "export 1"] {
        let result = analyze(&format!("# header\r\n{name}=value"));
        assert_eq!(result.kind, DocumentKind::Invalid);
        assert_eq!(result.diagnostics[0].line, 2);
        assert_eq!(result.diagnostics[0].kind, DiagnosticKind::InvalidName);
    }

    let result = analyze("export NO_EQUALS");
    assert_eq!(result.kind, DocumentKind::Invalid);
    assert_eq!(
        result.diagnostics[0].kind,
        DiagnosticKind::MissingAssignment
    );
}

#[test]
fn prose_and_bad_quoted_values_prevent_qualification_but_keep_valid_rows() {
    let source = "prose\nA=one\nB='a\nb' junk\nC=three\nmore prose\nD=\"open\nE=hidden";
    let result = analyze(source);
    assert_eq!(result.kind, DocumentKind::Invalid);
    let rows: Vec<_> = result.occurrences.iter().map(|row| row.line).collect();
    assert_eq!(rows, [2, 5]);
    let issues: Vec<_> = result
        .diagnostics
        .iter()
        .map(|d| (d.line, d.kind))
        .collect();
    assert_eq!(
        issues,
        [
            (1, DiagnosticKind::MissingAssignment),
            (4, DiagnosticKind::UnexpectedSuffix),
            (6, DiagnosticKind::MissingAssignment),
            (7, DiagnosticKind::UnterminatedQuote),
        ]
    );
}

#[test]
fn duplicates_are_case_sensitive_and_preserve_order() {
    let source = "A=one\na=two\nexport A='three'\nA=";
    let result = analyze(source);
    assert_eq!(result.kind, DocumentKind::Complete);
    let values: Vec<_> = result
        .occurrences
        .iter()
        .map(|row| &source[row.value.clone()])
        .collect();
    assert_eq!(values, ["one", "two", "three", ""]);
    let issues: Vec<_> = result
        .diagnostics
        .iter()
        .map(|d| (d.line, d.kind))
        .collect();
    assert_eq!(
        issues,
        [
            (3, DiagnosticKind::DuplicateName),
            (4, DiagnosticKind::DuplicateName)
        ]
    );
}

#[test]
fn escapes_protect_delimiters_without_decoding_or_expansion() {
    let source = r##"A = "a\"#b=c\\" # one
B='it\'s # here' # two
C=${HOST}=$(command) \#tag  # three
D=""# four"##;
    let result = analyze(source);
    assert_eq!(result.kind, DocumentKind::Complete);
    let values: Vec<_> = result
        .occurrences
        .iter()
        .map(|row| &source[row.value.clone()])
        .collect();
    assert_eq!(
        values,
        [
            r##"a\"#b=c\\"##,
            r"it\'s # here",
            r"${HOST}=$(command) \#tag",
            ""
        ]
    );
    let comments: Vec<_> = result
        .comments
        .iter()
        .map(|range| &source[range.clone()])
        .collect();
    assert_eq!(comments, ["# one", "# two", "# three", "# four"]);
}

#[test]
fn spans_preserve_multiline_source_and_distinguish_copy_forms() {
    let source = "\u{feff}  # header\r\n  export\t _K1 \t=  ' a\r\n# b\nc=🍵 ' \t# tail\r\nZ=z\n";
    let result = analyze(source);
    assert_eq!(result.kind, DocumentKind::Complete);
    let row = &result.occurrences[0];
    assert_eq!(row.line, 2);
    assert_eq!(result.occurrences[1].line, 5);
    assert_eq!(&source[row.export_prefix.clone().unwrap()], "export");
    assert_eq!(&source[row.value.clone()], " a\r\n# b\nc=🍵 ");
    let assignment = [
        &source[row.name.clone()],
        &source[row.equals.clone()],
        &source[row.value_token.clone()],
    ]
    .concat();
    assert_eq!(assignment, "_K1=' a\r\n# b\nc=🍵 '");
    assert_eq!(&source[result.comments[0].clone()], "# header");
    assert_eq!(&source[result.comments[1].clone()], "# tail");
    let token = row.value_token.clone();
    let preserved = [
        &source[..token.start],
        &source[token.clone()],
        &source[token.end..],
    ]
    .concat();
    assert_eq!(preserved.as_bytes(), source.as_bytes());
}

#[test]
fn debug_and_diagnostics_do_not_echo_input() {
    let result = analyze(
        "TEST_KEY=test-value # test-comment\nTEST_KEY='test-other'\nTEST_BROKEN=\"test-open",
    );
    let debug = format!("{result:?}");
    for marker in [
        "TEST_KEY",
        "test-value",
        "test-comment",
        "test-other",
        "TEST_BROKEN",
        "test-open",
    ] {
        assert!(!debug.contains(marker));
    }
}
