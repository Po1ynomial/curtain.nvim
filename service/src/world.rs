//! Typst worlds for editor revisions and the deterministic in-memory probe.
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};

use time::{OffsetDateTime, UtcOffset};
use typst::diag::{FileError, FileResult, PackageError};
use typst::foundations::{Bytes, Datetime, Duration, IntoValue};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook, TextElem};
use typst::utils::LazyHash;
use typst::visualize::Color;
use typst::{Library, LibraryExt, World};
use typst_kit::downloader::SystemDownloader;
use typst_kit::files::{FileLoader, FileStore};
use typst_kit::fonts::{self, FontStore};
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};

use crate::capture;

/// Derive an ID even for a buffer that has never been written to disk.
pub fn file_id(root: &Path, path: &Path) -> Result<FileId, String> {
    if !root.is_absolute() || !path.is_absolute() {
        return Err("expected absolute project root and file path".into());
    }
    let path = VirtualPath::virtualize(root, path).map_err(|err| err.to_string())?;
    if path.is_root() {
        return Err("expected a file below the project root".into());
    }
    Ok(RootedPath::new(VirtualRoot::Project, path).intern())
}

/// Resources shared across revisions. Construct on a worker: initial font
/// discovery can be expensive.
#[derive(Clone)]
pub struct Environment {
    library: Arc<LazyHash<Library>>,
    fonts: &'static FontStore,
    packages: Arc<SystemPackages>,
    download: bool,
}

impl Environment {
    pub fn new(inputs: BTreeMap<String, String>, download: bool, foreground: [u8; 3]) -> Self {
        static FONTS: LazyLock<FontStore> = LazyLock::new(|| {
            let mut store = FontStore::new();
            store.extend(fonts::system());
            store.extend(fonts::embedded());
            store
        });
        let inputs = inputs
            .into_iter()
            .map(|(k, v)| (k.into(), v.into_value()))
            .collect();
        let mut library = Library::builder().with_inputs(inputs).build();
        let [r, g, b] = foreground;
        library
            .styles
            .set(TextElem::fill, Color::from_u8(r, g, b, 255).into());
        let directory = |name: &str| {
            std::env::var_os(name)
                .and_then(|path| std::path::absolute(path).ok())
                .map(FsPackages::new)
        };
        let packages = SystemPackages::from_parts(
            directory("TYPST_PACKAGE_PATH").or_else(FsPackages::system_data),
            directory("TYPST_PACKAGE_CACHE_PATH").or_else(FsPackages::system_cache),
            UniversePackages::new(SystemDownloader::new("curtain-service")),
        );
        Self {
            library: Arc::new(capture::instrumented(library)),
            fonts: &FONTS,
            packages: Arc::new(packages),
            download,
        }
    }
}

/// Clones share a snapshot, including the first read (or error) of each file.
/// A new revision gets a fresh store, never a timestamp-based cache hit.
#[derive(Clone)]
pub struct Project {
    main: Source,
    overlays: Arc<HashMap<FileId, Overlay>>,
    library: Arc<LazyHash<Library>>,
    fonts: &'static FontStore,
    disk: Option<Arc<FileStore<Disk>>>,
}

/// Open buffers can belong to different project roots. Preserve incremental
/// spans when possible and only re-parse buffers this revision actually uses.
#[derive(Clone)]
struct Overlay {
    source: Source,
    rebased: OnceLock<Source>,
}

impl Overlay {
    fn new(source: Source) -> Self {
        Self {
            source,
            rebased: OnceLock::new(),
        }
    }

    fn source(&self, id: FileId) -> &Source {
        if self.source.id() == id {
            &self.source
        } else {
            self.rebased
                .get_or_init(|| Source::new(id, self.source.text().into()))
        }
    }
}

impl Project {
    pub fn new(
        main: Source,
        root: PathBuf,
        overlays: HashMap<PathBuf, Source>,
        env: &Environment,
    ) -> Self {
        let buffers = overlays
            .iter()
            .filter_map(|(path, source)| {
                let id = file_id(&root, path).ok()?;
                Some((id, Overlay::new(source.clone())))
            })
            .collect();
        Self {
            main,
            overlays: Arc::new(buffers),
            library: env.library.clone(),
            fonts: env.fonts,
            disk: Some(Arc::new(FileStore::new(Disk {
                root,
                overlays,
                aliases: OnceLock::new(),
                packages: env.packages.clone(),
                download: env.download,
                dependencies: Mutex::default(),
                now: OnceLock::new(),
            }))),
        }
    }

