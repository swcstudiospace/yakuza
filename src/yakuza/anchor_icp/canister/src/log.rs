// SPDX-License-Identifier: Apache-2.0

//! The list of lines, apart from the canister that holds it.

use std::collections::BTreeMap;

/// The first word of each kind of line, with the format's version.
const TAG: &str = "yakuza-anchor-v1";
const GRANT: &str = "yakuza-grant-v1";
const REVOKE: &str = "yakuza-revoke-v1";

/// The longest line, an anchor's: the tag, two digests, a count of twenty digits and the spaces.
const LONGEST: usize = TAG.len() + 64 + 20 + 64 + 3;

/// The most anchors or grants kept, and apart from them the most revocations, so that every grant
/// a list can hold can also be revoked. A full list is under 30 MB of text.
const MOST: usize = 100_000;

/// The most lines in one answer, well inside the limit on a reply.
pub const PAGE: usize = 1000;

/// Why a line was not kept.
#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    NotALine,
    Full,
}

impl Refusal {
    pub fn reason(&self) -> &'static str {
        match self {
            Refusal::NotALine => "that is not a line this list takes",
            Refusal::Full => "the list is full",
        }
    }
}

/// 32 bytes written as 64 lowercase hexadecimal digits.
fn is_digest(word: &str) -> bool {
    word.len() == 64
        && word
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

/// A count in decimal with no sign and no leading zeros.
fn is_count(word: &str) -> bool {
    word.parse::<u64>()
        .is_ok_and(|count| count.to_string() == word)
}

/// Whether a line is `yakuza-anchor-v1 <ledger-id> <count> <head>`, written the one way that
/// `anchor_verify` reads.
fn is_anchor(line: &str) -> bool {
    let words: Vec<&str> = line.split(' ').collect();
    matches!(words.as_slice(), [tag, ledger, count, head]
        if *tag == TAG && is_digest(ledger) && is_count(count) && is_digest(head))
}

/// Whether a line is `yakuza-grant-v1 <authority> <deploy>` or
/// `yakuza-revoke-v1 <authority> <deploy>`, written the one way that `admission_verify` reads.
fn is_statement(line: &str) -> bool {
    let words: Vec<&str> = line.split(' ').collect();
    matches!(words.as_slice(), [tag, authority, deploy]
        if (*tag == GRANT || *tag == REVOKE) && is_digest(authority) && is_digest(deploy))
}

fn is_revocation(line: &str) -> bool {
    line.split(' ').next() == Some(REVOKE)
}

/// Lines in the order they were first written. Nothing is changed or taken out.
///
/// A list holds anchors or statements, never both, as set when it is made. So whoever writes a
/// ledger's anchors cannot put a grant where a host would read one.
#[derive(Default)]
pub struct Log {
    statements: bool,
    lines: Vec<String>,
    places: BTreeMap<String, u64>,
    revocations: usize,
}

impl Log {
    /// An empty list of statements, or of anchors.
    pub fn of(statements: bool) -> Log {
        Log {
            statements,
            ..Log::default()
        }
    }

    /// Keeps a line and says where it stands. A line that is already there stays where it was, so
    /// that writing again after a lost reply adds nothing.
    pub fn add(&mut self, line: String) -> Result<u64, Refusal> {
        let taken = line.len() <= LONGEST
            && if self.statements {
                is_statement(&line)
            } else {
                is_anchor(&line)
            };
        if !taken {
            return Err(Refusal::NotALine);
        }
        if let Some(&place) = self.places.get(&line) {
            return Ok(place);
        }
        let revocation = is_revocation(&line);
        let of_its_kind = if revocation {
            self.revocations
        } else {
            self.lines.len() - self.revocations
        };
        if of_its_kind >= MOST {
            return Err(Refusal::Full);
        }
        let place = self.lines.len() as u64;
        self.places.insert(line.clone(), place);
        self.lines.push(line);
        self.revocations += usize::from(revocation);
        Ok(place)
    }

    /// Up to [`PAGE`] lines from `start` on: none once `start` is past the end.
    pub fn page(&self, start: u64) -> Vec<String> {
        let start = usize::try_from(start).unwrap_or(usize::MAX);
        self.lines.iter().skip(start).take(PAGE).cloned().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(count: u64) -> String {
        format!("{TAG} {} {count} {}", "ab".repeat(32), "cd".repeat(32))
    }

    #[test]
    fn lines_are_kept_in_the_order_written() {
        let mut log = Log::default();
        assert_eq!(log.add(line(2)), Ok(0));
        assert_eq!(log.add(line(1)), Ok(1));
        assert_eq!(log.page(0), [line(2), line(1)]);
        assert_eq!(log.page(1), [line(1)]);
        assert!(log.page(2).is_empty());
        assert!(log.page(u64::MAX).is_empty());
    }

    #[test]
    fn a_line_written_again_adds_nothing() {
        let mut log = Log::default();
        log.add(line(1)).unwrap();
        log.add(line(2)).unwrap();
        assert_eq!(log.add(line(1)), Ok(0));
        assert_eq!(log.page(0).len(), 2);
    }

    fn statement(tag: &str, deploy: u64) -> String {
        format!("{tag} {} {deploy:064x}", "ab".repeat(32))
    }

    #[test]
    fn a_list_takes_its_own_kind_only() {
        let mut log = Log::of(true);
        assert_eq!(log.add(statement(GRANT, 1)), Ok(0));
        assert_eq!(log.add(statement(REVOKE, 1)), Ok(1));
        assert_eq!(log.add(line(1)), Err(Refusal::NotALine));
        assert_eq!(log.page(0), [statement(GRANT, 1), statement(REVOKE, 1)]);
        let mut anchors = Log::of(false);
        for tag in [GRANT, REVOKE] {
            assert_eq!(anchors.add(statement(tag, 1)), Err(Refusal::NotALine));
        }
        assert_eq!(anchors.add(line(1)), Ok(0));
    }

    #[test]
    fn only_a_line_in_a_known_form_is_kept() {
        let digest = "ab".repeat(32);
        let mut log = Log::default();
        for bad in [
            String::new(),
            "yakuza-anchor-v1".to_string(),
            format!("yakuza-anchor-v2 {digest} 1 {digest}"),
            format!("{TAG} {digest} 01 {digest}"),
            format!("{TAG} {digest} +1 {digest}"),
            format!("{TAG} {digest} 18446744073709551616 {digest}"),
            format!("{TAG} {digest} 1 {}", "AB".repeat(32)),
            format!("{TAG} {digest} 1 {}", &digest[1..]),
            format!("{TAG}  {digest} 1 {digest}"),
            format!("{} extra", line(1)),
            format!("{}\n{}", line(1), line(2)),
            format!("yakuza-grant-v2 {digest} {digest}"),
            format!("{GRANT} {digest}"),
            format!("{GRANT} {digest} {digest} {digest}"),
            format!("{REVOKE} {digest} {}", "AB".repeat(32)),
            format!("{REVOKE} {digest} {}", &digest[1..]),
            format!("{TAG} {digest} {digest}"),
            format!("{GRANT} {digest} 1 {digest}"),
        ] {
            assert_eq!(log.add(bad.clone()), Err(Refusal::NotALine), "{bad:?}");
        }
        assert!(log.page(0).is_empty());
    }

    #[test]
    fn the_longest_line_is_kept_and_no_longer_one() {
        let longest = line(u64::MAX);
        assert_eq!(longest.len(), LONGEST);
        assert_eq!(Log::default().add(longest.clone()), Ok(0));
        assert_eq!(
            Log::default().add(format!("{longest}a")),
            Err(Refusal::NotALine)
        );
    }

    #[test]
    fn answers_are_paged_and_the_list_has_an_end() {
        let mut log = Log::default();
        for count in 0..MOST as u64 {
            log.add(line(count)).unwrap();
        }
        assert_eq!(log.add(line(MOST as u64)), Err(Refusal::Full));
        assert_eq!(log.add(line(0)), Ok(0));
        assert_eq!(log.page(0).len(), PAGE);
        assert_eq!(log.page(MOST as u64 - 1), [line(MOST as u64 - 1)]);
    }

    #[test]
    fn every_grant_a_list_holds_can_be_revoked() {
        let mut log = Log::of(true);
        for deploy in 0..MOST as u64 {
            log.add(statement(GRANT, deploy)).unwrap();
        }
        assert_eq!(log.add(statement(GRANT, MOST as u64)), Err(Refusal::Full));
        for deploy in 0..MOST as u64 {
            log.add(statement(REVOKE, deploy)).unwrap();
        }
        assert_eq!(log.add(statement(REVOKE, MOST as u64)), Err(Refusal::Full));
        assert_eq!(
            log.page(2 * MOST as u64 - 1),
            [statement(REVOKE, MOST as u64 - 1)]
        );
    }
}
