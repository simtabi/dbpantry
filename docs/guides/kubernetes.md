# Kubernetes

`MDB_BACKEND=kubernetes` deploys the engines to a Kubernetes cluster with the
Helm chart in [deploy/helm/dbpantry](../../deploy/helm/dbpantry), configured
from the same `.env` as Compose (design.md D-64). `make up`, `make down`,
`make psql`, `make backup`, `make restore` and `make destroy` work the same
way; they reach the databases through `kubectl exec` instead of
`compose exec`.

It works on local clusters (OrbStack, kind, Docker Desktop, Rancher Desktop)
and on real ones. Tested: OrbStack's built-in cluster (Kubernetes 1.35) and
kind 0.33 (all five engines on kind; PG and MySQL on both). A separate
instance home (`MDB_HOME`, as the binary uses) is tested on a live cluster by
check 91: `MDB_VERIFY_K8S_CONTEXT=orbstack make verify CHECKS=91` (any local
context: `kind-*`, `orbstack`, `docker-desktop`, `rancher-desktop`,
`minikube`). It deploys into its own `mdbscratch*` namespace and deletes it.

## Requirements

| Tool | Version | Notes |
|---|---|---|
| kubectl | within one minor version of the cluster | on PATH |
| Helm | 3.x or 4.x | on PATH; tested with 4.3.1 |
| kind | 0.20 or later | only for kind clusters, to load the local images |
| minikube | any | only for minikube clusters; load the images with `minikube image load` (see [Images](#images)) |
| A StorageClass | any `ReadWriteOnce` class | the cluster's default is used unless `MDB_K8S_STORAGE_CLASS` names one |

## Quick start

```bash
# .env
MDB_BACKEND=kubernetes
MDB_K8S_CONTEXT=orbstack          # required: `kubectl config get-contexts`
MDB_PROFILES="pg,mysql"

make build    # the images, as localhost/dbpantry-*; a real cluster needs them pushed (see Images)
make up       # secrets, certs and overrides, then helm upgrade --install --wait
make psql
make backup   # dumps stream through kubectl exec into backups/, as on Compose
```

`MDB_K8S_CONTEXT` has no default on purpose. A backend that deployed to
whatever context happened to be current would, sooner or later, deploy a
development database to production.

| Setting | Default | What it does |
|---|---|---|
| `MDB_K8S_CONTEXT` | none, required | kubeconfig context; `KUBECONFIG` is honoured |
| `MDB_K8S_NAMESPACE` | `COMPOSE_PROJECT_NAME` | namespace, created when missing |
| `MDB_K8S_RELEASE` | `COMPOSE_PROJECT_NAME` | Helm release name |
| `MDB_K8S_STORAGE_CLASS` | the cluster's default | StorageClass of every volume |
| `MDB_K8S_VALUES` | none | extra values files, colon-separated, applied last |
| `MDB_K8S_LOAD_IMAGES` | `auto` | copy local images into the cluster: `auto` on `kind-*` contexts only |
| `MDB_IMAGE_PREFIX` | `localhost` | the name prefix the images are built and run under; set it to your own registry (environment variable, see [Images](#images)) |
| `MDB_K8S_CNPG_READY_TIMEOUT` | `MDB_WAIT_TIMEOUT`, else `600` | seconds `make up` waits for a CloudNativePG Cluster's instances to be ready |

## What `make up` does

1. `scripts/helm-values` renders a values file from `.env`: `MDB_PROFILES`
   enables engines, `MDB_<ENGINE>_VERSION` is the image tag,
   `MDB_<ENGINE>_MEM_LIMIT` and `_CPU_LIMIT` become requests and limits, and
   every variable the engine's Compose service passes is passed the same way,
   resolved the way Compose resolves it (environment, then `.env`, then the
   default). Every value is a double-quoted string.
2. Publishes `secrets/*.txt` as the Secret `dbpantry-secrets` (mounted at
   `/run/secrets`, as Compose bind-mounts it), `certs/<engine>/` plus
   `certs/ca.crt` as `dbpantry-certs-<engine>` (the CA key never leaves the
   checkout), and `overrides/<engine>/` as the ConfigMap
   `dbpantry-overrides-<engine>`. It uses `kubectl apply`, so running it again
   after `make rotate-secrets` updates them. Engine TLS follows
   `MDB_TLS_ENFORCE` (`global.tls.enforce`). Installed without `make up`, the
   chart enforces it by default: each engine then requires its
   `dbpantry-certs-<engine>` Secret and refuses plaintext clients. Set
   `global.tls.enforce=false` to run without certificates.
3. On a kind context, `kind load docker-image` for each locally built engine
   image, under the same prefix the chart runs (`global.imageRegistry`, from
   `MDB_IMAGE_PREFIX`). OrbStack and Docker Desktop share Docker's image store
   already; minikube and a real cluster need the images loaded or pushed first
   (see [Images](#images)).
4. `helm upgrade --install --wait` with that values file and any
   `MDB_K8S_VALUES`.
5. With a CloudNativePG Cluster, waits until `.status.readyInstances` reaches
   `.spec.instances` (`helm --wait` cannot see a custom resource), for at most
   `MDB_K8S_CNPG_READY_TIMEOUT` seconds, and fails with the Cluster's phase if
   it does not get there.

`make down` uninstalls the release and waits for the pods to stop. The
PersistentVolumeClaims stay (`persistentVolumeClaimRetentionPolicy: Retain`),
so `make up` brings the same data back. Only `make destroy` deletes them, with
the same typed confirmation as on Compose, and it keeps the `pitr-*` recovery
volumes unless you add `--include-recovery`.

## Images

No dbpantry image is published to a public registry: the cluster runs the
images `make build` built, named `<prefix>/dbpantry-<engine>:<version>`. The
prefix is `MDB_IMAGE_PREFIX`, `localhost` by default, and `make up` hands it to
the chart as `global.imageRegistry`, so the chart runs exactly what was built.
`imagePullPolicy` is `IfNotPresent`, so an image already in the cluster's store
is used as it is. The old `ghcr.io/simtabi/dbpantry-*` images are frozen
([Release](release.md)), and nothing falls back to them.

Build the images first, on the same architecture as the cluster's nodes:

```bash
make build                       # every image: the engines, cli, caddy, pgbouncer and patroni
```

**kind** loads them for you: on a `kind-*` context `make up` runs
`kind load docker-image` for each image it is about to deploy
(`MDB_K8S_LOAD_IMAGES=auto`). To load one by hand:

```bash
kind load docker-image localhost/dbpantry-pg:17 --name kind   # the cluster of context kind-kind
```

**minikube** shares no image store with your Docker, so load them before
`make up`:

```bash
minikube image load localhost/dbpantry-pg:17
minikube image load localhost/dbpantry-patroni:17     # with the ha profile
```

**Any other cluster** pulls from a registry, so build under your registry's
name, push, and deploy with the same prefix. `MDB_IMAGE_PREFIX` is read from
the environment, not from `.env`:

```bash
export MDB_IMAGE_PREFIX=registry.example.com/team
make build
docker push registry.example.com/team/dbpantry-pg:17
make up
```

`make up` then renders `global.imageRegistry: registry.example.com/team`, and
every dbpantry image in the release carries that prefix. Add the pull secret
with `global.imagePullSecrets` in a values file named by `MDB_K8S_VALUES`.
Installing the chart by hand works the same way:
`helm install dbpantry deploy/helm/dbpantry --set global.imageRegistry=registry.example.com/team ...`.

## What gets deployed

One StatefulSet per enabled engine, with one replica:

| Object | Name | Notes |
|---|---|---|
| Service | `pg`, `mysql`, `mariadb`, `mongodb`, `cassandra` | the Compose service names, so apps use the same host names; `service.prefixWithRelease: true` prefixes them |
| Headless Service | `<release>-<engine>-hl` | stable pod DNS |
| StatefulSet | `<release>-<engine>` | probes are the image healthchecks |
| PVCs | `data-<release>-<engine>-0`, `pitr-<release>-<engine>-0` | `pitr` for PG, MySQL and MariaDB |
| NetworkPolicy | `<release>-dbpantry` | only pods in the namespace, plus `networkPolicy.extraFrom` |
| ServiceAccount | `<release>-dbpantry` | no API token mounted |

The containers run with the same hardening as the Compose services: no
privilege escalation, every capability dropped except the six the init and
the supervisor need (`CHOWN`, `SETUID`, `SETGID`, `DAC_OVERRIDE`, `FOWNER`,
and `KILL` to stop the server, which runs as another user), and the
`RuntimeDefault` seccomp profile. That passes the Pod Security "baseline"
level. It does not pass "restricted", because the images start as root and
drop to the engine's user, exactly as they do under Compose.

## High availability

Add `ha` to `MDB_PROFILES` (with `pg`) and `make up` replaces the single
PostgreSQL StatefulSet with a cluster of `MDB_K8S_HA_REPLICAS` (default 3).
Either way, Service `pg` always points at the primary and `pg-ro` balances
over the replicas, so applications use the same host names as with Compose.
`make backup`, `make psql` and the backup jobs reach the primary.

### Patroni (default)

`MDB_K8S_HA_PROVIDER=patroni` runs the dbpantry-patroni image, which has the
same PostgreSQL and extensions as the standalone engine. Patroni stores the
leader lock in ConfigMaps (`<MDB_HA_CLUSTER_NAME>-leader`, `-config`), so
there is no etcd and no HAProxy. Its namespaced Role can only touch
ConfigMaps, Endpoints, Pods and Services in the release namespace.
`scripts/ha status` shows the members.

`make down` keeps the ConfigMaps with the data. `make destroy` deletes both:
a new cluster on fresh volumes would otherwise wait for a leader that
"already initialised".

### CloudNativePG

`MDB_K8S_HA_PROVIDER=cnpg` renders a CloudNativePG `Cluster` instead. The
operator must already be installed in the cluster, and the chart refuses to
render without it:

```bash
kubectl --context <ctx> apply --server-side -f \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.30/releases/cnpg-1.30.1.yaml
```

The operator owns the pods, failover and its own `<release>-pg-rw/-ro/-r`
Services. The chart adds `pg` and `pg-ro`. Differences from Patroni:

- It runs CloudNativePG's PostgreSQL image (`engines.pg.ha.cnpg.imageName`),
  not dbpantry-pg, so the dbpantry extensions are not in it.
- The superuser password is `secrets/pg_superuser_password.txt`, published as
  the basic-auth Secret `<release>-pg-superuser` from files in a private
  temporary directory, never on a command line. The operator keeps the
  password equal to that Secret, so `make rotate-secrets` republishes it as
  soon as the password changes (check 61; its live half runs only with
  `MDB_VERIFY_KIND_CONTEXT=kind-<name>`, a kind cluster with the operator).
- `make up` returns once every instance is ready, not when Helm is done.
- `make down` hibernates the Cluster (`cnpg.io/hibernation=on`): the pods
  stop and the volumes stay. `make up` wakes it, and `make destroy` deletes
  the Cluster, then its volumes.
- `scripts/ha` is Patroni-only; use `kubectl cnpg status`.

## Scheduled backups

With `backup` in `MDB_PROFILES`, each of pg, mysql and mariadb gets a CronJob
`<release>-backup-<engine>`. It runs daily at `MDB_BACKUP_SCHEDULE` (HHMM, in
`MDB_TZ`), or on the full cron line in `MDB_K8S_BACKUP_SCHEDULE`. The job runs
the same `scripts/backup` as the Compose sidecar against the engine Service.
It writes dumps and `.sha256` files to the claim `<release>-backups-<engine>`
(`MDB_K8S_BACKUP_STORAGE`, default 20Gi), then prunes artifacts older than
`MDB_BACKUP_RETAIN_DAILY` days in that claim only. Files that are not
dbpantry artifacts are never pruned. The job waits up to 2 minutes for the
database port before it starts.

`make up` creates the claims, not the chart (`backup.createClaims: false`).
On storage classes that bind on first use (`WaitForFirstConsumer`, as with
local-path and most cloud classes), a claim the chart owned kept
`helm --wait` waiting for a job that would not run until 03:00. `make down`
and `make destroy` keep the claims, which are recovery volumes like `pitr`.
`make destroy --include-recovery` deletes them too.

Run a backup now, or read one back:

```bash
kubectl -n <ns> create job --from=cronjob/<release>-backup-pg manual-1
make backup ENGINE=pg      # host side: streams into MDB_BACKUP_DIR (environment or .env), else backups/
```

Dumps in the claim stay in the cluster. Copy them off the cluster, for
example with a pod that mounts the claim plus `kubectl cp`, or object storage
of your own.

### Restore checks

With the backup profile, each engine also gets a CronJob,
`<release>-verify-backup-<engine>`, that restores the newest dump of each database
in its claim into a throwaway server and checks that rows came back, as `make
verify-backups` does under Compose (design.md D-120). The server runs inside
the job's own pod, as a native sidecar on an empty data directory with a
password made for that run, so the engine's own server is never touched. It
runs daily at 05:30 (`MDB_K8S_VERIFY_SCHEDULE`), after the backup's deadline,
because both mount the same ReadWriteOnce claim. A failed check is a failed Job,
and raises `backup.verify_failed` when `MDB_ALERT_WEBHOOK_URL` is set.

```bash
dbpantry backup verify     # runs every restore check once and waits for each
```

Encrypted dumps need the age identity, which is kept off the server by default
(D-113). To check them in the cluster, give it a Secret:

```bash
kubectl -n <ns> create secret generic <release>-backup-identity --from-file=identity=keys/backup.age-identity
```

Without it, an encrypted dump fails its check and says why.

## The UIs

With the `ui` profile, the chart runs Adminer, phpMyAdmin (when MySQL or
MariaDB is on) and pgAdmin (when PostgreSQL is), on the images Compose pins.
Each is a `ClusterIP` Service on port 80, covered by the chart's NetworkPolicy:

```bash
kubectl -n <ns> port-forward svc/<release>-pgadmin 8082:80   # then http://127.0.0.1:8082
```

pgAdmin runs in server mode, with its own login: `MDB_PGADMIN_EMAIL` (default
`admin@db.localhost`) and `secrets/pgadmin_password.txt`. Under Compose it is a
desktop app behind the host's loopback in dev, and in server mode under prod; in
a cluster any pod in the namespace can reach it. There is no Caddy: the cluster's ingress controller is the front
door there (see [An Ingress for the UIs](#an-ingress-for-the-uis)).

## Poolers, exporters and Prometheus

The `pooler`, `metrics` and `monitoring` profiles deploy what they deploy under
Compose (design.md D-130), each a Deployment with a `ClusterIP` Service of the
Compose service's name:

| Profile | Deploys | Service |
|---|---|---|
| `pooler` | pgBouncer for PostgreSQL, ProxySQL for MySQL and MariaDB, for each enabled engine | `pg-pooler:6432`, `mysql-pooler:6033`, `mariadb-pooler:6033` |
| `metrics` | the Prometheus exporters; Cassandra serves its own (the JMX agent in its image) | `pg-exporter:9187`, `mysqld-exporter:9104`, `mariadb-exporter:9104`, `mongodb-exporter:9216`, `cassandra-metrics:9404` |
| `monitoring` | Prometheus, scraping those exporters and evaluating `config/prometheus/rules.yml` | `<release>-prometheus:9090` |

`make up` reads each pooler's image, port, bootstrap and settings from the
engine's descriptor and its Compose service, as `gen-compose` does, and points
it at the engine's Service; with `ha`, `pg-pooler` follows the primary through
`pg`. The pgBouncer and `dbpantry-cli` images (MongoDB's exporter) are built
here and loaded into kind like the engines'. Passwords stay in files: each
exporter reads its own as it starts.

ProxySQL copies the server's users when it starts. `project new` for MySQL or
MariaDB restarts its Deployment for you (`kubectl rollout restart`); for a user you create
another way, run `dbpantry pooler sync mysql` (or `mariadb`). pgBouncer looks each login up and
needs nothing.

Prometheus keeps its data in an `emptyDir`; set `MDB_K8S_PROMETHEUS_STORAGE=10Gi`
for a claim. `MDB_PROMETHEUS_RETENTION` and `MDB_PROMETHEUS_SCRAPE_INTERVAL` work
as under Compose. Cassandra's metrics come from the agent in its own image, through
the `cassandra-metrics` Service rather than the engine's own, which a
LoadBalancer may publish (design.md D-131).

## An Ingress for the UIs

Set a host for each UI that should be reachable from outside, and `make up`
renders one Ingress for them:

```bash
# .env
MDB_K8S_INGRESS_HOST_PGADMIN=pgadmin.db.example.com
MDB_K8S_INGRESS_HOST_PROMETHEUS=prometheus.db.example.com
#MDB_K8S_INGRESS_HOST_ADMINER=...  MDB_K8S_INGRESS_HOST_PHPMYADMIN=...
MDB_K8S_INGRESS_CLASS=nginx
MDB_K8S_INGRESS_CONTROLLER_NAMESPACE=ingress-nginx
```

For TLS, set `MDB_K8S_INGRESS_TLS_SECRET` to the name of a `kubernetes.io/tls`
Secret covering the hosts, or let your controller's certificate annotations
provide one.

Only a UI that runs gets a rule, and no database or pooler ever does. A second
NetworkPolicy opens just those pods to the controller's namespace. Basic auth,
IP allow lists and certificates are your controller's: put its annotations
(`ingress.annotations`, for example ingress-nginx's `auth-type` and
`auth-secret`, or cert-manager's `cluster-issuer`) in an `MDB_K8S_VALUES` file.
The UIs carry their own logins as well (pgAdmin's server mode).

## Reaching the databases

Inside the cluster, connect to the Service: `pg.<namespace>.svc:5432`. From
your machine:

```bash
scripts/runtime forward   # kubectl port-forward each engine to 127.0.0.1:MDB_<ENGINE>_HOST_PORT
```

The Services are `ClusterIP`. Set `service.type: LoadBalancer` in an
`MDB_K8S_VALUES` file to publish them, and only with `MDB_TLS_ENFORCE=true`.

## Differences from Compose

- **No Caddy.** An optional Ingress fronts the UIs and Prometheus instead
  ([above](#an-ingress-for-the-uis)), so `prod` is not deployed; `make up`
  names any profile it skips. `make pitr-restore` and `make upgrade`
  need the Compose backend and refuse to run here.
- **No Ingress for the databases.** Their protocols are not HTTP, so an
  Ingress cannot carry them; use a Service of type LoadBalancer, or a TCP route
  in your gateway.
- **No `nofile` ulimit.** Kubernetes cannot set per-container ulimits.
  `MDB_MYSQL_NOFILE` and `MDB_MARIADB_NOFILE` take effect only where the
  container runtime's default allows it; raise the node or runtime default if
  MySQL warns about open files.
- **A crash-looping pod blocks its own fix.** If an engine fails to start and
  you change its settings, a StatefulSet does not replace a pod that never
  became ready. Delete the pod
  (`kubectl delete pod <release>-<engine>-0`) and the new one uses the new
  settings. This is standard StatefulSet behaviour, not specific to dbpantry.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `needs MDB_K8S_CONTEXT` | set it in `.env`; see `kubectl config get-contexts` |
| Helm says `TLS handshake timeout` while kubectl works | the API server name resolves to an IPv6 address that does not answer, and Helm does not fall back to IPv4. Seen with OrbStack's `k8s.orb.local`. Point a kubeconfig context at `https://127.0.0.1:26443` with `tls-server-name: k8s.orb.local`, or, without touching the kubeconfig, export `HELM_KUBEAPISERVER=https://127.0.0.1:26443` and `HELM_KUBETLS_SERVER_NAME=k8s.orb.local` |
| Built `dbpantry-*` images vanish from `docker images` while a local cluster runs | OrbStack and Docker Desktop share Docker's image store with the cluster, and the kubelet deletes unused images when the disk is over its threshold (`kubectl get events --field-selector involvedObject.kind=Node` shows `ImageGCFailed` or `FreedDiskSpace`). Free disk space, then `make build` again; `make verify` rebuilds an image a check needs |
| `ErrImagePull` / `ErrImageNeverPull` on kind or minikube | the image is not in the cluster's store: `make build`, then load it (kind: `make up` does, or `MDB_K8S_LOAD_IMAGES=true`; minikube: `minikube image load`). See [Images](#images) |
| `ErrImagePull` on another cluster | `global.imageRegistry` is `localhost`, which no cluster can pull from: push the images and set `MDB_IMAGE_PREFIX` (see [Images](#images)) |
| `another operation (install/upgrade/rollback) is in progress` | an interrupted `make up` left the release `pending-upgrade`. Run `helm --kube-context <ctx> -n <ns> history <release>`, then `helm ... rollback <release> <last deployed revision>`, and run `make up` again |
| CloudNativePG: `conflict with "kubectl-annotate" ... cnpg.io/hibernation` | a Cluster hibernated by an older dbpantry. Run `kubectl annotate clusters.postgresql.cnpg.io <release>-pg cnpg.io/hibernation-`, then `make up` (current versions do this themselves) |
| HA: a replica logs `no pg_hba.conf entry for replication` | a dbpantry-patroni image from before D-65; rebuild it and delete the pod |
| MongoDB: `Permission denied` on the password file | the chart mounts MongoDB's Secret `0444` because its entrypoint reads it as `mongodb`; keep `engines.mongodb.secretMode` |

## Operators for the other engines

Planned, not built: [Operators](operators.md) (design.md D-67).
