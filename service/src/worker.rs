//! Jobs own immutable compiler inputs. Only the coordinator decides if a
//! result still belongs to the current document and demand.
use std::collections::HashMap;
use std::io;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use curtain_service::asset::Store;
use curtain_service::discover::Candidate;
use curtain_service::world::{Environment, Project};
use curtain_service::{Compiler, Snapshot};
use typst::syntax::Source;

use crate::protocol::{Key, Outcome, Settings, Stamp};

#[derive(Default, Clone)]
pub struct Resources {
    env: Arc<OnceLock<Environment>>,
    compiler: Arc<Compiler>,
}

pub struct Compile {
    pub resources: Resources,
    pub settings: Settings,
    pub source: Source,
    pub root: PathBuf,
    pub overlays: HashMap<PathBuf, Source>,
    pub candidates: Vec<Candidate>,
}

pub struct Job {
    pub stamp: Stamp,
    pub task: Task,
}

pub enum Task {
    Compile(Box<Compile>),
    Render {
        snapshot: Arc<Snapshot>,
        index: usize,
        key: Key,
    },
}

pub enum Output {
    Compiled(Arc<Snapshot>),
    Rendered(Key, Outcome),
}

impl Task {
    pub fn run(self, store: &Store) -> io::Result<Output> {
        match self {
            Self::Compile(input) => {
                let Compile {
                    resources,
                    settings,
                    source,
                    root,
                    overlays,
                    candidates,
                } = *input;
                let env = resources.env.get_or_init(|| {
                    Environment::new(settings.inputs, !settings.offline, settings.foreground)
                });
                let project = Project::new(source, root, overlays, env);
                let snapshot = resources
                    .compiler
                    .compile(project, candidates, settings.recovery);
                // Each cold generation can retain an entire paged document.
                // Keep hot entries and enough history for both worker lanes,
                // not dozens of obsolete layouts during continuous edits.
                comemo::evict(3);
                Ok(Output::Compiled(Arc::new(snapshot)))
            }
            Self::Render {
                snapshot,
                index,
                key,
            } => {
                // Typst failures are per object, not operational service errors.
                let outcome = match snapshot.layout_for(
                    index,
                    key.width_pt.into(),
                    key.size_pt.into(),
                    key.cell,
                ) {
                    Ok(Some(equation)) => match store.publish(&equation) {
                        Ok(asset) => Outcome::Ready {
                            asset,
                            origin: equation.origin,
                        },
                        Err(e) if e.kind() == io::ErrorKind::InvalidInput => Outcome::Unavailable,
                        Err(e) => return Err(e),
                    },
                    _ => Outcome::Unavailable,
                };
                Ok(Output::Rendered(key, outcome))
            }
        }
    }
}