    /// Track the requested path even on failure, plus the resolved target and
    /// the editor's spelling of any overlay used to serve it.
    pub fn dependencies(&self) -> Vec<PathBuf> {
        let Some(files) = &self.disk else {
            return vec![];
        };
        files
            .loader()
            .dependencies
            .lock()
            .unwrap()
            .iter()
            .cloned()
            .collect()
    }

    /// The probe never consults the host filesystem, package registry or clock.
    pub fn from_text(text: &str) -> Self {
        static LIBRARY: LazyLock<Arc<LazyHash<Library>>> =
            LazyLock::new(|| Arc::new(capture::instrumented(capture::ORIGINAL.clone())));
        static FONTS: LazyLock<FontStore> = LazyLock::new(|| {
            let mut store = FontStore::new();
            store.extend(fonts::embedded());
            store
        });
        Self {
            main: Source::new(project_id("/main.typ"), text.into()),
            overlays: Arc::default(),
            library: LIBRARY.clone(),
            fonts: &FONTS,
            disk: None,
        }
    }

    pub fn insert(&mut self, path: &str, text: &str) {
        let id = project_id(path);
        Arc::make_mut(&mut self.overlays).insert(id, Overlay::new(Source::new(id, text.into())));
    }

    pub fn source_file(&self) -> &Source {
        &self.main
    }

    pub fn edit(&mut self, range: std::ops::Range<usize>, text: &str) {
        self.main.edit(range, text);
    }

    /// Control group for measuring whether the capture rule changes output.
    pub fn uninstrumented(&self) -> Self {
        let mut library = (**self.library).clone();
        library.rules = capture::ORIGINAL.rules.clone();
        Self {
            library: Arc::new(LazyHash::new(library)),
            ..self.clone()
        }
    }

    fn buffer(&self, id: FileId) -> Option<&Source> {
        if id == self.main.id() {
            return Some(&self.main);
        }
        let overlay = self.overlays.get(&id)?;
        if let Some(files) = &self.disk {
            let disk = files.loader();
            disk.record(&disk.root, id).ok()?;
        }
        Some(overlay.source(id))
    }

    fn files(&self, id: FileId) -> FileResult<&FileStore<Disk>> {
        self.disk
            .as_deref()
            .ok_or_else(|| FileError::NotFound(id.vpath().get_with_slash().into()))
    }
}

fn project_id(path: &str) -> FileId {
    RootedPath::new(VirtualRoot::Project, VirtualPath::new(path).unwrap()).intern()
}

struct Disk {
    root: PathBuf,
    overlays: HashMap<PathBuf, Source>,
    aliases: OnceLock<HashMap<PathBuf, PathBuf>>,
    packages: Arc<SystemPackages>,
    download: bool,
    dependencies: Mutex<BTreeSet<PathBuf>>,
    now: OnceLock<OffsetDateTime>,
}

impl Disk {
    /// Match only targets reached through a project path. Try the real path
    /// first, and avoid resolving unrelated buffers on every keystroke when
    /// a document needs no disk reads.
    fn overlay(&self, target: &Path) -> Option<(&PathBuf, &Source)> {
        if let Some(entry) = self.overlays.get_key_value(target) {
            return Some(entry);
        }
        let aliases = self.aliases.get_or_init(|| {
            let mut paths: Vec<_> = self.overlays.keys().collect();
            paths.sort_unstable();
            let mut aliases = HashMap::new();
            for path in paths {
                if let Ok(real) = path.canonicalize() {
                    aliases.entry(real).or_insert_with(|| path.clone());
                }
            }
            aliases
        });
        self.overlays.get_key_value(aliases.get(target)?)
    }

    fn record(&self, root: &Path, id: FileId) -> FileResult<PathBuf> {
        if !root.is_absolute() {
            return Err(FileError::AccessDenied);
        }
        let path = id.vpath().realize(root)?;
        self.dependencies.lock().unwrap().insert(path.clone());
        Ok(path)
    }
}

