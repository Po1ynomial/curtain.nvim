//! Drive the scheduler without threads so races are reproducible.
use super::*;
use serde_json::{Value, json};

fn request(session: &mut Session, id: Id, value: Value) -> Vec<Value> {
    let mut out = vec![];
    session
        .handle(&mut out, id, serde_json::from_value(value).unwrap())
        .unwrap();
    serde_json::Deserializer::from_slice(&out)
        .into_iter()
        .collect::<Result<_, _>>()
        .unwrap()
}

fn open(session: &mut Session, doc: Id) {
    let root = std::env::temp_dir();
    request(
        session,
        doc,
        json!({"op":"open", "doc":doc,"revision":1,"text":"$x$",
        "path":root.join(format!("{doc}.typ")), "root":root}),
    );
}

fn demand(session: &mut Session, id: Id, doc: Id, priority: &str) -> Vec<Value> {
    let stamp = session.docs[&doc].stamp;
    request(
        session,
        id,
        json!({"op":"demand", "doc":doc,"revision":stamp.revision,"generation":stamp.generation,
        "items":[{"object":1,"width_pt":160,"size_pt":11,"priority":priority}]}),
    )
}

#[test]
fn virtual_documents_have_distinct_ids_and_do_not_invalidate_other_jobs() {
    let mut session = Session::default();
    let virtual_doc = |doc: Id| {
        json!({"op":"open", "doc":doc, "revision":1,
        "root":std::env::temp_dir(), "text":"$x$"})
    };
    open(&mut session, 1);
    request(&mut session, 2, virtual_doc(2));
    demand(&mut session, 3, 2, "visible");
    let job = session.next_job().unwrap();
    request(&mut session, 4, virtual_doc(3));
    assert_ne!(
        session.docs[&2].document.source().id(),
        session.docs[&3].document.source().id()
    );
    demand(&mut session, 5, 3, "visible");
    let Task::Compile(input) = session.next_job().unwrap().task else {
        panic!("expected compilation")
    };
    assert_eq!(input.overlays.len(), 1);
    assert!(
        input
            .overlays
            .contains_key(&std::env::temp_dir().join("1.typ"))
    );
    request(
        &mut session,
        6,
        json!({"op":"replace", "doc":3, "revision":2, "text":"$y$"}),
    );
    request(&mut session, 7, json!({"op":"close", "doc":3}));
    assert_eq!(session.docs[&2].stamp, job.stamp);
}

#[test]
fn supersession_reuses_running_work_and_priority_is_global() {
    let mut session = Session::default();
    open(&mut session, 1);
    open(&mut session, 2);
    demand(&mut session, 3, 1, "prefetch");
    demand(&mut session, 4, 2, "visible");
    let job = session.next_job().unwrap();
    assert_eq!(job.stamp.doc, 2);
    let events = demand(&mut session, 5, 2, "preview");
    assert_eq!(
        events,
        [json!({"v":3,"id":4,"event":"done","status":"cancelled"})]
    );
    assert_eq!(session.next_job().unwrap().stamp.doc, 1);
    assert!(session.next_job().is_none());
    let dir = tempfile::tempdir().unwrap();
    let store = curtain_service::asset::Store::new(dir.path().into()).unwrap();
    let result = job.task.run(&store);
    session
        .finish(&mut vec![], job.stamp, None, result)
        .unwrap();
    let Task::Render { key, .. } = session.next_job().unwrap().task else {
        panic!("compiled twice")
    };
    let mut out = vec![];
    session
        .finish(
            &mut out,
            job.stamp,
            Some(key),
            Ok(Output::Rendered(key, Outcome::Unavailable)),
        )
        .unwrap();
    assert_eq!(String::from_utf8(out).unwrap().lines().count(), 2);
    let hit = demand(&mut session, 6, 2, "visible");
    assert_eq!(hit[0]["status"], "unavailable");
    assert_eq!(hit[1]["status"], "ok");
    assert!(session.next_job().is_none());
}

#[test]
fn neither_a_late_completion_nor_an_error_can_retire_a_new_revision() {
    let mut session = Session::default();
    open(&mut session, 1);
    demand(&mut session, 2, 1, "visible");
    let first = session.next_job().unwrap();
    let events = request(
        &mut session,
        3,
        json!({"op":"replace","doc":1,"revision":2,"text":"$y$"}),
    );
    assert_eq!(events[0]["status"], "cancelled");
    demand(&mut session, 4, 1, "visible");
    let second = session.next_job().unwrap();
    request(&mut session, 5, json!({"op":"close","doc":1}));
    open(&mut session, 1);
    demand(&mut session, 6, 1, "preview");
    let third = session.next_job().unwrap();
    let mut out = vec![];
    let key = Key {
        object: 1,
        width_pt: 160,
        size_pt: 11,
        cell: None,
    };
    session
        .finish(
            &mut out,
            first.stamp,
            Some(key),
            Ok(Output::Rendered(key, Outcome::Unavailable)),
        )
        .unwrap();
    session
        .finish(&mut out, second.stamp, None, Err(io::Error::other("stale")))
        .unwrap();
    assert!(out.is_empty());
    assert!(session.next_job().is_none());
    session
        .finish(
            &mut out,
            third.stamp,
            None,
            Err(io::Error::other("current")),
        )
        .unwrap();
    let event: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(event["id"], 6);
    assert_eq!(event["code"], "worker");
    assert!(session.next_job().is_none());
}

#[test]
fn invalid_demand_is_atomic_and_empty_demand_cancels() {
    let mut session = Session::default();
    open(&mut session, 1);
    demand(&mut session, 2, 1, "preview");
    let mut next = json!({"op":"demand","doc":1,"revision":1,"generation":1,
        "items":[{"object":2,"width_pt":160,"size_pt":11}]});
    let events = request(&mut session, 3, next.clone());
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["code"], "invalid_demand");
    next["items"] = json!([]);
    let events = request(&mut session, 4, next);
    assert_eq!(events[0]["id"], 2);
    assert_eq!(events[0]["status"], "cancelled");
    assert_eq!(events[1]["status"], "ok");
    assert!(session.next_job().is_none());
}
