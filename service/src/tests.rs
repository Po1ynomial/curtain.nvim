use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use crate::world::{Environment, Project, file_id};
use crate::{Cell, Equation, Origin, Snapshot};
use typst::foundations::NativeElement;
use typst::introspection::Introspector;
use typst::layout::{Frame, FrameItem};
use typst::math::EquationElem;
use typst::syntax::Source;
use typst_layout::PagedDocument;

const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures");
static ENV: LazyLock<Environment> =
    LazyLock::new(|| Environment::new(Default::default(), false, [0; 3]));

fn revision(main: Source, overlays: HashMap<PathBuf, Source>) -> Project {
    Project::new(main, ROOT.into(), overlays, &ENV)
}

pub(super) fn project(text: &str) -> Project {
    let root = Path::new(ROOT);
    let id = file_id(root, &root.join("equations.typ")).unwrap();
    revision(Source::new(id, text.into()), HashMap::new())
}

fn text(frame: &Frame) -> String {
    let mut result = String::new();
    for (_, item) in frame.items() {
        match item {
            FrameItem::Group(group) => result.push_str(&text(&group.frame)),
            FrameItem::Text(run) => result.push_str(&run.text),
            _ => {}
        }
    }
    result
}

fn layout(snapshot: &Snapshot, index: usize) -> Equation {
    snapshot.layout(index, 240., 11.).unwrap().unwrap()
}

fn fixture() -> Project {
    project(include_str!("../tests/fixtures/equations.typ"))
}

#[test]
fn frame_annotations_do_not_change_the_document() {
    for project in [
        fixture(),
        project(
            "#set page(width: 130pt, height: 120pt, margin: 8pt)\n#let s = [An $x$ next to $y$ with other text.]\n#s #s #s #s #s #s #s #s",
        ),
    ] {
        let original = typst::compile::<PagedDocument>(&project.uninstrumented())
            .output
            .unwrap();
        let snapshot = Snapshot::compile(&project);
        let actual = snapshot.document().as_ref().unwrap();
        let equations = |doc: &PagedDocument| {
            let intro: &dyn Introspector = doc.introspector().as_ref();
            intro
                .query(&EquationElem::ELEM.select())
                .iter()
                .map(|e| (e.span(), e.location()))
                .collect::<Vec<_>>()
        };
        assert!(!equations(&original).is_empty());
        assert_eq!(equations(&original), equations(actual));
        assert_eq!(original.pages().len(), actual.pages().len());
        for (a, b) in original.pages().iter().zip(actual.pages()) {
            let before = typst_render::render(a, &Default::default());
            let after = typst_render::render(b, &Default::default());
            assert_eq!(a.frame.size(), b.frame.size());
            assert!(
                before.data() == after.data(),
                "instrumentation changed pixels"
            );
        }
    }
}

#[test]
fn numbered_equations_keep_real_counter_and_inherited_styles() {
    let project = fixture();
    let snapshot = Snapshot::compile(&project);
    snapshot.document().as_ref().unwrap();
    for (index, number) in [(1, "(1)"), (2, "Eq.11"), (3, "(12)")] {
        for width in [140., 280.] {
            let eq = snapshot.layout(index, width, 11.).unwrap().unwrap();
            assert_eq!(eq.origin, Origin::Document);
            assert_eq!(eq.frame.width().to_pt(), width);
            let value = text(&eq.frame).replace(' ', "");
            assert!(value.contains(number), "expected {number} in {value:?}");
            let image = eq.rasterize();
            assert!(image.pixels().iter().any(|pixel| pixel.alpha() == 0));
            assert!(image.pixels().iter().any(|p| p.blue() > p.red()));
        }
    }
    let unnumbered = layout(&snapshot, 4);
    assert!(unnumbered.frame.width().to_pt() < 200.);
    assert!(text(&layout(&snapshot, 2).frame).contains('7'));
    assert!(text(&layout(&snapshot, 3).frame).contains('4'));
}

#[test]
fn inserting_an_equation_renumbers_later_equations() {
    let project = project("#set math.equation(numbering: \"(1)\")\n$ x $\n#pagebreak()\n$ y $");
    let before = Snapshot::compile(&project);
    assert!(text(&layout(&before, 1).frame).contains("(2)"));
    let pos = project.source_file().text().find("$ x").unwrap();
    let mut main = project.source_file().clone();
    main.edit(pos..pos, "$ a $\n");
    let project = revision(main, HashMap::new());
    let after = Snapshot::compile(&project);
    assert!(text(&layout(&after, 2).frame).contains("(3)"));
}

