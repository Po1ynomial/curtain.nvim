//! Global, content-addressed PNGs. Always render and encode again: neither
//! source text nor a project path captures all of an equation's dependencies.
//! Reuse saves disk writes, not rendering time. An encoder change may cause a
//! harmless miss. Pruning is best-effort and only runs between sessions.

use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use sha2::{Digest, Sha256};
use tempfile::NamedTempFile;

use crate::Equation;

const MAX_BYTES: u64 = 128 * 1024 * 1024;
const MAX_FILES: usize = 8192;

#[derive(Clone)]
pub struct Store {
    dir: PathBuf,
    // Keep the shared lock or private temporary directory until the last worker exits.
    _session: Arc<dyn Send + Sync>,
}

/// One shared image, plus a compact inline crop only when it cuts through ink.
#[derive(Clone, Debug, serde::Serialize)]
pub struct Asset {
    #[serde(flatten)]
    pub full: Image,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipped: Option<Image>,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct Image {
    pub path: PathBuf,
    pub width: u32,
    pub height: u32,
}

/// Cursor variants belong only to the current revision's small result
/// cache. Never publish them into the persistent, content-addressed store.
#[derive(Clone, serde::Serialize)]
pub struct Variant {
    #[serde(flatten)]
    image: Image,
    #[serde(skip)]
    _file: Arc<tempfile::TempPath>,
}

impl Variant {
    pub fn write(image: tiny_skia::Pixmap) -> io::Result<Self> {
        let parent = std::env::var_os("CURTAIN_PREVIEW_PARENT")
            .map(PathBuf::from)
            .filter(|path| path.is_absolute())
            .unwrap_or_else(std::env::temp_dir);
        let mut file = tempfile::Builder::new()
            .suffix(".png")
            .tempfile_in(parent)?;
        file.write_all(&image.encode_png().map_err(io::Error::other)?)?;
        Ok(Self {
            image: Image {
                path: file.path().to_owned(),
                width: image.width(),
                height: image.height(),
            },
            _file: Arc::new(file.into_temp_path()),
        })
    }
}

impl Store {
    /// `root` is the absolute, user-controlled curtain cache directory.
    pub fn new(root: PathBuf) -> io::Result<Self> {
        if !root.is_absolute() {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                "cache root must be absolute",
            ));
        }
        let dir = root.join("v1");
        fs::create_dir_all(&dir)?;
        if let Some(lock) = start_session(&root, &dir) {
            return Ok(Self {
                dir,
                _session: Arc::new(lock),
            });
        }
        // Never publish unprotected paths that another service could prune.
        let private = tempfile::tempdir_in(root)?;
        Ok(Self {
            dir: private.path().to_owned(),
            _session: Arc::new(private),
        })
    }

    /// Require finite, positive frame dimensions. Allow at most 8192 px per
    /// side and 4,194,304 pixels total (16 MiB for the RGBA canvas). This is
    /// not a bound on renderer scratch space, PNG encoding or concurrent work.
    pub fn publish(&self, equation: &Equation) -> io::Result<Asset> {
        check_size(equation)?;
        let (full, clipped) = equation.images();
        Ok(Asset {
            full: self.write(&full)?,
            clipped: clipped
                .as_ref()
                .map(|image| self.write(image))
                .transpose()?,
        })
    }

    fn write(&self, image: &tiny_skia::Pixmap) -> io::Result<Image> {
        let png = image.encode_png().map_err(io::Error::other)?;

        // The PNG includes both dimensions and pixels, and no project metadata.
        let mut name = String::with_capacity(68);
        for byte in Sha256::digest(&png) {
            write!(name, "{byte:02x}").unwrap();
        }
        name.push_str(".png");
        let path = self.dir.join(name);
        if !matches_png(&path, &png)? {
            let mut tmp = NamedTempFile::new_in(&self.dir)?;
            tmp.write_all(&png)?;
            if let Err(err) = tmp.persist_noclobber(&path) {
                if err.error.kind() != ErrorKind::AlreadyExists {
                    return Err(err.error);
                }
                // Another process may have won. Only replace a damaged entry,
                // atomically; racing repairs install the same complete bytes.
                if !matches_png(&path, &png)? {
                    err.file.persist(&path).map_err(|err| err.error)?;
                }
            }
        }
        Ok(Image {
            path,
            width: image.width(),
            height: image.height(),
        })
    }
}

fn start_session(root: &Path, dir: &Path) -> Option<File> {
    let path = root.join("v1.lock");
    if !fs::symlink_metadata(dir).ok()?.is_dir()
        || fs::symlink_metadata(&path).is_ok_and(|m| !ordinary_file(&m))
    {
        return None;
    }
    let lock = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .ok()?;
    if lock.try_lock().is_ok() {
        let _ = prune(dir);
        lock.unlock().ok()?;
    }
    // A concurrent startup may be pruning. Wait before exposing any paths.
    lock.lock_shared().ok()?;
    Some(lock)
}

