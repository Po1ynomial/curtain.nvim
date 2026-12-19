use std::collections::BTreeMap;
use std::ops::Range;

use serde::Serialize;
use typst::syntax::{LinkedNode, Source, SyntaxKind, SyntaxMode};

use crate::discover::{Candidate, discover};

/// Zero-based Neovim row and UTF-8 byte column.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Position {
    pub row: usize,
    pub col: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Extent {
    pub start: Position,
    pub end: Position,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Inline,
    Block,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Object {
    pub id: u64,
    pub render_revision: u64,
    pub extent: Extent,
    pub fragments: Vec<Extent>,
    pub kind: Kind,
}

pub struct Document {
    source: Source,
    candidates: Vec<Candidate>,
    objects: Vec<Object>,
    starts: Vec<usize>,
    // Keyed by opening delimiter byte, including temporarily broken equations.
    anchors: BTreeMap<usize, Anchor>,
    next_id: u64,
    revision: u64,
}

struct Anchor {
    end: usize,
    id: u64,
}

fn anchor(range: &Range<usize>) -> (usize, Anchor) {
    (
        range.start,
        Anchor {
            end: range.end,
            id: 0,
        },
    )
}

impl Document {
    pub fn new(source: Source) -> Self {
        let mut doc = Self {
            source,
            candidates: vec![],
            objects: vec![],
            starts: vec![],
            anchors: BTreeMap::new(),
            next_id: 1,
            revision: 0,
        };
        doc.refresh(0..0, 0);
        doc
    }

    pub fn source(&self) -> &Source {
        &self.source
    }

    pub fn candidates(&self) -> &[Candidate] {
        &self.candidates
    }

    pub fn objects(&self) -> &[Object] {
        &self.objects
    }

    /// Apply a Neovim on_lines event. Separators belong between lines only.
    pub fn edit(&mut self, first: usize, last: usize, lines: Vec<String>) -> Result<(), String> {
        let count = self.starts.len();
        if first > last || last > count {
            return Err(format!(
                "invalid line range {first}..{last} for {count} lines"
            ));
        }
        if lines.iter().any(|line| line.contains('\n')) {
            return Err("replacement line contains LF".into());
        }

        let eof = self.source.text().len();
        let mut start = self.starts.get(first).copied().unwrap_or(eof);
        let end = self.starts.get(last).copied().unwrap_or(eof);
        let mut text = lines.join("\n");
        if last < count {
            if !lines.is_empty() {
                text.push('\n');
            }
        } else if first > 0 {
            // At EOF, include the preceding separator instead of a following one.
            if first < count {
                start -= 1;
            }
            if !lines.is_empty() {
                text.insert(0, '\n');
            }
        }
        self.splice(start..end, &text);
        Ok(())
    }

    pub fn replace(&mut self, text: &str) {
        self.splice(0..self.source.text().len(), text);
    }

    /// An external dependency can change every rendering without a text edit.
    pub fn invalidate(&mut self) {
        self.revision += 1;
        for object in &mut self.objects {
            object.render_revision = self.revision;
        }
    }

    fn splice(&mut self, range: Range<usize>, text: &str) {
        // Restrict the diff to the notified lines: inserting a duplicate must
        // not slide the change past an identical equation on the next line.
        let old = &self.source.text()[range.clone()];
        if old == text {
            self.invalidate();
            return;
        }
        let mut prefix = common_bytes(old.chars(), text.chars());
        let suffix = common_bytes(old.chars().rev(), text.chars().rev());
        let shared = old.len().min(text.len());
        // Don't split a surviving equation between overlapping matches. For
        // "intro $a$ $b$" -> "intro $b$", the shared '$' belongs to the suffix.
        if prefix + suffix > shared {
            let start = range.end - suffix;
            let end = start + (prefix + suffix - shared);
            if let Some((&pos, anchor)) = self.anchors.range(start..end).next_back()
                && anchor.end > end
            {
                prefix = shared - (range.end - pos);
            }
        }
        let suffix = suffix.min(shared - prefix);
        let changed = range.start + prefix..range.end - suffix;
        let replacement = &text[prefix..text.len() - suffix];
        self.source.edit(changed.clone(), replacement);
        self.refresh(changed, range.start + prefix + replacement.len());
    }

    fn refresh(&mut self, old: Range<usize>, new_end: usize) {
        self.revision += 1;
        // Typst also recognizes lone CR and Unicode separators; Neovim doesn't.
        self.starts.clear();
        self.starts.push(0);
        self.starts
            .extend(self.source.text().match_indices('\n').map(|(i, _)| i + 1));
        self.candidates = discover(&self.source);
        let mut anchors = self.candidates.iter().map(|c| anchor(&c.range)).collect();
        broken_equations(LinkedNode::new(self.source.root()), &mut anchors);

        // Spans can be renumbered on reparse. Match untouched opening dollars
        // by position; inside a bulk rewrite pair equal-sized groups in order.
        let mut inside = self.anchors.range(old.clone());
        let paired = inside.clone().count() == anchors.range(old.start..new_end).count();
        for (&pos, anchor) in &mut anchors {
            let previous = if pos < old.start {
                self.anchors.get(&pos)
            } else if pos >= new_end {
                self.anchors.get(&(old.end + (pos - new_end)))
            } else if paired {
                inside.next().map(|(_, a)| a)
            } else {
                None
            };
            if let Some(previous) = previous {
                anchor.id = previous.id;
            }
        }

        self.objects.clear();
        for candidate in &self.candidates {
            let id = &mut anchors.get_mut(&candidate.range.start).unwrap().id;
            if *id == 0 {
                *id = self.next_id;
                self.next_id += 1;
            }
            self.objects
                .push(Object::new(candidate, *id, self.revision, &self.starts));
        }
        anchors.retain(|_, anchor| anchor.id != 0);
        self.anchors = anchors;
    }
}

fn common_bytes(a: impl Iterator<Item = char>, b: impl Iterator<Item = char>) -> usize {
    a.zip(b)
        .take_while(|(a, b)| a == b)
        .map(|(c, _)| c.len_utf8())
        .sum()
}

// Discovery deliberately omits erroneous nodes. Keep their anchors, but never
// expose them as candidates or conceal their source while they're incomplete.
fn broken_equations(node: LinkedNode<'_>, anchors: &mut BTreeMap<usize, Anchor>) {
    if !node.diagnosis().errors {
        return;
    }
    if node.kind() == SyntaxKind::Equation {
        if node.mode_after() == Some(SyntaxMode::Markup) {
            let (start, slot) = anchor(&node.range());
            anchors.insert(start, slot);
        }
        return;
    }
    for child in node.children() {
        broken_equations(child, anchors);
    }
}

impl Object {
    fn new(candidate: &Candidate, id: u64, render_revision: u64, starts: &[usize]) -> Self {
        let position = |byte| {
            let row = starts.partition_point(|&start| start <= byte) - 1;
            Position {
                row,
                col: byte - starts[row],
            }
        };
        let start = position(candidate.range.start);
        let end = position(candidate.range.end);
        let mut fragments = vec![];
        for row in start.row..=end.row {
            let left = if row == start.row { start.col } else { 0 };
            let right = if row == end.row {
                end.col
            } else {
                starts[row + 1] - starts[row] - 1
            };
            if left < right {
                fragments.push(Extent {
                    start: Position { row, col: left },
                    end: Position { row, col: right },
                });
            }
        }
        Self {
            id,
            render_revision,
            extent: Extent { start, end },
            fragments,
            kind: if candidate.block {
                Kind::Block
            } else {
                Kind::Inline
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn doc(text: &str) -> Document {
        Document::new(Source::detached(text))
    }

    fn ids(doc: &Document) -> Vec<u64> {
        assert_eq!(doc.candidates().len(), doc.objects().len());
        for c in doc.candidates() {
            assert_eq!(doc.source().find(c.span).unwrap().range(), c.range);
        }
        doc.objects().iter().map(|o| o.id).collect()
    }

    #[test]
    fn byte_extents_and_nonempty_fragments() {
        let d = doc("🦀 $α$ and $ \nβ\n\n  $ <label>\n$x$");
        let [inline, block, alone] = d.objects() else {
            panic!("{:?}", d.objects())
        };
        let extent = |r, a, s, b| Extent {
            start: Position { row: r, col: a },
            end: Position { row: s, col: b },
        };
        assert_eq!(inline.extent, extent(0, 5, 0, 9));
        assert_eq!(inline.fragments, [inline.extent]);
        assert_eq!(block.extent, extent(0, 14, 3, 3));
        assert_eq!(
            block.fragments,
            [extent(0, 14, 0, 16), extent(1, 0, 1, 2), extent(3, 0, 3, 3)]
        );
        assert_eq!(serde_json::to_value(block).unwrap()["kind"], "block");
        assert_eq!(serde_json::to_value(alone).unwrap()["kind"], "inline");
    }

    #[test]
    fn edits_match_line_splicing_including_eof_and_empty_buffers() {
        for text in ["", "a", "a\n", "a\n\nb", "α\rβ\n$x$\n"] {
            let original: Vec<_> = text.split('\n').collect();
            for first in 0..=original.len() {
                for last in first..=original.len() {
                    for lines in [vec![], vec![""], vec!["$y$"], vec!["", "z", ""]] {
                        let mut d = doc(text);
                        let mut expected = original.clone();
                        expected.splice(first..last, lines.iter().copied());
                        d.edit(first, last, lines.into_iter().map(String::from).collect())
                            .unwrap();
                        assert_eq!(d.source().text(), expected.join("\n"));
                        assert_eq!(d.starts.len(), expected.len().max(1));
                    }
                }
            }
        }
    }

    #[test]
    fn rejected_edits_are_atomic() {
        let mut d = doc("$x$");
        let before = d.objects().to_vec();
        assert!(d.edit(1, 0, vec![]).is_err());
        assert!(d.edit(0, 2, vec![]).is_err());
        assert!(d.edit(1, 1, vec!["a\nb".into()]).is_err());
        assert_eq!(d.source().text(), "$x$");
        assert_eq!(d.objects(), before);
    }

    #[test]
    fn identical_equations_follow_their_lines() {
        let mut d = doc("$x$\n$x$");
        let original = ids(&d);
        assert_ne!(original[0], original[1]);
        d.edit(0, 0, vec!["$x$".into()]).unwrap();
        let three = ids(&d);
        assert_eq!(three[1..], original);
        assert!(!original.contains(&three[0]));
        d.edit(1, 2, vec![]).unwrap();
        assert_eq!(ids(&d), [three[0], three[2]]);
        d.edit(1, 1, vec!["$x$".into()]).unwrap();
        assert!(!three.contains(&ids(&d)[1]));
    }

    #[test]
    fn direct_edits_and_syntax_recovery_keep_only_live_ids() {
        let mut d = doc("$α$ then $y$");
        let original = ids(&d);
        d.edit(0, 1, vec!["$β$ then $y$".into()]).unwrap();
        assert_eq!(ids(&d), original);
        d.edit(0, 1, vec!["$β^$ then $y$".into()]).unwrap();
        assert_eq!(ids(&d), [original[1]]);
        d.edit(0, 0, vec!["intro".into()]).unwrap();
        d.edit(1, 2, vec!["$ β^2 $ then $y$".into()]).unwrap();
        assert_eq!(ids(&d), original);
        assert_eq!(d.objects()[0].kind, Kind::Block);
        d.replace("intro\n$y$");
        assert_eq!(ids(&d), [original[1]]);
        d.replace("intro\n$α$ then $y$");
        assert_ne!(ids(&d)[0], original[0]);
        assert_eq!(ids(&d)[1], original[1]);
    }

    #[test]
    fn unclosed_equation_is_not_a_deleted_equation() {
        let mut d = doc("$x$");
        let original = ids(&d);
        d.replace("$");
        assert!(ids(&d).is_empty());
        d.replace("$x");
        assert!(ids(&d).is_empty());
        d.replace("$x+1$");
        assert_eq!(ids(&d), original);
        d.replace("$x^");
        d.replace("");
        d.replace("$x$");
        assert_ne!(ids(&d), original);
    }

    #[test]
    fn removing_a_broken_equation_does_not_steal_its_neighbors_id() {
        let mut d = doc("$x$ and $y$");
        let original = ids(&d);
        d.replace("$x^$ and $y$");
        d.replace("$y$");
        assert_eq!(ids(&d), [original[1]]);
    }

    #[test]
    fn every_revision_invalidates_even_unchanged_equations() {
        let mut d = doc("#let x = 1\n$x$ $x$");
        let original = ids(&d);
        let revision = d.objects()[0].render_revision;
        d.edit(0, 1, vec!["#let x = 200".into()]).unwrap();
        assert!(
            d.objects()
                .iter()
                .all(|o| o.render_revision == revision + 1)
        );
        d.replace("#let x = 200\n$x$ $x$");
        d.invalidate();
        assert_eq!(ids(&d), original);
        assert!(
            d.objects()
                .iter()
                .all(|o| o.render_revision == revision + 3)
        );
    }
}
