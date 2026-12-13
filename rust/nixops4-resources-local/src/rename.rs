//! Carefully moving a file to a path if it is free.
//!
//! A move happens as a rename where it can, then as a hard link, and as a copy
//! across file systems, in the order of how much of the file each one keeps.
//! A rename and a hard link keep the inode, and with it the extended
//! attributes, the ownership and the timestamps, while a copy carries the
//! contents and the mode alone. Further improvements are possible.

use std::fs::OpenOptions;
use std::io;
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::Path;

use rustix::fs::{renameat_with, RenameFlags, CWD};
use rustix::io::Errno;

/// Why a move did not happen.
#[derive(Debug)]
pub(crate) enum MoveError {
    /// Something else occupies the new path.
    Taken,
    /// The old path, or the directory of the new path, is missing.
    Missing(io::Error),
    /// The rename failed.
    Rename(io::Error),
    /// The hard link that stands in for a rename failed.
    Link(io::Error),
    /// The old file could not be opened, or its mode not read.
    Read(io::Error),
    /// The copy could not be created at the new path.
    Create(io::Error),
    /// The contents could not be copied.
    Copy(io::Error),
    /// The copy's mode could not be set.
    Mode(io::Error),
    /// The copy could not be synced to disk.
    Sync(io::Error),
    /// The new path is a hard link to the old file, which stayed behind.
    RemoveAfterLink(io::Error),
    /// The new path is a copy of the old file, which stayed behind.
    RemoveAfterCopy(io::Error),
}

/// Move a file, and refuse when the new path is already taken. It works
/// across file systems.
pub(crate) fn move_file(from: &Path, to: &Path) -> Result<(), MoveError> {
    match renameat_with(CWD, from, CWD, to, RenameFlags::NOREPLACE) {
        Ok(()) => Ok(()),
        Err(Errno::XDEV) => copy_and_unlink(from, to),
        // `EINVAL` comes from a file system that does not support
        // `RenameFlags::NOREPLACE`, such as NFS, and `ENOSYS` or `ENOTSUP`
        // from a kernel or platform without the call.
        Err(Errno::INVAL | Errno::NOSYS | Errno::NOTSUP) => link_and_unlink(from, to),
        Err(e) => Err(missing_or(io::Error::from(e), MoveError::Rename)),
    }
}

/// `Taken` if the path exists, and `rest` for every other error.
fn taken_or(e: io::Error, rest: impl FnOnce(io::Error) -> MoveError) -> MoveError {
    match e.kind() {
        io::ErrorKind::AlreadyExists => MoveError::Taken,
        _ => rest(e),
    }
}

/// `Missing` if either path is absent, `Taken` if the new path exists,
/// and `rest` for every other error.
fn missing_or(e: io::Error, rest: impl FnOnce(io::Error) -> MoveError) -> MoveError {
    match e.kind() {
        io::ErrorKind::NotFound => MoveError::Missing(e),
        _ => taken_or(e, rest),
    }
}

/// Give the file a second name at the new path, then unlink the old one.
/// The link fails if the new path exists, which gives the same refusal as
/// the rename. The file has both names until the unlink.
fn link_and_unlink(from: &Path, to: &Path) -> Result<(), MoveError> {
    match std::fs::hard_link(from, to) {
        Ok(()) => std::fs::remove_file(from).map_err(MoveError::RemoveAfterLink),
        Err(e) if e.kind() == io::ErrorKind::CrossesDevices => copy_and_unlink(from, to),
        Err(e) => Err(missing_or(e, MoveError::Link)),
    }
}

fn copy_and_unlink(from: &Path, to: &Path) -> Result<(), MoveError> {
    // `Read` rather than `Missing`: the open takes only the old path, so a
    // `NotFound` here can only be about the old path.
    let mut source = std::fs::File::open(from).map_err(MoveError::Read)?;
    let mode = source.metadata().map_err(MoveError::Read)?.permissions();
    // The umask can clear bits from the mode at creation, so the mode is
    // set again in `write_copy`. `mode()` here keeps it secure until then.
    let mut target = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode.mode())
        .open(to)
        .map_err(|e| taken_or(e, MoveError::Create))?;

    let written = write_copy(&mut source, &mut target, mode);
    drop(target);
    match written {
        Ok(()) => std::fs::remove_file(from).map_err(MoveError::RemoveAfterCopy),
        Err(e) => {
            // Remove the partial copy, so that a later attempt is not
            // blocked by the junk that this attempt would have left at the new path.
            let _ = std::fs::remove_file(to);
            Err(e)
        }
    }
}

