//! Native Typst document discovery, capture and independent equation layout.
pub mod asset;
mod capture;
pub mod discover;
pub mod document;
mod trace;
pub mod world;

use std::collections::HashMap;

use comemo::Track;
use typst::World;
use typst::diag::{SourceResult, bail};
use typst::engine::{Engine, Route, Sink, Traced};
use typst::foundations::{Content, Smart, StyleChain, Styles, Target, TargetElem};
use typst::introspection::{EmptyIntrospector, Introspector, Locator, LocatorLink};
use typst::layout::{Abs, Axes, Frame, Length, Region, Sides, Size};
use typst::model::ParElem;
use typst::syntax::Span;
use typst::text::{TextElem, TextSize};
use typst::utils::{Protected, Scalar};
use typst_layout::{Page, PagedDocument};

use capture::Capture;
use discover::{Candidate, discover};
use world::Project;

/// A compiled revision owns its immutable world, even if the editor has
/// already moved on to a different revision of the same buffer.
pub struct Snapshot {
    world: Project,
    candidates: Vec<Candidate>,
    document: SourceResult<PagedDocument>,
    captures: HashMap<Span, Option<Capture>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Origin {
    Document,
    Trace,
}

pub struct Equation {
    pub frame: Frame,
    pub origin: Origin,
}

/// Keep the introspector paired with the layout callback that captured its location.
struct LayoutInput<'a> {
    intro: &'a dyn Introspector,
    content: Content,
    styles: Styles,
    measurement: Option<LocatorLink<'a>>,
    origin: Origin,
}

impl Snapshot {
    pub fn compile(world: &Project) -> Self {
        Self::compile_indexed(world.clone(), discover(world.source_file()))
    }

    /// `candidates` must come from the same source revision as `world`.
    pub fn compile_indexed(world: Project, candidates: Vec<Candidate>) -> Self {
        let document = typst::compile::<PagedDocument>(&world).output;
        let captures = document.as_ref().map(capture::collect).unwrap_or_default();
        Self {
            world,
            candidates,
            document,
            captures,
        }
    }

    pub fn dependencies(&self) -> Vec<std::path::PathBuf> {
        self.world.dependencies()
    }

    pub fn candidates(&self) -> &[Candidate] {
        &self.candidates
    }

    pub fn document(&self) -> &SourceResult<PagedDocument> {
        &self.document
    }

    fn input(&self, span: Span) -> Option<LayoutInput<'_>> {
        match &self.document {
            Ok(document) => {
                // Never fall back to tracing for a successful document: an
                // absent capture might be hidden or replaced by a show rule.
                let capture = self.captures.get(&span)?.as_ref()?;
                let intro = document.introspector().as_ref();
                intro.position(capture.location)?;
                Some(LayoutInput {
                    intro,
                    content: capture.styled.child.clone(),
                    styles: capture.styled.styles.clone(),
                    // Use Typst's measure() path: a fresh synthetic tree would
                    // resolve nested page-sensitive numbering against page 1.
                    measurement: Some(LocatorLink::measure(capture.location, span)),
                    origin: Origin::Document,
                })
            }
            Err(_) => {
                // No final layout or inherited show rules. Still evaluate the exact
                // source expression, never a copy of its enclosing declarations.
                let content = trace::trace_equation(&self.world, span)?;
                let mut styles = self.world.library().styles.clone();
                styles.set(TargetElem::target, Target::Paged);
                Some(LayoutInput {
                    intro: &EmptyIntrospector,
                    content,
                    styles,
                    measurement: None,
                    origin: Origin::Trace,
                })
            }
        }
    }

    /// `Ok(None)` means there is no trustworthy result: leave the source visible.
    pub fn layout(
        &self,
        index: usize,
        width_pt: f64,
        size_pt: f64,
    ) -> SourceResult<Option<Equation>> {
        let Some(candidate) = self.candidates.get(index) else {
            return Ok(None);
        };
        let span = candidate.span;
        if !width_pt.is_finite() || !size_pt.is_finite() || width_pt <= 0.0 || size_pt <= 0.0 {
            bail!(span, "invalid editor geometry");
        }
        let Some(LayoutInput {
            intro,
            content,
            mut styles,
            measurement,
            origin,
        }) = self.input(span)
        else {
            return Ok(None);
        };
        // An inline formula can normally borrow space from the paragraph's
        // leading. An isolated transparent image has no such extra space.
        styles.set(ParElem::leading, Length::zero());
        styles.set(ParElem::first_line_indent, Default::default());
        styles.set(ParElem::hanging_indent, Length::zero());
        styles.set(TextElem::size, TextSize(Abs::pt(size_pt).into()));
        let width = if candidate.block {
            Abs::pt(width_pt)
        } else {
            Abs::inf()
        };
        let region = Region::new(Size::new(width, Abs::inf()), Axes::splat(false));
        let world: &dyn World = &self.world;
        let mut sink = Sink::new();
        let trace = Traced::default();
        let mut engine = Engine {
            world: world.track(),
            library: world.library(),
            introspector: Protected::new(intro.track()),
            traced: trace.track(),
            sink: sink.track_mut(),
            route: Route::default(),
        };
        let frame = typst_layout::layout_frame(
            &mut engine,
            &content,
            measurement
                .as_ref()
                .map_or_else(Locator::root, Locator::link),
            StyleChain::new(&styles),
            region,
        )?;
        let delayed = sink.delayed();
        if !delayed.is_empty() {
            return Err(delayed);
        }
        Ok(Some(Equation { frame, origin }))
    }
}

impl Equation {
    /// Rasterize at twice the logical resolution on a transparent background.
    pub fn rasterize(&self) -> tiny_skia::Pixmap {
        let page = Page {
            frame: self.frame.clone(),
            // Leave a small transparent margin for glyph overhang and rounding.
            bleed: Sides::splat(Abs::pt(1.)),
            fill: Smart::Custom(None),
            numbering: None,
            supplement: Content::empty(),
            number: 1,
        };
        typst_render::render(
            &page,
            &typst_render::RenderOptions {
                pixel_per_pt: Scalar::new(2.),
                render_bleed: true,
            },
        )
    }
}
