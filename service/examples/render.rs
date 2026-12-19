use std::error::Error;
use std::path::PathBuf;

use curtain_service::{Snapshot, world::Project};

fn main() -> Result<(), Box<dyn Error>> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target/probe");
    std::fs::create_dir_all(&dir)?;
    let text = include_str!("../fixtures/probe.typ");
    let mut project = Project::from_text(text);
    project.insert(
        "/lib/notation.typ",
        include_str!("../fixtures/notation.typ"),
    );
    let snapshot = Snapshot::compile(&project);
    let doc = snapshot.document().as_ref().map_err(|e| format!("{e:?}"))?;
    typst_render::render(&doc.pages()[0], &Default::default())
        .save_png(dir.join("document.png"))?;
    for (idx, candidate) in snapshot.candidates().iter().enumerate() {
        for width in [140, 280] {
            let equation = snapshot
                .layout(idx, width as f64, 11.)
                .map_err(|e| format!("{e:?}"))?
                .ok_or_else(|| format!("missing {candidate:?}"))?;
            let image = equation.rasterize();
            println!(
                "{idx} {} @ {width}pt: {} × {}px",
                &text[candidate.range.clone()],
                image.width(),
                image.height()
            );
            image.save_png(dir.join(format!("eq-{idx}-{width}.png")))?;
        }
    }
    println!("{}", dir.display());
    Ok(())
}
