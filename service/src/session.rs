//! Single-owner document coordinator. Parsing and revision checks are serial;
//! compilation, rendering and image publication run on workers.
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use curtain_service::{
    Snapshot,
    document::Document,
    world::{file_id, virtual_file_id},
};
use typst::syntax::Source;

use crate::protocol::{
    Command, Event, Id, Item, Key, Outcome, Priority, Settings, Stamp, Status, send,
};
use crate::worker::{Compile, Job, Output, Resources, Task};

#[derive(Default)]
pub struct Session {
    docs: BTreeMap<Id, Entry>,
    generation: u64,
    dispatch: u64,
}

struct Entry {
    path: Option<PathBuf>,
    root: PathBuf,
    settings: Settings,
    resources: Resources,
    document: Document,
    stamp: Stamp,
    demand: Option<Demand>,
    last_dispatch: u64,
    state: Revision,
}

/// Entirely disposable when the document or an overlay changes.
#[derive(Default)]
struct Revision {
    running: bool,
    snapshot: Option<Arc<Snapshot>>,
    prior_dependencies: HashSet<PathBuf>,
    recent: VecDeque<(Key, Outcome)>,
    highlights: VecDeque<(Key, Outcome)>,
}

struct Demand {
    id: Id,
    pending: VecDeque<Target>,
}

struct Target {
    index: usize,
    byte: Option<usize>,
    key: Key,
    priority: Priority,
}

impl Demand {
    fn new(id: Id, document: &Document, mut items: Vec<Item>) -> Result<Self, &'static str> {
        items.sort_by_key(|item| (item.priority, item.key.cursor.is_some()));
        let mut has_cursor = false;
        let mut seen = HashSet::new();
        let mut pending = VecDeque::new();
        for Item { key, priority } in items {
            if !(1..=4094).contains(&key.width_pt) || !(1..=256).contains(&key.size_pt) {
                return Err("expected width_pt in 1..4094 and size_pt in 1..256");
            }
            let index = document.index(key.object).ok_or("unknown object id")?;
            let byte = if let Some(cursor) = key.cursor {
                if has_cursor || priority != Priority::Preview {
                    return Err("only one cursor on the active preview is supported");
                }
                has_cursor = true;
                Some(
                    document
                        .cursor_byte(index, cursor.row, cursor.col)
                        .ok_or("invalid preview cursor")?,
                )
            } else {
                None
            };
            if seen.insert(key) {
                pending.push_back(Target {
                    index,
                    byte,
                    key,
                    priority,
                });
            }
        }
        Ok(Self { id, pending })
    }
}

fn done(out: &mut impl Write, id: Id) -> io::Result<()> {
    send(out, id, Event::Done { status: Status::Ok })
}

fn reject(out: &mut impl Write, id: Id, code: &'static str, message: &str) -> io::Result<()> {
    send(out, id, Event::Error { code, message })
}

impl Entry {
    fn cancel(&mut self, out: &mut impl Write) -> io::Result<()> {
        if let Some(previous) = self.demand.take() {
            send(
                out,
                previous.id,
                Event::Done {
                    status: Status::Cancelled,
                },
            )?;
        }
        Ok(())
    }

    fn objects(&self, out: &mut impl Write, id: Option<Id>) -> io::Result<()> {
        send(
            out,
            id,
            Event::Objects {
                stamp: self.stamp,
                objects: self.document.objects(),
                incomplete: self.document.incomplete(),
            },
        )
    }

    fn invalidate(
        &mut self,
        out: &mut impl Write,
        id: Option<Id>,
        generation: u64,
    ) -> io::Result<()> {
        self.cancel(out)?;
        self.stamp.generation = generation;
        self.state = Revision::default();
        self.objects(out, id)
    }

    fn overlay_changed(&mut self, path: &Path, resolved: Option<&Path>) -> bool {
        // An in-flight compilation may not yet have reached its import.
        if self.state.running {
            return true;
        }
        // Retain existing assets for an unrelated edit. Retire the old world
        // even then: a new width may take a different layout branch and read
        // a previously unseen file. Keep tracking dependencies of cached hits.
        if let Some(snapshot) = self.state.snapshot.take() {
            if !snapshot.complete() {
                return true;
            }
            self.state
                .prior_dependencies
                .extend(snapshot.dependencies());
        }
        self.state.prior_dependencies.contains(path)
            || resolved.is_some_and(|p| self.state.prior_dependencies.contains(p))
    }

