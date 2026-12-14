use std::collections::{BTreeMap, HashSet};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use rustix::fs::{self, FileType};
use serde::Serialize;
use sha2::{Digest, Sha256};

use crate::filesystem::{Root, ScanContext, identity, valid_relative};
use crate::*;

#[derive(Clone, Debug)]
pub struct ExplorerOptions {
    pub root: PathBuf,
    pub exclusions: Vec<PathBuf>,
    pub limits: ScanLimits,
    pub minimum_large_file_bytes: u64,
    pub max_content_bytes: u64,
    pub detect_duplicates: bool,
    /// Files smaller than this are never compared. Keeps whole-disk scans bounded.
    pub minimum_duplicate_bytes: u64,
    /// Skip dot-folders and dot-files, where copies usually belong to tools and apps.
    pub skip_hidden: bool,
    /// Report at most this many files across duplicate groups, largest groups first.
    pub max_duplicate_files: usize,
    /// Look only for project build folders: files are not recorded and hidden folders are not entered.
    pub artifacts_only: bool,
    pub progress: Option<ProgressObserver>,
}

impl ExplorerOptions {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root,
            exclusions: vec![],
            limits: ScanLimits::default(),
            minimum_large_file_bytes: 100 * 1024 * 1024,
            max_content_bytes: 512 * 1024 * 1024,
            detect_duplicates: false,
            minimum_duplicate_bytes: 1,
            skip_hidden: false,
            max_duplicate_files: usize::MAX,
            artifacts_only: false,
            progress: None,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct ObservedFile {
    pub path: PathBuf,
    pub logical_bytes: u64,
    pub allocated_bytes: u64,
    pub identity: FileIdentity,
}

#[derive(Debug, Serialize)]
pub struct DuplicateGroup {
    pub files: Vec<ObservedFile>,
    pub bytes_per_file: u64,
}

#[derive(Debug, Serialize)]
pub struct ProjectArtifact {
    pub path: PathBuf,
    pub project: PathBuf,
    pub kind: String,
    pub measurement: Measurement,
    pub identity: FileIdentity,
    pub review_required: bool,
    pub activity: Activity,
    pub explanation: String,
}

#[derive(Debug, Serialize)]
pub struct ExplorationReport {
    pub schema_version: u32,
    pub read_only: bool,
    pub root: PathBuf,
    pub large_files: Vec<ObservedFile>,
    pub duplicates: Vec<DuplicateGroup>,
    pub omitted_duplicate_groups: u64,
    pub project_artifacts: Vec<ProjectArtifact>,
    pub issues: Vec<ScanIssue>,
    pub omitted_issue_count: u64,
    pub visited_entries: u64,
    pub content_bytes_read: u64,
    pub hard_link_aliases: u64,
    pub cancelled: bool,
    pub incomplete: bool,
}

impl DiskeyEngine {
    pub fn explore(
        &self,
        options: &ExplorerOptions,
        cancellation: Cancellation,
    ) -> io::Result<ExplorationReport> {
        if options.exclusions.iter().any(|p| !valid_relative(p)) {
            return Err(io::Error::other("Exclusions must be scope-relative paths"));
        }
        let root = Root::open(&options.root)?;
        if cloud_path(&root.path) {
            return Err(io::Error::other(
                "Cloud-managed roots are excluded from content inspection",
            ));
        }
        let mut explorer = Explorer {
            root,
            options,
            context: {
                let mut context = ScanContext::new(options.limits.clone(), cancellation);
                context.progress = options.progress.clone();
                context
            },
            files: vec![],
            artifacts: vec![],
            seen: HashSet::new(),
            aliases: 0,
            read: 0,
            content_limited: false,
        };
        explorer.walk(Path::new(""), 0)?;
        let mut duplicates = if options.detect_duplicates && !explorer.context.stopped() {
            explorer.duplicates()?
        } else {
            vec![]
        };
        let mut reported = 0usize;
        let kept = duplicates
            .iter()
            .take_while(|group| {
                reported = reported.saturating_add(group.files.len());
                reported <= options.max_duplicate_files
            })
            .count();
        let omitted_duplicate_groups = (duplicates.len() - kept) as u64;
        duplicates.truncate(kept);
        let mut large_files = explorer
            .files
            .into_iter()
            .filter(|file| file.logical_bytes >= options.minimum_large_file_bytes)
            .collect::<Vec<_>>();
        large_files.sort_by(|a, b| {
            b.logical_bytes
                .cmp(&a.logical_bytes)
                .then_with(|| a.path.cmp(&b.path))
        });
        Ok(ExplorationReport {
            schema_version: 1,
            read_only: true,
            root: explorer.root.path,
            large_files,
            duplicates,
            omitted_duplicate_groups,
            project_artifacts: explorer.artifacts,
            incomplete: explorer.context.stopped()
                || explorer.context.issue_count > 0
                || explorer.content_limited,
            omitted_issue_count: explorer
                .context
                .issue_count
                .saturating_sub(explorer.context.issues.len() as u64),
            issues: explorer.context.issues,
            visited_entries: explorer.context.visited,
            content_bytes_read: explorer.read,
            hard_link_aliases: explorer.aliases,
            cancelled: explorer.context.cancellation.is_cancelled(),
        })
    }
}

struct Explorer<'a> {
    root: Root,
    options: &'a ExplorerOptions,
    context: ScanContext,
    files: Vec<ObservedFile>,
    artifacts: Vec<ProjectArtifact>,
    seen: HashSet<(u64, u64)>,
    aliases: u64,
    read: u64,
    content_limited: bool,
}

