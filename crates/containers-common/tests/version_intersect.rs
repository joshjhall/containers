//! Tests for [`Constraint::intersect`] — combining constraints, empty
//! intersections, and style mismatches.

use containers_common::version::{Constraint, IntersectError, Version, VersionStyle};

fn ver(s: &str) -> Version {
    Version::parse(s, VersionStyle::Semver).unwrap()
}

fn cn(s: &str) -> Constraint {
    Constraint::parse(s, VersionStyle::Semver).unwrap()
}

#[test]
fn intersect_overlapping_ranges_narrows_to_inner_bounds() {
    // >=1.7,<2.0 ∩ >=1.8.5,<3.0 should match 1.9.0 but reject the
    // boundaries that fall outside either operand.
    let combined = cn(">=1.7, <2.0").intersect(&cn(">=1.8.5, <3.0")).unwrap();
    assert!(combined.matches(&ver("1.8.5")));
    assert!(combined.matches(&ver("1.9.0")));
    assert!(!combined.matches(&ver("1.8.0")));
    assert!(!combined.matches(&ver("2.0.0")));
    assert!(!combined.matches(&ver("3.0.0")));
}

#[test]
fn intersect_with_any_returns_other() {
    let lhs = cn(">=1.0");
    let rhs = cn("*");
    let combined = lhs.intersect(&rhs).unwrap();
    assert_eq!(combined, lhs);
    let combined2 = rhs.intersect(&lhs).unwrap();
    assert_eq!(combined2, lhs);
}

#[test]
fn empty_intersection_returns_loud_error() {
    let err = cn(">=2.0").intersect(&cn("<1.0")).unwrap_err();
    let IntersectError::Empty { left, right } = err else {
        panic!("expected Empty, got {err:?}");
    };
    assert!(left.contains(">=2.0"), "left should contain operand: {left}");
    assert!(right.contains("<1.0"), "right should contain operand: {right}");
}

#[test]
fn empty_intersection_for_disjoint_ranges() {
    assert!(matches!(
        cn(">=2.0, <3.0").intersect(&cn(">=4.0, <5.0")).unwrap_err(),
        IntersectError::Empty { .. }
    ));
}

#[test]
fn intersect_pin_with_compatible_range() {
    let combined = cn("=1.5.0").intersect(&cn(">=1.0, <2.0")).unwrap();
    assert!(combined.matches(&ver("1.5.0")));
    assert!(!combined.matches(&ver("1.4.0")));
}

#[test]
fn intersect_pin_with_incompatible_range_is_empty() {
    assert!(matches!(
        cn("=1.5.0").intersect(&cn(">=2.0")).unwrap_err(),
        IntersectError::Empty { .. }
    ));
}

#[test]
fn intersect_caret_with_minimum() {
    // ^1.2.3 := >=1.2.3, <2.0.0; ∩ >=1.5 = >=1.5, <2.0.0
    let combined = cn("^1.2.3").intersect(&cn(">=1.5")).unwrap();
    assert!(combined.matches(&ver("1.5.0")));
    assert!(combined.matches(&ver("1.99.99")));
    assert!(!combined.matches(&ver("1.4.0")));
    assert!(!combined.matches(&ver("2.0.0")));
}

#[test]
fn intersect_two_caret_ranges_disjoint() {
    // ^1.0 := >=1.0, <2.0; ^2.0 := >=2.0, <3.0; disjoint at 2.0
    assert!(matches!(cn("^1.0").intersect(&cn("^2.0")).unwrap_err(), IntersectError::Empty { .. }));
}

#[test]
fn intersect_two_pins_same_version_succeeds() {
    let combined = cn("=1.5.0").intersect(&cn("=1.5.0")).unwrap();
    assert!(combined.matches(&ver("1.5.0")));
}

#[test]
fn intersect_two_pins_differing_versions_is_empty() {
    assert!(matches!(
        cn("=1.5.0").intersect(&cn("=1.6.0")).unwrap_err(),
        IntersectError::Empty { .. }
    ));
}

/// Asserts that `a` and `b` intersect in either order, and that `witness`
/// satisfies the combined constraint.
fn assert_overlap(a: &str, b: &str, witness: &str) {
    for (l, r) in [(a, b), (b, a)] {
        let combined =
            cn(l).intersect(&cn(r)).unwrap_or_else(|e| panic!("{l} and {r} should overlap: {e}"));
        assert!(combined.matches(&ver(witness)), "{witness} should satisfy {l} and {r}");
    }
}

/// Asserts that `a` and `b` have an empty intersection in either order.
fn assert_conflict(a: &str, b: &str) {
    for (l, r) in [(a, b), (b, a)] {
        assert!(
            matches!(cn(l).intersect(&cn(r)), Err(IntersectError::Empty { .. })),
            "{l} and {r} should conflict"
        );
    }
}

