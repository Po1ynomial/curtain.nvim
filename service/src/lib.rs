//! Native Typst document discovery, capture and independent equation layout.
pub mod asset;
mod capture;
pub mod discover;
pub mod document;
mod trace;
pub mod world;

#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::num::NonZeroU16;

use comemo::Track;
use typst::World;
use typst::diag::{SourceResult, bail};
use typst::engine::{Engine, Route, Sink, Traced};
use typst::foundations::{Content, Selector, Smart, StyleChain, Styles, Target, TargetElem};
use typst::introspection::{EmptyIntrospector, Introspector, Locator, LocatorLink};
use typst::layout::{Abs, Axes, FixedAlignment, Frame, Length, Region, Sides, Size};
use typst::math::EquationElem;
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

/// Physical terminal cell, shared by both presentation modes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, serde::Deserialize, serde::Serialize)]
pub struct Cell {
    pub width: NonZeroU16,
    pub height: NonZeroU16,
}

/// Canvas bounds affect layout independently of scheduling priority.
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, Hash, serde::Deserialize, serde::Serialize,
)]
#[serde(rename_all = "snake_case")]
pub enum Canvas {
    #[default]
    Conceal,
    Preview,
}

pub struct Equation {
    pub frame: Frame,
    pub origin: Origin,
    pixel_per_pt: f32,
    bleed: Abs,
}

/// Keep the introspector paired with the layout callback that captured its location.
struct LayoutInput<'a> {
    intro: &'a dyn Introspector,
    content: Content,
    styles: Styles,
    measurement: Option<LocatorLink<'a>>,
    numbered: bool,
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
                let elem = intro.query_first(&Selector::Location(capture.location))?;
                let numbered = elem.to_packed::<EquationElem>().is_some_and(|eq| {
                    eq.numbering
                        .get_ref(StyleChain::new(&capture.styled.styles))
                        .is_some()
                });
                Some(LayoutInput {
                    intro,
                    content: capture.styled.child.clone(),
                    styles: capture.styled.styles.clone(),
                    // Use Typst's measure() path: a fresh synthetic tree would
                    // resolve nested page-sensitive numbering against page 1.
                    measurement: Some(LocatorLink::measure(capture.location, span)),
                    numbered,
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
                    numbered: false,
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
        self.layout_for(index, width_pt, size_pt, None)
    }

    /// Use the same captured content for grid-bound and unrestricted images.
    pub fn layout_for(
        &self,
        index: usize,
        width_pt: f64,
        size_pt: f64,
        grid: Option<(Cell, Canvas)>,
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
            numbered,
            origin,
        }) = self.input(span)
        else {
            return Ok(None);
        };
        // Only concealment may borrow space from the paragraph's leading.
        // Preview needs the full ascent and descent before snapping to rows.
        if !matches!(grid, Some((_, Canvas::Conceal))) {
            styles.set(ParElem::leading, Length::zero());
        }
        styles.set(ParElem::first_line_indent, Default::default());
        styles.set(ParElem::hanging_indent, Length::zero());
        styles.set(TextElem::size, TextSize(Abs::pt(size_pt).into()));
        let locator = measurement
            .as_ref()
            .map_or_else(Locator::root, Locator::link);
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
        let mut layout = |width| {
            typst_layout::layout_frame(
                &mut engine,
                &content,
                locator.relayout(),
                StyleChain::new(&styles),
                Region::new(Size::new(width, Abs::inf()), Axes::splat(false)),
            )
        };
        // With infinite width Typst reserves the number and its gutter on
        // both sides. A finite region smaller than that clips the formula.
        let mut frame = layout(Abs::inf())?;
        if candidate.block && numbered && frame.width() < Abs::pt(width_pt) {
            frame = layout(Abs::pt(width_pt))?;
        }
        let delayed = sink.delayed();
        if !delayed.is_empty() {
            return Err(delayed);
        }
        let (pixel_per_pt, bleed) = if let Some((cell, canvas)) = grid {
            let multiline = self.world.source_file().text()[candidate.range.clone()].contains('\n');
            let baseline = Abs::pt(size_pt);
            let cell_width = baseline * f64::from(cell.width.get()) / f64::from(cell.height.get());
            fit_canvas(&mut frame, baseline, cell_width, multiline, canvas);
            let ppi = (f64::from(cell.height.get()) * 72. / size_pt)
                .floor()
                .max(72.);
            (ppi as f32 / 72., Abs::zero())
        } else {
            (2., Abs::pt(1.))
        };
        Ok(Some(Equation {
            frame,
            origin,
            pixel_per_pt,
            bleed,
        }))
    }
}

/// Keep the same glyph scale and horizontal extent in both modes. Only
/// single-line concealment may clip a small overflow instead of adding a row.
fn fit_canvas(frame: &mut Frame, baseline: Abs, cell_width: Abs, multiline: bool, canvas: Canvas) {
    let cells = |n: f64| (n - 0.001).ceil().max(1.);
    let mut size = frame.size();
    size.y = if canvas == Canvas::Conceal && !multiline && size.y <= baseline * 1.5 {
        baseline
    } else {
        baseline * cells(size.y / baseline)
    };
    if multiline {
        size.x = cell_width * cells(size.x / cell_width);
    }
    frame.resize(size, Axes::splat(FixedAlignment::Center));
}

impl Equation {
    /// Rasterize on a transparent background using the layout's density.
    pub fn rasterize(&self) -> tiny_skia::Pixmap {
        let page = Page {
            frame: self.frame.clone(),
            bleed: Sides::splat(self.bleed),
            fill: Smart::Custom(None),
            numbering: None,
            supplement: Content::empty(),
            number: 1,
        };
        typst_render::render(
            &page,
            &typst_render::RenderOptions {
                pixel_per_pt: Scalar::new(self.pixel_per_pt.into()),
                render_bleed: true,
            },
        )
    }
}