impl FileLoader for Disk {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        let package;
        let root = match id.root() {
            VirtualRoot::Project => &self.root,
            VirtualRoot::Package(spec) => {
                package = if self.download {
                    self.packages.obtain(spec)?
                } else {
                    // Never call the network-capable resolver in offline mode.
                    self.packages
                        .data()
                        .and_then(|p| p.obtain(spec))
                        .or_else(|| self.packages.cache()?.obtain(spec))
                        .ok_or_else(|| PackageError::NotFound(spec.clone()))?
                };
                package.path()
            }
        };
        let path = self.record(root, id)?;
        let error = |err| FileError::from_io(err, &path);
        let target = path.canonicalize().map_err(error)?;
        match id.root() {
            VirtualRoot::Project => {
                // Typst confines the virtual path, not the symlink destination.
                // FileStore parses these bytes under the original FileId so
                // relative imports still resolve beside the link.
                let overlay = self.overlay(&target);
                let mut deps = self.dependencies.lock().unwrap();
                deps.insert(target.clone());
                if let Some((alias, source)) = overlay {
                    deps.insert(alias.clone());
                    return Ok(Bytes::from_string(source.clone()));
                }
            }
            VirtualRoot::Package(_) => {
                if !target.starts_with(root.canonicalize().map_err(error)?) {
                    return Err(FileError::AccessDenied);
                }
            }
        }
        let meta = fs::metadata(&target).map_err(error)?;
        if meta.is_dir() {
            return Err(FileError::IsDirectory);
        }
        if !meta.is_file() {
            return Err(FileError::AccessDenied);
        }
        fs::read(target).map(Bytes::new).map_err(error)
    }
}

