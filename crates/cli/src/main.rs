//! `jj-proxis` -- an otherwise-unmodified `jj` that reads and writes the Proxis
//! store. `jj-proxis init [DIR]` creates a repo whose commit store is Proxis;
//! every other subcommand is jj's own, dispatched through `CliRunner` with the
//! Proxis backend registered. jj has no plugin system, so registering a backend
//! means this small binary linked against `jj-cli` -- the design's distribution cost.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use jj_lib::backend::{Backend, BackendInitError, BackendLoadError};
use jj_lib::config::StackedConfig;
use jj_lib::repo::{BackendInitializer, StoreFactories};
use jj_lib::settings::UserSettings;
use jj_lib::signing::Signer;
use jj_lib::workspace::Workspace;

use jj_cli::cli_util::CliRunner;

use proxis_backend::ProxisBackend;

/// Registers Proxis as a loadable commit-store type. jj's default factories
/// (git, the simple op store, the default index) are supplied by `CliRunner`;
/// we add only the commit backend.
fn proxis_store_factories() -> StoreFactories {
    let mut factories = StoreFactories::empty();
    factories.add_backend(
        ProxisBackend::name(),
        Box::new(|_settings: &UserSettings, store_path: &Path| {
            ProxisBackend::load(store_path)
                .map(|backend| Box::new(backend) as Box<dyn Backend>)
                .map_err(|err| BackendLoadError(Box::new(err)))
        }),
    );
    factories
}

/// `jj-proxis init [DIR]` -- create a Proxis-backed jj repo.
fn cmd_init(root: &Path) -> Result<(), Box<dyn std::error::Error>> {
    std::fs::create_dir_all(root)?;
    let settings = UserSettings::from_config(StackedConfig::with_defaults())?;
    let signer = Signer::from_settings(&settings)?;

    let initializer: &BackendInitializer =
        &|_settings: &UserSettings, store_path: &Path| {
            ProxisBackend::init(store_path)
                .map(|backend| Box::new(backend) as Box<dyn Backend>)
                .map_err(|err| BackendInitError(Box::new(err)))
        };

    pollster::block_on(Workspace::init_with_backend(
        &settings, root, initializer, signer,
    ))?;
    println!(
        "Initialized a Proxis-backed jj repo at {} (store type: {})",
        root.display(),
        ProxisBackend::name()
    );
    Ok(())
}

fn main() -> ExitCode {
    let mut args = std::env::args_os();
    let _bin = args.next();
    if args.next().and_then(|a| a.to_str().map(str::to_owned)).as_deref() == Some("init") {
        let root = args
            .next()
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        return match cmd_init(&root) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("jj-proxis: init failed: {err}");
                ExitCode::FAILURE
            }
        };
    }

    // Everything else is real jj, over the Proxis store.
    let exit = CliRunner::init()
        .version(env!("CARGO_PKG_VERSION"))
        .add_store_factories(proxis_store_factories())
        .run();
    ExitCode::from(exit)
}
