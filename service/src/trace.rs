use comemo::Track;
use typst::World;
use typst::engine::{Route, Sink, Traced};
use typst::foundations::{Content, Value};
use typst::math::EquationElem;
use typst::syntax::Span;

/// Return the equation observed exactly once at `span` while evaluating the main document.
/// This does not run layout or recover surrounding styles. Unreached expressions
/// (including those deferred to layout) produce no trace.
pub fn trace_equation(world: &dyn World, span: Span) -> Option<Content> {
    let main = world.source(world.main()).ok()?;
    let mut sink = Sink::new();

    // A later error can abort the module without invalidating earlier observations.
    let _ = typst_eval::eval(
        world.track(),
        world.library(),
        Traced::new(span).track(),
        sink.track_mut(),
        Route::default().track(),
        &main,
    );

    match &sink.values()[..] {
        [(Value::Content(content), _)]
            if content.is::<EquationElem>() && content.span() == span =>
        {
            Some(content.clone())
        }
        _ => None,
    }
}
