use std::collections::HashSet;
use std::io;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::filesystem::valid_relative;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Catalog {
    pub version: u32,
    pub rules: Vec<Rule>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rule {
    pub id: String,
    pub selector: Selector,
    pub owner_bundle_id: Option<String>,
    pub explanation: String,
    pub consequences: String,
    #[serde(default)]
    pub process_names: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Selector {
    Exact { path: String },
    ChromiumProfiles { root: String, suffix: String },
}

impl Catalog {
    pub fn bundled() -> io::Result<Self> {
        Self::parse(include_str!("../rules/macos.json"))
    }

    pub fn parse(json: &str) -> io::Result<Self> {
        let catalog: Self = serde_json::from_str(json).map_err(io::Error::other)?;
        catalog.validate()?;
        Ok(catalog)
    }

    pub fn validate(&self) -> io::Result<()> {
        let mut ids = HashSet::new();
        if self.version != 1 {
            return Err(io::Error::other("Unsupported catalog version"));
        }
        for rule in &self.rules {
            if rule.id.is_empty()
                || !ids.insert(&rule.id)
                || rule.explanation.is_empty()
                || rule.consequences.is_empty()
            {
                return Err(io::Error::other(
                    "Rules require unique IDs, explanations, and consequences",
                ));
            }
            let valid = match &rule.selector {
                Selector::Exact { path } => valid_relative(Path::new(path)),
                Selector::ChromiumProfiles { root, suffix } => {
                    valid_relative(Path::new(root)) && valid_relative(Path::new(suffix))
                }
            };
            if !valid {
                return Err(io::Error::other(
                    "Rule paths must be relative and cannot contain traversal",
                ));
            }
        }
        Ok(())
    }
}

pub(crate) fn chromium_profile(name: &str) -> bool {
    name == "Default"
        || name
            .strip_prefix("Profile ")
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|c| c.is_ascii_digit()))
}
