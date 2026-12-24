//! Best-effort *document* compilation.
use std::ops::Range;

use comemo::Track;
use typst::WorldExt;
use typst::diag::{SourceDiagnostic, SourceResult};
use typst::ecow::EcoVec;
use typst::engine::{Engine, Sink};
use typst::foundations::{Content, Output, StyleChain, Target};
use typst::introspection::Introspector;
use typst::syntax::{LinkedNode, Side, Source, Span, SyntaxKind as K, ast};
use typst_layout::PagedDocument;

use crate::discover::{Candidate, discover, discover_with_broken};
use crate::{Compiler, Project, Snapshot};

/// Typst continues past show-rule errors but promotes them to fatal errors
/// after convergence. Keep each pass's delayed errors with its own document.
/// Typst still owns the entire introspection loop and discards earlier passes.
struct Layout {
    document: PagedDocument,
    delayed: EcoVec<SourceDiagnostic>,
}

impl Output for Layout {
    fn target() -> Target {
        Target::Paged
    }

    fn introspector(&self) -> &dyn Introspector {
        self.document.introspector().as_ref()
    }

    fn create(engine: &mut Engine, content: &Content, styles: StyleChain) -> SourceResult<Self> {
        let mut sink = Sink::new();
        let document = typst_layout::layout_document(
            &mut Engine {
                sink: sink.track_mut(),
                route: engine.route.clone(),
                ..*engine
            },
            content,
            styles,
        )?;
        let delayed = sink.delayed();
        // This output is only used for compilation, never span tracing.
        for item in sink.introspections() {
            engine.sink.introspection(item.clone());
        }
        for warning in sink.warnings() {
            engine.sink.warn(warning);
        }
        Ok(Self { document, delayed })
    }
}

pub(super) fn compile(
    compiler: &Compiler,
    original: Project,
    candidates: Vec<Candidate>,
) -> Snapshot {
    let source = original.source_file();
    let syntax = source.root().diagnosis().errors;
    let world = if syntax {
        original.with_main(repair_syntax(source))
    } else {
        original.clone()
    };
    match typst::compile::<Layout>(&world).output {
        Ok(layout) => finish(world, candidates, layout, syntax.then_some(source)),
        Err(errors) => {
            if let Some(repaired) = repair_evaluation(compiler, &world, &candidates, &errors)
                && let Ok(layout) = typst::compile::<Layout>(&repaired).output
            {
                return finish(repaired, candidates, layout, Some(source));
            }
            // Only trace the real source, with diagnostics in its own spans.
            let errors = if syntax {
                source
                    .root()
                    .errors_and_warnings()
                    .0
                    .into_iter()
                    .map(Into::into)
                    .collect()
            } else {
                errors
            };
            Snapshot::new(original, candidates, Err(errors), false)
        }
    }
}

fn finish(
    world: Project,
    candidates: Vec<Candidate>,
    layout: Layout,
    original: Option<&Source>,
) -> Snapshot {
    let recovered = original.is_some() || !layout.delayed.is_empty();
    let mut snapshot = Snapshot::new(world, candidates, Ok(layout.document), recovered);
    let world = &snapshot.world;
    if let Some(original) = original {
        // Edits preserve byte offsets, not Typst spans. Rebind the original
        // index in order, skipping any extra equations introduced by repair.
        let current = world.source_file();
        let equations = discover(current);
        for candidate in &mut snapshot.candidates {
            let range = candidate.range.clone();
            if let Some(eq) = enclosing(&equations, &range)
                .filter(|eq| eq.range == range && eq.block == candidate.block)
                .filter(|_| original.text()[range.clone()] == current.text()[range.clone()])
            {
                *candidate = eq.clone();
            } else {
                candidate.span = Span::detached();
            }
        }
        snapshot.captures.remove(&Span::detached());
    }
    // A delayed error can leave a partially typeset equation in the final
    // layout. Check both the original failure and its call sites.
    for error in &layout.delayed {
        for span in
            std::iter::once(error.span).chain(error.trace.iter().map(|point| point.span.into()))
        {
            if span.id() == Some(world.source_file().id())
                && let Some(range) = world.range(span)
                && let Some(eq) = enclosing(&snapshot.candidates, &range)
            {
                snapshot.captures.remove(&eq.span);
            }
        }
    }
    snapshot
}

fn enclosing<'a>(candidates: &'a [Candidate], range: &Range<usize>) -> Option<&'a Candidate> {
    let end = candidates.partition_point(|c| c.range.start <= range.start);
    candidates[..end]
        .last()
        .filter(|c| range.end <= c.range.end)
}

/// Repair all closed equations together before evaluation. If the stream
/// stops inside markup (including a table or an unclosed equation), compile
/// only the intact prefix. Never guess the missing delimiters.
fn repair_syntax(source: &Source) -> Source {
    let mut repaired = source.clone();
    let root = LinkedNode::new(source.root());
    let mut text = source.text().as_bytes().to_vec();
    for range in discover_with_broken(source).1 {
        // An unmatched opening dollar becomes an Error node.
        if let Some(dollar) = root.leaf_at(range.start, Side::After)
            && dollar.kind() == K::Dollar
            && let Some(eq) = dollar.parent().and_then(|n| n.cast::<ast::Equation>())
        {
            placeholder(&mut text[range], eq.block());
        }
    }
    repaired.replace(std::str::from_utf8(&text).unwrap());
    if repaired.root().diagnosis().errors {
        let root = LinkedNode::new(repaired.root());
        if let Some(node) = root.children().find(|n| n.diagnosis().errors)
            && node.next_sibling().is_none()
        {
            let start = node
                .prev_sibling_with_trivia()
                .filter(|n| n.kind() == K::Hash)
                .map_or(node.offset(), |hash| hash.offset());
            repaired.edit(start..repaired.text().len(), "");
        }
    }
    repaired
}

