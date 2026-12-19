//! Deterministic in-memory project. The probe never reads the host filesystem
//! on behalf of a document or contacts a package registry.
use std::collections::HashMap;
use std::sync::LazyLock;

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, World};
use typst_kit::fonts::{self, FontStore};

use crate::capture;

static FONTS: LazyLock<FontStore> = LazyLock::new(|| {
    let mut store = FontStore::new();
    store.extend(fonts::embedded());
    store
});

fn project_id(path: &str) -> FileId {
    RootedPath::new(VirtualRoot::Project, VirtualPath::new(path).unwrap()).intern()
}

pub struct Project {
    main: Source,
    files: HashMap<FileId, Source>,
    library: &'static LazyHash<Library>,
}

impl Project {
    pub fn from_text(text: &str) -> Self {
        Self {
            main: Source::new(project_id("/main.typ"), text.into()),
            files: HashMap::new(),
            library: &capture::INSTRUMENTED,
        }
    }

    pub fn insert(&mut self, path: &str, text: &str) {
        let id = project_id(path);
        self.files.insert(id, Source::new(id, text.into()));
    }

    pub fn source_file(&self) -> &Source {
        &self.main
    }

    pub fn edit(&mut self, range: std::ops::Range<usize>, text: &str) {
        self.main.edit(range, text);
    }

    /// Control group for measuring whether the capture rule changes output.
    pub fn uninstrumented(&self) -> Self {
        Self {
            main: self.main.clone(),
            files: self.files.clone(),
            library: &capture::ORIGINAL,
        }
    }
}

impl World for Project {
    fn library(&self) -> &LazyHash<Library> {
        self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        FONTS.book()
    }

    fn main(&self) -> FileId {
        self.main.id()
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        if id == self.main.id() {
            return Ok(self.main.clone());
        }
        self.files
            .get(&id)
            .cloned()
            .ok_or_else(|| FileError::NotFound(id.vpath().get_with_slash().into()))
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        Ok(Bytes::new(self.source(id)?.text().as_bytes().to_vec()))
    }

    fn font(&self, index: usize) -> Option<Font> {
        FONTS.font(index)
    }

    fn today(&self, _: Option<Duration>) -> Option<Datetime> {
        None
    }
}
