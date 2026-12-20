# Isolated Japan East staging

This is the only AZD entry point for `hdb-release-stg`. It does not import the historical IaC. Use only the approved subscription, resource group `rg-loyalty-hdb-release-stg`, and synthetic data. Do **not** use `azd up` or `azd deploy`: package first, then deploy immutable digests through Bicep.

## Pre-deployment validation

Set `APPROVED_SUBSCRIPTION` to the approved subscription ID in your local
operator environment, not in the repository. From the repository root, an
authorized operator can check the exact shared PostgreSQL 17 declaration
(Intel Gen1, 4 vCores per node, two zone-redundant nodes, private network,
seven-day backup) without creating resources:

```sh
az deployment sub validate --subscription "${APPROVED_SUBSCRIPTION:?Set the approved staging subscription}" \
  --location japaneast --name loyalty-db-preflight \
  --template-file infra/staging/database-preflight.bicep --validation-level Provider
```

Use `validate`, never `create`, for this entry point. The approved template and a deliberately unsupported 3-vCore control both passed validation, so that result does not confirm SKU availability. Japan East only returned the location in the capabilities response. With explicit quota confirmation and approval, use the actual provisioning result to verify allocation for each pool. Stop if the approved configuration is rejected; do not select another region, register features, or lower the DB shape. Also confirm 10.5 vCPU of regional Container Apps capacity and check governance, deploy/role-assignment permissions and Private Link approval rights.

## Required GitHub branch protection

Before release packaging, a repository administrator must configure a
[classic branch protection rule](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/managing-a-branch-protection-rule)
for `main` in **Settings → Branches**:

- Keep **Require a pull request before merging** enabled and leave the PR bypass list empty. **Require approvals** may be disabled, but the classic protection API must still return an explicit approval count of `0` in the PR policy. If approvals are required, enable **Dismiss stale pull request approvals when new commits are pushed**.
- Require the `Lean release gate` status check from **GitHub Actions** (app ID `15368`) and require branches to be up to date before merging. If the check is not selectable yet, run the canonical CI on the candidate PR first. That PR run registers the check but is not release evidence.
- Enable **Do not allow bypassing the above settings**. Do not allow force pushes or branch deletion.

Confirm the effective rule with read-only `gh` access to branch protection
(repository Administration read permission):

```sh
python3 scripts/verify_release_source.py --check-main-protection
```

The current verifier checks classic branch protection, not rulesets alone.
It does not change settings or attest that a particular commit was reviewed.

## Deployment order

Before packaging a release candidate, run the source gate from a clean checkout with an authenticated `gh` that can read branch protection and a successful CI run ID. Store the evidence outside the checkout. Continue only if this command succeeds:

```sh
SOURCE_SHA="$(python3 scripts/verify_release_source.py --run-id "$RUN_ID" \
  --evidence-out "$EVIDENCE_DIR/source-gate.json")" || exit 1
```

The verifier accepts a successful `push` or `workflow_dispatch` run **on `main`** and checks the current-attempt **Lean release gate** and its `lean-release-conformance-attempt-<number>` evidence. It rejects PR and feature-branch runs, evidence from another attempt or SHA, and less than 100% coverage of the [Lean-formalizable obligations](../../formal/release-obligations.json) or production posting commands. GitHub must show that the candidate is the observed protected `main` tip or one of its ancestors. The receipt records that tip, the merge base and the verified protection settings. It does not prove historical protection or a specific review.