impl World for Project {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }

    fn main(&self) -> FileId {
        self.main.id()
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        if let Some(source) = self.buffer(id) {
            return Ok(source.clone());
        }
        self.files(id)?.source(id)
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        if let Some(source) = self.buffer(id) {
            return Ok(Bytes::from_string(source.clone()));
        }
        self.files(id)?.file(id)
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        let mut now = *self.disk.as_ref()?.loader().now.get_or_init(|| {
            OffsetDateTime::now_local().unwrap_or_else(|_| OffsetDateTime::now_utc())
        });
        if let Some(offset) = offset {
            let seconds = time::Duration::from(offset).whole_seconds();
            if !(-86_399..=86_399).contains(&seconds) {
                return None;
            }
            now = now.to_offset(UtcOffset::from_whole_seconds(seconds as i32).ok()?);
        }
        Datetime::from_ymd(now.year(), u8::from(now.month()), now.day())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    static ENV: LazyLock<Environment> =
        LazyLock::new(|| Environment::new(BTreeMap::new(), false, [0; 3]));

    fn project(root: &Path) -> Project {
        Project::new(
            Source::new(project_id("main.typ"), String::new()),
            root.into(),
            HashMap::new(),
            &ENV,
        )
    }

    #[test]
    fn lexical_ids_do_not_require_a_root_on_disk() {
        let dir = tempdir().unwrap();
        let root = dir.path().join("not-created");
        assert_eq!(
            file_id(&root, &root.join("a/../b/main.typ")).unwrap(),
            project_id("b/main.typ")
        );
        assert!(file_id(&root, &root.join("../outside.typ")).is_err());
        assert!(file_id(&root, &dir.path().join("elsewhere.typ")).is_err());
        assert!(file_id(&root, Path::new("main.typ")).is_err());
        assert!(file_id(Path::new("."), Path::new("main.typ")).is_err());
    }

    #[test]
    fn first_read_pins_both_representations_and_failures_across_clones() {
        let dir = tempdir().unwrap();
        let root = &dir.path().canonicalize().unwrap();
        let first = project(root);
        let clone = first.clone();
        let a = project_id("a.typ");
        let b = project_id("b.typ");
        let c = project_id("c.typ");
        fs::write(root.join("a.typ"), "\u{feff}a").unwrap();
        fs::write(root.join("b.typ"), "b").unwrap();
        assert_eq!(first.source(a).unwrap().text(), "a");
        assert_eq!(&*first.file(b).unwrap(), b"b");
        assert!(matches!(first.source(c), Err(FileError::NotFound(_))));
        for name in ["a.typ", "b.typ", "c.typ"] {
            fs::write(root.join(name), "new").unwrap();
        }
        assert_eq!(&*clone.file(a).unwrap(), "\u{feff}a".as_bytes());
        assert_eq!(clone.source(b).unwrap().text(), "b");
        assert!(matches!(clone.file(c), Err(FileError::NotFound(_))));
        assert_eq!(
            clone.dependencies(),
            ["a.typ", "b.typ", "c.typ"].map(|name| root.join(name))
        );
        let next = project(root);
        for id in [a, b, c] {
            assert_eq!(next.source(id).unwrap().text(), "new");
        }
    }

    #[test]
    fn overlay_ids_are_relative_to_the_importer_project() {
        let dir = tempdir().unwrap();
        let root = &dir.path().canonicalize().unwrap();
        let lib = root.join("lib");
        fs::create_dir(&lib).unwrap();
        fs::write(lib.join("data.txt"), "buffer").unwrap();
        fs::write(lib.join("defs.typ"), "#missing").unwrap();
        let main = Source::new(
            project_id("src/main.typ"),
            "#import \"../lib/defs.typ\": x\n#assert(x == \"buffer\")".into(),
        );
        let text = "#let x = read(\"data.txt\")";
        let overlays = HashMap::from([
            (
                lib.join("defs.typ"),
                Source::new(project_id("defs.typ"), text.into()),
            ),
            (root.join("unused.typ"), Source::detached(String::new())),
        ]);
        let world = Project::new(main, root.into(), overlays, &ENV);
        assert!(world.dependencies().is_empty());
        typst::compile::<typst_layout::PagedDocument>(&world)
            .output
            .unwrap();
        assert_eq!(
            world.dependencies(),
            [lib.join("data.txt"), lib.join("defs.typ")]
        );
        let id = project_id("lib/defs.typ");
        assert_eq!(world.source(id).unwrap().id(), id);
        assert_eq!(&*world.file(id).unwrap(), text.as_bytes());
    }

    #[test]
    fn offline_packages_use_the_cache_but_never_the_network() {
        struct NoNetwork;
        impl typst_kit::downloader::Downloader for NoNetwork {
            fn stream(
                &self,
                _: &dyn std::any::Any,
                _: &str,
            ) -> std::io::Result<(Option<usize>, Box<dyn std::io::Read>)> {
                panic!("unexpected download")
            }
        }

        let dir = tempdir().unwrap();
        let cache = dir.path().join("cache");
        let package = cache.join("preview/example/1.0.0");
        fs::create_dir_all(&package).unwrap();
        fs::write(package.join("lib.typ"), "cached").unwrap();
        let env = Environment {
            packages: Arc::new(SystemPackages::from_parts(
                None,
                Some(FsPackages::new(cache)),
                UniversePackages::new(NoNetwork),
            )),
            ..ENV.clone()
        };
        let world = Project::new(
            Source::detached(String::new()),
            dir.path().into(),
            HashMap::new(),
            &env,
        );
        let id = |spec: &str| {
            RootedPath::new(
                VirtualRoot::Package(spec.parse().unwrap()),
                VirtualPath::new("lib.typ").unwrap(),
            )
            .intern()
        };
        assert_eq!(
            world.source(id("@preview/example:1.0.0")).unwrap().text(),
            "cached"
        );
        assert!(matches!(
            world.file(id("@preview/example:2.0.0")),
            Err(FileError::Package(PackageError::NotFound(_)))
        ));
        #[cfg(unix)]
        {
            let outside = dir.path().join("outside.typ");
            fs::write(&outside, "private").unwrap();
            std::os::unix::fs::symlink(outside, package.join("link.typ")).unwrap();
            let link = RootedPath::new(
                VirtualRoot::Package("@preview/example:1.0.0".parse().unwrap()),
                VirtualPath::new("link.typ").unwrap(),
            )
            .intern();
            assert!(matches!(world.file(link), Err(FileError::AccessDenied)));
        }
    }

    #[cfg(unix)]
    #[test]
    fn project_links_follow_targets_but_keep_virtual_import_paths() {
        use std::os::unix::fs::symlink;
        let dir = tempdir().unwrap();
        let root = dir.path().join("project");
        fs::create_dir(&root).unwrap();
        let preamble = dir.path().join("shared.typ");
        fs::write(&preamble, r#"#let value = read("data.txt")"#).unwrap();
        fs::write(root.join("data.txt"), "local").unwrap();
        fs::write(dir.path().join("data.txt"), "shared").unwrap();
        let link = root.join("preamble.typ");
        symlink(&preamble, &link).unwrap();
        symlink("..", root.join("lib")).unwrap();
        let main = Source::new(
            project_id("main.typ"),
            r#"
            #import "preamble.typ" as file
            #import "lib/shared.typ" as directory
            #assert(file.value == "local")
            #assert(directory.value == "shared")
        "#
            .into(),
        );
        let world = Project::new(main, root, HashMap::new(), &ENV);
        typst::compile::<typst_layout::PagedDocument>(&world)
            .output
            .unwrap();
        let deps = world.dependencies();
        assert!(deps.contains(&link));
        assert!(deps.contains(&preamble.canonicalize().unwrap()));
    }
}
