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

/// `dir` must exist as a real directory (not a symlink to one).
pub fn check_real_dir(dir: &Path) -> EResult<()> {
    match std::fs::symlink_metadata(dir) {
        Ok(m) if m.file_type().is_symlink() => err(ErrorCode::Io, format!("{} is a symlink", dir.display())),
        Ok(m) if m.is_dir() => Ok(()),
        Ok(_) => err(ErrorCode::Io, format!("{} is not a directory", dir.display())),
        Err(e) => err(ErrorCode::Io, format!("{}: {e}", dir.display())),
    }
}

/// Create `dir` (mode 0700) when missing, then check it is a real directory.
pub fn ensure_real_dir(dir: &Path) -> EResult<()> {
    if std::fs::symlink_metadata(dir).is_err() {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|e| io(format!("cannot create {}: {e}", dir.display())))?;
    }
    check_real_dir(dir)
}

/// A regular, non-empty file at `p` that is not a symlink.
pub fn is_regular_nonempty(p: &Path) -> bool {
    std::fs::symlink_metadata(p).map(|m| m.file_type().is_file() && m.len() > 0).unwrap_or(false)
}

/// A fresh temporary file next to `target` (O_CREAT | O_EXCL | O_NOFOLLOW,
/// mode 0600), registered for cleanup.
pub fn create_temp(target: &Path) -> EResult<(File, PathBuf)> {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = target.parent().ok_or_else(|| io("target has no folder".into()))?;
    check_real_dir(dir)?;
    let name = target.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = dir.join(format!(".{name}.{}.{nanos}.part", std::process::id()));
    let f = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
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

/// Write `bytes` to `target` atomically and privately.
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
    fn cleanup_removes_temps_in_flight() {
        let dir = crate::decode::tests::temp_dir("fs3");
        let (_f, tmp) = create_temp(&dir.join("audio.m4a")).unwrap();
        assert!(tmp.exists());
        cleanup_where(|p| p.starts_with(&dir));
        assert!(!tmp.exists());
        std::fs::remove_dir_all(dir).ok();
    }
}
