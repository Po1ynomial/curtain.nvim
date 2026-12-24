//! Hold worker results until after the next request to reproduce races deterministically.
use super::*;
use curtain_service::asset::Store;
use serde_json::{Value, json};

fn events(out: &[u8]) -> Vec<Value> {
    serde_json::Deserializer::from_slice(out)
        .into_iter()
        .collect::<Result<_, _>>()
        .unwrap()
}

fn request(session: &mut Session, id: Id, value: Value) -> Vec<Value> {
    let mut out = vec![];
    session
        .handle(&mut out, id, serde_json::from_value(value).unwrap())
        .unwrap();
    events(&out)
}

fn open(session: &mut Session, doc: Id, text: &str) -> Value {
    request(
        session,
        doc,
        json!({"op":"open", "doc":doc, "revision":1,
        "root":std::env::temp_dir(), "text":text, "settings":{"offline":true}}),
    )
    .remove(0)
}

fn demand(session: &mut Session, id: Id, index: &Value, priority: &str) -> Vec<Value> {
    request(
        session,
        id,
        json!({"op":"demand", "doc":index["doc"], "revision":index["revision"],
        "generation":index["generation"], "items":[{"object":index["objects"][0]["id"],
        "width_pt":160,"size_pt":11,"priority":priority}]}),
    )
}

fn finish(session: &mut Session, job: Job, store: &Store) -> Vec<Value> {
    let result = job.task.run(store).unwrap();
    let key = match &result {
        Output::Rendered(key, _) => Some(*key),
        Output::Compiled(_) => None,
    };
    let mut out = vec![];
    session
        .finish(&mut out, job.stamp, key, Ok(result))
        .unwrap();
    events(&out)
}

fn expect_preview(session: &mut Session, job: Job, store: &Store, id: Id) {
    finish(session, job, store);
    let render = session.next_job().unwrap();
    let result = finish(session, render, store);
    assert_eq!(result.len(), 2);
    assert_eq!(result[0]["id"], id);
    assert_eq!(result[0]["status"], "ready");
    assert_eq!(result[1]["id"], id);
    assert_eq!(result[1]["status"], "ok");
}

#[test]
fn preview_supersedes_visible_work_and_takes_priority_over_prefetch() {
    let mut session = Session::default();
    let background = open(&mut session, 1, "$x$");
    let active = open(&mut session, 2, "$y$");
    demand(&mut session, 3, &background, "prefetch");
    demand(&mut session, 4, &active, "visible");
    let cancelled = demand(&mut session, 5, &active, "preview");
    assert_eq!(cancelled[0]["event"], "done");
    assert_eq!(cancelled[0]["id"], 4);
    assert_eq!(cancelled[0]["status"], "cancelled");
    let job = session.next_job().unwrap();
    assert_eq!(job.stamp.doc, 2);
    // Changes in an unrelated virtual document cannot retire this preview.
    request(&mut session, 6, json!({"op":"close", "doc":1}));
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().into()).unwrap();
    expect_preview(&mut session, job, &store, 5);
}

#[test]
fn conditional_demand_skips_failed_snapshots_even_on_replay() {
    let mut session = Session::default();
    let index = open(&mut session, 1, "$x$ and $si$ and $y$");
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().into()).unwrap();
    let item = |i: usize, conditional: bool| {
        json!({
            "object":index["objects"][i]["id"], "width_pt":1, "size_pt":11,
            "require_document":conditional
        })
    };
    let items = |items: Value| {
        json!({
            "op":"demand", "doc":1, "revision":1, "generation":index["generation"], "items":items
        })
    };
    let conditional = items(json!([item(0, true), item(2, true)]));
    request(&mut session, 2, conditional.clone());
    let compile = session.next_job().unwrap();
    // Replace the demand during compilation. Only the preview should run.
    let mixed = items(json!([item(0, true), item(1, false), item(2, true)]));
    assert_eq!(request(&mut session, 3, mixed)[0]["status"], "cancelled");
    assert!(finish(&mut session, compile, &store).is_empty());
    let preview = session.next_job().unwrap();
    let result = finish(&mut session, preview, &store);
    assert_eq!(result[0]["object"], index["objects"][1]["id"]);
    assert_eq!(result[0]["status"], "unavailable");
    assert_eq!(result[1]["event"], "done");
    assert!(session.next_job().is_none());

    // Leaving the edit should still allow ordinary strict fallback.
    request(
        &mut session,
        4,
        items(json!([item(0, false), item(2, false)])),
    );
    let first = session.next_job().unwrap();
    assert_eq!(finish(&mut session, first, &store)[0]["origin"], "trace");
    let last = session.next_job().unwrap();
    assert_eq!(
        finish(&mut session, last, &store)[0]["status"],
        "unavailable"
    );
    let skipped = request(&mut session, 5, conditional);
    assert_eq!(skipped.len(), 1);
    assert_eq!(skipped[0]["event"], "done");
    assert_eq!(skipped[0]["status"], "ok");
    assert!(session.next_job().is_none());
}

#[test]
fn late_results_and_errors_cannot_retire_a_reopened_document() {
    let mut session = Session::default();
    let index = open(&mut session, 1, "$x$");
    demand(&mut session, 2, &index, "visible");
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().into()).unwrap();
    let compile = session.next_job().unwrap();
    finish(&mut session, compile, &store);
    let first = session.next_job().unwrap();
    let edited = request(
        &mut session,
        3,
        json!({"op":"replace","doc":1,"revision":2,"text":"$y$"}),
    );
    assert_eq!(edited[0]["status"], "cancelled");
    demand(&mut session, 4, &edited[1], "visible");
    let second = session.next_job().unwrap();
    request(&mut session, 5, json!({"op":"close","doc":1}));
    let reopened = open(&mut session, 1, "$z$");
    demand(&mut session, 6, &reopened, "preview");
    let current = session.next_job().unwrap();
    let mut out = vec![];
    assert!(finish(&mut session, first, &store).is_empty());
    session
        .finish(&mut out, second.stamp, None, Err(io::Error::other("stale")))
        .unwrap();
    assert!(out.is_empty());
    expect_preview(&mut session, current, &store, 6);
}
