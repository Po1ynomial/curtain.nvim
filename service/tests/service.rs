//! Black-box protocol tests against the actual persistent process.
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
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
        let mut child = Command::new(env!("CARGO_BIN_EXE_curtain-service"))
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
        assert_eq!(client.read(), json!({"event":"ready","v":3,"id":null}));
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
            command["v"] = json!(3);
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
            assert_eq!(event["v"], 3);
            assert_ne!(event["event"], "error", "{event}");
            if event["event"] == "done" {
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
            "revision":10,"text":text,"settings":{"offline":true,"inputs":{"k":"42"}}}),
        )
    }

    fn render(&mut self, objects: &Value) -> Value {
        let result = self.request(demand(objects, json!([item(objects, 0, 200)])));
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

fn demand(objects: &Value, items: Value) -> Value {
    json!({"op":"demand","doc":objects["doc"],"revision":objects["revision"],
        "generation":objects["generation"],"items":items})
}

fn item(objects: &Value, index: usize, width: u16) -> Value {
    json!({"object":objects["objects"][index]["id"],"width_pt":width,"size_pt":11})
}

fn png(event: &Value) -> &Path {
    assert_eq!(event["origin"], "document", "{event}");
    let path = Path::new(event["asset"]["path"].as_str().unwrap());
    let pixels = tiny_skia::Pixmap::load_png(path).unwrap();
    assert_eq!(event["asset"]["width"], pixels.width());
    assert_eq!(event["asset"]["height"], pixels.height());
    path
}

#[test]
fn discovery_is_lazy_and_demand_is_prioritized_deduplicated_and_width_specific() {
    let mut c = Client::start();
    let objects = &c.open(
        1,
        "main.typ",
        "#set math.equation(numbering: \"(1)\")\n🦀 $x$ and\n$ #sys.inputs.k $ <label>",
    )[0];
    assert_eq!(objects["objects"][0]["extent"]["start"]["col"], 5);
    assert_eq!(objects["objects"][1]["kind"], "block");
    let cache = c.dir.path().join("cache/v1");
    assert_eq!(fs::read_dir(&cache).unwrap().count(), 0);
    let mut preview = item(objects, 1, 140);
    let visible = preview.clone();
    preview["priority"] = json!("preview");
    let events = c.request(demand(
        objects,
        json!([
            item(objects, 0, 140),
            visible,
            preview,
            item(objects, 1, 280)
        ]),
    ));
    assert_eq!(events.len(), 3);
    assert_eq!(events[0]["object"], objects["objects"][1]["id"]);
    assert_eq!(events[0]["asset"]["width"], 284);
    assert_eq!(events[2]["asset"]["width"], 564);
    assert_ne!(png(&events[0]), png(&events[2]));
    assert_eq!(png(&events[1]), png(&c.render(objects)));
    assert_eq!(fs::read_dir(&cache).unwrap().count(), 3);
    c.request(json!({"op":"shutdown"}));
    assert!(c.child.wait().unwrap().success());
}

#[test]
fn incomplete_ids_are_for_retained_previews_not_demand() {
    let mut c = Client::start();
    let initial = &c.open(1, "main.typ", "$new^$\n🦀 $x$")[0];
    assert_eq!(initial["incomplete"], json!([]));
    let id = &initial["objects"][0]["id"];
    let broken = &c.request(json!({"op":"edit","doc":1,"base":10,"revision":11,
        "first":1,"last":2,"lines":["🦀 $", "α"]}))[0];
    assert_eq!(broken["objects"], json!([]));
    assert_eq!(
        broken["incomplete"],
        json!([{"id":id,"extent":{
            "start":{"row":1,"col":5},"end":{"row":2,"col":2}
        }}])
    );
    c.error(
        demand(broken, json!([item(initial, 0, 200)])),
        "invalid_demand",
    );
    let refreshed = &c.request(json!({"op":"revalidate","doc":1}))[0];
    assert_eq!(refreshed["incomplete"], broken["incomplete"]);
    let repaired = &c.request(json!({"op":"replace","doc":1,"revision":12,
        "text":"$new^$\n🦀 $x^2$"}))[0];
    assert_eq!(repaired["incomplete"], json!([]));
    assert_eq!(&repaired["objects"][0]["id"], id);
}

#[test]
fn virtual_documents_import_relative_to_the_root_and_follow_unsaved_files() {
    let mut c = Client::start();
    let root = c.dir.path().to_owned();
    let mut open = json!({"op":"open", "doc":1, "revision":1, "root":".",
        "text":"#import \"main.typ\": radius\n$#radius$", "settings":{"offline":true}});
    c.error(open.clone(), "invalid_path");
    open["root"] = json!(root);
    fs::write(root.join("main.typ"), "#let radius = 1").unwrap();
    let main = &c.request(open)[0];
    let first = c.render(main);
    let opened = c.open(2, "main.typ", "#let radius = 2");
    assert_eq!(opened[1]["doc"], 1);
    assert_ne!(png(&first), png(&c.render(&opened[1])));
    let closed = c.request(json!({"op":"close", "doc":2}));
    assert_eq!(png(&first), png(&c.render(&closed[0])));
}

#[test]
fn overlays_and_disk_revalidation_change_assets_but_not_editor_identity() {
    let mut c = Client::start();
    let import = c.dir.path().join("notation.typ");
    fs::write(&import, "#let radius = 1").unwrap();
    let main = &c.open(1, "a.typ", "#import \"notation.typ\": radius\n$#radius$")[0];
    let first = c.render(main);
    let old_png = fs::read(png(&first)).unwrap();
    // Do not churn the main buffer for unrelated overlays, but keep its
    // dependency on notation.typ even after retiring the old world.
    assert_eq!(c.open(3, "unrelated.typ", "$z$").len(), 1);
    assert_eq!(png(&c.render(main)), png(&first));
    assert!(c.request(json!({"op":"close", "doc":3})).is_empty());
    let opened = c.open(2, "notation.typ", "#let radius = 2");
    let from_overlay = &opened[1];
    assert!(from_overlay["id"].is_null());
    assert_eq!(from_overlay["revision"], main["revision"]);
    assert_eq!(from_overlay["objects"][0]["id"], main["objects"][0]["id"]);
    assert_ne!(
        from_overlay["objects"][0]["render_revision"],
        main["objects"][0]["render_revision"]
    );
    c.error(demand(main, json!([])), "stale_demand");
    let second = c.render(from_overlay);
    assert_ne!(png(&first), png(&second));
    let changed = c.request(json!({"op":"edit","doc":2,"base":10,"revision":13,
        "first":0,"last":1,"lines":["#let radius = 3"]}));
    let third = c.render(&changed[1]);
    assert_ne!(png(&second), png(&third));
    let closed = c.request(json!({"op":"close","doc":2}));
    assert_eq!(png(&c.render(&closed[0])), png(&first));
    fs::write(import, "#let radius = 3").unwrap();
    let refreshed = c.request(json!({"op":"revalidate"}));
    assert_eq!(png(&c.render(&refreshed[0])), png(&third));
    assert_eq!(fs::read(png(&first)).unwrap(), old_png);
}

#[cfg(unix)]
#[test]
fn linked_preamble_tracks_edits_through_the_link_and_the_external_target() {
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
    let disk = c.render(main);
    let original = png(&disk);
    let mut edited = None;
    for file in ["shared.typ", "paper/preamble.typ"] {
        let opened = c.open(2, file, "#let k = 2");
        assert_eq!(opened[1]["doc"], 1);
        assert!(opened[1]["id"].is_null());
        let second = c.render(&opened[1]);
        assert_ne!(png(&second), original);
        let changed = c.request(json!({"op":"edit", "doc":2, "base":10, "revision":11,
            "first":0, "last":1, "lines":["#let k = 3"]}));
        let third = c.render(&changed[1]);
        assert_ne!(png(&third), png(&second));
        assert_eq!(
            edited.get_or_insert_with(|| png(&third).to_owned()),
            png(&third)
        );
        let closed = c.request(json!({"op":"close", "doc":2}));
        assert_eq!(png(&c.render(&closed[0])), original);
    }
    fs::remove_file(&link).unwrap();
    fs::write(c.dir.path().join("other.typ"), "#let k = 3").unwrap();
    symlink("../other.typ", link).unwrap();
    let refreshed = c.request(json!({"op":"revalidate"}));
    assert_eq!(png(&c.render(&refreshed[0])), edited.unwrap());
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
        requests.push(demand(&opened[0], json!([item(&opened[0], 0, 200)])));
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
                files.insert(id, png(&event).to_owned());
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
    c.error(json!({"op":"shutdown","v":99}), "version");
    c.error(json!({"op":"unknown"}), "invalid_request");
    let initial = &c.open(1, "a.typ", "$x$\n#unknown")[0];
    c.error(
        json!({"op":"edit","doc":1,"base":9,"revision":11,"first":0,"last":1,"lines":[]}),
        "resync",
    );
    c.error(
        json!({"op":"edit","doc":1,"base":10,"revision":11,"first":0,"last":4,"lines":[]}),
        "resync",
    );
    c.error(
        json!({"op":"replace","doc":1,"revision":9,"text":""}),
        "stale_revision",
    );
    c.error(
        demand(initial, json!([item(initial, 0, 0)])),
        "invalid_demand",
    );
    assert_eq!(c.render(initial)["origin"], "trace");
    let repaired = c.request(json!({"op":"replace","doc":1,"revision":12,"text":"#unknown\n$x$"}));
    assert_eq!(c.render(&repaired[0])["status"], "unavailable");
    let fixed = c.request(
        json!({"op":"edit","doc":1,"base":12,"revision":13,"first":0,"last":1,"lines":[]}),
    );
    assert_eq!(c.render(&fixed[0])["origin"], "document");
    c.request(json!({"op":"close","doc":1}));
    c.error(demand(initial, json!([])), "not_open");
    c.open(1, "a.typ", "$y$");
    c.error(demand(initial, json!([])), "stale_demand");
}