#[test]
fn dependency_edit_changes_pixels_without_changing_source() {
    let project = fixture();
    let path = Path::new(ROOT).join("notation.typ");
    let original = Snapshot::compile(&project);
    assert!(original.dependencies().contains(&path));

    // Override the real import with an unsaved buffer in the next revision.
    let id = file_id(Path::new(ROOT), &path).unwrap();
    let overlay = Source::new(id, "#let velocity = $sqrt(12345)$".into());
    let updated = Snapshot::compile(&revision(
        project.source_file().clone(),
        HashMap::from([(path.clone(), overlay)]),
    ));
    assert!(updated.dependencies().contains(&path));
    assert!(layout(&updated, 0).rasterize().width() > layout(&original, 0).rasterize().width());
}

#[test]
fn editor_size_overrides_document_size() {
    let project = project("#set text(size: 24pt)\n$frac(1, 22)$");
    let snapshot = Snapshot::compile(&project);
    let small = layout(&snapshot, 0);
    let big = snapshot.layout(0, 240., 22.).unwrap().unwrap();
    assert!((big.frame.width().to_pt() / small.frame.width().to_pt() - 2.).abs() < 0.01);
}

#[test]
fn fallback_respects_reachability_in_an_invalid_document() {
    let project = project("#let k = 42\n$ #k $\n#missing\n$ y $");
    let snapshot = Snapshot::compile(&project);
    assert!(snapshot.document().is_err());
    let recovered = layout(&snapshot, 0);
    assert_eq!(recovered.origin, Origin::Trace);
    assert!(text(&recovered.frame).contains("42"));
    assert!(snapshot.layout(1, 240., 11.).unwrap().is_none());
}

#[test]
fn counter_includes_generated_equations_but_not_unnumbered_ones() {
    let project = project(
        r#"
#set math.equation(numbering: "(1)")
#for i in range(3) [$ #i $]
#[
  #set math.equation(numbering: none)
  $ x $
]
$ y $
"#,
    );
    let snapshot = Snapshot::compile(&project);
    snapshot.document().as_ref().unwrap();
    assert!(!text(&layout(&snapshot, 0).frame).contains('('));
    assert!(text(&layout(&snapshot, 1).frame).contains("(4)"));
}

#[test]
fn contextual_number_uses_document_location_not_editor_page() {
    let project = project(
        r#"
#set math.equation(numbering: n => context [P#counter(page).get().first():#n])
$ a $
#pagebreak()
$ b $
"#,
    );
    let snapshot = Snapshot::compile(&project);
    let pages = snapshot.document().as_ref().unwrap().pages();
    for (i, expected) in ["P1:1", "P2:2"].into_iter().enumerate() {
        assert!(text(&pages[i].frame).contains(expected));
        let value = text(&layout(&snapshot, i).frame);
        assert!(
            value.contains(expected),
            "{expected} not found in {value:?}"
        );
    }
}

#[test]
fn a_style_only_edit_changes_the_equation_color() {
    let project = project("#show math.equation: set text(fill: red)\n$x$");
    let first = Snapshot::compile(&project);
    let red = layout(&first, 0).rasterize();
    let pos = project.source_file().text().find("red").unwrap();
    let mut main = project.source_file().clone();
    main.edit(pos..pos + 3, "blue");
    let project = revision(main, HashMap::new());
    let second = Snapshot::compile(&project);
    let blue = layout(&second, 0).rasterize();
    assert!(red.pixels().iter().any(|p| p.red() > p.blue()));
    assert!(blue.pixels().iter().any(|p| p.blue() > p.red()));
}