fn ordinary_file(meta: &fs::Metadata) -> bool {
    #[cfg(unix)]
    if std::os::unix::fs::MetadataExt::nlink(meta) != 1 {
        return false;
    }
    meta.is_file()
}

fn prune(dir: &Path) -> io::Result<()> {
    let mut files = Vec::new();
    let mut bytes = 0u64;
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(hash) = name.as_encoded_bytes().strip_suffix(b".png") else {
            continue;
        };
        if hash.len() != 64 || !hash.iter().all(|&b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
            continue;
        }
        let meta = entry.metadata()?; // Does not follow symlinks.
        if ordinary_file(&meta) {
            bytes = bytes.saturating_add(meta.len());
            files.push((meta.modified()?, meta.len(), entry.path()));
        }
    }
    let mut count = files.len();
    if count > MAX_FILES || bytes > MAX_BYTES {
        files.sort_unstable_by_key(|file| file.0);
        for (_, size, path) in files {
            if count <= MAX_FILES && bytes <= MAX_BYTES {
                break;
            }
            if fs::remove_file(path).is_ok() {
                bytes -= size;
                count -= 1;
            }
        }
    }
    Ok(())
}

fn check_size(equation: &Equation) -> io::Result<()> {
    // Match typst-render's f32 raster scale, rounding up conservatively.
    let side = |pt: f64| {
        let size = pt + 2.0 * equation.bleed.to_pt();
        let px = (size as f32 * equation.pixel_per_pt).ceil();
        if pt.is_finite() && pt > 0.0 && px <= 8192.0 {
            Ok(px)
        } else {
            Err(io::Error::new(
                ErrorKind::InvalidInput,
                "invalid or oversized equation dimension",
            ))
        }
    };
    if side(equation.frame.width().to_pt())? * side(equation.frame.height().to_pt())? > 4_194_304.0
    {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            "equation exceeds pixel budget",
        ));
    }
    Ok(())
}

