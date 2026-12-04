use std::collections::HashSet;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use sha2::{Digest, Sha256};

use crate::filesystem::{Root, ScanContext, identity};
use crate::{Cancellation, FileIdentity, Measurement, ScanLimits};

pub(crate) struct TreeSnapshot {
    pub identity: FileIdentity,
    pub digest: Vec<u8>,
    pub measurement: Measurement,
}

pub(crate) fn capture(
    root: &Root,
    relative: &Path,
    limits: &ScanLimits,
    cancellation: &Cancellation,
) -> io::Result<TreeSnapshot> {
    let fd = root.open_dir(relative)?;
    let stamp = identity(&fs::fstat(&fd)?);
    let mut context = ScanContext::new(limits.clone(), cancellation.clone());
    let mut hash = Sha256::new();
    let mut measurement = Measurement::default();
    let mut seen = HashSet::new();
    walk(
        fd,
        Path::new(""),
        stamp.device,
        &mut hash,
        &mut context,
        &mut measurement,
        &mut seen,
    )?;
    if identity(&fs::fstat(root.open_dir(relative)?)?) != stamp {
        return Err(io::Error::other("Snapshot root changed"));
    }
    measurement.complete = true;
    Ok(TreeSnapshot {
        identity: stamp,
        digest: hash.finalize().to_vec(),
        measurement,
    })
}

#[allow(clippy::unnecessary_cast)]
fn walk(
    fd: OwnedFd,
    path: &Path,
    device: u64,
    hash: &mut Sha256,
    context: &mut ScanContext,
    measurement: &mut Measurement,
    seen: &mut HashSet<(u64, u64)>,
) -> io::Result<()> {
    if !context.visit(path, path.components().count()) {
        return Err(io::Error::other("Snapshot interrupted or exceeded limits"));
    }
    let before = fs::fstat(&fd)?;
    measurement.newest_modified_unix_seconds = Some(
        measurement
            .newest_modified_unix_seconds
            .unwrap_or(i64::MIN)
            .max(before.st_mtime as i64),
    );
    if before.st_dev as u64 != device {
        return Err(io::Error::other("Snapshot crossed a volume"));
    }
    let mut directory = Dir::new(fd)?;
    let mut names = Vec::new();
    while let Some(entry) = directory.read() {
        let entry = entry?;
        let name = std::ffi::OsStr::from_bytes(entry.file_name().to_bytes());
        if name == "." || name == ".." {
            continue;
        }
        if !context.visit(&path.join(name), path.components().count() + 1) {
            return Err(io::Error::other("Snapshot interrupted or exceeded limits"));
        }
        names.push(name.to_owned());
    }
    names.sort();
    for name in names {
        let child = path.join(&name);
        let stat = fs::statat(directory.fd()?, &name, AtFlags::SYMLINK_NOFOLLOW)?;
        measurement.newest_modified_unix_seconds = Some(
            measurement
                .newest_modified_unix_seconds
                .unwrap_or(i64::MIN)
                .max(stat.st_mtime as i64),
        );
        if stat.st_dev as u64 != device {
            return Err(io::Error::other("Snapshot crossed a volume"));
        }
        hash.update((child.as_os_str().as_bytes().len() as u64).to_le_bytes());
        hash.update(child.as_os_str().as_bytes());
        hash.update(serde_json::to_vec(&identity(&stat))?);
        hash.update(stat.st_mode.to_le_bytes());
        hash.update(stat.st_size.to_le_bytes());
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => {
                let opened = fs::openat(
                    directory.fd()?,
                    &name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )?;
                if identity(&stat) != identity(&fs::fstat(&opened)?) {
                    return Err(io::Error::other("Directory replaced during snapshot"));
                }
                walk(opened, &child, device, hash, context, measurement, seen)?;
            }
            FileType::RegularFile => {
                if seen.insert((stat.st_dev as u64, stat.st_ino as u64)) {
                    measurement.unique_files += 1;
                    measurement.logical_bytes = measurement
                        .logical_bytes
                        .saturating_add(stat.st_size.max(0) as u64);
                    measurement.allocated_bytes = measurement
                        .allocated_bytes
                        .saturating_add((stat.st_blocks.max(0) as u64).saturating_mul(512));
                } else {
                    measurement.hard_link_aliases += 1;
                }
            }
            _ => return Err(io::Error::other("Snapshot contains a link or special file")),
        }
    }
    if identity(&before) != identity(&directory.stat()?) {
        return Err(io::Error::other("Directory changed during snapshot"));
    }
    // Rename changes the root's ctime; descendant stamps still detect in-place writes.
    if path.as_os_str().is_empty() {
        hash.update(before.st_mtime.to_le_bytes());
        hash.update(before.st_mtime_nsec.to_le_bytes());
    }
    Ok(())
}
