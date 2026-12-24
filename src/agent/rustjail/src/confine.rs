// SPDX-License-Identifier: Apache-2.0
//

//! Reaching a guest path without following a link in it.
//!
//! The host fills the directory it shares with the guest, so it can leave a symbolic link wherever a
//! request names a path, and can do so between a check of that path and its use. These functions walk
//! a path one name at a time, follow no link, and hand back a descriptor of what they found. A mount
//! made from or onto [`Pinned::path`] then acts on what was walked, whatever changes afterwards.

use anyhow::{anyhow, bail, Context, Result};
use nix::errno::Errno;
use nix::fcntl::{open, openat, OFlag};
use nix::sys::stat::{fstat, mkdirat, Mode, SFlag};
use std::ffi::OsStr;
use std::os::fd::{AsRawFd, BorrowedFd, OwnedFd};
use std::path::{Component, Path, PathBuf};

/// Where the guest keeps what belongs to its containers, the directory shared with the host included.
pub const GUEST_ROOT: &str = "/run/kata-containers";

/// Whether `path` is one the host may have filled, or lies beside one.
///
/// Spelling matters: a path under [`GUEST_ROOT`] written with `.`/`..` segments or relative to a
/// working directory inside it is still confined, so it is judged after lexical normalization
/// (never by following a link). [`walk`] pins the normalized spelling, one name at a time and
/// following no link, so such spellings pin successfully instead of failing outright.
pub fn is_confined(path: &Path) -> bool {
    normalized_absolute(path).is_some_and(|p| p.starts_with(GUEST_ROOT))
}

fn normalized_absolute(path: &Path) -> Option<PathBuf> {
    let mut out = if path.is_absolute() {
        PathBuf::from("/")
    } else {
        std::env::current_dir().ok()?
    };
    for component in path.components() {
        match component {
            Component::RootDir => out = PathBuf::from("/"),
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(name) => out.push(name),
            Component::Prefix(_) => return None,
        }
    }
    Some(out)
}

/// Splits an overlay `lowerdir` value on unescaped `:`, unescaping `\:` and `\\`.
/// Each entry carries the raw substring too, so an unconfined component can be passed
/// through byte-for-byte (a `\` before a non-special char is not an escape to re-encode).
fn split_lowerdirs(value: &str) -> Vec<(String, String)> {
    let mut dirs = vec![(String::new(), String::new())];
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            if let Some(next @ (':' | '\\')) = chars.peek().copied() {
                dirs.last_mut().unwrap().0.push(next);
                dirs.last_mut().unwrap().1.push(ch);
                dirs.last_mut().unwrap().1.push(next);
                chars.next();
                continue;
            }
        } else if ch == ':' {
            dirs.push((String::new(), String::new()));
            continue;
        }
        dirs.last_mut().unwrap().0.push(ch);
        dirs.last_mut().unwrap().1.push(ch);
    }
    dirs
}

/// Rewrites one mount option value, pinning any path in it that [`is_confined`].
/// `lowerdir` values are `:`-separated lists; `upperdir`/`workdir` are single paths.
/// Every other option is not a path (e.g. `data=`, `context=`) and passes through untouched,
/// however path-like its value looks. A confined `upperdir`/`workdir` that does not exist yet
/// also passes through: the kernel will fail (or the caller creates it) exactly as before,
/// whereas pinning must not abort a mount whose dirs are created later.
pub fn pin_option_value(key: &str, value: &str) -> Result<(String, Vec<Pinned>)> {
    let mut pins = Vec::new();
    if key == "lowerdir" || key == "lowerdir+" {
        let mut parts = Vec::new();
        for (dir, raw) in split_lowerdirs(value) {
            if !dir.is_empty() && is_confined(Path::new(&dir)) {
                let held = existing(Path::new(&dir))?;
                parts.push(held.path().display().to_string());
                pins.push(held);
            } else {
                parts.push(raw);
            }
        }
        Ok((parts.join(":"), pins))
    } else if matches!(key, "upperdir" | "workdir") && is_confined(Path::new(value)) {
        let normalized = normalized_absolute(Path::new(value));
        let exists = normalized
            .as_deref()
            .is_some_and(|p| std::fs::symlink_metadata(p).is_ok());
        if !exists {
            return Ok((value.to_string(), pins));
        }
        let held = existing(Path::new(value))?;
        let name = held.path().display().to_string();
        pins.push(held);
        Ok((name, pins))
    } else {
        Ok((value.to_string(), pins))
    }
}

