use alloy::signers::gcp::gcloud_sdk::google::cloud::kms::v1::key_management_service_client::KeyManagementServiceClient;
use alloy::signers::gcp::gcloud_sdk::GoogleApi;
use alloy::signers::gcp::{GcpKeyRingRef, GcpSigner, KeySpecifier};
use anyhow::Context;

const GCP_KMS_ENDPOINT: &str = "https://cloudkms.googleapis.com";

/// Create a signer for a GCP KMS key version, authenticating with Application Default
/// Credentials. The key must use `EC_SIGN_SECP256K1_SHA256`.
///
/// `resource_name`:
/// `projects/{project}/locations/{location}/keyRings/{ring}/cryptoKeys/{key}/cryptoKeyVersions/{version}`.
pub async fn gcp_kms_signer(resource_name: &str) -> anyhow::Result<GcpSigner> {
    let key = parse_key_version_name(resource_name)?;
    let keyring = GcpKeyRingRef::new(&key.project, &key.location, &key.key_ring);
    let specifier = KeySpecifier::new(keyring, &key.crypto_key, key.version);

    let client = GoogleApi::from_function(KeyManagementServiceClient::new, GCP_KMS_ENDPOINT, None)
        .await
        .context("failed to create GCP KMS client")?;

    GcpSigner::new(client, specifier, None)
        .await
        .with_context(|| {
            format!(
                "failed to initialize GCP KMS signer for '{resource_name}'; \
             the key must use EC_SIGN_SECP256K1_SHA256"
            )
        })
}

#[derive(Debug, PartialEq, Eq)]
struct KeyVersionName {
    project: String,
    location: String,
    key_ring: String,
    crypto_key: String,
    version: u64,
}

fn parse_key_version_name(resource_name: &str) -> anyhow::Result<KeyVersionName> {
    let parts: Vec<&str> = resource_name.split('/').collect();
    let ["projects", project, "locations", location, "keyRings", key_ring, "cryptoKeys", crypto_key, "cryptoKeyVersions", version] =
        parts.as_slice()
    else {
        anyhow::bail!(
            "invalid GCP KMS key version name '{resource_name}': expected \
             'projects/{{project}}/locations/{{location}}/keyRings/{{ring}}/cryptoKeys/{{key}}/cryptoKeyVersions/{{version}}'"
        );
    };
    anyhow::ensure!(
        [project, location, key_ring, crypto_key]
            .iter()
            .all(|s| !s.is_empty()),
        "invalid GCP KMS key version name '{resource_name}': empty segment"
    );
    let version = version
        .parse()
        .with_context(|| format!("invalid GCP KMS key version number '{version}'"))?;
    Ok(KeyVersionName {
        project: project.to_string(),
        location: location.to_string(),
        key_ring: key_ring.to_string(),
        crypto_key: crypto_key.to_string(),
        version,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_key_version_name() {
        let parsed = parse_key_version_name(
            "projects/p/locations/europe-west3/keyRings/r/cryptoKeys/deployer/cryptoKeyVersions/2",
        )
        .unwrap();
        assert_eq!(
            parsed,
            KeyVersionName {
                project: "p".into(),
                location: "europe-west3".into(),
                key_ring: "r".into(),
                crypto_key: "deployer".into(),
                version: 2,
            }
        );
    }

    #[test]
    fn rejects_malformed_key_version_names() {
        for name in [
            "",
            "projects/p/locations/l/keyRings/r/cryptoKeys/k",
            "projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/x",
            "projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1/extra",
            "projects//locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1",
            "project/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1",
        ] {
            assert!(parse_key_version_name(name).is_err(), "accepted {name:?}");
        }
    }
}
