//! Record the *result* of Typst's native equation rule inside the layout
//! result itself. A side table populated in the callback would lose cache hits
//! and mix provisional layout passes with the final document.
use std::collections::HashMap;
use std::sync::LazyLock;

use typst::diag::SourceResult;
use typst::engine::Engine;
use typst::foundations::{Content, NativeElement, Packed, StyleChain, StyledElem, Target};
use typst::introspection::{Location, Tag, TagElem, TagFlags};
use typst::layout::{Frame, FrameItem};
use typst::math::EquationElem;
use typst::syntax::Span;
use typst::utils::LazyHash;
use typst::{Library, LibraryExt};
use typst_layout::PagedDocument;

pub(crate) static ORIGINAL: LazyLock<Library> = LazyLock::new(Library::default);

/// Install the same capture rule on both the probe and configured libraries.
pub(crate) fn instrumented(mut library: Library) -> LazyHash<Library> {
    library
        .rules
        .replace::<EquationElem>(Target::Paged, capture);
    LazyHash::new(library)
}

// Private frame annotation, not an element visible to query(), counters or
// references. Keep the real equation location on the native layouter.
const PRIVATE: TagFlags = TagFlags {
    introspectable: false,
    tagged: false,
};

fn capture(
    equation: &Packed<EquationElem>,
    engine: &mut Engine,
    styles: StyleChain,
) -> SourceResult<Content> {
    let native = ORIGINAL
        .rules
        .get(Target::Paged, equation.pack_ref())
        .unwrap();
    let output = native.apply(equation.pack_ref(), engine, styles)?;
    let Some(location) = equation.location() else {
        return Ok(output);
    };
    let payload = StyledElem::new(output.clone(), styles.to_map())
        .pack()
        .spanned(equation.span())
        .located(location);
    Ok(Content::sequence([
        TagElem::packed(Tag::Start(payload, PRIVATE)),
        TagElem::packed(Tag::End(location, 0, PRIVATE)),
        output,
    ]))
}

pub(crate) struct Capture {
    pub location: Location,
    pub styled: Packed<StyledElem>,
}

pub(crate) fn collect(document: &PagedDocument) -> HashMap<Span, Option<Capture>> {
    fn visit(frame: &Frame, captures: &mut HashMap<Span, Option<Capture>>) {
        for (_, item) in frame.items() {
            match item {
                FrameItem::Group(group) => visit(&group.frame, captures),
                FrameItem::Tag(Tag::Start(content, PRIVATE)) => {
                    let Some(styled) = content.to_packed::<StyledElem>() else {
                        continue;
                    };
                    // One syntactic expression can run more than once. Do not
                    // silently choose a single occurrence for the editor.
                    captures
                        .entry(content.span())
                        .and_modify(|slot| *slot = None)
                        .or_insert_with(|| {
                            Some(Capture {
                                location: content.location().unwrap(),
                                styled: styled.clone(),
                            })
                        });
                }
                _ => {}
            }
        }
    }
    let mut captures = HashMap::new();
    for page in document.pages() {
        visit(&page.frame, &mut captures);
    }
    captures
}

#[cfg(test)]
mod tests {
    use crate::Snapshot;
    use crate::world::{Environment, Project, file_id};
    use typst::syntax::Source;

    #[test]
    fn captured_styles_use_foreground_unless_the_document_sets_fill() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = file_id(root, &root.join("main.typ")).unwrap();
        let main = Source::new(
            id,
            r#"
            #assert(sys.inputs.mode == "editor")
            #datetime.today()
            $x$
            #set text(fill: rgb("ff0000"))
            $y$
        "#
            .into(),
        );
        let env = Environment::new(
            [("mode".into(), "editor".into())].into(),
            false,
            [0, 0, 255],
        );
        let project = Project::new(main, root.into(), Default::default(), &env);
        let snapshot = Snapshot::compile(&project);
        snapshot.document().as_ref().unwrap();
        let render = |index| {
            snapshot
                .layout(index, 240., 11.)
                .unwrap()
                .unwrap()
                .rasterize()
        };
        assert!(render(0).pixels().iter().any(|p| p.blue() > p.red()));
        assert!(render(1).pixels().iter().any(|p| p.red() > p.blue()));
    }
}
