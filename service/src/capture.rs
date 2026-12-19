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

pub(crate) static ORIGINAL: LazyLock<LazyHash<Library>> =
    LazyLock::new(|| LazyHash::new(Library::default()));

pub(crate) static INSTRUMENTED: LazyLock<LazyHash<Library>> = LazyLock::new(|| {
    let mut library = (**ORIGINAL).clone();
    library
        .rules
        .replace::<EquationElem>(Target::Paged, capture);
    LazyHash::new(library)
});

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