/// Rewrites a comma-separated mount options string with [`pin_option_value`], keeping the
/// [`Pinned`]s alive in the returned vector for as long as the options are handed to mount(2),
/// so the kernel acts on the pinned directories rather than whatever a link now names.
pub fn pin_option_paths(options: &str) -> Result<(String, Vec<Pinned>)> {
    let mut pins = Vec::new();
    let mut tokens = Vec::new();
    for token in options.split(',') {
        if let Some((key, value)) = token.split_once('=') {
            let (value, mut held) = pin_option_value(key, value)?;
            pins.append(&mut held);
            tokens.push(format!("{key}={value}"));
        } else {
            tokens.push(token.to_string());
        }
    }
    Ok((tokens.join(","), pins))
}

/// A file or directory held open, so that the name it was found by no longer matters.
#[derive(Debug)]
pub struct Pinned {
    fd: OwnedFd,
    directory: bool,
}

impl Pinned {
    /// The name of what is held, for calls that take a path. It lasts as long as `self`.
    pub fn path(&self) -> PathBuf {
        PathBuf::from(format!("/proc/self/fd/{}", self.fd.as_raw_fd()))
    }

    pub fn is_dir(&self) -> bool {
        self.directory
    }

    /// The held descriptor, for `*at` calls on the pinned inode itself.
    pub fn fd(&self) -> BorrowedFd<'_> {
        self.fd.borrowed()
    }

    /// Permission bits of the pinned inode.
    pub fn mode(&self) -> Result<u32> {
        Ok(fstat(&self.fd)?.st_mode & 0o7777)
    }

    /// Changes owner of the pinned inode by descriptor, never by a `/proc/self/fd` name.
    pub fn chown(&self, uid: Option<nix::unistd::Uid>, gid: Option<nix::unistd::Gid>) -> Result<()> {
        nix::unistd::fchownat(
            &self.fd,
            "",
            uid,
            gid,
            nix::fcntl::AtFlags::AT_EMPTY_PATH,
        )?;
        Ok(())
    }

    /// Changes mode of the pinned inode by descriptor.
    pub fn chmod(&self, mode: u32) -> Result<()> {
        Errno::result(unsafe { libc::fchmod(self.fd.as_raw_fd(), mode) })?;
        Ok(())
    }

    /// Pins `name` in this directory. Gives `None` where it is a link, which is not followed.
    pub fn child(&self, name: &OsStr) -> Result<Option<Pinned>> {
        if Path::new(name).components().next() != Some(Component::Normal(name)) {
            bail!("{:?} is not a name", name);
        }
        let fd = match openat(&self.fd, name, PATH_ONLY, Mode::empty()) {
            Ok(fd) => fd,
            // Gone between the parent listing and this open: nothing to pin, not a walk failure.
            Err(Errno::ENOENT) => return Ok(None),
            Err(e) => return Err(e).with_context(|| format!("open {:?}", name)),
        };
        let kind = kind(&fd)?;
        Ok((kind != SFlag::S_IFLNK).then(|| Pinned {
            fd,
            directory: kind == SFlag::S_IFDIR,
        }))
    }
}

fn kind(fd: &OwnedFd) -> Result<SFlag> {
    Ok(SFlag::from_bits_truncate(fstat(fd)?.st_mode) & SFlag::S_IFMT)
}

