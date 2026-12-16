mod catalog;
mod cleanup;
mod discovery;
mod engine;
mod explorer;
mod filesystem;
mod history;
mod inventory;
mod large;
mod model;
mod native;
mod snapshot;
mod storage;

pub use catalog::{Catalog, Rule, Selector};
pub use cleanup::{CleanupPlan, CleanupReceipt, RecoveryItem, ScanSession};
pub use engine::{DiskeyEngine, ScanOptions};
pub use explorer::{
    DuplicateGroup, ExplorationReport, ExplorerOptions, ObservedFile, ProjectArtifact,
};
pub use filesystem::{Cancellation, ProgressObserver, ScanLimits, ScanProgress};
pub use inventory::{AppInventory, InstalledCode, Ownership};
pub use large::{LargeItem, LargeOptions, LargeReport, find_large};
pub use model::*;
pub use native::{
    NativeBridge, NativeClaim, NativePathObservation, NativeProvider, NativeRequest,
    NativeSnapshot, TrashProvider,
};
pub use storage::{StorageGroup, StorageItem, StorageOptions, StorageReport};

mod uninstall;
pub use uninstall::{
    ApplicationList, LeftoverGroup, LeftoverPlan, LeftoverReport, UninstallApp, UninstallCandidate,
    UninstallPlan, UninstallReceipt, UninstallRecord, UninstallReport, UninstallSession,
};