/// Compare the entire encoding, including the PNG trailer. Never decode a
/// cache entry or allocate based on an untrusted file size or image header.
fn matches_png(path: &Path, png: &[u8]) -> io::Result<bool> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(err),
    };
    if !metadata.is_file() || metadata.len() != png.len() as u64 {
        return Ok(false);
    }
    let mut file = File::open(path)?;
    let mut buf = [0; 8192];
    for chunk in png.chunks(buf.len()) {
        let bytes = &mut buf[..chunk.len()];
        file.read_exact(bytes)?;
        if bytes != chunk {
            return Ok(false);
        }
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use std::sync::Barrier;
    use std::time::{Duration, SystemTime};

    use tempfile::tempdir;
    use typst::layout::{Abs, Frame, Size};
    use typst::visualize::Color;

    use super::*;
    use crate::Origin;

    fn blank(width: f64, height: f64) -> Equation {
        Equation {
            frame: Frame::soft(Size::new(Abs::pt(width), Abs::pt(height))),
            origin: Origin::Document,
            pixel_per_pt: 2.,
            bleed: Abs::pt(1.),
            inline_crop: None,
        }
    }

    #[test]
    fn blank_margins_do_not_create_a_second_png() {
        let root = tempdir().unwrap();
        let store = Store::new(root.path().to_owned()).unwrap();
        let mut eq = blank(12., 8.);
        eq.inline_crop = Some(10);
        let asset = store.publish(&eq).unwrap();
        assert_eq!(asset.full.height, 10);
        assert!(asset.clipped.is_none());
        assert_eq!(fs::read_dir(&store.dir).unwrap().count(), 1);
    }

    #[test]
    fn identical_images_are_reused_across_sessions() {
        assert!(Store::new(PathBuf::from("relative")).is_err());
        let dir = tempdir().unwrap();
        let root = dir.path().join("curtain");
        let eq = blank(10.25, 5.0);
        let asset = Store::new(root.clone()).unwrap().publish(&eq).unwrap().full;
        let image = tiny_skia::Pixmap::load_png(&asset.path).unwrap();
        assert_eq!((image.width(), image.height()), (asset.width, asset.height));

        let past = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
        File::options()
            .write(true)
            .open(&asset.path)
            .unwrap()
            .set_modified(past)
            .unwrap();
        let store = Store::new(root).unwrap();
        let again = store
            .publish(&Equation {
                origin: Origin::Trace,
                ..eq
            })
            .unwrap()
            .full;
        assert_eq!(again.path, asset.path);
        assert_eq!(fs::metadata(again.path).unwrap().modified().unwrap(), past);
        // Same number of transparent pixels, different shape.
        assert_ne!(
            store.publish(&blank(5.0, 10.25)).unwrap().full.path,
            asset.path
        );
    }

    #[test]
    fn prunes_oldest_only_after_all_stores_and_clones_exit() {
        let root = tempdir().unwrap();
        let open = || Store::new(root.path().to_owned()).unwrap();
        let first = open();
        let worker = first.clone();
        drop(first);
        let old = worker.publish(&blank(12., 8.)).unwrap().full.path;
        let new = worker.dir.join(format!("{:064x}.png", 1));
        let file = File::create(&new).unwrap();
        file.set_len(MAX_BYTES).unwrap();
        file.set_modified(SystemTime::now() + Duration::from_secs(60))
            .unwrap();
        drop(file);

        let second = open();
        assert!(old.exists());
        drop(worker);
        let third = open();
        assert!(old.exists());
        drop((second, third));
        let _next = open();
        assert!(!old.exists());
        assert!(new.exists());
    }

    #[cfg(unix)]
    #[test]
    fn pruning_skips_links_directories_and_unrelated_names() {
        let root = tempdir().unwrap();
        let dir = root.path().join("v1");
        fs::create_dir(&dir).unwrap();
        let png = |i: u8| dir.join(format!("{i:064x}.png"));
        let unrelated = dir.join(format!("{}.png", "g".repeat(64)));
        fs::write(&unrelated, b"keep").unwrap();
        std::os::unix::fs::symlink(&unrelated, png(1)).unwrap();
        fs::write(dir.join("other.png"), b"keep").unwrap();
        fs::hard_link(dir.join("other.png"), png(2)).unwrap();
        fs::create_dir(png(3)).unwrap();
        let file = File::create(png(4)).unwrap();
        file.set_len(MAX_BYTES + 1).unwrap();
        file.set_modified(SystemTime::now() + Duration::from_secs(60))
            .unwrap();
        let _store = Store::new(root.path().to_owned()).unwrap();
        assert!(!png(4).exists());
        assert!(png(1).is_symlink());
        assert_eq!(fs::read(png(2)).unwrap(), b"keep");
        assert!(png(3).is_dir());
        assert_eq!(fs::read(unrelated).unwrap(), b"keep");
        assert_eq!(fs::read(dir.join("other.png")).unwrap(), b"keep");
    }

    #[test]
    fn unavailable_lock_isolates_active_assets() {
        let root = tempdir().unwrap();
        fs::create_dir(root.path().join("v1.lock")).unwrap();
        let store = Store::new(root.path().to_owned()).unwrap();
        let path = store.publish(&blank(12., 8.)).unwrap().full.path;
        assert!(path.exists());
        drop(store);
        assert!(!path.exists());
    }

    #[test]
    fn different_pixels_get_a_new_path_and_leave_the_original_intact() {
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        let publish = |color: Color| {
            let mut eq = blank(12., 8.);
            eq.frame.fill(color);
            store.publish(&eq).unwrap().full
        };
        let red = publish(Color::RED);
        let original = fs::read(&red.path).unwrap();
        let blue = publish(Color::BLUE);
        assert_eq!((red.width, red.height), (blue.width, blue.height));
        assert_ne!(red.path, blue.path);
        assert_eq!(fs::read(red.path).unwrap(), original);
    }

    #[test]
    fn repairs_truncation_and_same_length_corruption() {
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        let eq = blank(18., 12.);
        let path = store.publish(&eq).unwrap().full.path;
        let expected = fs::read(&path).unwrap();
        let mut damaged = expected.clone();
        *damaged.last_mut().unwrap() ^= 1;
        for bad in [&expected[..expected.len() - 1], &damaged[..]] {
            fs::write(&path, bad).unwrap();
            assert_eq!(store.publish(&eq).unwrap().full.path, path);
            assert_eq!(fs::read(&path).unwrap(), expected);
        }
    }

    #[test]
    fn limits_include_bleed_and_area_before_allocation() {
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        let mut wide = blank(2048., 1.);
        wide.pixel_per_pt = 4.;
        // The width alone fits; the bleed takes it over the limit.
        assert_eq!(
            store.publish(&wide).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
        let large_area = blank(1023., 1022.);
        assert_eq!(
            store.publish(&large_area).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
        assert_eq!(fs::read_dir(&store.dir).unwrap().count(), 0);
        wide.bleed = Abs::zero();
        assert!(store.publish(&wide).is_ok());
    }

    #[test]
    fn concurrent_publishers_observe_one_complete_file() {
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        let start = Barrier::new(8);
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    let eq = blank(240., 40.);
                    start.wait();
                    let asset = store.publish(&eq).unwrap().full;
                    assert_eq!(
                        fs::read(asset.path).unwrap(),
                        eq.rasterize().encode_png().unwrap()
                    );
                });
            }
        });
        assert_eq!(fs::read_dir(&store.dir).unwrap().count(), 1);
    }
}