/// Fill the contents, set the mode, and sync to storage.
fn write_copy(
    source: &mut std::fs::File,
    target: &mut std::fs::File,
    mode: std::fs::Permissions,
) -> Result<(), MoveError> {
    io::copy(source, target).map_err(MoveError::Copy)?;
    target.set_permissions(mode).map_err(MoveError::Mode)?;
    target.sync_all().map_err(MoveError::Sync)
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
        std::fs::write(&from, "the state\n").unwrap();

        link_and_unlink(&from, &to).unwrap();

        assert!(!std::fs::exists(&from).unwrap());
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the state\n");
    }

    #[test]
    fn link_and_unlink_refuses_a_name_that_is_taken() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the state\n").unwrap();
        std::fs::write(&to, "in the way\n").unwrap();

        assert!(matches!(link_and_unlink(&from, &to), Err(MoveError::Taken)));
        assert_eq!(std::fs::read_to_string(&from).unwrap(), "the state\n");
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "in the way\n");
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

    #[test]
    fn link_and_unlink_reports_the_old_file_it_could_not_remove() {
        let dir = tempfile::tempdir().unwrap();
        let old_dir = dir.path().join("old");
        std::fs::create_dir(&old_dir).unwrap();
        let from = old_dir.join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the state\n").unwrap();
        assert_not_root();
        // Make the directory refuse the unlink of the file in it.
        std::fs::set_permissions(&old_dir, std::fs::Permissions::from_mode(0o500)).unwrap();

        let e = link_and_unlink(&from, &to).expect_err("expected an error");

        assert!(matches!(e, MoveError::RemoveAfterLink(_)), "{:?}", e);
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the state\n");
        std::fs::set_permissions(&old_dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn copy_and_unlink_reports_the_old_file_it_could_not_remove() {
        let dir = tempfile::tempdir().unwrap();
        let old_dir = dir.path().join("old");
        std::fs::create_dir(&old_dir).unwrap();
        let from = old_dir.join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the state\n").unwrap();
        assert_not_root();
        // Make the directory refuse the unlink of the file in it.
        std::fs::set_permissions(&old_dir, std::fs::Permissions::from_mode(0o500)).unwrap();

        let e = copy_and_unlink(&from, &to).expect_err("expected an error");

        assert!(matches!(e, MoveError::RemoveAfterCopy(_)), "{:?}", e);
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the state\n");
        std::fs::set_permissions(&old_dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }

    /// A directory mode does not stop a process with uid 0, so the two tests
    /// of a refused unlink need a user that the mode binds.
    fn assert_not_root() {
        assert_ne!(
            rustix::process::getuid().as_raw(),
            0,
            "this test must not run as root"
        );
    }

    /// A temporary directory on another file system than `dir`. `/dev/shm`
    /// is one on Linux, in a Nix build as well as in the development shell.
    pub(crate) fn on_another_file_system(dir: &Path) -> tempfile::TempDir {
        use std::os::unix::fs::MetadataExt as _;

        let other = tempfile::tempdir_in("/dev/shm").unwrap();
        assert_ne!(
            std::fs::metadata(dir).unwrap().dev(),
            std::fs::metadata(other.path()).unwrap().dev(),
            "/dev/shm is another file system"
        );
        other
    }

    #[test]
    #[cfg_attr(
        not(target_os = "linux"),
        ignore = "no second file system known on this platform"
    )]
    fn move_file_copies_to_another_file_system() {
        let dir = tempfile::tempdir().unwrap();
        let other = on_another_file_system(dir.path());
        let from = dir.path().join("old");
        let to = other.path().join("new");
        std::fs::write(&from, "the state\n").unwrap();
        // A mode with bits that the usual umask clears, so the copy keeps
        // the mode only by setting it again.
        std::fs::set_permissions(&from, std::fs::Permissions::from_mode(0o666)).unwrap();

        move_file(&from, &to).unwrap();

        assert!(!std::fs::exists(&from).unwrap());
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "the state\n");
        assert_eq!(mode_of(&to), 0o666);
    }

    #[test]
    fn copy_and_unlink_carries_the_contents_and_the_mode() {
        let dir = tempfile::tempdir().unwrap();
        for mode in [0o600, 0o644, 0o666] {
            let from = dir.path().join("old");
            let to = dir.path().join(format!("new{:o}", mode));
            std::fs::write(&from, "the state\n").unwrap();
            std::fs::set_permissions(&from, std::fs::Permissions::from_mode(mode)).unwrap();

            copy_and_unlink(&from, &to).unwrap();

            assert!(!std::fs::exists(&from).unwrap());
            assert_eq!(std::fs::read_to_string(&to).unwrap(), "the state\n");
            assert_eq!(mode_of(&to), mode);
        }
    }

    #[test]
    fn copy_and_unlink_refuses_a_name_that_is_taken() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("old");
        let to = dir.path().join("new");
        std::fs::write(&from, "the state\n").unwrap();
        std::fs::write(&to, "in the way\n").unwrap();

        assert!(matches!(copy_and_unlink(&from, &to), Err(MoveError::Taken)));
        assert_eq!(std::fs::read_to_string(&from).unwrap(), "the state\n");
        assert_eq!(std::fs::read_to_string(&to).unwrap(), "in the way\n");
    }
}
