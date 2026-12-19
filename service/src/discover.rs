use std::ops::Range;

use typst::syntax::{LinkedNode, Source, Span, SyntaxKind as K, SyntaxMode, ast};

#[derive(Debug, Clone)]
pub struct Candidate {
    pub span: Span,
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
            let node = source.find(candidate.span).unwrap();
            assert_eq!(node.kind(), K::Equation);
            assert_eq!(node.range(), candidate.range);
            assert_eq!(&text[candidate.range.clone()], math);
            assert_eq!(candidate.block, block);
        }
    }

    #[test]
    fn keeps_delimiters_but_not_labels() {
        check(
            "Inline $x$ and $y $.\n$ x^2 + y^2 $ <eq>",
            &[("$x$", false), ("$y $", false), ("$ x^2 + y^2 $", true)],
        );
    }

    #[test]
    fn uses_utf8_byte_ranges() {
        check(
            "🦀 数学 $α + β$ → $γ$",
            &[("$α + β$", false), ("$γ$", false)],
        );
    }

    #[test]
    fn follows_nested_markup_and_content_arguments() {
        check(
            "= *Title $a$*\n- #align(center)[_Body $b$_]\n#[#figure([$c$], caption: [$d$])]",
            &[
                ("$a$", false),
                ("$b$", false),
                ("$c$", false),
                ("$d$", false),
            ],
        );
    }

    #[test]
    fn stops_at_outer_equation() {
        check("$ x + #box[$y$] $", &[("$ x + #box[$y$] $", true)]);
    }

    #[test]
    fn skips_non_markup_and_dynamic_bodies() {
        check(
            r#"`$a$` \$b\$ // $c$
#let x = [$d$]
#let f(n) = [$e$]
#show heading: it => [$f$]
#{ [$g$] }
#foo($h$, x => [$i$])
#$j$
#for x in (1, 2) [$k$]
#while false [$l$]
#repeat[$m$]
$n$"#,
            &[("$n$", false)],
        );
    }

    #[test]
    fn skips_broken_equations_without_losing_valid_neighbors() {
        check("$x^$ then $y$ and $z", &[("$y$", false)]);
    }
}
