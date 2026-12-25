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
use std::borrow::Cow;
use std::collections::VecDeque;
use std::ffi::{OsStr, OsString};
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Component, Path, PathBuf};

/// Where the guest keeps what belongs to its containers, the directory shared with the host included.
pub const GUEST_ROOT: &str = "/run/kata-containers";

/// Where the names that [`Pinned::path`] hands out live.
const HELD: &str = "/proc/self/fd";

/// How many links [`is_confined`] follows before it takes the path for a confined one.
const MAX_LINKS: usize = 40;

/// Whether the kernel, reading `path` from left to right, would step into [`GUEST_ROOT`].
///
/// Links on the way there are followed as the kernel follows them, so another spelling of the root
/// counts, `/var/run` for `/run` included. Past that point a link can send the rest of the path
/// anywhere, so nothing that follows clears the path, a `..` included. Such a path is walked by these
/// functions, which refuse links and `..` outright. A relative path is read from the working
/// directory. A held name stands for what was already walked and does not count.
pub fn is_confined(path: &Path) -> bool {
    if path.strip_prefix(HELD).is_ok_and(|rest| {
        rest.components()
            .all(|component| matches!(component, Component::Normal(_)))
    }) {
        return false;
    }
    let mut walked = if path.is_absolute() {
        PathBuf::from("/")
    } else {
        std::env::current_dir().unwrap_or_default()
    };
    let mut ahead: VecDeque<OsString> = path
        .components()
        .map(|component| component.as_os_str().to_owned())
        .collect();
    let mut links = 0;
    while !walked.starts_with(GUEST_ROOT) {
        let Some(name) = ahead.pop_front() else {
            return false;
        };
        match Path::new(&name).components().next() {
            Some(Component::RootDir) => walked = PathBuf::from("/"),
            Some(Component::ParentDir) => {
                walked.pop();
            }
            Some(Component::Normal(_)) => {
                walked.push(&name);
                if walked.starts_with(GUEST_ROOT) {
                    break;
                }
                // Only a link can be read as one.
                if let Ok(target) = std::fs::read_link(&walked) {
                    links += 1;
                    if links > MAX_LINKS {
                        break;
                    }
                    walked.pop();
                    for part in target.components().rev() {
                        ahead.push_front(part.as_os_str().to_owned());
                    }
                }
            }
            _ => {}
        }
    }
    true
}

/// Splits an overlay `lowerdir` value on unescaped `:`. Each entry is the directory it names, with
/// `\:` and `\\` unescaped, and the text it was written as.
fn split_lowerdirs(value: &str) -> Vec<(String, String)> {
    let mut dirs = vec![(String::new(), String::new())];
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == ':' {
            dirs.push((String::new(), String::new()));
            continue;
        }
        let (name, written) = dirs.last_mut().expect("never empty");
        written.push(ch);
        match chars.peek().copied() {
            Some(next @ (':' | '\\')) if ch == '\\' => {
                name.push(next);
                written.push(next);
                chars.next();
            }
            _ => name.push(ch),
        }
    }
    dirs
}