enum Replacement {
    Equation { block: bool },
    Lookup,
}

struct TargetRange {
    range: Range<usize>,
    replacement: Replacement,
}

/// The prefix may have been shortened. Only defer discovered equations and
/// bare top-level lookups, never statements, function calls or declarations.
fn targets(source: &Source, candidates: &[Candidate]) -> Vec<TargetRange> {
    let mut targets: Vec<_> = candidates
        .iter()
        .take_while(|eq| eq.range.end <= source.text().len())
        .map(|eq| TargetRange {
            range: eq.range.clone(),
            replacement: Replacement::Equation { block: eq.block },
        })
        .collect();
    for node in LinkedNode::new(source.root()).children() {
        if node.kind() == K::Ident
            && let Some(hash) = node.prev_sibling_with_trivia()
            && hash.kind() == K::Hash
        {
            targets.push(TargetRange {
                range: hash.offset()..node.range().end,
                replacement: Replacement::Lookup,
            });
        }
    }
    targets.sort_by_key(|target| target.range.start);
    targets
}

/// Defer each expression to realization, where Typst collects failures instead
/// of aborting on the first one. Return the wrapped ranges in target order.
fn probe(
    compiler: &Compiler,
    source: &Source,
    targets: &[TargetRange],
) -> Option<(Source, Vec<Range<usize>>)> {
    const OPEN: &str = "#context [";
    let mut text = String::with_capacity(source.text().len() + (OPEN.len() + 1) * targets.len());
    let mut ranges = Vec::with_capacity(targets.len());
    let mut cursor = 0;
    for target in targets {
        text.push_str(source.text().get(cursor..target.range.start)?);
        text.push_str(OPEN);
        let start = text.len();
        text.push_str(source.text().get(target.range.clone())?);
        ranges.push(start..text.len());
        text.push(']');
        cursor = target.range.end;
    }
    text.push_str(&source.text()[cursor..]);
    // Retain only the incremental parse. A superseded job can update it, but
    // every job replaces the entire text before releasing the lock.
    let mut previous = compiler.probe.lock().unwrap();
    let parsed = match previous.as_mut() {
        Some(old) if old.id() == source.id() => {
            old.replace(&text);
            old
        }
        _ => previous.insert(Source::new(source.id(), text)),
    };
    Some((parsed.clone(), ranges))
}

/// The probe can change label attachment and numbering. Use *only* its
/// diagnostics and recompile ordinary markup once, regardless of error count.
fn repair_evaluation(
    compiler: &Compiler,
    world: &Project,
    candidates: &[Candidate],
    errors: &[SourceDiagnostic],
) -> Option<Project> {
    let source = world.source_file();
    if source.root().diagnosis().errors {
        return None;
    }
    let targets = targets(source, candidates);
    for error in errors {
        if error.span.id() != Some(source.id()) {
            return None;
        }
        let r = world.range(error.span)?;
        if !targets
            .iter()
            .any(|t| t.range.start <= r.start && r.end <= t.range.end)
        {
            return None;
        }
    }
    let (wrapped, ranges) = probe(compiler, source, &targets)?;
    let probe = world.with_main(wrapped);
    let pass = typst::compile::<Layout>(&probe).output.ok()?;
    let mut bytes = source.text().as_bytes().to_vec();
    for error in pass.delayed {
        if error.span.id() != Some(source.id()) {
            continue;
        }
        let Some(r) = probe.range(error.span) else {
            continue;
        };
        let end = ranges.partition_point(|range| range.start <= r.start);
        if end == 0 || ranges[end - 1].end < r.end {
            continue;
        }
        let target = &targets[end - 1];
        let slice = &mut bytes[target.range.clone()];
        match target.replacement {
            Replacement::Equation { block } => placeholder(slice, block)?,
            Replacement::Lookup => slice.fill(b' '),
        }
    }
    if bytes == source.text().as_bytes() {
        return None;
    }
    let mut repaired = source.clone();
    repaired.replace(std::str::from_utf8(&bytes).ok()?);
    Some(world.with_main(repaired))
}

/// Keep the equation's delimiters, byte length and line breaks. A whitespace-
/// only body would become inline and lose its number and label association.
fn placeholder(equation: &mut [u8], block: bool) -> Option<()> {
    let [b'$', body @ .., b'$'] = equation else {
        return None;
    };
    for byte in &mut *body {
        if !matches!(*byte, b'\n' | b'\r') {
            *byte = b' ';
        }
    }
    // A block needs whitespace on both sides; inline math must touch a dollar.
    let zero = if block {
        let [_, inner @ .., _] = body else {
            return None;
        };
        inner.iter_mut().find(|b| **b == b' ')?
    } else if body.first() == Some(&b' ') {
        body.first_mut()?
    } else {
        body.last_mut().filter(|b| **b == b' ')?
    };
    *zero = b'0';
    Some(())
}
