//! Black-box protocol tests against the actual persistent process.
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::Duration;

use serde_json::{Value, json};
use tempfile::TempDir;

struct Client {
    child: Child,
    events: Receiver<Value>,
    dir: TempDir,
    seq: u64,
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Client {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let previews = dir.path().join("previews");
        fs::create_dir(&previews).unwrap();
        let mut child = Command::new(env!("CARGO_BIN_EXE_curtain-service"))
            .env("CURTAIN_PREVIEW_PARENT", previews)
            .args(["--cache-dir"])
            .arg(dir.path().join("cache"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, events) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let event = serde_json::from_str(&line.unwrap()).unwrap();
                if tx.send(event).is_err() {
                    break;
                }
            }
        });
        let client = Self {
            child,
            events,
            dir,
            seq: 0,
        };
        let ready = client.read();
        assert_eq!(ready["event"], "ready");
        assert_eq!(ready["v"], 4);
        assert!(ready["id"].is_null());
        client
    }

    fn read(&self) -> Value {
        self.events
            .recv_timeout(Duration::from_secs(15))
            .expect("service stopped responding")
    }

    fn send(&mut self, mut command: Value) -> u64 {
        self.seq += 1;
        command["id"] = json!(self.seq);
        if command.get("v").is_none() {
            command["v"] = json!(4);
        }
        writeln!(self.child.stdin.as_mut().unwrap(), "{command}").unwrap();
        self.seq
    }

    fn request(&mut self, command: Value) -> Vec<Value> {
        let id = self.send(command);
        let mut events = vec![];
        loop {
            let event = self.read();
            assert!(event["id"] == id || event["id"].is_null(), "{event}");
            assert_eq!(event["v"], 4);
            assert_ne!(event["event"], "error", "{event}");
            if event["event"] == "done" {
                assert_eq!(event["id"], id);
                assert_eq!(event["status"], "ok");
                return events;
            }
            events.push(event);
        }
    }

    fn error(&mut self, command: Value, code: &str) {
        let id = self.send(command);
        let event = self.read();
        assert_eq!(event["id"], id);
        assert_eq!(event["event"], "error");
        assert_eq!(event["code"], code, "{event}");
    }

    fn open(&mut self, doc: u64, file: &str, text: &str) -> Vec<Value> {
        let root = self.dir.path();
        self.request(
            json!({"op":"open","doc":doc,"path":root.join(file),"root":root,
            "revision":10,"text":text,"settings":{"offline":true}}),
        )
    }

    fn render(&mut self, objects: &Value) -> Value {
        let result = self.request(demand(objects));
        assert_eq!(result.len(), 1);
        let event = &result[0];
        assert_eq!(event["event"], "rendered");
        for field in ["doc", "revision", "generation"] {
            assert_eq!(event[field], objects[field]);
        }
        assert_eq!(
            event["render_revision"],
            objects["objects"][0]["render_revision"]
        );
        event.clone()
    }
}

fn demand(objects: &Value) -> Value {
    json!({"op":"demand","doc":objects["doc"],"revision":objects["revision"],
        "generation":objects["generation"],"items":[{"object":objects["objects"][0]["id"],
        "width_pt":200,"size_pt":11}]})
}

fn png(event: &Value) -> Vec<u8> {
    assert_eq!(event["status"], "ready", "{event}");
    pixels(event)
}

fn pixels(event: &Value) -> Vec<u8> {
    let bytes = fs::read(event["asset"]["path"].as_str().unwrap()).unwrap();
    let pixels = tiny_skia::Pixmap::decode_png(&bytes).unwrap();
    assert_eq!(event["asset"]["width"], pixels.width());
    assert_eq!(event["asset"]["height"], pixels.height());
    pixels.take()
}

fn with_highlight(c: &mut Client, text: &str) -> Value {
    c.request(json!({"op":"open","doc":1,"revision":1,"root":c.dir.path(),
        "text":text,"settings":{"offline":true,"preview_highlight":true}}))
        .remove(0)
}

fn cursor(index: &Value, row: usize, col: usize, insert: bool) -> Value {
    let mut request = demand(index);
    request["items"][0]["priority"] = json!("preview");
    request["items"][0]["cursor"] = json!({"row":row,"col":col,"insert":insert,"color":[255,0,0]});
    request
}