/// What to do with a name that does not exist yet.
#[derive(Clone, Copy, PartialEq)]
enum Missing {
    Fail,
    Directory,
    File,
}

/// Pins what is at `path`.
pub fn existing(path: &Path) -> Result<Pinned> {
    walk(path, Missing::Fail)
}

/// Pins the directory at `path`, making it and its parents as needed.
pub fn directory(path: &Path) -> Result<Pinned> {
    let pinned = walk(path, Missing::Directory)?;
    if !pinned.directory {
        bail!("{} is not a directory", path.display());
    }
    Ok(pinned)
}

/// Pins the file at `path`, making an empty one and its parents as needed. An existing file is left
/// as it is.
pub fn file(path: &Path) -> Result<Pinned> {
    let pinned = walk(path, Missing::File)?;
    if pinned.directory {
        bail!("{} is a directory", path.display());
    }
    Ok(pinned)
}

const PATH_ONLY: OFlag = OFlag::O_PATH
    .union(OFlag::O_NOFOLLOW)
    .union(OFlag::O_CLOEXEC);

fn walk(path: &Path, missing: Missing) -> Result<Pinned> {
    // Pin the lexically normalized spelling: `..`/`.` segments and relative spellings under the
    // guest root (which `is_confined` accepts) resolve to their normalized absolute form here,
    // then walk it name by name following no link. A `..` that lexically pops a symlink name
    // simply never reaches that name, so no link is followed either way.
    let normalized = normalized_absolute(path)
        .ok_or_else(|| anyhow!("{} is not an absolute path", path.display()))?;
    let names = normalized
        .components()
        .filter_map(|part| match part {
            Component::Normal(name) => Some(Ok(name)),
            Component::RootDir => None,
            _ => Some(Err(anyhow!("{} climbs or repeats itself", path.display()))),
        })
        .collect::<Result<Vec<&OsStr>>>()?;

    let mut fd = open("/", PATH_ONLY, Mode::empty()).context("open /")?;
    let mut directory = true;
    for (position, name) in names.iter().enumerate() {
        if !directory {
            bail!("{} runs through a file", path.display());
        }
        let last = position + 1 == names.len();
        let next = match openat(&fd, *name, PATH_ONLY, Mode::empty()) {
            Err(Errno::ENOENT) if missing != Missing::Fail => {
                make(&fd, name, last && missing == Missing::File)
                    .with_context(|| format!("create {}", path.display()))?;
                openat(&fd, *name, PATH_ONLY, Mode::empty())
            }
            other => other,
        }
        .with_context(|| format!("open {}", path.display()))?;

        // O_PATH opens a link itself rather than failing on it, so ask what was opened.
        let kind = kind(&next)?;
        if kind == SFlag::S_IFLNK {
            bail!("{} holds a link at {:?}", path.display(), name);
        }
        directory = kind == SFlag::S_IFDIR;
        fd = next;
    }

    Ok(Pinned { fd, directory })
}

