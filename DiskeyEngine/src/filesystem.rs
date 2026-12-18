use std::collections::HashSet;
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::ffi::OsStringExt;
use std::path::{Component, Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags, Stat};

use crate::{FileIdentity, IssueKind, Measurement, ScanIssue};

#[derive(Clone, Debug, serde::Serialize)]
pub struct ScanProgress {
    pub phase: &'static str,
    pub visited_entries: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_bytes: Option<u64>,
}

#[derive(Clone)]
pub struct ProgressObserver(pub Arc<dyn Fn(ScanProgress) + Send + Sync>);

impl std::fmt::Debug for ProgressObserver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ProgressObserver")
    }
}

#[derive(Clone, Debug, Default)]
pub struct Cancellation(Arc<AtomicBool>);

impl Cancellation {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Relaxed);
    }
    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}

#[derive(Clone, Debug)]
pub struct ScanLimits {
    pub max_entries: u64,
    pub max_depth: usize,
    pub max_issues: usize,
}

impl Default for ScanLimits {
    fn default() -> Self {
        Self {
            max_entries: 500_000,
            max_depth: 64,
            max_issues: 1_000,
        }
    }
}

pub(crate) struct ScanContext {
    pub limits: ScanLimits,
    pub cancellation: Cancellation,
    pub visited: u64,
    pub exhausted: bool,
    pub issues: Vec<ScanIssue>,
    pub issue_count: u64,
    pub progress: Option<ProgressObserver>,
    pub content_bytes: Option<u64>,
    phase: &'static str,
}

impl ScanContext {
    pub fn new(limits: ScanLimits, cancellation: Cancellation) -> Self {
        Self {
            limits,
            cancellation,
            visited: 0,
            exhausted: false,
            issues: vec![],
            issue_count: 0,
            progress: None,
            content_bytes: None,
            phase: "scanning",
        }
    }

    pub fn stopped(&self) -> bool {
        self.exhausted || self.cancellation.is_cancelled()
    }

    pub fn visit(&mut self, path: &Path, depth: usize) -> bool {
        if self.stopped() {
            return false;
        }
        if self.visited >= self.limits.max_entries || depth > self.limits.max_depth.min(128) {
            self.issue(
                path,
                IssueKind::LimitReached,
                "Scan budget reached; results are incomplete",
            );
            self.exhausted = true;
            return false;
        }
        self.visited += 1;
        if self.visited.is_multiple_of(1024) {
            self.notify();
        }
        true
    }

    pub fn phase(&mut self, phase: &'static str) {
        self.phase = phase;
        self.notify();
    }
    pub fn notify(&self) {
        if let Some(observer) = &self.progress {
            (observer.0)(ScanProgress {
                phase: self.phase,
                visited_entries: self.visited,
                content_bytes: self.content_bytes,
            });
        }
    }

    pub fn issue(&mut self, path: &Path, kind: IssueKind, detail: impl ToString) {
        self.issue_count += 1;
        if self.issues.len() < self.limits.max_issues {
            self.issues.push(ScanIssue {
                path: path.to_owned(),
                kind,
                detail: detail.to_string(),
            });
        }
    }

    pub fn io_issue(&mut self, path: &Path, error: io::Error) {
        self.issue(path, IssueKind::Unreadable, error);
    }
}

pub(crate) struct Root {
    pub path: PathBuf,
    pub fd: OwnedFd,
}

pub(crate) fn valid_relative(path: &Path) -> bool {
    !path.as_os_str().is_empty() && path.components().all(|c| matches!(c, Component::Normal(_)))
}

