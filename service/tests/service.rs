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
    let bytes = fs::read(event["asset"]["path"].as_str().unwrap()).unwrap();
    let pixels = tiny_skia::Pixmap::decode_png(&bytes).unwrap();
    assert_eq!(event["asset"]["width"], pixels.width());
    assert_eq!(event["asset"]["height"], pixels.height());
    pixels.take()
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