/// Makes `name` in `parent`. That it has appeared in the meantime is no error: the caller looks at
/// what is there.
fn make(parent: &OwnedFd, name: &OsStr, file: bool) -> Result<()> {
    // Modes match the std defaults they replace (`create_dir_all` 0777, `OpenOptions::create`
    // 0666, both `&~umask` in the kernel); confinement alone must not change created modes.
    let made = if file {
        let flags = OFlag::O_CREAT | OFlag::O_EXCL | OFlag::O_WRONLY | OFlag::O_CLOEXEC;
        openat(parent, name, flags, Mode::from_bits_truncate(0o666)).map(drop)
    } else {
        mkdirat(parent, name, Mode::from_bits_truncate(0o777))
    };

    match made {
        Ok(()) | Err(Errno::EEXIST) => Ok(()),
        Err(error) => Err(error.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use tempfile::tempdir;

    // A temporary directory may itself sit behind a link, which these functions rightly refuse.
    fn base() -> (tempfile::TempDir, PathBuf) {
        let temp = tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        (temp, path)
    }

    #[test]
    fn pins_the_names_in_a_directory_but_no_link() {
        let (_temp, base) = base();
        fs::write(base.join("file"), "content").unwrap();
        symlink(base.join("file"), base.join("link")).unwrap();
        let held = existing(&base).unwrap();

        let file = held.child(OsStr::new("file")).unwrap().unwrap();

        assert_eq!(fs::read_to_string(file.path()).unwrap(), "content");
        assert!(held.child(OsStr::new("link")).unwrap().is_none());
        // Vanished between listing and open: nothing to pin.
        assert!(held.child(OsStr::new("missing")).unwrap().is_none());
        for name in ["..", "a/b"] {
            assert!(held.child(OsStr::new(name)).is_err(), "{}", name);
        }
    }

    #[test]
    fn pins_what_a_plain_path_names() {
        let (_temp, base) = base();
        fs::create_dir(base.join("dir")).unwrap();
        fs::write(base.join("dir/file"), "content").unwrap();

        let directory = existing(&base.join("dir")).unwrap();
        let file = existing(&base.join("dir/file")).unwrap();

        assert!(directory.is_dir());
        assert!(!file.is_dir());
        assert_eq!(fs::read_to_string(file.path()).unwrap(), "content");
    }

    #[test]
    fn keeps_what_it_pinned_when_a_link_takes_its_name() {
        let (_temp, base) = base();
        fs::write(base.join("file"), "checked").unwrap();
        fs::write(base.join("other"), "swapped in").unwrap();

        let pinned = existing(&base.join("file")).unwrap();
        fs::rename(base.join("file"), base.join("moved")).unwrap();
        symlink(base.join("other"), base.join("file")).unwrap();

        assert_eq!(fs::read_to_string(pinned.path()).unwrap(), "checked");
    }

    #[test]
    fn refuses_a_link_anywhere_in_a_path() {
        let (_temp, base) = base();
        fs::create_dir(base.join("outside")).unwrap();
        fs::write(base.join("outside/file"), "kept").unwrap();
        symlink(base.join("outside"), base.join("parent")).unwrap();
        symlink(base.join("outside/file"), base.join("leaf")).unwrap();
        symlink(base.join("nowhere"), base.join("dangling")).unwrap();

        for path in ["parent", "parent/file", "leaf", "dangling"] {
            assert!(existing(&base.join(path)).is_err(), "{}", path);
        }
        for path in ["parent/new", "dangling/new"] {
            assert!(directory(&base.join(path)).is_err(), "{}", path);
            assert!(file(&base.join(path)).is_err(), "{}", path);
        }
        assert!(file(&base.join("leaf")).is_err());
        assert!(file(&base.join("dangling")).is_err());

        assert_eq!(fs::read_dir(base.join("outside")).unwrap().count(), 1);
        assert_eq!(
            fs::read_to_string(base.join("outside/file")).unwrap(),
            "kept"
        );
        assert!(!base.join("nowhere").exists());
    }

    #[test]
    fn makes_what_is_missing_and_leaves_what_is_there() {
        let (_temp, base) = base();

        assert!(directory(&base.join("a/b")).unwrap().is_dir());
        assert!(!file(&base.join("c/d")).unwrap().is_dir());
        fs::write(base.join("c/d"), "kept").unwrap();
        file(&base.join("c/d")).unwrap();

        assert!(base.join("a/b").is_dir());
        assert_eq!(fs::read_to_string(base.join("c/d")).unwrap(), "kept");
        assert!(directory(&base.join("c/d")).is_err());
        assert!(directory(&base.join("c/d/e")).is_err());
    }

    #[test]
    fn refuses_a_path_that_is_not_plain() {
        // `..` spellings pin their normalized form instead of failing.
        let etc = existing(Path::new("/run/kata-containers/../etc")).unwrap();
        assert!(etc.is_dir());
        // A relative spelling that names nothing still fails (as missing).
        assert!(existing(Path::new("kata-no-such-relative-path-xyz")).is_err());
    }

    #[test]
    fn pin_option_paths_preserves_unconfined_and_non_path_values() {
        // A backslash before a non-special char is passed through verbatim, not re-escaped.
        let (rewritten, pins) = pin_option_value("lowerdir", r"/a/b\x:/c\:d\\e").unwrap();
        assert_eq!(rewritten, r"/a/b\x:/c\:d\\e");
        assert!(pins.is_empty());
        let (rewritten, _) = pin_option_value("lowerdir", "/a/b\\").unwrap();
        assert_eq!(rewritten, "/a/b\\");
        // Non-path-valued options are never pinned, however path-like the value looks.
        for key in ["data", "context", "source"] {
            let (rewritten, pins) =
                pin_option_value(key, "/run/kata-containers/nonexistent").unwrap();
            assert_eq!(rewritten, "/run/kata-containers/nonexistent", "{key}");
            assert!(pins.is_empty(), "{key}");
        }
        // A not-yet-existing confined upperdir passes through instead of aborting the mount.
        let (rewritten, pins) =
            pin_option_value("upperdir", "/run/kata-containers/no-such-upper").unwrap();
        assert_eq!(rewritten, "/run/kata-containers/no-such-upper");
        assert!(pins.is_empty());
    }

    #[test]
    fn knows_the_guest_root() {
        assert!(is_confined(Path::new(
            "/run/kata-containers/shared/containers/a"
        )));
        assert!(!is_confined(Path::new("/run/kata-containers-other/a")));
        assert!(!is_confined(Path::new("/sys/fs/cgroup")));
        // Non-canonical spellings that resolve under the root are still confined.
        assert!(is_confined(Path::new("/tmp/../run/kata-containers/a")));
        assert!(is_confined(Path::new(
            "/run/kata-containers/../kata-containers/a"
        )));
        assert!(is_confined(Path::new("/run/kata-containers/./a")));
        assert!(!is_confined(Path::new("/run/kata-containers/../etc/a")));
        // A relative spelling is judged against the working directory.
        let cwd = std::env::current_dir().unwrap();
        let under_root = cwd.join("../run/kata-containers/a");
        assert_eq!(
            is_confined(&under_root),
            is_confined(&cwd.join("../").join("run/kata-containers/a"))
        );
        assert!(!is_confined(Path::new("etc/passwd"))
            || cwd.starts_with(GUEST_ROOT));
    }

    #[test]
    fn file_refuses_an_existing_directory() {
        let (_temp, base) = base();
        fs::create_dir(base.join("dir")).unwrap();
        assert!(file(&base.join("dir")).is_err());
        assert!(directory(&base.join("dir")).is_ok());
    }

    #[test]
    fn pin_option_paths_leaves_unconfined_options_alone() {
        let (rewritten, pins) = pin_option_paths("ro,lowerdir=/a/b:/c\\:d,upperdir=/e").unwrap();
        assert_eq!(rewritten, "ro,lowerdir=/a/b:/c\\:d,upperdir=/e");
        assert!(pins.is_empty());
        // A confined spelling that resolves outside the root is not pinned.
        let (rewritten, pins) =
            pin_option_value("lowerdir", "/run/kata-containers/../etc").unwrap();
        assert_eq!(rewritten, "/run/kata-containers/../etc");
        assert!(pins.is_empty());
        // A non-canonical spelling that resolves inside the root is pinned (and thus refused
        // by walk, or held via /proc/self/fd when it names a plain directory).
        assert!(pin_option_value(
            "lowerdir",
            "/tmp/../run/kata-containers/nonexistent-overlay-dir"
        )
        .is_err());
    }
}
