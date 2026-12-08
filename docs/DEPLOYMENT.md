# Deployment on AWS

**Status:** live at https://feedwatch.sholaayeni.xyz since 2026-11-18 (on the IP since 2026-11-17). Every merge to `main` deploys through GitHub Actions (ADR 0008). CloudFront waits on account verification. **Updated:** 2026-12-06

Feedwatch runs on AWS in **eu-north-1**, the only Region the account's service control policy allows for regional services. Everything is created and changed through the **AWS MCP** (`aws___run_script` with boto3) and the installed `aws-*` skills, without Terraform ([ADR 0005](adr/0005-no-terraform-aws-mcp.md)). It's one EC2 host ([ADR 0006](adr/0006-single-ec2-host.md)), built by CodeBuild and served by Caddy, because GitHub OIDC and CloudFront aren't available in this account yet ([ADR 0007](adr/0007-codebuild-and-caddy.md)).

## Rules

- Check prices first, with the `aws-billing-and-cost-management` skill and the Price List API, and get the owner's OK before creating billable resources. The owner approved this deployment on 2026-11-17.
- Tag every resource `project=feedwatch`. Each step looks its resource up by name or tag first, so it can safely run again.
- Keep the account ID and secrets out of this repo. Secrets are generated inside the AWS MCP sandbox and stored as SSM SecureString. On the host they're written only to per-service env files, `/opt/feedwatch/.env.<service>` (mode 600), each holding just that service's settings.

## Cost

Priced on 2026-11-17 from the AWS Price List API (eu-north-1, on demand):

| Item                                     | Monthly    |
| ---------------------------------------- | ---------- |
| EC2 t4g.small, 730 h × $0.0172           | $12.56     |
| Public IPv4 (Elastic IP), 730 h × $0.005 | $3.65      |
| EBS gp3 20 GB × $0.0836                  | $1.67      |
| CloudWatch Logs, about 1 GB × $0.54      | $0.54      |
| CloudWatch alarms, 2 × $0.10             | $0.20      |
| ECR, about 1 GB × $0.10                  | $0.10      |
| **Priced total**                         | **$18.72** |

Not priced: custom metrics (3), CodeBuild minutes per deploy, and S3 requests. Budget `feedwatch-monthly` alerts at 80% of $25 actual and 100% forecast. It covers the whole account: a linked account can't activate cost allocation tags, and Feedwatch was the only spend when it was created.

## Resources

| #   | Resource                                                           | Detail                                                                                                                                                                                                     |
| --- | ------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | Budget `feedwatch-monthly`                                         | $25/month; filtered on the `project=feedwatch` cost allocation tag, which must be activated in Billing; emails the owner                                                                                   |
| 2   | SNS topic `feedwatch-alerts`                                       | Email subscription to the owner, who must click the confirmation link                                                                                                                                      |
| 3   | ECR `feedwatch-poller`, `feedwatch-api`                            | Scan on push, keep the last 10 images                                                                                                                                                                      |
| 4   | S3 site bucket                                                     | Private, versioned, public access blocked. Name in `/feedwatch/site/bucket`                                                                                                                                |
| 5   | IAM role `feedwatch-host` and instance profile                     | SSM core, ECR read, read `/feedwatch/*` parameters and the site bucket, write `/feedwatch/*` logs                                                                                                          |
| 6   | IAM role `feedwatch-build`                                         | CodeBuild: push to the two ECR repos, write the site bucket, write `/feedwatch/build` logs                                                                                                                 |
| 7   | Security group `feedwatch-host`                                    | 80 and 443 in from anywhere (Caddy); no SSH                                                                                                                                                                |
| 8   | Elastic IP                                                         | The host's stable address                                                                                                                                                                                  |
| 9   | Log groups `/feedwatch/{poller,api,influxdb,grafana,router,build}` | 14-day retention                                                                                                                                                                                           |
| 10  | SSM parameters                                                     | `/feedwatch/rpc/{ethereum,arbitrum,base}`, `/feedwatch/influx/{token,password}` and `/feedwatch/grafana/admin-password` (SecureString), and `/feedwatch/site/{bucket,url,address}`                         |
| 11  | CodeBuild project `feedwatch-build`                                | arm64, privileged, buildspec [`scripts/aws/buildspec.yml`](../scripts/aws/buildspec.yml)                                                                                                                   |
| 12  | EC2 `feedwatch-host`                                               | t4g.small, Amazon Linux 2023 arm64, 20 GB gp3 encrypted, IMDSv2 required, user data [`scripts/aws/host-bootstrap.sh`](../scripts/aws/host-bootstrap.sh)                                                    |
| 13  | CloudWatch alarms                                                  | `feedwatch-poll-cycle-failed` (EMF metric `Feedwatch/PollCycleFailed`, at least 3 in 5 minutes, or missing data) and `feedwatch-host-status` (EC2 status checks), both to SNS                              |
| 14  | SSM document `feedwatch-deploy`                                    | Optional `Tag` string parameter (default empty). Runs `git pull` in `/opt/feedwatch/platform`, then `deploy.sh` under a lock. Passes `ROLLBACK_TAG` when `Tag` is set. The only thing GitHub Actions can run |
| 15  | IAM user `feedwatch-deployer`                                      | Path `/feedwatch/`; inline policy `feedwatch-deploy-only` (send `feedwatch-deploy` to `project=feedwatch` instances, read results and `/feedwatch/site/url`). Key in the repos' Actions secrets (ADR 0008) |
| —   | CloudFront OAC `feedwatch-web`, function `feedwatch-index`         | Created; the distribution waits on account verification (ADR 0007)                                                                                                                                         |