/// Rewrites the value of one overlay option, pinning each directory in it that [`is_confined`].
/// `lowerdir` is a `:`-separated list and the others one directory each. The value of any other
/// option is no path and is left as it is, whatever it looks like.
pub fn pin_option_value(key: &str, value: &str) -> Result<(String, Vec<Pinned>)> {
    let mut pins = Vec::new();
    let mut pin = |dir: &str| -> Result<Option<String>> {
        if dir.is_empty() || !is_confined(Path::new(dir)) {
            return Ok(None);
        }
        let held = existing(Path::new(dir))?;
        let name = held.path().display().to_string();
        pins.push(held);
        Ok(Some(name))
    };
    let value = match key {
        "lowerdir" => split_lowerdirs(value)
            .into_iter()
            .map(|(dir, written)| Ok(pin(&dir)?.unwrap_or(written)))
            .collect::<Result<Vec<_>>>()?
            .join(":"),
        "lowerdir+" | "datadir+" | "upperdir" | "workdir" => {
            pin(value)?.unwrap_or_else(|| value.to_string())
        }
        _ => value.to_string(),
    };
    Ok((value, pins))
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

    /// Pins `name` in this directory. Gives `None` where it is a link, which is not followed.
    pub fn child(&self, name: &OsStr) -> Result<Option<Pinned>> {
        if Path::new(name).components().next() != Some(Component::Normal(name)) {
            bail!("{:?} is not a name", name);
        }
        let fd = openat(&self.fd, name, PATH_ONLY, Mode::empty())
            .with_context(|| format!("open {:?}", name))?;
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

/// Holds what is at `path` without following a link to it, when this build refuses links there.
/// Acting by the hold's name then acts on what is at `path` now, whatever is put under that name
/// later.
pub fn hold_confined(path: &Path) -> Result<Option<Pinned>> {
    (cfg!(feature = "refuse-links") && is_confined(path))
        .then(|| existing(path))
        .transpose()
}

/// The name to give a call that takes a path: the hold's, or `path` itself when nothing is held.
pub fn name_of<'a>(held: Option<&Pinned>, path: &'a Path) -> Cow<'a, Path> {
    held.map_or(Cow::Borrowed(path), |held| Cow::Owned(held.path()))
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
    let mut parts = path.components();
    if parts.next() != Some(Component::RootDir) {
        bail!("{} is not an absolute path", path.display());
    }
    let names = parts
        .map(|part| match part {
            Component::Normal(name) => Ok(name),
            _ => Err(anyhow!("{} climbs or repeats itself", path.display())),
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

/// Makes `name` in `parent`, with the modes the standard library asks for, less the umask. That it
/// has appeared in the meantime is no error: the caller looks at what is there.
fn make(parent: &OwnedFd, name: &OsStr, file: bool) -> Result<()> {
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
    use test_utils::skip_if_not_root;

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
        for name in ["..", "a/b", "missing"] {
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
        for path in ["relative", "/run/../etc", ""] {
            assert!(existing(Path::new(path)).is_err(), "{:?}", path);
        }
    }

    #[test]
    fn knows_the_guest_root() {
        assert!(is_confined(Path::new(
            "/run/kata-containers/shared/containers/a"
        )));
        assert!(!is_confined(Path::new("/run/kata-containers-other/a")));
        assert!(!is_confined(Path::new("/sys/fs/cgroup")));
        // Any spelling that steps into the root counts, also one that then leaves it.
        for path in [
            "/tmp/../run/kata-containers/a",
            "/run/kata-containers/./a",
            "/run/kata-containers/../etc/a",
            "/run/../run/kata-containers/a/../../../etc",
        ] {
            assert!(is_confined(Path::new(path)), "{}", path);
        }
        assert!(!is_confined(Path::new(
            "/run/kata/../kata-containers-other"
        )));
    }

    #[test]
    fn knows_the_guest_root_behind_a_link() {
        let (_temp, base) = base();
        symlink("/run", base.join("absolute")).unwrap();
        symlink("absolute", base.join("relative")).unwrap();
        symlink("loop", base.join("loop")).unwrap();
        for path in [
            base.join("absolute/kata-containers/a"),
            base.join("relative/kata-containers"),
            base.join("loop/a"),
            PathBuf::from("/proc/self/root/run/kata-containers/a"),
        ] {
            assert!(is_confined(&path), "{}", path.display());
        }
        assert!(!is_confined(&base.join("absolute/lock")));
    }

    #[test]
    fn does_not_count_a_held_name() {
        skip_if_not_root!();
        fs::create_dir_all(GUEST_ROOT).unwrap();
        let guest = tempfile::tempdir_in(GUEST_ROOT).unwrap();
        let held = existing(&guest.path().canonicalize().unwrap()).unwrap();

        assert!(!is_confined(&held.path()));
        assert!(!is_confined(&held.path().join("leaf")));
    }

    #[test]
    fn file_refuses_an_existing_directory() {
        let (_temp, base) = base();
        fs::create_dir(base.join("dir")).unwrap();
        assert!(file(&base.join("dir")).is_err());
        assert!(directory(&base.join("dir")).is_ok());
    }

    #[test]
    fn pin_option_paths_pins_only_overlay_directories() {
        // Unconfined directories and values that are no path come back as they were written.
        for options in [
            r"ro,lowerdir=/a/b\x:/c\:d\\e::/f,upperdir=/e",
            r"lowerdir=/a\",
            "context=/run/kata-containers/none,data=/run/kata-containers/none",
        ] {
            let (rewritten, pins) = pin_option_paths(options).unwrap();
            assert_eq!(rewritten, options);
            assert!(pins.is_empty());
        }
        for key in ["lowerdir", "lowerdir+", "datadir+", "upperdir", "workdir"] {
            for dir in ["/run/kata-containers/none", "/run/kata-containers/../etc"] {
                assert!(pin_option_value(key, dir).is_err(), "{}={}", key, dir);
            }
        }
    }
}