impl Root {
    pub fn resolve_bundle_alias(&self, source: &Path, boundary: &Path) -> io::Result<PathBuf> {
        if !valid_relative(source) || !valid_relative(boundary) || !source.starts_with(boundary) {
            return Err(io::Error::other("Invalid bundle alias scope"));
        }
        let mut path = source.to_owned();
        for _ in 0..32 {
            let components = path
                .components()
                .map(|c| c.as_os_str().to_owned())
                .collect::<Vec<_>>();
            let mut prefix = PathBuf::new();
            let mut replaced = false;
            for (index, component) in components.iter().enumerate() {
                prefix.push(component);
                if self.entry_type(&prefix)? != FileType::Symlink {
                    continue;
                }
                if !prefix.starts_with(boundary) {
                    return Err(io::Error::other("Alias escapes bundle boundary"));
                }
                let parent = prefix
                    .parent()
                    .ok_or_else(|| io::Error::other("Missing alias parent"))?;
                let fd = self.open_dir(parent)?;
                let target = fs::readlinkat(&fd, component, Vec::new())?;
                let target = PathBuf::from(std::ffi::OsString::from_vec(target.into_bytes()));
                if !valid_relative(&target) {
                    return Err(io::Error::other("Bundle alias must stay within its bundle"));
                }
                let mut resolved = parent.join(target);
                for rest in &components[index + 1..] {
                    resolved.push(rest);
                }
                if !resolved.starts_with(boundary) {
                    return Err(io::Error::other("Alias escapes bundle boundary"));
                }
                path = resolved;
                replaced = true;
                break;
            }
            if !replaced {
                return Ok(path);
            }
        }
        Err(io::Error::other("Bundle alias cycle or nesting limit"))
    }

    pub fn open(path: &Path) -> io::Result<Self> {
        let path = path.canonicalize()?;
        let mut fd = fs::open("/", dir_flags(), Mode::empty())?;
        for component in path.components() {
            if let Component::Normal(name) = component {
                fd = fs::openat(&fd, name, dir_flags(), Mode::empty())?;
            }
        }
        Ok(Self { path, fd })
    }

    pub fn open_dir(&self, relative: &Path) -> io::Result<OwnedFd> {
        if !valid_relative(relative) {
            return Err(io::Error::other(
                "Expected a nonempty relative path without traversal",
            ));
        }
        let mut fd = fs::openat(&self.fd, ".", dir_flags(), Mode::empty())?;
        let device = fs::fstat(&self.fd)?.st_dev;
        for component in relative.components() {
            if let Component::Normal(name) = component {
                fd = fs::openat(&fd, name, dir_flags(), Mode::empty())?;
                if fs::fstat(&fd)?.st_dev != device {
                    return Err(io::Error::other("Path crosses a volume boundary"));
                }
            }
        }
        Ok(fd)
    }

    pub fn open_regular(&self, relative: &Path) -> io::Result<File> {
        if !valid_relative(relative) {
            return Err(io::Error::other("Invalid relative file path"));
        }
        let parent = relative.parent().filter(|p| !p.as_os_str().is_empty());
        let directory = match parent {
            Some(path) => self.open_dir(path)?,
            None => fs::openat(&self.fd, ".", dir_flags(), Mode::empty())?,
        };
        let name = relative
            .file_name()
            .ok_or_else(|| io::Error::other("Missing file name"))?;
        let expected = fs::statat(&directory, name, AtFlags::SYMLINK_NOFOLLOW)?;
        #[cfg(target_os = "macos")]
        if expected.st_flags & 0x40000000 != 0 {
            return Err(io::Error::other(
                "Dataless file excluded to avoid downloading cloud content",
            ));
        }
        let fd = fs::openat(
            &directory,
            name,
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
            Mode::empty(),
        )?;
        let before = fs::fstat(&fd)?;
        if FileType::from_raw_mode(before.st_mode) != FileType::RegularFile
            || before.st_dev != fs::fstat(&self.fd)?.st_dev
            || identity(&before) != identity(&expected)
        {
            return Err(io::Error::other(
                "File is not regular or crosses a volume boundary",
            ));
        }
        #[cfg(target_os = "macos")]
        if before.st_flags & 0x40000000 != 0 {
            return Err(io::Error::other(
                "Dataless file excluded to avoid downloading cloud content",
            ));
        }
        Ok(File::from(fd))
    }

