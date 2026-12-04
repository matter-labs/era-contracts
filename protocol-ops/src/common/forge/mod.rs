mod cast_transactions;
mod runner;
mod script;
pub mod scripts;
use std::path::{Path, PathBuf};

use crate::common::anvil::eip7954_code_size_limit;

pub use cast_transactions::{split_into_bundles, SafeBundle};
pub use runner::ForgeRunner;
pub use script::{ForgeScript, ForgeScriptArg, ForgeScriptArgs};

/// CTM deployments include the Airbender v3 `GkrWhirVerifier`, whose runtime exceeds EIP-170: only
/// a run opted into EIP-7954 ([`crate::common::anvil::EIP7954_CODE_SIZE_LIMIT_ENV`]) skips forge's
/// EIP-170 check, leaving the limit to its L1. Otherwise forge refuses the deployment as the
/// network would.
fn apply_code_size_limit(args: &mut ForgeScriptArgs, eip7954: bool) {
    if eip7954 {
        args.add_arg(ForgeScriptArg::DisableCodeSizeLimit);
    }
}

/// Default gas limit for forge scripts that execute L1→L2 or governance transactions.
pub const DEFAULT_SCRIPT_GAS_LIMIT: u64 = 1_000_000_000_000;

/// Forge is a wrapper around the forge binary.
pub struct Forge {
    path: PathBuf,
}

impl Forge {
    /// Create a new Forge instance.
    pub fn new(path: &Path) -> Self {
        Forge {
            path: path.to_path_buf(),
        }
    }

    /// Create a new ForgeScript instance.
    ///
    /// The script path can be passed as a relative path to the base path
    /// or as an absolute path.
    pub fn script(&self, path: &Path, mut args: ForgeScriptArgs) -> ForgeScript {
        apply_code_size_limit(&mut args, eip7954_code_size_limit());
        ForgeScript {
            base_path: self.path.clone(),
            script_path: path.to_path_buf(),
            args,
            envs: Vec::new(),
            timing_label: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Forge keeps its EIP-170 check unless the run opts into EIP-7954.
    #[test]
    fn forge_keeps_the_eip170_check_by_default() {
        let flag = "--disable-code-size-limit".to_string();
        let mut args = ForgeScriptArgs::default();
        apply_code_size_limit(&mut args, false);
        assert!(!args.build().contains(&flag));
        apply_code_size_limit(&mut args, true);
        assert!(args.build().contains(&flag));
    }
}