#[test]
fn fraction_arguments_and_call_select_distinct_ink_on_the_original_canvas() {
    let mut c = Client::start();
    let index = with_highlight(&mut c, "α $frac(a, b)$");
    let plain = c.render(&index);
    let original = png(&plain);
    let mut mask = |prefix: &str| {
        let reply = c.request(cursor(&index, 0, prefix.len(), false)).remove(0);
        assert_eq!(reply["asset"]["width"], plain["asset"]["width"]);
        assert_eq!(reply["asset"]["height"], plain["asset"]["height"]);
        pixels(&reply)
            .as_chunks::<4>()
            .0
            .iter()
            .zip(original.as_chunks::<4>().0)
            .enumerate()
            .filter_map(|(i, (pixel, base))| {
                // Antialiasing can round coverage differently for red and black.
                assert_eq!(pixel[3] == 0, base[3] == 0);
                if pixel == base {
                    return None;
                }
                assert_eq!(*pixel, [pixel[3], 0, 0, pixel[3]]);
                Some(i)
            })
            .collect::<Vec<_>>()
    };
    let numerator = mask("α $frac(");
    let denominator = mask("α $frac(a, ");
    let whole = mask("α $");
    assert!(numerator.last().unwrap() < denominator.first().unwrap());
    assert!(whole.len() > numerator.len() + denominator.len()); // includes the rule
    assert_eq!(
        whole.len(),
        original
            .as_chunks::<4>()
            .0
            .iter()
            .filter(|p| p[3] > 0)
            .count()
    );
    assert_eq!(png(&c.render(&index)), original);
}

#[test]
fn cursor_columns_use_utf8_bytes_and_only_fall_back_one_character() {
    let mut c = Client::start();
    let index = with_highlight(&mut c, "$\nβ  + alpha\n$");
    c.render(&index);
    c.error(cursor(&index, 1, 1, false), "invalid_demand");
    let beta = pixels(&c.request(cursor(&index, 1, 0, false))[0]);
    let left = c.request(cursor(&index, 1, 2, true)).remove(0);
    assert_eq!(beta, pixels(&left));
    assert!(left["valid_cols"][1].as_u64().unwrap() <= 3);
    for (col, insert) in [(2, false), (3, true)] {
        let space = c.request(cursor(&index, 1, col, insert)).remove(0);
        assert!(space["asset"].is_null());
    }
    let alpha = c.request(cursor(&index, 1, 7, false)).remove(0);
    assert_ne!(pixels(&alpha), beta);
    assert_eq!(
        pixels(&alpha),
        pixels(&c.request(cursor(&index, 1, 6, false))[0])
    );
}

#[test]
fn attachment_includes_both_operands_but_an_unused_argument_has_no_ink() {
    let mut c = Client::start();
    let index = with_highlight(&mut c, "#let fixed(x) = $z$\n$ x^2 + fixed(y) $");
    c.render(&index);
    let mut red = |col| {
        let image = pixels(&c.request(cursor(&index, 1, col, false))[0]);
        image
            .as_chunks::<4>()
            .0
            .iter()
            .map(|p| p[0] > 0)
            .collect::<Vec<_>>()
    };
    let base = red(2);
    let exponent = red(4);
    let both = red(3);
    assert!(base != exponent && base.contains(&true) && exponent.contains(&true));
    assert!(
        both.iter()
            .enumerate()
            .all(|(i, &pixel)| pixel == (base[i] || exponent[i]))
    );
    let argument = c.request(cursor(&index, 1, 14, false)).remove(0);
    assert!(argument["asset"].is_null());
}

#[test]
fn temporary_image_failure_preserves_placements_and_allows_retry() {
    let mut c = Client::start();
    let index = with_highlight(&mut c, "$x$ and $y$");
    let base = png(&c.render(&index));
    let tint = cursor(&index, 0, 1, false);
    let mut request = tint.clone();
    let mut neighbor = demand(&index)["items"][0].clone();
    neighbor["object"] = index["objects"][1]["id"].clone();
    request["items"].as_array_mut().unwrap().push(neighbor);
    let previews = c.dir.path().join("previews");
    fs::remove_dir(&previews).unwrap();
    let replies = c.request(request);
    assert_eq!(replies[0]["status"], "unavailable");
    png(&replies[1]);
    assert_eq!(png(&c.render(&index)), base);
    fs::create_dir(&previews).unwrap();
    assert_ne!(pixels(&c.request(tint)[0]), base);
}

#[test]
fn cursor_motion_cannot_mix_new_disk_contents_with_a_cached_placement() {
    let mut c = Client::start();
    let data = c.dir.path().join("n.txt");
    fs::write(&data, "1").unwrap();
    let index = with_highlight(&mut c, "$ x + #read(\"n.txt\") $");
    let plain = png(&c.render(&index));
    fs::write(&data, "123456789").unwrap();
    c.open(2, "unrelated.typ", "text"); // retires the world, not this placement
    let reply = c.request(cursor(&index, 0, 2, false)).remove(0);
    let colored = pixels(&reply);
    assert_ne!(plain, colored);
    assert!(
        plain
            .iter()
            .skip(3)
            .step_by(4)
            .eq(colored.iter().skip(3).step_by(4))
    );
    let path = std::path::Path::new(reply["asset"]["path"].as_str().unwrap());
    c.request(json!({"op":"close","doc":1}));
    assert!(!path.exists());
}