    pub fn read_file(&self, relative: &Path, max_bytes: u64) -> io::Result<Vec<u8>> {
        let mut file = self.open_regular(relative)?;
        let before = fs::fstat(&file)?;
        if before.st_size < 0 || before.st_size as u64 > max_bytes {
            return Err(io::Error::other("Metadata file exceeds the size limit"));
        }
        let mut bytes = Vec::new();
        Read::by_ref(&mut file)
            .take(max_bytes + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > max_bytes || identity(&before) != identity(&fs::fstat(&file)?) {
            return Err(io::Error::other("Metadata changed during reading"));
        }
        Ok(bytes)
    }

    pub fn entry_type(&self, relative: &Path) -> io::Result<FileType> {
        if !valid_relative(relative) {
            return Err(io::Error::other("Invalid relative path"));
        }
        let parent = relative.parent().filter(|p| !p.as_os_str().is_empty());
        let directory = match parent {
            Some(path) => self.open_dir(path)?,
            None => fs::openat(&self.fd, ".", dir_flags(), Mode::empty())?,
        };
        let stat = fs::statat(
            &directory,
            relative
                .file_name()
                .ok_or_else(|| io::Error::other("Missing name"))?,
            AtFlags::SYMLINK_NOFOLLOW,
        )?;
        Ok(FileType::from_raw_mode(stat.st_mode))
    }

    pub fn children(&self, relative: &Path, context: &mut ScanContext) -> io::Result<Vec<PathBuf>> {
        let fd = if relative.as_os_str().is_empty() {
            fs::openat(&self.fd, ".", dir_flags(), Mode::empty())?
        } else {
            self.open_dir(relative)?
        };
        let mut names = Vec::new();
        let mut directory = Dir::new(fd)?;
        let before = identity(&directory.stat()?);
        while let Some(entry) = directory.read() {
            let entry = entry?;
            let name = std::ffi::OsStr::from_bytes(entry.file_name().to_bytes());
            if name == "." || name == ".." {
                continue;
            }
            let path = relative.join(name);
            if !context.visit(&self.path.join(&path), relative.components().count()) {
                break;
            }
            names.push(path);
        }
        if before != identity(&directory.stat()?) {
            context.issue(
                &self.path.join(relative),
                IssueKind::ChangedDuringScan,
                "Directory changed during listing",
            );
        }
        names.sort();
        Ok(names)
    }

    pub fn measure(
        &self,
        relative: &Path,
        context: &mut ScanContext,
    ) -> io::Result<(Measurement, FileIdentity)> {
        let fd = self.open_dir(relative)?;
        self.measure_opened(fd, relative, context)
    }

    /// Like `measure`, but also accepts a single regular file.
    #[allow(clippy::unnecessary_cast)]
    pub fn measure_entry(
        &self,
        relative: &Path,
        context: &mut ScanContext,
    ) -> io::Result<(Measurement, FileIdentity)> {
        if self.entry_type(relative)? != FileType::RegularFile {
            return self.measure(relative, context);
        }
        let stat = fs::fstat(&self.open_regular(relative)?)?;
        let measurement = Measurement {
            logical_bytes: stat.st_size.max(0) as u64,
            allocated_bytes: (stat.st_blocks.max(0) as u64).saturating_mul(512),
            unique_files: 1,
            newest_modified_unix_seconds: Some(stat.st_mtime as i64),
            complete: true,
            ..Measurement::default()
        };
        Ok((measurement, identity(&stat)))
    }

    pub fn measure_scope(&self, context: &mut ScanContext) -> io::Result<Measurement> {
        let fd = fs::openat(&self.fd, ".", dir_flags(), Mode::empty())?;
        self.measure_opened(fd, Path::new(""), context)
            .map(|(measurement, _)| measurement)
    }

    #[allow(clippy::unnecessary_cast)]
    fn measure_opened(
        &self,
        fd: OwnedFd,
        relative: &Path,
        context: &mut ScanContext,
    ) -> io::Result<(Measurement, FileIdentity)> {
        let before = fs::fstat(&fd)?;
        let issues_before = context.issue_count;
        let mut measurement = Measurement::default();
        let mut seen = HashSet::new();
        measure_dir(
            fd,
            &self.path.join(relative),
            before.st_dev as u64,
            0,
            context,
            &mut measurement,
            &mut seen,
        )?;
        measurement.complete = context.issue_count == issues_before && !context.stopped();
        Ok((measurement, identity(&before)))
    }
}

fn dir_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW
}

#[allow(clippy::unnecessary_cast)]
pub(crate) fn identity(stat: &Stat) -> FileIdentity {
    FileIdentity {
        device: stat.st_dev as u64,
        inode: stat.st_ino as u64,
        modified_seconds: stat.st_mtime as i64,
        modified_nanoseconds: stat.st_mtime_nsec as i64,
        changed_seconds: stat.st_ctime as i64,
        changed_nanoseconds: stat.st_ctime_nsec as i64,
    }
}