    fn deliver(&mut self, out: &mut impl Write, key: Key, outcome: &Outcome) -> io::Result<()> {
        let Some(demand) = &mut self.demand else {
            return Ok(());
        };
        let Some(pos) = demand.pending.iter().position(|t| t.key == key) else {
            return Ok(());
        };
        let target = demand.pending.remove(pos).unwrap();
        let render_revision = self.document.objects()[target.index].render_revision;
        send(
            out,
            demand.id,
            Event::Rendered {
                stamp: self.stamp,
                key,
                render_revision,
                outcome,
            },
        )?;
        if demand.pending.is_empty() {
            done(out, demand.id)?;
            self.demand = None;
        }
        Ok(())
    }

    fn request(&mut self, out: &mut impl Write, demand: Demand) -> io::Result<()> {
        self.cancel(out)?;
        if demand.pending.is_empty() {
            return done(out, demand.id);
        }
        self.demand = Some(demand);
        let recent = std::mem::take(&mut self.state.recent);
        let highlights = std::mem::take(&mut self.state.highlights);
        for (key, outcome) in recent.iter().chain(&highlights) {
            self.deliver(out, *key, outcome)?;
        }
        self.state.recent = recent;
        self.state.highlights = highlights;
        Ok(())
    }
}

impl Session {
    fn overlays_changed(
        &mut self,
        out: &mut impl Write,
        path: Option<&Path>,
        resolved: Option<&Path>,
    ) -> io::Result<()> {
        let Some(path) = path else { return Ok(()) };
        for doc in self.docs.values_mut() {
            if doc.path.as_deref() != Some(path) && doc.overlay_changed(path, resolved) {
                self.generation += 1;
                doc.document.invalidate();
                doc.invalidate(out, None, self.generation)?;
            }
        }
        Ok(())
    }

    pub fn handle(&mut self, out: &mut impl Write, id: Id, command: Command) -> io::Result<()> {
        let unknown = "document is not open";
        match command {
            Command::Open {
                doc,
                revision,
                path,
                resolved,
                root,
                text,
                settings,
            } => {
                if self.docs.contains_key(&doc)
                    || (path.is_some() && self.docs.values().any(|d| d.path == path))
                {
                    return reject(out, id, "already_open", "document id or path already open");
                }
                // Path identity must agree with the absolute dependency paths
                // reported by the world, even for not-yet-created buffers.
                if !root.is_absolute()
                    || root
                        .components()
                        .chain(path.iter().flat_map(|p| p.components()))
                        .any(|c| c == std::path::Component::ParentDir)
                {
                    return reject(
                        out,
                        id,
                        "invalid_path",
                        "expected a normalized absolute root and normalized paths",
                    );
                }
                let file = if let Some(path) = &path {
                    match file_id(&root, path) {
                        Ok(file) => file,
                        Err(e) => return reject(out, id, "invalid_path", &e),
                    }
                } else {
                    virtual_file_id()
                };
                self.generation += 1;
                let entry = Entry {
                    document: Document::new(Source::new(file, text)),
                    stamp: Stamp {
                        doc,
                        revision,
                        generation: self.generation,
                    },
                    path: path.clone(),
                    root,
                    settings,
                    resources: Resources::default(),
                    demand: None,
                    last_dispatch: 0,
                    state: Revision::default(),
                };
                entry.objects(out, Some(id))?;
                self.docs.insert(doc, entry);
                self.overlays_changed(out, path.as_deref(), resolved.as_deref())?;
            }
            Command::Edit { doc, revision, .. } | Command::Replace { doc, revision, .. } => {
                let Some(entry) = self.docs.get_mut(&doc) else {
                    return reject(out, id, "not_open", unknown);
                };
                if revision <= entry.stamp.revision {
                    return reject(out, id, "stale_revision", "revision must increase");
                }
                match command {
                    Command::Edit {
                        base,
                        first,
                        last,
                        lines,
                        ..
                    } => {
                        if base != entry.stamp.revision {
                            return reject(
                                out,
                                id,
                                "resync",
                                "base revision mismatch; send replace",
                            );
                        }
                        if let Err(e) = entry.document.edit(first, last, lines) {
                            return reject(out, id, "resync", &e);
                        }
                    }
                    Command::Replace { text, .. } => entry.document.replace(&text),
                    _ => unreachable!(),
                }
                self.generation += 1;
                entry.stamp.revision = revision;
                entry.invalidate(out, Some(id), self.generation)?;
                let path = entry.path.clone();
                self.overlays_changed(out, path.as_deref(), None)?;
            }
            Command::Demand {
                doc,
                revision,
                generation,
                items,
            } => {
                let Some(entry) = self.docs.get_mut(&doc) else {
                    return reject(out, id, "not_open", unknown);
                };
                if revision != entry.stamp.revision || generation != entry.stamp.generation {
                    return reject(
                        out,
                        id,
                        "stale_demand",
                        "demand must match the latest objects event",
                    );
                }
                return match Demand::new(id, &entry.document, items) {
                    Ok(demand) => entry.request(out, demand),
                    Err(e) => reject(out, id, "invalid_demand", e),
                };
            }
            Command::Revalidate { doc } => {
                if doc.is_some_and(|doc| !self.docs.contains_key(&doc)) {
                    return reject(out, id, "not_open", unknown);
                }
                for entry in self
                    .docs
                    .values_mut()
                    .filter(|e| doc.is_none_or(|d| d == e.stamp.doc))
                {
                    self.generation += 1;
                    entry.document.invalidate();
                    entry.invalidate(out, Some(id), self.generation)?;
                }
            }
            Command::Close { doc } => {
                let Some(mut entry) = self.docs.remove(&doc) else {
                    return reject(out, id, "not_open", unknown);
                };
                entry.cancel(out)?;
                self.overlays_changed(out, entry.path.as_deref(), None)?;
            }
            Command::Shutdown => self.cancel_all(out)?,
        }
        done(out, id)
    }

