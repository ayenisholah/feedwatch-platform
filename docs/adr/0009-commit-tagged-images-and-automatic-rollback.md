# 0009: Commit-tagged images, automatic rollback, and deployment verification

**Status:** Accepted, 2026-12-06.

## Context

Feedwatch deployments use `TAG=latest` and `docker image prune -f`, so a failed deployment
leaves no previous image to restore. The smoke check only verifies `"status":"ok"` and times
out after 120 seconds — shorter than the 180-second window before the API reports `degraded`
when the poller has stopped writing. There is no way to confirm which code version is running,
and no automatic recovery when a deployment breaks the site.

## Decision

### 1. Release identity

Tag every image in a release with one tag joined from three 7-character commits:
`<platform>-<poller>-<api>`, for example `3f9c2ab-81d0e4c-c4a7e19`.

**Rationale:** `compose.aws.yaml` already uses a single `${TAG}` variable for both the API
and poller, so one tag per release matches the existing compose structure and rolls both back
together. The platform commit alone is not enough: Deploy also runs from feedwatch-api and
feedwatch-poller merges, which leave the platform HEAD unchanged, so the rebuild would overwrite
the previous release under the same tag. Joining the commits of every input gives a new tag
whenever any of them changes.

The API's own commit is baked into its binary at compile time via `option_env!("COMMIT_SHA")`
and reported by `/api/health`. The same value is stored as the image label
`org.opencontainers.image.revision`, so `deploy.sh` can read the expected commit of any image
on disk, a rollback target included, without starting it.

### 2. Image retention

Keep the last 2 commit-tagged images per service; prune older ones within the 85% disk guard.

**Rationale:** One previous image is the minimum for rollback; two gives a fallback if the
previous release was itself broken. The 85% disk guard still fires before image storage
fills the 20 GB EBS volume. Keeping two images adds at most ~600 MB over keeping one,
which is acceptable on the existing host (ADR 0006).

### 3. Rollback execution location

Rollback runs from GitHub Actions by re-sending `feedwatch-deploy` with `Tag=<prev>`.
The SSM document is extended to accept an optional `Tag` parameter (passed as `ROLLBACK_TAG`
to `deploy.sh`). No new IAM permissions are required — the existing
`ssm:SendCommand` on `feedwatch-deploy` already covers this.

**Rationale:** A second SSM document (`feedwatch-rollback`) would require an IAM policy update
for `feedwatch-deployer`, which the organisation SCP makes hard to test quickly (ADR 0008).
Extending the existing document keeps the same IAM surface. The host cannot self-initiate
rollback because it does not know when the smoke check in Actions has failed.

### 4. Smoke check window and verification

Extend the smoke check from 120 s (12 × 10 s) to 200 s (20 × 10 s) and add a commit check:
the response's `"commit"` field must match the API commit that `deploy.sh` started, which it
reads from the image label and prints as `API_COMMIT=`.

**Rationale:** `POLL_STALE_AFTER_S = 180`. A 120-second window closes before the poller can
be declared stale, so a poller crash could pass the old smoke check. 200 seconds exceeds
the threshold. Verifying the commit prevents a stale container from masking a failed
deployment: the old binary never reports the new commit. The expected value comes from the
host, not from `${{ github.sha }}`, because Deploy runs from four repositories and the
triggering commit is usually not the API's.

The smoke check also runs when `deploy.sh` itself fails, once it has printed `SWITCHING_TO=`
(just before `docker compose up`). From that point a failure can leave the site broken, and
only the smoke check can tell. A failure before that line (a broken build, for example)
changed nothing: the previous release is still running and there is nothing to roll back.
The rollback step verifies its own result the same way, against the previous release's commit.

### 5. Failure injection method for testing

Inject failure by pushing a commit to `feedwatch-api` that changes the runtime entrypoint to a
path that does not exist: `ENTRYPOINT ["/app-missing"]`.

**Rationale:** The image builds, `deploy.sh` reaches `SWITCHING_TO`, and `docker compose up`
replaces the running API with a container that cannot start. That is the real failure this
ADR addresses: a release that builds but breaks the live site. It is deterministic: the
container never serves a request, so it cannot pass the smoke check by luck during a restart
loop. A build failure (`RUN false`) is not a useful test: the deploy stops before any
container changes, and the previous release simply keeps running. The InfluxDB volume is
never at risk either way.

## Consequences

- Every deploy is traceable to a commit. `/api/health` reports the running commit.
- A failed smoke check triggers automatic rollback with no manual step, and the rollback
  is verified against the previous release's commit.
- Known gaps: the static site is not versioned, so a rollback keeps the newest feedwatch-web
  build; `BUILD=ecr` still deploys `:latest` and cannot roll back.
- The InfluxDB volume is preserved across all rollbacks.
- Deployment and rollback events appear in Grafana's **Deployment events** panel.
- The SSM document gains one optional parameter; the IAM policy is unchanged.
- Disk usage increases by at most one additional image (~300 MB) per service over the
  previous single-image baseline.
