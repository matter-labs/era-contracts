use std::fs;
use std::path::Path;
use std::process::Command;

#[test]
fn release_tag_preview_uses_the_source_checkout_with_external_output() {
    let checkout = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
    let source = checkout.join(
        "l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet/transaction-simulator.json",
    );
    let output_dir = tempfile::tempdir().unwrap();
    let out = output_dir.path().join("EXECUTE.md");
    let result = Command::new(env!("CARGO_BIN_EXE_protocol_ops"))
        .current_dir(checkout)
        .args(["dev", "execution-runbook", "--env", "mainnet"])
        .args(["--exclude-tag", "test_", "--input"])
        .arg(&source)
        .arg("--out")
        .arg(&out)
        .output()
        .unwrap();
    assert!(result.status.success(), "{result:?}");

    let runbook = fs::read_to_string(out).unwrap();
    assert!(runbook.contains(
        "In your era-contracts checkout, start in the directory containing \
         [`l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet/transaction-simulator.json`]("
    ));
    let preview = runbook
        .lines()
        .find(|line| line.starts_with("git --no-replace-objects --literal-pathspecs log"))
        .unwrap();
    let displayed = Command::new("sh")
        .args(["-c", preview])
        .current_dir(source.parent().unwrap())
        .output()
        .unwrap();
    assert!(displayed.status.success(), "{displayed:?}");
    let expected = Command::new("git")
        .args(["--no-replace-objects", "log", "-1", "--format=%H", "--"])
        .arg(&source)
        .current_dir(checkout)
        .output()
        .unwrap();
    assert!(expected.status.success(), "{expected:?}");
    let expected = String::from_utf8(expected.stdout).unwrap();
    assert!(!expected.trim().is_empty());
    assert!(String::from_utf8(displayed.stdout)
        .unwrap()
        .starts_with(expected.trim()));
}
