# Build-only GitHub proof of concept

`official_build_test.yml` builds the default output set of `official_build.yml` without
Azure authentication, registry publishing, or deployment. Existing workflows and Dockerfiles
are unchanged. Cryptography package pins are patched and the SDK explicitly references
patched ASP.NET Core WebUtilities on the POC branch to address restore-blocking advisories;
vulnerability auditing and warnings-as-errors remain enabled.
All remote changes stay on the POC branch; no default-branch merge is needed.
The `id-token: write` permission is used only for GitHub provenance signing.

## Output coverage

`build/Get-OfficialBuildPlan.ps1` reads the official workflow's default build groups and
their composite actions, deduplicating shared images. It includes container images, five
Helm charts, the CGS JavaScript app and constitution, and the Azure CLI extension wheel.
Unsupported build definitions fail planning instead of silently omitting outputs.

Each output builds independently on the existing ephemeral 1ES pool, with at most four
parallel builds. Dockerfiles compile their own dependencies; redundant host .NET and
blobfuse compilation from the original workflow is not repeated. The cleanroom-client
image still builds its prerequisite CLI wheel. CCF image names and Docker targets match
the original actions, including their existing default-target behavior.

The original Dockerfiles reference the `cleanroombuild` ACR mirror for some base images.
Those references are not rewritten. If an anonymous pull is unavailable, the affected
build fails explicitly: this workflow does not acquire Azure credentials or silently
substitute a different base image. No Azure environment secrets are requested.

Builds use Docker's default build network, as the original workflow does. On the current
1ES runner image, the Docker storage directory carries inherited default ACLs, so the
`resolv.conf` and `hosts` files BuildKit generates for `RUN` steps are `0640` plus ACL and
unreadable by non-root users. Root steps (NuGet, npm, pip) resolve DNS, but apt's `_apt`
download user and non-root Go builders cannot. Before product compilation, a preflight
Docker build checks an anonymous mirror pull, an unprivileged lookup, and
`apt-get update`. If that fails, the step clears the inherited ACLs from Docker's storage
on that ephemeral single-job runner, resets the generated resolver files to `0644`, and
checks again; otherwise it fails before the long build. No custom DNS server or Azure
login is used.

## Running

Pushes changing the POC workflow or its helpers on
`users/yavohra/github-build-only-cgs` trigger a full build. This narrowly scoped push
trigger permits testing before the workflow exists on the default branch.
Manual dispatch is available only once GitHub recognizes the workflow on the default
branch; do not merge merely to bootstrap the POC. Reusable workflow calls are also supported.

## Handoff and verification

Select an exact successful workflow run and source commit, not an unqualified latest run.
Artifacts are retained for 30 days:

- `official-build-plan`: all expected output definitions.
- `handoff-<name>-<commit>`: `<name>.tar.gz` and its `provenance.jsonl` signature bundle.
- `official-build-inventory-<commit>`: signed complete inventory, including GitHub artifact
  IDs, sizes, digests when returned by GitHub, and source/run identity.

Each output archive contains:

- `payload/`: a Docker-save image tar plus `image.json`, or the relevant files/chart/wheel.
- `sbom/_manifest/spdx_2.2/`: the SPDX SBOM and its generated integrity files.
- `source.json`: output name/kind, repository, commit, workflow identity, run and attempt.
- `attestations/provenance.jsonl` and `attestations/sbom.jsonl`: signed build provenance and
  SPDX SBOM attestations whose subject is the shipped output itself: the image index digest
  for containers, otherwise the payload file.
- `SHA256SUMS`: checksums covering the payload, SBOM, attestations, and source metadata.

Container SBOMs scan the locally built image. Other SBOMs scan the delivered files and
dependencies detectable within them; opaque chart/wheel archives do not imply complete
transitive dependency enumeration. CGS app outputs include the resolved npm lockfile.
The workflow does not claim reproducible builds: existing builds use mutable base tags
and dependency resolution such as `npm install`.

Before extracting or publishing an output, verify its archive against the intended source
and signer. From the downloaded output directory, for example:

```bash
gh attestation verify identity.tar.gz \
  --repo Azure/azure-cleanroom \
  --signer-workflow Azure/azure-cleanroom/.github/workflows/official_build_test.yml \
  --source-digest <expected-full-commit-sha> \
  --bundle provenance.jsonl
mkdir verified
tar -xzf identity.tar.gz -C verified
(cd verified && sha256sum --check SHA256SUMS)
docker load --input verified/payload/identity.tar
```

Verify the signed inventory similarly, and confirm every expected output is present.
Confirm `source.json` matches the selected run and commit. After `docker load`, compare
the loaded image's config ID with `payload/image.json`. This ID is not a registry
manifest digest; record the final manifest digest separately when pushing to ACR.

The full-build gate fails if any planned output fails or any expected handoff artifact
is missing. Partial artifacts may remain for diagnosis but must not be promoted as a full build.

## GHCR handoff

Each build job pushes its output to `ghcr.io/azure/azurecleanroom-poc/<path>` with only the
workflow token (`packages: write`). `<path>` is the repository path the official release uses,
read from the `release-*` actions by `build/Get-OfficialBuildPlan.ps1`, so the layout mirrors
`<acr>/<env>/azurecleanroom/<path>` and `mcr.microsoft.com/azurecleanroom/<path>`; for example
`ccf/app/run-js/snp`, `workloads/helm/frontend-service`, and `cli/cleanroom-whl`. Tags match
the release: the full and 8-character commit, or the chart version (plus the full commit) for
Helm charts. There is no `latest` tag.

Images are copied from their OCI layout, so the GHCR digest equals the built image index
digest. Other outputs are OCI artifacts, matching the original release actions (`oras push`,
Helm chart media types for charts). Attached to each digest as referrers:

- signed build provenance and signed SPDX SBOM (Sigstore bundles, pushed by the attest actions);
- the SPDX SBOM (`application/spdx+json`);
- `source.json` and `SHA256SUMS` (`application/vnd.microsoft.azurecleanroom.handoff-evidence.v1`).

The inventory job checks every tag and referrer, records each output's repository, digest,
tags, and referrer digests in the signed inventory, and pushes the inventory with its
provenance as `ghcr.io/azure/azurecleanroom-poc/handoff/inventory:<commit>-<run id>-<run attempt>`.
Each repository path is a separate GHCR package and must be public so the ADO consumer can
`az acr import` it without a GitHub credential; the import preserves digests and signatures.
## Customer verification

Each output's provenance and SBOM are signed with its registry digest as the subject (for
images, the image index digest). Anyone holding a published reference can verify it
without the handoff archive or these artifacts:

```bash
gh attestation verify oci://<registry>/<repository>@sha256:<digest> \
  --repo Azure/azure-cleanroom \
  --signer-workflow Azure/azure-cleanroom/.github/workflows/official_build_test.yml
```

For a public repository the signatures are recorded in the public Sigstore transparency log
and GitHub's attestation store, which do not expire with workflow artifacts.

## Next stage: ADO and registry evidence

The ADO consumer is `.pipelines/POC.GitHubHandoff.AcrPublish.yml` in Azure-CleanRoomService.
It imports the signed inventory, every output, and their referrers from GHCR into an
isolated POC path in `cleanroomemubvtregistry` with `az acr import` (no GitHub credential),
then verifies everything from ACR content alone, pinned to the exact run attempt and
commit. Preservation through the approved MCR promotion route still needs separate
validation.