#[test]
fn intersect_partial_less_eq_covers_whole_series() {
    // <=1.2 := <1.3.0; <=1 := <2.0.0
    assert_overlap("<=1.2", ">=1.2.3", "1.2.3");
    assert_conflict("<=1.2", ">=1.3.0");
    assert_overlap("<=1", ">=1.2.3", "1.2.3");
    assert_conflict("<=1", ">=2.0.0");
}

#[test]
fn intersect_partial_exact_is_a_range() {
    // =1.2 := >=1.2.0, <1.3.0; =1 := >=1.0.0, <2.0.0
    assert_overlap("=1.2", ">=1.2.3", "1.2.3");
    assert_overlap("=1.2", "=1.2.5", "1.2.5");
    assert_conflict("=1.2", ">=1.3.0");
    assert_conflict("=1.2", "<1.2.0");
    assert_conflict("=1.2", "=1.3");
    assert_conflict("=1.2", "=1.3.0");
    assert_overlap("=1", ">=1.2.3", "1.2.3");
    assert_overlap("=1", "=1.2", "1.2.0");
    assert_conflict("=1", ">=2.0.0");
    assert_conflict("=1", "=2");
}

#[test]
fn intersect_bare_partial_is_a_range() {
    // A bare `1.2` is normalised to `=1.2`.
    assert_overlap("1.2", ">=1.2.3", "1.2.3");
    assert_conflict("1.2", ">=1.3.0");
}

#[test]
fn intersect_partial_greater_starts_at_next_series() {
    // >1.2 := >=1.3.0; >1 := >=2.0.0
    assert_overlap(">1.2", "<1.3.1", "1.3.0");
    assert_overlap(">1.2", "=1.3.0", "1.3.0");
    assert_conflict(">1.2", "<1.3.0");
    assert_conflict(">1.2", "=1.2.9");
    assert_overlap(">1", "<2.0.1", "2.0.0");
    assert_conflict(">1", "<2.0.0");
}

#[test]
fn intersect_full_versions_keep_exact_bounds() {
    assert_overlap("<=1.2.0", ">=1.2.0", "1.2.0");
    assert_overlap(">1.2.0", "<1.3.0", "1.2.1");
    assert_conflict("<=1.2.0", ">=1.2.3");
    assert_conflict("=1.2.0", ">=1.2.3");
    assert_conflict(">1.2.0", "=1.2.0");
}

#[test]
fn intersect_adjacent_full_versions_is_empty() {
    // No version lies strictly between consecutive patches.
    assert_conflict(">1.2.3", "<1.2.4");
    assert_overlap(">1.2.3", "<=1.2.4", "1.2.4");
}

#[test]
fn intersect_greater_carries_past_the_largest_component() {
    let max = u64::MAX;
    assert_overlap(&format!(">1.2.{max}"), "<1.4.0", "1.3.0");
    assert_overlap(&format!(">1.{max}"), "<3.0.0", "2.0.0");
    assert_overlap(&format!(">1.{max}.{max}"), "<3.0.0", "2.0.0");
    assert_conflict(&format!(">{max}"), ">=1.0.0");
}

#[test]
fn intersect_partial_bounds_handle_pre_releases() {
    assert_conflict("=1.2", ">=1.3.0-alpha");
    assert_conflict("<=1.2", ">=1.3.0-alpha");
    assert_conflict("=1.2", "=1.2.3-alpha");
    assert_overlap(">1.2", "<=1.3.0-alpha", "1.3.0-alpha");
}

#[test]
fn intersect_agrees_with_semver_matching() {
    // For every pair, `intersect` must succeed exactly when some version in the
    // grid satisfies both sides. The grid extends past every bound used here.
    let mut versions = Vec::new();
    for major in 0..4 {
        for minor in 0..5 {
            for patch in 0..6 {
                for pre in ["", "-0", "-alpha", "-alpha.0", "-beta"] {
                    versions.push(ver(&format!("{major}.{minor}.{patch}{pre}")));
                }
            }
        }
    }

    let bounds = [
        "1",
        "2",
        "1.2",
        "1.3",
        "0.2.3",
        "1.2.0",
        "1.2.3",
        "1.2.4",
        "1.3.0",
        "2.0.0",
        "1.2.3-alpha",
        "1.3.0-alpha",
        "2.0.0-alpha",
    ];
    let mut exprs = vec!["1.*".to_owned(), "1.2.*".to_owned()];
    for op in ["=", ">", ">=", "<", "<=", "~", "^"] {
        exprs.extend(bounds.iter().map(|bound| format!("{op}{bound}")));
    }

    for left in &exprs {
        for right in &exprs {
            let (l, r) = (cn(left), cn(right));
            // Match the combined list: semver decides pre-releases on the whole
            // requirement, not on each side alone.
            let both = cn(&format!("{left}, {right}"));
            let expected = versions.iter().any(|v| both.matches(v));
            assert_eq!(l.intersect(&r).is_ok(), expected, "{left} and {right}");
        }
    }
}
