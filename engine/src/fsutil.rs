//! Safe file writing in a library folder: never follow symlinks, private
//! modes, atomic rename, and temporary files that are removed on exit.

use crate::protocol::{EResult, EngineError, ErrorCode, err};
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Temporary files in flight; removed by [`cleanup_all`] on quit / EOF.
static TEMPS: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());

fn io(m: String) -> EngineError {
    EngineError::new(ErrorCode::Io, m)
}

/// Normalise a folder path: `..` is refused, `.` and trailing slashes are
/// dropped. lstat(2) follows a symlink when the path ends in `/`, `/.` or
/// `..`, so every symlink check must run on the cleaned path.
pub fn clean_dir(dir: &Path) -> EResult<PathBuf> {
    use std::path::Component;
    let mut out = PathBuf::new();
    for c in dir.components() {
        match c {
            Component::ParentDir => {
                return err(ErrorCode::Io, format!("{}: `..` is not allowed", dir.display()));
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    if out.as_os_str().is_empty() {
        return err(ErrorCode::Io, "empty folder path");
    }
    Ok(out)
}

/// `dir` must exist as a real directory (not a symlink to one).
pub fn check_real_dir(dir: &Path) -> EResult<()> {
    let dir = &clean_dir(dir)?;
    match std::fs::symlink_metadata(dir) {
        Ok(m) if m.file_type().is_symlink() => err(ErrorCode::Io, format!("{} is a symlink", dir.display())),
        Ok(m) if m.is_dir() => Ok(()),
        Ok(_) => err(ErrorCode::Io, format!("{} is not a directory", dir.display())),
        Err(e) => err(ErrorCode::Io, format!("{}: {e}", dir.display())),
    }
}

/// Create `dir` (mode 0700) when missing, then check it is a real directory.
pub fn ensure_real_dir(dir: &Path) -> EResult<()> {
    let dir = &clean_dir(dir)?;
    if std::fs::symlink_metadata(dir).is_err() {
        let mut b = std::fs::DirBuilder::new();
        b.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            b.mode(0o700);
        }
        b.create(dir)
            .map_err(|e| io(format!("cannot create {}: {e}", dir.display())))?;
    }
    check_real_dir(dir)
}

/// A regular, non-empty file at `p` that is not a symlink.
pub fn is_regular_nonempty(p: &Path) -> bool {
    std::fs::symlink_metadata(p).map(|m| m.file_type().is_file() && m.len() > 0).unwrap_or(false)
}

/// Read a UTF-8 regular file at `p` without following a symlink (`O_NOFOLLOW`)
/// and without blocking on FIFOs (`O_NONBLOCK`), refusing non-regular files or
/// files larger than `max_bytes`.
pub fn read_regular_string_bounded(p: &Path, max_bytes: u64) -> Option<String> {
    use std::io::Read;
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    #[cfg(not(unix))]
    {
        if !std::fs::symlink_metadata(p).map(|m| m.file_type().is_file()).unwrap_or(false) {
            return None;
        }
    }
    let f = opts.open(p).ok()?;
    let meta = f.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() > max_bytes {
        return None;
    }
    let mut buf = Vec::with_capacity((meta.len() as usize).min(1024 * 1024));
    f.take(max_bytes.saturating_add(1)).read_to_end(&mut buf).ok()?;
    if (buf.len() as u64) > max_bytes {
        return None;
    }
    String::from_utf8(buf).ok()
}

/// A fresh temporary file next to `target` (O_CREAT | O_EXCL | O_NOFOLLOW,
/// mode 0600), registered for cleanup.
pub fn create_temp(target: &Path) -> EResult<(File, PathBuf)> {
    let dir = target.parent().ok_or_else(|| io("target has no folder".into()))?;
    check_real_dir(dir)?;
    let name = target.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = dir.join(format!(".{name}.{}.{nanos}.part", std::process::id()));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let f = opts
        .open(&tmp)
        .map_err(|e| io(format!("cannot write {}: {e}", tmp.display())))?;
    TEMPS.lock().unwrap_or_else(|p| p.into_inner()).push(tmp.clone());
    Ok((f, tmp))
}

fn unregister(tmp: &Path) {
    TEMPS.lock().unwrap_or_else(|p| p.into_inner()).retain(|p| p != tmp);
}

/// Remove a temporary file.
pub fn discard(tmp: &Path) {
    let _ = std::fs::remove_file(tmp);
    unregister(tmp);
}

/// Rename the temporary file over `target`. rename(2) replaces a symlink at
/// the target itself and never follows it.
pub fn commit(tmp: &Path, target: &Path) -> EResult<()> {
    let r = std::fs::rename(tmp, target);
    if let Err(e) = r {
        discard(tmp);
        return err(ErrorCode::Io, format!("cannot save {}: {e}", target.display()));
    }
    unregister(tmp);
    Ok(())
}

/// A temporary file for `target` that is removed when dropped, unless
/// [`PendingFile::commit`] renamed it over the target first.
pub struct PendingFile {
    tmp: Option<PathBuf>,
    target: PathBuf,
}

impl PendingFile {
    /// Create a fresh temporary file next to `target` (see [`create_temp`]).
    pub fn create(target: &Path) -> EResult<(File, PendingFile)> {
        let (f, tmp) = create_temp(target)?;
        Ok((f, PendingFile { tmp: Some(tmp), target: target.to_path_buf() }))
    }

    pub fn target(&self) -> &Path {
        &self.target
    }

    /// Rename the temporary file over the target.
    pub fn commit(mut self) -> EResult<PathBuf> {
        if let Some(tmp) = self.tmp.take() {
            commit(&tmp, &self.target)?;
        }
        Ok(self.target.clone())
    }
}

impl Drop for PendingFile {
    fn drop(&mut self) {
        if let Some(tmp) = self.tmp.take() {
            discard(&tmp);
        }
    }
}

/// Write `bytes` to `target` atomically and privately.
#[cfg(test)]
pub fn write_atomic(target: &Path, bytes: &[u8]) -> EResult<()> {
    use std::io::Write;
    let (mut f, tmp) = create_temp(target)?;
    let r = f.write_all(bytes).and_then(|_| f.sync_all());
    drop(f);
    if let Err(e) = r {
        discard(&tmp);
        return err(ErrorCode::Io, format!("write error: {e}"));
    }
    commit(&tmp, target)
}

/// Remove every temporary file still in flight (called before exit).
pub fn cleanup_all() {
    cleanup_where(|_| true);
}

fn cleanup_where(pred: impl Fn(&Path) -> bool) {
    let mut list = TEMPS.lock().unwrap_or_else(|p| p.into_inner());
    list.retain(|p| {
        if pred(p) {
            let _ = std::fs::remove_file(p);
            false
        } else {
            true
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn atomic_write_is_private_and_replaces_symlinks() {
        let dir = crate::decode::tests::temp_dir("fs");
        let target = dir.join("a.bin");
        let victim = dir.join("victim");
        std::fs::write(&victim, b"keep").unwrap();
        std::os::unix::fs::symlink(&victim, &target).unwrap();
        write_atomic(&target, b"new").unwrap();
        assert_eq!(std::fs::read(&victim).unwrap(), b"keep");
        assert!(std::fs::symlink_metadata(&target).unwrap().file_type().is_file());
        assert_eq!(std::fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2, "no temp left");
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn symlinked_dir_and_symlinked_file_are_refused() {
        let dir = crate::decode::tests::temp_dir("fs2");
        let link = dir.join("link");
        std::os::unix::fs::symlink(&dir, &link).unwrap();
        assert_eq!(check_real_dir(&link).unwrap_err().code, ErrorCode::Io);
        assert!(write_atomic(&link.join("x"), b"x").is_err());
        let f = dir.join("f");
        std::fs::write(dir.join("real"), b"x").unwrap();
        std::os::unix::fs::symlink(dir.join("real"), &f).unwrap();
        assert!(!is_regular_nonempty(&f));
        assert!(is_regular_nonempty(&dir.join("real")));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn pending_file_is_removed_unless_committed() {
        use std::io::Write;
        let dir = crate::decode::tests::temp_dir("fs5");
        let target = dir.join("audio.wav");
        let (mut f, pending) = PendingFile::create(&target).unwrap();
        f.write_all(b"x").unwrap();
        drop(pending);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0, "temp left after drop");
        let (mut f, pending) = PendingFile::create(&target).unwrap();
        f.write_all(b"y").unwrap();
        assert_eq!(pending.commit().unwrap(), target);
        assert_eq!(std::fs::read(&target).unwrap(), b"y");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn cleanup_removes_temps_in_flight() {
        let dir = crate::decode::tests::temp_dir("fs3");
        let (_f, tmp) = create_temp(&dir.join("audio.m4a")).unwrap();
        assert!(tmp.exists());
        cleanup_where(|p| p.starts_with(&dir));
        assert!(!tmp.exists());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn trailing_slash_dot_and_dotdot_do_not_hide_a_symlink() {
        let dir = crate::decode::tests::temp_dir("fs4");
        let outside = dir.join("outside");
        std::fs::create_dir_all(outside.join("sub")).unwrap();
        let link = dir.join("link");
        std::os::unix::fs::symlink(&outside, &link).unwrap();
        for p in ["link/", "link/.", "link/./", "link/sub/.."] {
            let path = PathBuf::from(format!("{}/{p}", dir.display()));
            assert_eq!(check_real_dir(&path).unwrap_err().code, ErrorCode::Io, "{p}");
            assert!(ensure_real_dir(&path).is_err(), "{p}");
        }
        assert_eq!(clean_dir(Path::new("/a/./b/")).unwrap(), PathBuf::from("/a/b"));
        assert!(check_real_dir(&PathBuf::from(format!("{}/outside/", dir.display()))).is_ok());
        std::fs::remove_dir_all(dir).ok();
    }
}