impl Explorer<'_> {
    #[allow(clippy::unnecessary_cast)]
    fn walk(&mut self, relative: &Path, depth: usize) -> io::Result<()> {
        if !self.context.visit(&self.root.path.join(relative), depth) {
            return Ok(());
        }
        for child in self.root.children(relative, &mut self.context)? {
            if self.context.stopped() {
                break;
            }
            if self
                .options
                .exclusions
                .iter()
                .any(|exclude| child.starts_with(exclude))
                || cloud_path(&child)
                || (self.options.skip_hidden
                    && child
                        .file_name()
                        .is_some_and(|name| name.as_encoded_bytes().starts_with(b".")))
            {
                continue;
            }
            let path = self.root.path.join(&child);
            let result = (|| -> io::Result<()> {
                match self.root.entry_type(&child)? {
                    FileType::Directory => {
                        if opaque_directory(&child) {
                            return Ok(());
                        }
                        if let Some(kind) = self.artifact(&child).filter(|_| {
                            !self
                                .options
                                .exclusions
                                .iter()
                                .any(|excluded| excluded.starts_with(&child))
                        }) {
                            let (measurement, stamp) =
                                self.root.measure(&child, &mut self.context)?;
                            let locked = [".git/index.lock", ".git/shallow.lock", ".git/HEAD.lock"]
                                .iter()
                                .any(|name| self.root.entry_type(&relative.join(name)).is_ok());
                            self.artifacts.push(ProjectArtifact { path: path.clone(), project: self.root.path.join(relative), kind: kind.into(), measurement, identity: stamp, review_required: true, activity: if locked { Activity::Running } else { Activity::Unknown }, explanation: "Generated-directory name matched a project manifest. This is not deletion authority: it may contain local edits, offline dependencies, or work from a running build. Process working directories and project activity require review.".into() });
                        } else if !(self.options.artifacts_only && hidden(&child)) {
                            self.walk(&child, depth + 1)?;
                        }
                    }
                    FileType::RegularFile if self.options.artifacts_only => {}
                    FileType::RegularFile => {
                        let opened = self.root.open_regular(&child)?;
                        let stat = fs::fstat(&opened)?;
                        let stamp = identity(&stat);
                        // Only multiply-linked files can alias; skipping the rest bounds memory.
                        if stat.st_nlink > 1 && !self.seen.insert((stamp.device, stamp.inode)) {
                            self.aliases += 1;
                            return Ok(());
                        }
                        let size = stat.st_size.max(0) as u64;
                        if size < self.retain_threshold() {
                            return Ok(());
                        }
                        if dataless(&stat) {
                            // Reading an evicted file would download it from iCloud.
                            self.context.issue(
                                &path,
                                IssueKind::UnsupportedFile,
                                "Stored in iCloud only; not downloaded or compared",
                            );
                            return Ok(());
                        }
                        self.files.push(ObservedFile {
                            path: path.clone(),
                            logical_bytes: size,
                            allocated_bytes: (stat.st_blocks.max(0) as u64).saturating_mul(512),
                            identity: stamp,
                        });
                    }
                    FileType::Symlink => {
                        self.context
                            .issue(&path, IssueKind::SymbolicLink, "Link excluded")
                    }
                    _ => self.context.issue(
                        &path,
                        IssueKind::UnsupportedFile,
                        "Special file excluded",
                    ),
                }
                Ok(())
            })();
            if let Err(error) = result {
                self.context.io_issue(&path, error);
            }
        }
        Ok(())
    }

    fn artifact(&self, path: &Path) -> Option<&'static str> {
        let parent = path.parent()?;
        let is_file = |path: &Path| self.root.entry_type(path).ok() == Some(FileType::RegularFile);
        let (manifests, kind): (&[&str], _) = match path.file_name()?.to_str()? {
            "node_modules" => (&["package.json"], "node_dependencies"),
            "target" => (&["Cargo.toml"], "rust_build"),
            ".venv" => (&["pyproject.toml"], "python_environment"),
            ".build" => (&["Package.swift"], "swift_build"),
            ".next" => (&["package.json"], "next_build"),
            "Pods" => (&["Podfile"], "cocoapods"),
            "venv" if is_file(&path.join("pyvenv.cfg")) => (
                &["pyproject.toml", "requirements.txt", "setup.py"],
                "python_environment",
            ),
            _ => return None,
        };
        manifests
            .iter()
            .any(|manifest| is_file(&parent.join(manifest)))
            .then_some(kind)
    }

    /// Smallest file worth remembering after enumeration.
    fn retain_threshold(&self) -> u64 {
        if self.options.detect_duplicates {
            self.options
                .minimum_duplicate_bytes
                .max(1)
                .min(self.options.minimum_large_file_bytes)
        } else {
            self.options.minimum_large_file_bytes
        }
    }

    fn duplicates(&mut self) -> io::Result<Vec<DuplicateGroup>> {
        self.context.content_bytes = Some(0);
        self.context.phase("comparing");
        let minimum = self.options.minimum_duplicate_bytes.max(1);
        let mut by_size: BTreeMap<u64, Vec<ObservedFile>> = BTreeMap::new();
        for file in &self.files {
            if file.logical_bytes >= minimum {
                by_size
                    .entry(file.logical_bytes)
                    .or_default()
                    .push(file.clone());
            }
        }
        let mut result = Vec::new();
        // Largest first: a budget stop or cancellation keeps the groups that matter most.
        for (size, files) in by_size
            .into_iter()
            .rev()
            .filter(|(_, files)| files.len() > 1)
        {
            if self.context.stopped() || self.content_limited {
                break;
            }
            let mut samples: BTreeMap<Vec<u8>, Vec<ObservedFile>> = BTreeMap::new();
            for file in files {
                match self.sample(&file, size) {
                    Ok(hash) => samples.entry(hash).or_default().push(file),
                    Err(error) => self.context.io_issue(&file.path, error),
                }
                if self.context.stopped() || self.content_limited {
                    break;
                }
            }
            for files in samples.into_values().filter(|files| files.len() > 1) {
                let mut full: BTreeMap<Vec<u8>, Vec<ObservedFile>> = BTreeMap::new();
                for file in files {
                    match self.hash(&file, size) {
                        Ok(hash) => full.entry(hash).or_default().push(file),
                        Err(error) => self.context.io_issue(&file.path, error),
                    }
                    if self.context.stopped() || self.content_limited {
                        break;
                    }
                }
                for files in full.into_values().filter(|files| files.len() > 1) {
                    let mut verified = vec![files[0].clone()];
                    for file in &files[1..] {
                        match self.equal(&files[0], file) {
                            Ok(true) => verified.push(file.clone()),
                            Ok(false) => {}
                            Err(error) => self.context.io_issue(&file.path, error),
                        }
                        if self.context.stopped() || self.content_limited {
                            break;
                        }
                    }
                    if verified.len() > 1 {
                        result.push(DuplicateGroup {
                            files: verified,
                            bytes_per_file: size,
                        });
                    }
                }
            }
        }
        result.sort_by_key(|group| std::cmp::Reverse(group.bytes_per_file));
        self.context.notify();
        Ok(result)
    }

    /// Hash the first and last 4 KiB. Media files often share headers, so the tail matters.
    fn sample(&mut self, file: &ObservedFile, size: u64) -> io::Result<Vec<u8>> {
        const SAMPLE: u64 = 4096;
        if size <= SAMPLE * 2 {
            return self.hash(file, size);
        }
        let mut opened = self.open(file)?;
        let mut buffer = [0; SAMPLE as usize];
        let mut hash = Sha256::new();
        self.budget(SAMPLE * 2)?;
        opened.read_exact(&mut buffer)?;
        hash.update(buffer);
        opened.seek(SeekFrom::Start(size - SAMPLE))?;
        opened.read_exact(&mut buffer)?;
        hash.update(buffer);
        if identity(&fs::fstat(&opened)?) != file.identity {
            return Err(io::Error::other("File changed while sampling"));
        }
        Ok(hash.finalize().to_vec())
    }

    fn open(&self, file: &ObservedFile) -> io::Result<File> {
        let opened = self.root.open_regular(
            file.path
                .strip_prefix(&self.root.path)
                .map_err(io::Error::other)?,
        )?;
        if identity(&fs::fstat(&opened)?) != file.identity {
            return Err(io::Error::other("File changed since enumeration"));
        }
        Ok(opened)
    }

    fn budget(&mut self, bytes: u64) -> io::Result<()> {
        if self.context.cancellation.is_cancelled() {
            return Err(io::Error::other("Content inspection cancelled"));
        }
        if self.read.saturating_add(bytes) > self.options.max_content_bytes {
            self.content_limited = true;
            return Err(io::Error::other("Content read budget exceeded"));
        }
        let before = self.read;
        self.read += bytes;
        if before >> 26 != self.read >> 26 {
            // Report roughly every 64 MiB of content compared.
            self.context.content_bytes = Some(self.read);
            self.context.notify();
        }
        Ok(())
    }

    fn hash(&mut self, file: &ObservedFile, length: u64) -> io::Result<Vec<u8>> {
        let mut opened = self.open(file)?;
        let mut remaining = length;
        let mut buffer = [0; 64 * 1024];
        let mut hash = Sha256::new();
        while remaining > 0 {
            let count = remaining.min(buffer.len() as u64) as usize;
            self.budget(count as u64)?;
            opened.read_exact(&mut buffer[..count])?;
            hash.update(&buffer[..count]);
            remaining -= count as u64;
        }
        if identity(&fs::fstat(&opened)?) != file.identity {
            return Err(io::Error::other("File changed while hashing"));
        }
        Ok(hash.finalize().to_vec())
    }

    fn equal(&mut self, a: &ObservedFile, b: &ObservedFile) -> io::Result<bool> {
        let mut left = self.open(a)?;
        let mut right = self.open(b)?;
        let mut remaining = a.logical_bytes;
        let mut first = [0; 64 * 1024];
        let mut second = [0; 64 * 1024];
        while remaining > 0 {
            let count = remaining.min(first.len() as u64) as usize;
            self.budget(count as u64 * 2)?;
            left.read_exact(&mut first[..count])?;
            right.read_exact(&mut second[..count])?;
            if first[..count] != second[..count] {
                return Ok(false);
            }
            remaining -= count as u64;
        }
        if identity(&fs::fstat(&left)?) != a.identity || identity(&fs::fstat(&right)?) != b.identity
        {
            return Err(io::Error::other("File changed while comparing"));
        }
        Ok(true)
    }
}

#[cfg(target_os = "macos")]
fn dataless(stat: &rustix::fs::Stat) -> bool {
    const SF_DATALESS: u32 = 0x4000_0000;
    stat.st_flags & SF_DATALESS != 0
}

#[cfg(not(target_os = "macos"))]
fn dataless(_: &rustix::fs::Stat) -> bool {
    false
}

fn hidden(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| name.as_encoded_bytes().starts_with(b"."))
}

fn cloud_path(path: &Path) -> bool {
    path.components().any(|part| {
        matches!(
            part.as_os_str().to_str(),
            Some("CloudStorage" | "Mobile Documents" | ".Trash" | "Backups.backupdb")
        )
    })
}
fn opaque_directory(path: &Path) -> bool {
    path.file_name().is_some_and(|name| name == ".git")
        || path
            .extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| {
                matches!(
                    ext.to_ascii_lowercase().as_str(),
                    "app"
                        | "bundle"
                        | "framework"
                        | "photoslibrary"
                        | "photolibrary"
                        | "sparsebundle"
                )
            })
}
