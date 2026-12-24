use std::ops::Range;

use typst::syntax::{LinkedNode, Source, Span, SyntaxKind as K, SyntaxMode, SyntaxNode, ast};

#[derive(Debug, Clone)]
pub struct Candidate {
    pub span: Span,
    // Cheap shared subtree. Resolve cursors relative to the equation, not
    // by walking every preceding sibling in the document for each motion.
    pub(crate) syntax: SyntaxNode,
    pub range: Range<usize>,
    pub block: bool,
}

/// Find outer equations in document markup, in source order.
pub fn discover(source: &Source) -> Vec<Candidate> {
    discover_with_broken(source).0
}

/// Apply the same markup and nesting rules to both kinds of equation. Only
/// well-formed equations can become render candidates.
pub(crate) fn discover_with_broken(source: &Source) -> (Vec<Candidate>, Vec<Range<usize>>) {
    let mut candidates = Vec::new();
    let mut broken = Vec::new();
    visit(LinkedNode::new(source.root()), &mut candidates, &mut broken);
    (candidates, broken)
}

fn visit(node: LinkedNode<'_>, candidates: &mut Vec<Candidate>, broken: &mut Vec<Range<usize>>) {
    match node.kind() {
        K::Equation => {
            // Typst marks missing delimiters as errors. Check only this equation,
            // not the whole document. A hash-prefixed equation is in code mode.
            if node.mode_after() != Some(SyntaxMode::Markup) {
                return;
            }
            if node.diagnosis().errors {
                broken.push(node.range());
            } else if let Some(eq) = node.cast::<ast::Equation>() {
                candidates.push(Candidate {
                    span: node.span(),
                    syntax: node.get().clone(),
                    range: node.range(),
                    block: eq.block(),
                });
            }
            return;
        }
        K::Markup
        | K::Strong
        | K::Emph
        | K::Heading
        | K::ListItem
        | K::EnumItem
        | K::TermItem
        | K::Ref
        | K::ContentBlock => {}
        // Follow calls to reach content arguments, not arbitrary code subtrees.
        K::FuncCall => {
            let Some(call) = node.cast::<ast::FuncCall>() else {
                return;
            };
            let name = match call.callee() {
                ast::Expr::Ident(name) => name,
                ast::Expr::FieldAccess(access) => access.field(),
                _ => return,
            };
            if name.as_str() == "repeat" {
                return;
            }
        }
        K::Args | K::Named => {}
        _ => return,
    }

    for child in node.children() {
        visit(child, candidates, broken);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn check(text: &str, expected: &[(&str, bool)]) {
        let source = Source::detached(text);
        let found = discover(&source);
        assert_eq!(found.len(), expected.len(), "{found:?}");
        for (candidate, &(math, block)) in found.iter().zip(expected) {
            assert_eq!(&text[candidate.range.clone()], math);
            assert_eq!(candidate.block, block);
        }
    }

    #[test]
    fn finds_outer_equations_in_markup_including_nested_content() {
        check(
            "🦀 $α$ and #align(center)[_Body $b$_]\n$ x + #box[$y$] $ <eq>",
            &[("$α$", false), ("$b$", false), ("$ x + #box[$y$] $", true)],
        );
    }

    #[test]
    fn skips_literal_text_and_dynamic_bodies() {
        check(
            r#"`$a$` \$b\$ // $c$
#let f(n) = [$d$]
#for x in (1, 2) [$e$]
#repeat[$f$]
$g$"#,
            &[("$g$", false)],
        );
    }

    #[test]
    fn skips_broken_equations_without_losing_valid_neighbors() {
        check("$x^$ then $y$ and $z", &[("$y$", false)]);
    }
}
