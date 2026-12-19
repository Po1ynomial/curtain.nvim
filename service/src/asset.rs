//! Global, content-addressed PNGs. Always render and encode again: neither
//! source text nor a project path captures all of an equation's dependencies.
//! Reuse saves disk writes, not rendering time. An encoder change may cause a
//! harmless miss. There is no eviction or crash-durability guarantee here.

use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, ErrorKind, Read, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};
use tempfile::NamedTempFile;

use crate::Equation;

#[derive(Clone)]
pub struct Store {
    dir: PathBuf,
}

/// An absolute path and the actual PNG dimensions in pixels, including bleed.
#[derive(Clone, Debug, serde::Serialize)]
pub struct Asset {
    pub path: PathBuf,
    pub width: u32,
    pub height: u32,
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
        Ok(Self { dir })
    }

    /// Require finite, positive frame dimensions. Allow at most 8192 px per
    /// side and 4,194,304 pixels total (16 MiB for the RGBA canvas). This is
    /// not a bound on renderer scratch space, PNG encoding or concurrent work.
    pub fn publish(&self, equation: &Equation) -> io::Result<Asset> {
        check_size(equation)?;
        let image = equation.rasterize();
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
        Ok(Asset {
            path,
            width: image.width(),
            height: image.height(),
        })
    }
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
        }
    }

    #[test]
    fn versioned_path_and_unchanged_file_across_sessions() {
        assert!(Store::new(PathBuf::from("relative")).is_err());
        let dir = tempdir().unwrap();
        let root = dir.path().join("curtain");
        let eq = blank(10.25, 5.0);
        let asset = Store::new(root.clone()).unwrap().publish(&eq).unwrap();
        assert_eq!(asset.path.parent().unwrap(), root.join("v1"));
        assert_eq!(asset.path.extension().unwrap(), "png");
        let stem = asset.path.file_stem().unwrap().to_str().unwrap();
        assert_eq!(stem.len(), 64);
        assert!(stem.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!((asset.width, asset.height), (25, 14));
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
            .unwrap();
        assert_eq!(again.path, asset.path);
        assert_eq!(fs::metadata(again.path).unwrap().modified().unwrap(), past);
        // Same number of transparent pixels, different shape.
        assert_ne!(store.publish(&blank(5.0, 10.25)).unwrap().path, asset.path);
    }

    #[test]
    fn different_pixels_get_a_new_path_and_leave_the_original_intact() {
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        let publish = |color: Color| {
            let mut eq = blank(12., 8.);
            eq.frame.fill(color);
            store.publish(&eq).unwrap()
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
        let path = store.publish(&eq).unwrap().path;
        let expected = fs::read(&path).unwrap();
        let mut damaged = expected.clone();
        *damaged.last_mut().unwrap() ^= 1;
        for bad in [&expected[..expected.len() - 1], &damaged[..]] {
            fs::write(&path, bad).unwrap();
            assert_eq!(store.publish(&eq).unwrap().path, path);
            assert_eq!(fs::read(&path).unwrap(), expected);
        }
    }

    #[test]
    fn limits_include_bleed_and_area_before_allocation() {
        assert!(check_size(&blank(4094., 1.)).is_ok());
        assert!(check_size(&blank(1022., 1022.)).is_ok());
        let mut dense = blank(2048., 1.);
        dense.pixel_per_pt = 4.;
        assert!(check_size(&dense).is_err());
        dense.bleed = Abs::zero();
        assert!(check_size(&dense).is_ok());
        for bad in [0., -1., 1e100, 4094.5] {
            assert!(check_size(&blank(bad, 1.)).is_err());
            assert!(check_size(&blank(1., bad)).is_err());
        }
        let dir = tempdir().unwrap();
        let store = Store::new(dir.path().to_owned()).unwrap();
        for eq in [blank(1023., 1022.), blank(1e100, 1.)] {
            assert_eq!(
                store.publish(&eq).unwrap_err().kind(),
                ErrorKind::InvalidInput
            );
        }
        assert_eq!(fs::read_dir(&store.dir).unwrap().count(), 0);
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
                    let asset = store.publish(&eq).unwrap();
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