    pub fn cancel_all(&mut self, out: &mut impl Write) -> io::Result<()> {
        for entry in self.docs.values_mut() {
            entry.cancel(out)?;
        }
        Ok(())
    }

    /// One job per revision at a time. Reconsider demand between renders, and
    /// rotate documents at equal priority. Nothing waits in a worker queue.
    pub fn next_job(&mut self) -> Option<Job> {
        let entry = self
            .docs
            .values_mut()
            .filter(|e| !e.state.running && e.demand.is_some())
            .min_by_key(|e| {
                (
                    e.demand.as_ref().unwrap().pending[0].priority,
                    e.last_dispatch,
                )
            })?;
        self.dispatch += 1;
        entry.last_dispatch = self.dispatch;
        entry.state.running = true;
        let stamp = entry.stamp;
        let target = &entry.demand.as_ref().unwrap().pending[0];
        let task = if let Some(byte) = target.byte {
            // A cursor is only a decoration of an existing result. If that
            // layout was evicted, never recompile just to recover its spans.
            let plain = Key {
                cursor: None,
                ..target.key
            };
            let layout = entry
                .state
                .recent
                .iter()
                .find_map(|(key, result)| match result {
                    Outcome::Ready { layout, .. } if *key == plain => layout.clone(),
                    _ => None,
                });
            Task::Highlight {
                key: target.key,
                byte,
                layout,
            }
        } else if let Some(snapshot) = &entry.state.snapshot {
            Task::Render {
                snapshot: snapshot.clone(),
                index: target.index,
                key: target.key,
                keep_layout: entry.settings.preview_highlight,
            }
        } else {
            let mut input = Compile {
                resources: entry.resources.clone(),
                settings: entry.settings.clone(),
                source: entry.document.source().clone(),
                root: entry.root.clone(),
                candidates: entry.document.candidates().to_vec(),
                overlays: HashMap::new(),
            };
            for other in self.docs.values() {
                // Only the worker can know which paths are reachable through links.
                if other.stamp.doc != stamp.doc
                    && let Some(path) = &other.path
                {
                    input
                        .overlays
                        .insert(path.clone(), other.document.source().clone());
                }
            }
            Task::Compile(Box::new(input))
        };
        Some(Job { stamp, task })
    }

    pub fn finish(
        &mut self,
        out: &mut impl Write,
        stamp: Stamp,
        key: Option<Key>,
        result: io::Result<Output>,
    ) -> io::Result<()> {
        let Some(entry) = self.docs.get_mut(&stamp.doc).filter(|e| e.stamp == stamp) else {
            return Ok(()); // closed, reopened, edited or invalidated during compilation
        };
        entry.state.running = false;
        match result {
            Ok(Output::Compiled(snapshot)) => entry.state.snapshot = Some(snapshot),
            Ok(Output::Rendered(key, outcome)) => {
                entry.deliver(out, key, &outcome)?;
                let (cache, capacity) = if key.cursor.is_some() {
                    (&mut entry.state.highlights, 4)
                } else {
                    // A placement may be rendered again after eviction, even
                    // from a new world. Never reuse a tint of its old frame.
                    entry
                        .state
                        .highlights
                        .retain(|(k, _)| Key { cursor: None, ..*k } != key);
                    (&mut entry.state.recent, 256)
                };
                cache.push_back((key, outcome));
                if cache.len() > capacity {
                    cache.pop_front();
                }
            }
            Err(error) => {
                // Decoration failures are transient. Leave the base visible,
                // let other placements finish, and don't cache the failure.
                if let Some(key) = key
                    && key.cursor.is_some()
                {
                    return entry.deliver(out, key, &Outcome::Unavailable);
                }
                if let Some(demand) = &entry.demand
                    && key.is_none_or(|k| demand.pending.iter().any(|t| t.key == k))
                {
                    reject(out, demand.id, "worker", &error.to_string())?;
                    entry.demand = None;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
