//! Moving a file to a path that is free.

use std::fs::OpenOptions;
use std::io;
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::Path;

use rustix::fs::{renameat_with, RenameFlags, CWD};
use rustix::io::Errno;

/// Why a move did not happen. The caller has the paths, and words the
/// message.
#[derive(Debug)]
pub(crate) enum MoveError {
    /// A file is at the new path.
    Taken,
    /// The rename found a path that is not there: the old one, or the
    /// directory of the new one. The system reports one errno for both, so
    /// the error comes along for a caller that can tell neither.
    Missing(io::Error),
    /// The rename, or the link that stands in for it.
    Rename(io::Error),
    /// Opening the file to copy it.
    Read(io::Error),
    /// Creating the copy.
    Create(io::Error),
    /// Copying the contents.
    Copy(io::Error),
    /// Removing the old file, once the new one is there.
    Remove(io::Error),
}

/// Move a file, and refuse when the new path is already taken.
///
/// This vendors `std::fs::rename_noreplace` because that is unstable
/// (<https://github.com/rust-lang/rust/issues/161427>), and adds the copy
/// across file systems, which std does not do.
pub(crate) fn move_file(from: &Path, to: &Path) -> Result<(), MoveError> {
    match renameat_with(CWD, from, CWD, to, RenameFlags::NOREPLACE) {
        Ok(()) => Ok(()),
        Err(Errno::XDEV) => copy_and_unlink(from, to),
        // `EINVAL` is a file system without the flag, NFS among them, and
        // `ENOSYS` or `ENOTSUP` a kernel or platform without the call. A hard
        // link refuses a taken name as the flag does, at the price of both
        // names existing until the unlink.
        Err(Errno::INVAL | Errno::NOSYS | Errno::NOTSUP) => link_and_unlink(from, to),
        Err(e) => Err(classify_rename(io::Error::from(e))),
    }
}

/// A taken new path, which every route reports the same way, and the rest as
/// the call that failed has it.
fn classify(e: io::Error, rest: impl FnOnce(io::Error) -> MoveError) -> MoveError {
    match e.kind() {
        io::ErrorKind::AlreadyExists => MoveError::Taken,
        _ => rest(e),
    }
}

/// The rename is the one call whose `ENOENT` is about either path.
fn classify_rename(e: io::Error) -> MoveError {
    match e.kind() {
        io::ErrorKind::NotFound => MoveError::Missing(e),
        _ => classify(e, MoveError::Rename),
    }
}

fn link_and_unlink(from: &Path, to: &Path) -> Result<(), MoveError> {
    match std::fs::hard_link(from, to) {
        Ok(()) => std::fs::remove_file(from).map_err(MoveError::Remove),
        Err(e) if e.kind() == io::ErrorKind::CrossesDevices => copy_and_unlink(from, to),
        Err(e) => Err(classify_rename(e)),
    }
}

fn copy_and_unlink(from: &Path, to: &Path) -> Result<(), MoveError> {
    // Read, and not `Missing`: this names the old path, so a path that is
    // not there is this one.
    let mut source = std::fs::File::open(from).map_err(MoveError::Read)?;
    let mode = source.metadata().map_err(MoveError::Read)?.permissions();
    // The mode at creation keeps the copy from ever being readable by more
    // than the source is; the umask can narrow it, hence the mode again below.
    let mut target = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode.mode())
        .open(to)
        .map_err(|e| classify(e, MoveError::Create))?;

    let copied = io::copy(&mut source, &mut target)
        .and_then(|_| target.set_permissions(mode))
        .and_then(|()| target.sync_all());
    drop(target);
    match copied {
        Ok(()) => std::fs::remove_file(from).map_err(MoveError::Remove),
        Err(e) => {
            // The partial copy is this function's own, so it goes, and a
            // retry does not find the name taken. Where the removal fails
            // too, the retry reports a name that is taken.
            let _ = std::fs::remove_file(to);
            Err(MoveError::Copy(e))
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// The mode of a file, as the owner-group-other bits.
    fn mode_of(name: &Path) -> u32 {
        std::fs::metadata(name).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn link_and_unlink_moves_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the records\n").unwrap();

        link_and_unlink(&from, &to).unwrap();

        assert!(!std::fs::exists(&from).unwrap());
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the records\n");
    }

    #[test]
    fn link_and_unlink_refuses_a_name_that_is_taken() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the records\n").unwrap();
        std::fs::write(&to, "someone else\n").unwrap();

        assert!(matches!(link_and_unlink(&from, &to), Err(MoveError::Taken)));
        assert_eq!(std::fs::read_to_string(&from).unwrap(), "the records\n");
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "someone else\n");
    }

    #[test]
    fn link_and_unlink_reports_a_missing_file() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");

        assert!(matches!(
            link_and_unlink(&from, &to),
            Err(MoveError::Missing(_))
        ));
    }

    /// A temporary directory on another file system, or `None` where this
    /// system has none to offer. `/dev/shm` is one on Linux, in a Nix build
    /// as well as in the development shell.
    pub(crate) fn on_another_file_system(dir: &Path) -> Option<tempfile::TempDir> {
        use std::os::unix::fs::MetadataExt as _;

        let other = tempfile::tempdir_in("/dev/shm").ok()?;
        let same_device =
            std::fs::metadata(dir).unwrap().dev() == std::fs::metadata(other.path()).unwrap().dev();
        if same_device {
            return None;
        }
        Some(other)
    }

    #[test]
    fn move_file_copies_to_another_file_system() {
        let dir = tempfile::tempdir().unwrap();
        let Some(other) = on_another_file_system(dir.path()) else {
            // Nothing to move across, so there is nothing to test here.
            return;
        };
        let from = dir.path().join("old");
        let to = other.path().join("new");
        std::fs::write(&from, "the records\n").unwrap();
        // A mode the usual umask takes bits off, so that the copy has to set
        // it again to carry it.
        std::fs::set_permissions(&from, std::fs::Permissions::from_mode(0o666)).unwrap();

        move_file(&from, &to).unwrap();

        assert!(!std::fs::exists(&from).unwrap());
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the records\n");
        assert_eq!(mode_of(&to), 0o666);
    }

    #[test]
    fn copy_and_unlink_carries_the_contents_and_the_mode() {
        let dir = tempfile::tempdir().unwrap();
        for mode in [0o600, 0o644, 0o666] {
            let from = dir.path().join("old");
            let to = dir.path().join(format!("new{:o}", mode));
            std::fs::write(&from, "the records\n").unwrap();
            std::fs::set_permissions(&from, std::fs::Permissions::from_mode(mode)).unwrap();

            copy_and_unlink(&from, &to).unwrap();

            assert!(!std::fs::exists(&from).unwrap());
            assert_eq!(std::fs::read_to_string(&to).unwrap(), "the records\n");
            assert_eq!(mode_of(&to), mode);
        }
    }

    #[test]
    fn copy_and_unlink_refuses_a_name_that_is_taken() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the records\n").unwrap();
        std::fs::write(&to, "someone else\n").unwrap();

        assert!(matches!(copy_and_unlink(&from, &to), Err(MoveError::Taken)));
        assert_eq!(std::fs::read_to_string(&from).unwrap(), "the records\n");
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "someone else\n");
    }
}