Regenerate older source receipts that lack the policy or lineage snapshot, then rerun the image gate against the new receipt; formal evidence verification requires their hashes to match. If a partial rerun does not produce new conformance evidence, rerun all jobs before packaging. See the [release criteria](../../README.md#43-horizondb-リリースゲート). This is a source gate, not approval to publish or evidence about the resulting image digests.

1. Reuse only the approved `hdb-release-stg` AZD environment; verify `AZURE_SUBSCRIPTION_ID` and `AZURE_LOCATION`. With `azd env set … -e hdb-release-stg`, set `STAGING_BUDGET_EMAIL` to the approved recipient, `STAGING_BUDGET_START_DATE` to the first of the deployment month and `STAGING_BUDGET_END_DATE` to the first day of a month after the rehearsal. Set `LOYALTY_STAGE_PHASE=foundation` via `azd env set LOYALTY_STAGE_PHASE foundation -e hdb-release-stg`. Review `azd provision --preview -e hdb-release-stg` and run `az deployment sub validate --validation-level Provider` against `infra/staging/main.bicep` with the same foundation parameters before `azd provision -e hdb-release-stg`. The preview alone may omit resources or miss template errors. This phase creates the ACR Basic registry, network, private services, DB, seven identities, budget and internal Container Apps environment, but no apps or jobs.
2. Package the pinned release source (including migrations 001–009) into the new registry. Export the verified revision with `git archive "$SOURCE_SHA"`, or copy only the reviewed Dockerfile inputs from that archive into clean build contexts and retain a SHA-256 manifest for each. Do not upload the working tree, environment files, private keys or local database/evidence files. Use the `AZURE_CONTAINER_REGISTRY_NAME` AZD output as `ACR`. From the build directory, build each row below:

   ```sh
   az acr build --registry "$ACR" --platform linux/amd64 --file "$DOCKERFILE" \
     --build-arg "RELEASE_SOURCE_SHA=$SOURCE_SHA" --image "loyalty-$REPOSITORY:$SOURCE_TAG" .
   ```

   Retain the build run IDs and input manifests as provenance evidence. Resolve each pushed manifest with `az acr repository show --name "$ACR" --image "loyalty-$REPOSITORY:$SOURCE_TAG" --query digest --output tsv`. Export the corresponding `STAGING_*_DIGEST` variable as the 64 lowercase hex characters **after** `sha256:`. Tags are only for publishing and lookup.

   | Repository | Dockerfile | AZD variable |
   | --- | --- | --- |
   | `api` | `Dockerfile.api` | `STAGING_API_DIGEST` |
   | `web` | `Dockerfile.web` | `STAGING_WEB_DIGEST` |
   | `relay` | `Dockerfile.worker` | `STAGING_RELAY_DIGEST` |
   | `receiver` | `tests/staging-receiver/Dockerfile` | `STAGING_RECEIVER_DIGEST` |
   | `bootstrap` | `scripts/azure-staging/Dockerfile.bootstrap` | `STAGING_BOOTSTRAP_DIGEST` |
   | `verify` | `tests/load/Dockerfile` | `STAGING_VERIFIER_DIGEST` |

   `loyalty-verify` and `loyalty-load` use the same pinned `verify` image; there is no separate `load` image.

   Run the image gate from the same clean candidate checkout with Trivy (report format as in v0.77) on a trusted operator machine. Use a registry-scoped pull credential for the approved ACR host, e.g. `trivy registry login --password-stdin` with a private `DOCKER_CONFIG`. Do not put the credential in command arguments or global scanner variables. Select a fresh output directory outside the checkout:

   ```sh
   python3 -m scripts.verify_release_images --registry "$ACR_LOGIN_SERVER" \
     --source-evidence "$EVIDENCE_DIR/source-gate.json" \
     --evidence-dir "$EVIDENCE_DIR/published-images" || exit 1
   ```

   Use the actual `loginServer` of the approved registry. The gate pulls only by digest, requests Linux amd64, checks the OCI revision label against the candidate, and records the full OS/application package scan without ignore filters. A missing scan, unsupported OS, or High/Critical finding prevents `image-gate.json` from being issued. Keep the original reports and the gate JSON together with the source evidence; diagnostics and local image archives do not substitute. The revision label is a consistency check, not signed build provenance. Review build records independently and handle any formally approved exception outside this automatic pass path.

   Before bootstrap and again before `apps`, set and compare the AZD digest parameters to the immutable references in the passing `image-gate.json`. If any digest changes, rerun the image gate; do not deploy a tag or a different manifest.

   The API, BFF and relay use Ubuntu 24.04 runtimes. The Rust and Node builders are unchanged. For the exact published images, rerun the BFF-to-API HTTPS, PostgreSQL TLS and HTTPS Outbox smoke; a local runtime scan does not establish those gates.

3. Configure credentials separately using `az deployment group create --resource-group rg-loyalty-hdb-release-stg --template-file infra/staging/credentials.bicep --parameters @"$SECURE_PARAMS"` against the approved subscription. The protected ARM parameter input must provide `adminLogin` (e.g. `loyalty_stage_admin`), `adminPassword`, `appPassword`, `outboxPassword`, `verifyPassword`, `hs256Key` and `deliveryToken`. Generate fresh independent synthetic secrets; the three runtime DB passwords must be distinct lowercase hex of at least 32 characters, and the HS256 key and bearer must be at least 32 bytes (64 hex characters is suitable). Keep the values out of AZD `.env`, source, command-line values and debug logs. The template configures HorizonDB's `passwordMethod`, reads the actual writer FQDN from ARM, writes via the Key Vault control plane, and assigns per-secret RBAC without opening the vault. Allow for RBAC propagation and verify all three private endpoint approvals and DNS before starting workloads. Keep the signer outside the workloads; use a staging-only HS256 issuer compatible with API claims.
4. Set `STAGING_TENANT_ID` to the synthetic stamp tenant (not the Azure tenant), and, to seed the load fixture, set `STAGING_LOAD_FIXTURE_ID` to a fresh fixture ID using 1–40 ASCII letters, digits, hyphens or underscores. Set `LOYALTY_STAGE_PHASE` to `bootstrap`, then run AZD preview and provision again. This defines `loyalty-bootstrap` but does not execute it. Run `az containerapp job start -g rg-loyalty-hdb-release-stg -n loyalty-bootstrap`; check `az containerapp job execution list` for success and verify migration, DB privilege and TLS results before proceeding. The bootstrap job alone receives `PGPASSWORD` through Key Vault and uses the private writer as `PGHOST`, the staging admin as `PGUSER`, and libpq `verify-full` with the system trust store. `PG_APP_PASSWORD`, `PG_OUTBOX_PASSWORD`, `PG_VERIFY_PASSWORD`, `TENANT_ID` and optional `LOAD_FIXTURE_ID` are separate inputs. It creates database `loyalty_stage` and logins `loyalty_stage_api`, `loyalty_stage_relay` and `loyalty_stage_verify`. Do not work around unavailable managed-admin privileges with application credentials.

   When seeding is enabled, verify the opening snapshot before starting any writers: 1,000,000 wallets at sequence zero, 3,180,000 lots, all wallet balances equal to the sum of their remaining lot points, and no ledger transactions, lot entries, command results or Outbox rows. The full fixture passed these checks through the local amd64 bootstrap entrypoint against PostgreSQL 17 over `verify-full`; verify them again on HorizonDB using the published bootstrap digest.

5. Before previewing or provisioning `apps`, confirm the [private evidence storage prerequisites](#private-verifier-evidence) and the foundation's `id-loyalty-load` with ACR pull access. Keep the same `STAGING_TENANT_ID`, set `STAGING_AUTH_ISSUER` and `STAGING_AUTH_AUDIENCE` to the approved JWT claim values, and set `LOYALTY_STAGE_PHASE` to `apps`. Preview and provision. Verify internal TLS, startup, auth, role denial tests, Outbox delivery and evidence persistence before sustained load. All three jobs are manual; do not start a second execution while any job is running. Clean up only the two approved groups after exporting evidence. The restore cluster is **not** provisioned by this template.

   Retain the named load and verifier job executions, their console evidence and original share artifacts. Run the [formal evidence gate](../../tests/load/README.md#formal-evidence-gate) against the same source and image evidence before accepting the load and Outbox results for release.

## Runtime surfaces

| Workload | Surface and environment |
| --- | --- |
| API (`loyalty-api`) | Internal ACA HTTPS → HTTP `8080`, `/healthz`; `LOYALTY_API_MODE=production`, `ISOLATION_MODE=DeploymentStamp`, `TENANT_ID`, `LOYALTY_AUTH_ISSUER`, `LOYALTY_AUTH_AUDIENCE`, `LOYALTY_AUTH_HS256_KEY`, `PG_DSN` (`loyalty_stage_api`, `sslmode=require` with native hostname/CA checks). |
| BFF (`loyalty-web`) | Internal ACA HTTPS → HTTP `8080`, `/healthz`; `RUST_API_URL` points to the API's HTTPS origin. It has no database or application secrets. |
| Worker (`loyalty-relay`) | No ingress; exactly one replica, `LOYALTY_WORKER_MODE=outbox`, `ISOLATION_MODE=DeploymentStamp`, `TENANT_ID`, `PG_DSN` (`loyalty_stage_relay`, `sslmode=require` with native hostname/CA checks), `OUTBOX_DELIVERY_URL` and `OUTBOX_DELIVERY_TOKEN`. It POSTs JSON with the bearer and a stable `Idempotency-Key`. |
| Receiver (`loyalty-receiver`) | Internal ACA HTTPS `POST /outbox` and `GET /healthz` → HTTP `8080`. `OUTBOX_DELIVERY_TOKEN`, `AZURE_CLIENT_ID`, `RECEIPT_TABLE_URL` (`https://<account>.table.core.windows.net/outboxreceipts`); Table Data Contributor on **that table only**. |
| Verification (`loyalty-verify`) | Manual, no ingress. `PG_VERIFY_DSN` (`loyalty_stage_verify`, verify-full), `AZURE_CLIENT_ID`, `TENANT_ID`, `RECEIPT_TABLE_URL` and `LOYALTY_EVIDENCE_MOUNT`. The DB login and receipt table access remain read-only. Set the run ID on the stored template and start without overrides. |
| HTTP load (`loyalty-load`) | Manual, no ingress. Same pinned image as verification, with a dedicated `id-loyalty-load` for ACR pull only (`None` lifecycle, not exposed to containers). No evidence volume, DB secret, receipt or journal access. Use an execution override for HTTP stages only. |

To reach BFF/API/receiver, send traffic from the same ACA environment, including from the authorized one-at-a-time load runner. Do not expose them just to reach them from a laptop. The `requestjournal` table is reserved for recovery rehearsal; no runtime app or job receives access to it here. Arrange the separate synthetic journal writer before the related gate.

### HTTP load and verifier starts

For HTTP stages (`smoke`, `hot`, `formal`, `replay`), export `loyalty-load`'s `properties.template`, retain the `load` container name, immutable digest, and sizing, and use `az containerapp job start --yaml` **on `loyalty-load` only**. Supply the stage, run ID and approved HTTP settings per the [load runbook](../../tests/load/README.md). Reject any override with `volumes`, `volumeMounts`, `LOYALTY_EVIDENCE_MOUNT`, DB credentials, `RECEIPT_TABLE_URL` or `AZURE_CLIENT_ID`. If used, the short-lived `load-bearer` job secret must be set on `loyalty-load` by the approved secure operator procedure. Use its secret reference, not the literal bearer in the override, and do not grant the load identity Key Vault access.

For verification, [Jobs Start](https://learn.microsoft.com/azure/rest/api/resource-manager/containerapps/jobs/start?view=rest-resource-manager-containerapps-2025-01-01) does not define `volumes` or `volumeMounts` in execution overrides. Once the HTTP execution has finished and no other job is running, follow the [verifier start procedure](../../tests/load/README.md#aca-job-executions) to update only the run ID and stage in the stored template. Start without YAML or container override flags after confirming the intended mount and settings.

### Private verifier evidence

- Before the `apps` phase, the storage owner must approve the dedicated synthetic evidence share, private network and DNS, access, retention and budget. Use a [classic Azure Files SMB share](https://learn.microsoft.com/azure/container-apps/storage-mounts#azure-files-volume) in a dedicated account, never the receipt/journal account. Disable public network access; verify the private `file` endpoint, DNS from the staging ACA VNet, and [SMB reachability on TCP 445](https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview) from the ACA subnet.
- Confirm a pre-registered **ReadWrite** SMB (`AzureFile`) binding named `loyalty-evidence` in the `loyalty-staging` ACA environment, pointing to the approved share. Private networking does not authenticate SMB. Use only the binding's separately approved authentication; this deployment does not require enabling preview managed identity authentication or handle storage credentials. Arrange separate read-only access for the export operator from the approved private network. Do not extend the jobs' DB or Table grants for evidence.
- The `apps` deployment requires a readable binding with that name; the template resolves only its resource name, not its properties. Stop if it is missing, unreadable or points to the wrong share. Only [`loyalty-verify`](https://learn.microsoft.com/azure/templates/microsoft.app/2025-01-01/jobs?pivots=deployment-language-bicep) mounts `release-evidence` at `/mnt/loyalty-evidence` with `uid=10001,gid=10001,dir_mode=0700,file_mode=0600`. There is no ephemeral fallback. Bootstrap, HTTP load and ordinary apps do not mount it.
- Run the authorized smoke before sustained load. Confirm the verifier runs as UID/GID `10001:10001`, the path is an actual SMB mount, and the owned directory and files present `0700` and `0600`, respectively. After the execution exits, use the separate read-only export path to verify that `ledger-outbox.csv`, `durable-receipts.csv` and `evidence-summary.json` are readable in its evidence directory. Stop if any check fails. Copy the evidence to approved durable storage and verify the exported artifacts against the summary before teardown; the job's local filesystem is ephemeral.

The approved `$173.16` estimate targets 48 hours staging plus 8 hours restore under a `$200` operating limit. The group-filtered subscription budget alerts at 80% actual cost in subscription billing currency; it is not a hard cap. Track elapsed time and charges for both groups and any job/registry runs. Include the separately approved share, network and export charges in the operating limit even if they fall outside the budget filter. Stop before either the time or cost limit. ACR Basic has an authenticated public registry endpoint, not an anonymous endpoint or a Private Link SKU.