#[test]
fn narrow_display_keeps_the_complete_equation_and_number_gutter() {
    let formula = "$ x_1 + x_2 + x_3 + x_4 + x_5 + x_6 + x_7 + x_8 + x_9 + x_10 $";
    let project = project(&format!(
        "{formula}\n#set math.equation(numbering: \"(1)\")\n{formula}"
    ));
    let snapshot = Snapshot::compile(&project);
    let cell = Cell {
        width: 7.try_into().unwrap(),
        height: 13.try_into().unwrap(),
    };
    let at = |index, width| {
        snapshot
            .layout_for(index, width, 11., Some(cell))
            .unwrap()
            .unwrap()
    };
    let plain = at(0, 178.);
    let numbered = at(1, 178.);
    for eq in [&plain, &numbered] {
        assert!(eq.frame.width().to_pt() > 178.);
        assert!(text(&eq.frame).contains("10"));
    }
    assert!(text(&numbered.frame).contains("(1)"));
    assert!(numbered.frame.width() > plain.frame.width());
    assert_eq!(at(0, 456.).frame.width(), plain.frame.width());
    assert_eq!(at(1, 456.).frame.width().to_pt(), 456.);
}

#[test]
fn inline_symbols_keep_their_baseline_next_to_ascenders_and_descenders() {
    let snapshot = Snapshot::compile(&project("$x$ $x A$ $x y$"));
    // Exactly two pixels per point, so a centered crop has no rounding error.
    let cell = Cell {
        width: 11.try_into().unwrap(),
        height: 22.try_into().unwrap(),
    };
    let render = |index| {
        let eq = snapshot
            .layout_for(index, 1., 11., Some(cell))
            .unwrap()
            .unwrap();
        let (full, crop) = eq.images();
        crop.unwrap_or(full)
    };
    let x = render(0);
    assert_eq!(x.height(), 22);
    for index in [1, 2] {
        let line = render(index);
        let left = tiny_skia::IntRect::from_xywh(0, 0, x.width(), x.height()).unwrap();
        assert!(
            line.clone_rect(left).unwrap() == x,
            "x moved in formula {index}"
        );
    }
}

#[test]
fn tall_inline_math_is_not_clipped_to_paragraph_leading() {
    let project = project("$frac(1, sqrt(2))$");
    let snapshot = Snapshot::compile(&project);
    let cell = Cell {
        width: 10.try_into().unwrap(),
        height: 20.try_into().unwrap(),
    };
    let equation = snapshot
        .layout_for(0, 240., 11., Some(cell))
        .unwrap()
        .unwrap();
    let (image, crop) = equation.images();
    let crop = crop.unwrap();
    assert_eq!(crop.height(), u32::from(cell.height.get()));
    assert!(image.height() > crop.height());
    let ink = |image: &tiny_skia::Pixmap| image.pixels().iter().filter(|p| p.alpha() > 0).count();
    assert!(ink(&image) > ink(&crop), "preview lost the overflow");
}

#[test]
fn aligned_displays_preserve_paragraph_leading_independently_of_source_lines() {
    let cell = Cell {
        width: 10.try_into().unwrap(),
        height: 20.try_into().unwrap(),
    };
    for formula in [
        "$\n x &= 1 \\\n x &= 1 \\\n x &= 1\n$",
        r"$ x &= 1 \ x &= 1 \ x &= 1 $",
    ] {
        let height = |settings: &str| {
            let snapshot = Snapshot::compile(&project(&format!("{settings}\n{formula}")));
            let equation = snapshot
                .layout_for(0, 240., 11., Some(cell))
                .unwrap()
                .unwrap();
            equation.rasterize().height()
        };
        let default = height("");
        assert!(height("#set par(leading: 0pt)") < default);
        assert!(height("#set par(leading: 1em)") > default);
    }
}

#[test]
fn no_arbitrary_capture_for_reused_or_replaced_content() {
    for source in [
        "#let twice(x) = [#x #x]\n#twice[$x$]",
        "#show math.equation: it => [omitted]\n$x$",
    ] {
        let project = project(source);
        let snapshot = Snapshot::compile(&project);
        snapshot.document().as_ref().unwrap();
        assert!(snapshot.layout(0, 240., 11.).unwrap().is_none(), "{source}");
    }
}

#[test]
fn recovery_policies_render_valid_documents_identically() {
    use crate::{Compiler, Recovery, discover::discover};

    let world = fixture();
    let compiler = Compiler::default();
    let render = |policy| compiler.compile(world.clone(), discover(world.source_file()), policy);
    let strict = render(Recovery::Strict);
    let best_effort = render(Recovery::BestEffort);
    for i in 0..strict.candidates().len() {
        let a = layout(&strict, i).rasterize();
        let b = layout(&best_effort, i).rasterize();
        assert!(a == b, "different rendering for equation {i}");
    }
}