## The host

- `host-bootstrap.sh` installs Docker and Compose, adds 2 GB of swap, clones this repo to `/opt/feedwatch/platform` and runs `deploy.sh`.
- `deploy.sh`:
  - pulls this repo;
  - writes one env file per service from SSM (`/opt/feedwatch/.env.{influxdb,poller,api,grafana}`, mode 600). Only InfluxDB gets the admin token and its password; Grafana gets its admin password. The API's CORS origin `FEEDWATCH_ALLOWED_ORIGIN` comes from `/feedwatch/site/url`;
  - starts InfluxDB first, and makes sure two bucket-scoped tokens exist: one that reads the `feedwatch` bucket (API and Grafana) and one that reads and writes it (the poller, which also reloads open incidents). They're created once through the InfluxDB CLI, kept in `/opt/feedwatch/influx-tokens.env` (mode 600), and recreated if InfluxDB no longer has them. They never leave the host;
  - syncs the site bucket to `/opt/feedwatch/site`;
  - logs in to ECR;
  - runs `docker compose -f compose.aws.yaml pull && up -d`;
  - prunes Docker build cache down to 3 GB, and fails if the disk is over 85% full, so a filling disk shows up as a failed `Deploy` run.
- [`compose.aws.yaml`](../compose.aws.yaml) runs Caddy (router), the poller, the API, InfluxDB and Grafana. Each logs to its CloudWatch log group through the awslogs driver.
- [`caddy/Caddyfile`](../caddy/Caddyfile) serves the site, `/api/*` and `/grafana*`. `SITE_ADDRESS` comes from `/feedwatch/site/address`: `:80` by default, and the domain once DNS points at the Elastic IP.

## Live check (2026-11-17)

