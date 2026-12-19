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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Project;
    use typst::syntax::{SyntaxKind, SyntaxNode};

    fn trace(text: &str) -> Option<Content> {
        let world = Project::from_text(text);
        let source = world.source(world.main()).unwrap();
        // Probe evaluator behavior even for constructs excluded by discovery.
        fn first_equation(node: &SyntaxNode) -> Option<Span> {
            if node.kind() == SyntaxKind::Equation {
                return Some(node.span());
            }
            node.children().find_map(first_equation)
        }
        trace_equation(&world, first_equation(source.root()).unwrap())
    }

    #[test]
    fn resolves_function_parameters_in_scope() {
        let equation = trace("#let f(n) = [$#n$]\n#f(42)").unwrap();
        assert_eq!(equation.plain_text(), "42");
    }

    #[test]
    fn keeps_observations_before_errors() {
        assert!(trace("$x$\n#missing").is_some());
        assert!(trace("$x$\n#let incomplete =").is_some());
        assert!(trace("#missing\n$x$").is_none());
    }

    #[test]
    fn rejects_repeated_evaluations_even_if_identical() {
        assert!(trace("#for i in (1, 2) [$x$]").is_none());
    }

    #[test]
    fn rejects_non_equation_content() {
        let world = Project::from_text("text");
        let source = world.source(world.main()).unwrap();
        let span = source.root().children().next().unwrap().span();
        assert!(trace_equation(&world, span).is_none());
    }
}