#[allow(clippy::too_many_arguments, clippy::unnecessary_cast)]
fn measure_dir(
    fd: OwnedFd,
    path: &Path,
    device: u64,
    depth: usize,
    context: &mut ScanContext,
    measurement: &mut Measurement,
    seen: &mut HashSet<(u64, u64)>,
) -> io::Result<()> {
    if !context.visit(path, depth) {
        return Ok(());
    }
    let before = fs::fstat(&fd)?;
    update_time(measurement, before.st_mtime as i64);
    let mut directory = Dir::new(fd)?;
    while let Some(entry) = directory.read() {
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) => {
                context.io_issue(path, error.into());
                break;
            }
        };
        let name = entry.file_name();
        if name.to_bytes() == b"." || name.to_bytes() == b".." {
            continue;
        }
        let child = path.join(std::ffi::OsStr::from_bytes(name.to_bytes()));
        if !context.visit(&child, depth + 1) {
            break;
        }
        let stat = match fs::statat(directory.fd()?, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(error) => {
                context.io_issue(&child, error.into());
                continue;
            }
        };
        if stat.st_dev as u64 != device {
            context.issue(&child, IssueKind::OtherVolume, "Excluded another volume");
            continue;
        }
        update_time(measurement, stat.st_mtime as i64);
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => {
                match fs::openat(directory.fd()?, name, dir_flags(), Mode::empty()) {
                    Ok(child_fd) => {
                        if identity(&stat) != identity(&fs::fstat(&child_fd)?) {
                            context.issue(
                                &child,
                                IssueKind::ChangedDuringScan,
                                "Directory changed before opening",
                            );
                        } else if let Err(error) = measure_dir(
                            child_fd,
                            &child,
                            device,
                            depth + 1,
                            context,
                            measurement,
                            seen,
                        ) {
                            context.io_issue(&child, error);
                        }
                    }
                    Err(error) => context.io_issue(&child, error.into()),
                }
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
            FileType::Symlink => context.issue(
                &child,
                IssueKind::SymbolicLink,
                "Symbolic link excluded; target was not followed",
            ),
            _ => context.issue(&child, IssueKind::UnsupportedFile, "Special file excluded"),
        }
    }
    if identity(&before) != identity(&directory.stat()?) {
        context.issue(
            path,
            IssueKind::ChangedDuringScan,
            "Directory changed during enumeration",
        );
    }
    Ok(())
}

fn update_time(measurement: &mut Measurement, seconds: i64) {
    measurement.newest_modified_unix_seconds = Some(
        measurement
            .newest_modified_unix_seconds
            .map_or(seconds, |value| value.max(seconds)),
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn replaced_ancestor_cannot_redirect_an_anchored_scan() {
        let fixture = tempfile::tempdir().unwrap();
        let home = fixture.path().join("home");
        let outside = fixture.path().join("outside");
        std::fs::create_dir_all(home.join("cache")).unwrap();
        std::fs::create_dir_all(outside.join("cache")).unwrap();
        std::fs::write(home.join("cache/blob"), b"original").unwrap();
        std::fs::write(outside.join("cache/private"), [0; 1024]).unwrap();
        let root = Root::open(&home).unwrap();
        std::fs::rename(&home, fixture.path().join("moved-home")).unwrap();
        symlink(&outside, &home).unwrap();
        let mut context = ScanContext::new(ScanLimits::default(), Cancellation::default());
        let (measurement, _) = root.measure(Path::new("cache"), &mut context).unwrap();
        assert_eq!(measurement.logical_bytes, 8);
        assert!(outside.join("cache/private").exists());
    }

    #[test]
    fn replacing_a_child_directory_with_a_link_is_rejected() {
        let fixture = tempfile::tempdir().unwrap();
        std::fs::create_dir(fixture.path().join("cache")).unwrap();
        let root = Root::open(fixture.path()).unwrap();
        std::fs::rename(
            fixture.path().join("cache"),
            fixture.path().join("original"),
        )
        .unwrap();
        symlink("original", fixture.path().join("cache")).unwrap();
        let mut context = ScanContext::new(ScanLimits::default(), Cancellation::default());
        assert!(root.measure(Path::new("cache"), &mut context).is_err());
    }
}
