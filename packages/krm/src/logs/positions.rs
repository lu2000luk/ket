//! How far each log source was read, kept in `positions.json` in the buffer directory. A position is saved once the
//! records before it were delivered or are in the buffer, so a crash repeats records rather than losing them.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde_json::Value;

use crate::scheduler::lock;
use crate::transport::Commit;

#[derive(Debug, Default)]
pub struct Positions {
    path: PathBuf,
    map: Mutex<BTreeMap<String, Value>>,
}

impl Positions {
    pub fn open(dir: &Path) -> Arc<Self> {
        let path = dir.join("positions.json");
        let map = match std::fs::read(&path) {
            Ok(b) => serde_json::from_slice(&b).unwrap_or_else(|e| {
                eprintln!("krm: {} is unreadable ({e}); log sources start as if new", path.display());
                BTreeMap::new()
            }),
            Err(_) => BTreeMap::new(),
        };
        Arc::new(Self { path, map: Mutex::new(map) })
    }

    pub fn get(&self, key: &str) -> Option<Value> {
        lock(&self.map).get(key).cloned()
    }

    /// Applies the commits (all of one store) and saves once.
    pub fn commit(commits: Vec<Commit>) {
        let Some(store) = commits.first().map(|c| c.store.clone()) else { return };
        for c in commits {
            lock(&c.store.map).insert(c.key, c.position);
        }
        if let Err(e) = store.save() {
            eprintln!("krm: log positions {}: {e}", store.path.display());
        }
    }

    fn save(&self) -> std::io::Result<()> {
        let bytes = serde_json::to_vec(&*lock(&self.map))?;
        if let Some(d) = self.path.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = self.path.with_extension("json.tmp");
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(&tmp, &self.path)
    }
}
