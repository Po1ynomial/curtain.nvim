//! Warm in-process latency, one real source edit and one demanded image per
//! sample. Run with `cargo run --release --example latency`.
use std::hint::black_box;
use std::time::{Duration, Instant};

use curtain_service::{Origin, Snapshot, world::Project};

fn main() {
    println!("µs p50/p95, 100 distinct warm edits per case");
    bench("inline", "", "$x^2 + 1000$", "", Origin::Document);
    bench(
        "display",
        "",
        "$ sum_(i=1)^n i^2 = frac(1000 n(n+1)(2n+1),6) $",
        "",
        Origin::Document,
    );
    bench(
        "trace",
        "#let k = 18\n",
        "$#k + 1000$",
        "\n#missing",
        Origin::Trace,
    );
    let context = "#set math.equation(numbering: \"(1)\")\n";
    for n in [32, 128, 512] {
        let paragraphs = |start, end| {
            (start..end)
                .map(|i| {
                    format!("Sample paragraph {i} and an equation.\n\n$ x_{i} + y = {i} $\n\n")
                })
                .collect::<String>()
        };
        bench(
            &format!("numbered+{n}"),
            &format!("{context}{}", paragraphs(0, n / 2)),
            "$ x = 1000 $",
            &format!("\n\n{}", paragraphs(n / 2, n)),
            Origin::Document,
        );
    }
}

fn bench(name: &str, prefix: &str, target: &str, suffix: &str, expected: Origin) {
    let source = format!("{prefix}{target}{suffix}");
    let start = source.find("1000").unwrap();
    let mut project = Project::from_text(&source);
    let mut timings = [const { Vec::new() }; 6];
    for i in 0..110 {
        let replacement = (1001 + i).to_string();
        let t0 = Instant::now();
        project.edit(start..start + 4, &replacement);
        let t1 = Instant::now();
        let snapshot = Snapshot::compile(&project);
        let index = snapshot
            .candidates()
            .iter()
            .position(|c| c.range.contains(&start))
            .unwrap();
        let t2 = Instant::now();
        let equation = snapshot.layout(index, 280., 11.).unwrap().unwrap();
        assert_eq!(equation.origin, expected);
        let t3 = Instant::now();
        let image = equation.rasterize();
        let t4 = Instant::now();
        black_box(image.encode_png().unwrap());
        let t5 = Instant::now();
        if i >= 10 {
            let sample = [t1 - t0, t2 - t1, t3 - t2, t4 - t3, t5 - t4, t5 - t0];
            for (series, duration) in timings.iter_mut().zip(sample) {
                series.push(duration);
            }
        }
        comemo::evict(30);
    }
    print!("{name:14}");
    for (label, mut samples) in ["edit", "compile+index", "layout", "raster", "png", "total"]
        .into_iter()
        .zip(timings)
    {
        samples.sort_unstable();
        let micros = |d: Duration| d.as_secs_f64() * 1e6;
        print!(
            " {label}={:.1}/{:.1}",
            micros(samples[49]),
            micros(samples[94])
        );
    }
    println!();
}
