//! JSON Lines. One terminal `done` or `error` per request. Notifications
//! about a dependent buffer have a null request id.
use std::collections::BTreeMap;
use std::io::{self, Write};
use std::path::PathBuf;
use std::sync::Arc;

use curtain_service::{
    Origin, Recovery,
    asset::{Asset, Variant},
    document::{Incomplete, Object},
    highlight::Layout,
};
use serde::{Deserialize, Serialize};

/// Bump when either side can no longer correctly interpret the other's messages,
/// including changes to field semantics and defaults. Compatible additions and
/// internal rendering changes don't require a bump. Update the Lua client and
/// protocol tests together.
pub const VERSION: u32 = 4;
pub type Id = u64;

#[derive(Deserialize)]
pub struct Request {
    pub v: u32,
    pub id: Id,
    #[serde(flatten)]
    pub command: Command,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Open {
        doc: Id,
        revision: u64,
        // Virtual documents have no filesystem identity.
        path: Option<PathBuf>,
        // Local identity hint for existing dependencies, never a wire field.
        #[serde(skip)]
        resolved: Option<PathBuf>,
        root: PathBuf,
        text: String,
        #[serde(default)]
        settings: Settings,
    },
    Edit {
        doc: Id,
        base: u64,
        revision: u64,
        first: usize,
        last: usize,
        lines: Vec<String>,
    },
    Replace {
        doc: Id,
        revision: u64,
        text: String,
    },
    Demand {
        doc: Id,
        revision: u64,
        generation: u64,
        items: Vec<Item>,
    },
    Revalidate {
        doc: Option<Id>,
    },
    Close {
        doc: Id,
    },
    Shutdown,
}

#[derive(Deserialize, Clone, PartialEq, Eq, Default)]
#[serde(default, deny_unknown_fields)]
pub struct Settings {
    pub inputs: BTreeMap<String, String>,
    pub offline: bool,
    pub recovery: Recovery,
    pub foreground: [u8; 3],
    pub preview_highlight: bool,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, Ord, PartialEq, PartialOrd)]
#[serde(rename_all = "snake_case")]
pub enum Priority {
    Preview,
    #[default]
    Visible,
    Prefetch,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq, Hash)]
pub struct Key {
    pub object: Id,
    pub width_pt: u16,
    pub size_pt: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cell: Option<curtain_service::Cell>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<Cursor>,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq, Hash)]
#[serde(deny_unknown_fields)]
pub struct Cursor {
    pub row: usize,
    pub col: usize,
    pub insert: bool,
    pub color: [u8; 3],
}

#[derive(Deserialize)]
pub struct Item {
    #[serde(flatten)]
    pub key: Key,
    #[serde(default)]
    pub priority: Priority,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
pub struct Stamp {
    pub doc: Id,
    pub revision: u64,
    pub generation: u64,
}

#[derive(Clone, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum Outcome {
    Ready {
        asset: Asset,
        origin: Origin,
        #[serde(skip)]
        layout: Option<Arc<Layout>>,
    },
    Highlight {
        valid_cols: [usize; 2],
        #[serde(skip_serializing_if = "Option::is_none")]
        asset: Option<Variant>,
    },
    Unavailable,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Ok,
    Cancelled,
}

#[derive(Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event<'a> {
    Ready,
    Objects {
        #[serde(flatten)]
        stamp: Stamp,
        objects: &'a [Object],
        incomplete: &'a [Incomplete],
    },
    Rendered {
        #[serde(flatten)]
        stamp: Stamp,
        #[serde(flatten)]
        key: Key,
        render_revision: u64,
        #[serde(flatten)]
        outcome: &'a Outcome,
    },
    Done {
        status: Status,
    },
    Error {
        code: &'static str,
        message: &'a str,
    },
}

pub fn send(out: &mut impl Write, id: impl Into<Option<Id>>, event: Event<'_>) -> io::Result<()> {
    #[derive(Serialize)]
    struct Response<'a> {
        v: u32,
        id: Option<Id>,
        #[serde(flatten)]
        event: Event<'a>,
    }
    serde_json::to_writer(
        &mut *out,
        &Response {
            v: VERSION,
            id: id.into(),
            event,
        },
    )?;
    out.write_all(b"\n")
}