- The first boot built everything on the host in about 29 minutes. The poller then checked 146 feeds per cycle in 554–640 ms, with Ethereum `USUAL` the one failing feed, as locally.
- `/` and `/compare/` return 200, unknown paths return 404, `/api/health` returns `{"status":"ok"}`, and `/grafana/` serves the provisioned dashboard to anonymous viewers.
- EMF metrics reached CloudWatch (fact F-18), and both alarms went `OK`.
- Two deploy bugs were found and fixed live: the 404 status (platform#14), and a stale bind mount after replacing the site directory (platform#15).

## Deploying a change

Every merge to `main` deploys itself ([ADR 0008](adr/0008-github-actions-deploy.md)). When `CI` passes for a push to `main` in any of the four repos, the `Deploy` workflow:

1. sends the SSM document `feedwatch-deploy` to the instance tagged `project=feedwatch`. The document pulls this repo, then runs `scripts/aws/deploy.sh` under `flock /opt/feedwatch/deploy.lock`, so deploys queue rather than overlap;
2. waits for the result and prints the host's output, failing on anything but `Success`;
3. checks `/api/health` (status ok **and** the API commit `deploy.sh` reports) and every page on `/feedwatch/site/url`.

The workflow is `.github/workflows/deploy.yml` in this repo; the other repos call it. It authenticates as the IAM user `feedwatch-deployer`, which may only send that document to that instance and read its results and the site URL. Its key lives in each repo's `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` secrets, set by `scripts/aws/set-deploy-secrets.sh` (`ROTATE=1` for the yearly rotation).

- **Redeploy by hand:** `gh workflow run Deploy --repo ayenisholah/feedwatch-platform`, or, through the AWS MCP, `ssm:SendCommand` with document `feedwatch-deploy`.
- **Build mode:** `/feedwatch/build/mode` selects how the host gets its artefacts. `host` (the default until the CodeBuild quota increase is granted, ADR 0007) builds everything on the host from `main`, in about 4 to 5 minutes. `ecr` uses what CodeBuild published, started with `codebuild:StartBuild` on `feedwatch-build`.
- **Never edit the host's env files (`/opt/feedwatch/.env.*`) by hand:** every deploy rewrites it from SSM. On 2026-11-17 a hand edit for the FR-FW-9 test left every RPC URL dead for about 11 hours. Change the SSM parameter, then deploy.
- **Extra checks:** Grafana `/grafana/api/health`, the poller's `/health` through SSM, and the `feedwatch-poll-cycle-failed` alarm state.

## Automatic rollback

When a deployment changes the running containers and the site then fails the GitHub Actions
smoke check, the `Deploy` workflow rolls back automatically, with no manual step (ADR 0009).

**How it works:**
1. `deploy.sh` tags each release `<platform>-<poller>-<api>` (three 7-character commits)
   and prints three lines the workflow reads from the SSM command output:
   `PREVIOUS_TAG=` (the rollback target), `API_COMMIT=` (the commit `/api/health` must report,
   from the API image's `org.opencontainers.image.revision` label) and `SWITCHING_TO=`
   (printed just before `docker compose up`).
2. The smoke check runs when the deploy succeeded, or when it failed after `SWITCHING_TO`.
   It needs `"status":"ok"` and `"commit":"<API_COMMIT>"` within 200 s.
3. If the smoke check fails, the workflow resends `feedwatch-deploy` with `Tag=<prev>`, which
   runs `deploy.sh` in rollback mode (`ROLLBACK_TAG` set by the SSM document parameter).
4. Rollback mode checks the previous images are on disk, skips the build and starts them.
5. The rollback step then polls `/api/health` for `ok` and the previous release's commit.
6. The InfluxDB volume is never touched; only application containers are replaced. A
   `rollback` event is written to InfluxDB and appears in the **Deployment events** panel.

A deploy that fails before `SWITCHING_TO` (a failed build, for example) changed nothing: the
previous release keeps running, the run reports it, and no rollback is attempted.

**After rollback:**
- `/api/health` returns the previous release's API commit.
- The Actions run is still red (the smoke check failed); the rollback step is green.
- Grafana shows a `rollback` event in the **Deployment events** panel.
- Historical incidents and feed data are intact (InfluxDB volume unchanged).

**Image retention:** `deploy.sh` keeps the last 2 release-tagged images per service within
the 85% disk guard. `/opt/feedwatch/tag.current` and `tag.previous` record the running release
and the rollback target. If no previous image exists (first deploy on this host), automatic
rollback cannot proceed and the workflow reports the gap explicitly.

**Known gaps:** the static site is not versioned, so a rollback keeps the newest
feedwatch-web build. `BUILD=ecr` deploys `:latest` and cannot roll back yet.

## Custom domain and HTTPS

Done on 2026-11-18: `feedwatch.sholaayeni.xyz` has an A record to the Elastic IP, and Caddy holds a Let's Encrypt certificate it renews itself (F-20). HTTP, including the bare IP, redirects to HTTPS. The steps, for a new domain:

1. In Namecheap, add an A record `feedwatch` pointing to the Elastic IP (look it up in the EC2 console or the `/feedwatch/site/url` parameter).
2. Set `/feedwatch/site/address` to `feedwatch.sholaayeni.xyz` and `/feedwatch/site/url` to `https://feedwatch.sholaayeni.xyz`, then redeploy (step 2 above). Caddy obtains the certificate on its own.

## CloudFront later (owner)

Open an AWS Support case asking for CloudFront to be enabled for the account (quote "Your account must be verified before you can add new CloudFront resources"). Once it's enabled, a distribution can front the site bucket (through the existing OAC and index function) and the host for `/api/*` and `/grafana/*`.

## Teardown

Delete in reverse order: alarms, EC2 instance, Elastic IP (release), security group, CodeBuild project, log groups, SSM parameters under `/feedwatch/`, the site bucket (empty it first, including all versions), ECR repositories, IAM roles and instance profile, SNS topic, the budget, and the CloudFront OAC and function.