#[test]
fn virtual_document_follows_unsaved_imports_then_returns_to_disk() {
    let mut c = Client::start();
    let root = c.dir.path().to_owned();
    fs::write(root.join("defs.typ"), "#let k = 1").unwrap();
    let main = &c.request(json!({"op":"open","doc":1,"revision":1,"root":root,
        "text":"#import \"defs.typ\": k\n$#k$", "settings":{"offline":true}}))[0];
    let disk = png(&c.render(main));
    let opened = c.open(2, "defs.typ", "#let k = 2");
    let updated = &opened[1];
    assert!(updated["id"].is_null());
    assert_eq!(updated["doc"], 1);
    assert_eq!(updated["objects"][0]["id"], main["objects"][0]["id"]);
    c.error(demand(main), "stale_demand");
    assert_ne!(disk, png(&c.render(updated)));
    let closed = c.request(json!({"op":"close","doc":2}));
    assert_eq!(disk, png(&c.render(&closed[0])));
}

#[cfg(unix)]
#[test]
fn linked_preamble_tracks_unsaved_target_and_retargeted_link() {
    use std::os::unix::fs::symlink;
    let mut c = Client::start();
    let paper = c.dir.path().join("paper");
    fs::create_dir(&paper).unwrap();
    let target = c.dir.path().join("shared.typ");
    let link = paper.join("preamble.typ");
    fs::write(&target, "#let k = 1").unwrap();
    symlink("../shared.typ", &link).unwrap();
    let main = &c.request(json!({"op":"open", "doc":1, "revision":1,
        "root":paper, "path":paper.join("main.typ"), "settings":{"offline":true},
        "text":"#import \"preamble.typ\": k\n$#k$"}))[0];
    let original = png(&c.render(main));
    let opened = c.open(2, "shared.typ", "#let k = 2");
    let edited = png(&c.render(&opened[1]));
    assert_ne!(edited, original);
    let closed = c.request(json!({"op":"close","doc":2}));
    assert_eq!(png(&c.render(&closed[0])), original);
    fs::remove_file(&link).unwrap();
    fs::write(c.dir.path().join("other.typ"), "#let k = 2").unwrap();
    symlink("../other.typ", link).unwrap();
    let refreshed = c.request(json!({"op":"revalidate"}));
    assert_eq!(png(&c.render(&refreshed[0])), edited);
}

#[test]
fn concurrent_projects_with_identical_virtual_paths_do_not_share_imports() {
    let mut c = Client::start();
    let mut requests = vec![];
    for doc in [1, 2] {
        let root = c.dir.path().join(format!("project{doc}"));
        fs::create_dir(&root).unwrap();
        fs::write(root.join("defs.typ"), format!("#let k = {doc}")).unwrap();
        let opened = c.request(json!({"op":"open","doc":doc,"root":root,
            "path":root.join("main.typ"),"revision":1,"settings":{"offline":true},
            "text":"#import \"defs.typ\": k\n$#k$"}));
        requests.push(demand(&opened[0]));
    }
    let ids = [c.send(requests[0].clone()), c.send(requests[1].clone())];
    let mut files = std::collections::HashMap::new();
    let mut done = vec![];
    for _ in 0..4 {
        let event = c.read();
        let id = event["id"].as_u64().unwrap();
        assert!(ids.contains(&id) && !done.contains(&id));
        match event["event"].as_str() {
            Some("rendered") => {
                assert_eq!(id, ids[event["doc"].as_u64().unwrap() as usize - 1]);
                files.insert(id, png(&event));
            }
            Some("done") => {
                assert!(files.contains_key(&id));
                assert_eq!(event["status"], "ok");
                done.push(id);
            }
            _ => panic!("{event}"),
        }
    }
    assert_eq!(done.len(), 2);
    assert_ne!(files[&ids[0]], files[&ids[1]]);
}

#[test]
fn malformed_requests_and_invalid_edits_do_not_desynchronize_the_stream() {
    let mut c = Client::start();
    writeln!(c.child.stdin.as_mut().unwrap(), "not json").unwrap();
    assert_eq!(c.read()["code"], "invalid_request");
    c.error(json!({"op":"shutdown","v":1}), "version");
    let initial = &c.open(1, "a.typ", "$x$")[0];
    c.error(
        json!({"op":"edit","doc":1,"base":9,"revision":11,"first":0,"last":1,"lines":[]}),
        "resync",
    );
    let original = png(&c.render(initial));
    let fixed = c.request(json!({"op":"replace","doc":1,"revision":12,"text":"$y$"}));
    assert_ne!(original, png(&c.render(&fixed[0])));
    c.request(json!({"op":"shutdown"}));
    assert!(c.child.wait().unwrap().success());
}
