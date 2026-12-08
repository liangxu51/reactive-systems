# reactive-systems Helm chart (minikube)

Deploys the full pipeline (Kafka, MongoDB, `order-service`,
`inventory-service`, `shipping-service`, `api-gateway`, `frontend`) to a
local minikube cluster. This chart is the project's only deployment
artifact. Kafka runs Zookeeper-less "KRaft" mode (see "Kafka KRaft
migration" below), so there's no separate Zookeeper component.

> ⚠️ **Demo only — not for production.** These services have no authentication or authorization; `GET /api/orders` exposes all order data (including customer PII) to any caller. Add auth and scope data access before any real deployment.

## 1. Point Docker at minikube and build the images

No registry is used — images are built straight into minikube's own Docker
daemon and referenced with `imagePullPolicy: IfNotPresent`. Because of that,
tag every rebuild with this chart's `appVersion` (bump it in `Chart.yaml`
first) rather than `latest` — with `IfNotPresent`, a node that already
pulled `order-service:latest` once will keep serving that stale image
forever, silently skipping any later rebuild under the same tag.

```bash
minikube start
eval $(minikube docker-env)

mvn clean package -pl order-service,inventory-service,shipping-service

# Bump appVersion in k8s/helm/reactive-systems/Chart.yaml first, then:
TAG=$(grep '^appVersion' k8s/helm/reactive-systems/Chart.yaml | cut -d '"' -f2)
docker build -t order-service:$TAG order-service
docker build -t inventory-service:$TAG inventory-service
docker build -t shipping-service:$TAG shipping-service

# order-service-cs (C#/.NET) is the chart's default enabled order-service
# variant (orderServiceCs.enabled: true) - build it too, or `helm install`
# below schedules a pod for an image that was never built. Unlike the Java
# services, its Dockerfile does its own `dotnet publish` build internally,
# so no separate `dotnet build`/`dotnet publish` step is needed here.
docker build -t order-service-cs:$TAG order-service-cs

cd frontend && npm ci && npm run build && cd ..
docker build -t frontend:$TAG frontend
```

(On Node 17+, `npm run build` fails with `error:0308010C:digital envelope
routines::unsupported` — this Angular 9 project uses a webpack version that
needs OpenSSL's legacy provider: prefix the build with
`NODE_OPTIONS=--openssl-legacy-provider`.)

(To use the Java `order-service` module or its virtual-thread
`order-service-vt` sibling instead of the default `order-service-cs`, also
run `mvn clean package -pl order-service-vt` and
`docker build -t order-service-vt:$TAG order-service-vt` - `order-service`
itself is already built by the `mvn` command above.)

Each service's `image.tag` in `values.yaml` defaults to empty, which falls
back to `Chart.yaml`'s `appVersion` at install/upgrade time. To rebuild just
one service without bumping the chart version, override its tag directly,
e.g. `--set orderService.image.tag=$(git rev-parse --short HEAD)`.

## 2. Install the chart

Since #55, this chart pulls in `kube-prometheus-stack` as a real Helm
dependency (see "Centralized monitoring and alerting" below) - fetch it
first, or `helm install`/`upgrade` fails outright with "found in
Chart.yaml, but missing in charts/ directory":

```bash
helm dependency build k8s/helm/reactive-systems
```

`kube-prometheus-stack`'s own CRDs also need installing once per cluster,
by hand - Helm's automatic CRD-first-install only covers a chart's own
top-level `crds/` directory, not the nested subchart these ship in (see
the ⚠️ callout under "Centralized monitoring and alerting" below for the
full explanation and exact commands), or `helm install`/`upgrade` fails
with `no matches for kind "Prometheus"/... in version
"monitoring.coreos.com/v1", ensure CRDs are installed first`:

```bash
tar xzf k8s/helm/reactive-systems/charts/kube-prometheus-stack-*.tgz -C /tmp
kubectl apply --server-side -f /tmp/kube-prometheus-stack/charts/crds/crds/
```

Installed into its own namespace so it doesn't mix with anything else
already running on the cluster. This installs `order-service-cs` (C#/.NET),
the chart's default enabled order-service variant:

```bash
helm install reactive-systems k8s/helm/reactive-systems \
  --namespace reactive-systems --create-namespace
```

`orderService` (Java), `orderServiceVt` (Java, virtual threads), and
`orderServiceCs` (C#/.NET) are three mutually-exclusive alternatives - each
Deployment's template `fail`s the render if more than one is enabled, since
all three would otherwise consume/produce on the same Kafka topic and Mongo
collection. To run one of the Java variants instead, disable `orderServiceCs`
and enable the one you want:

```bash
# order-service (Java)
helm install reactive-systems k8s/helm/reactive-systems \
  --namespace reactive-systems --create-namespace \
  --set orderServiceCs.enabled=false \
  --set orderService.enabled=true

# order-service-vt (Java, virtual threads)
helm install reactive-systems k8s/helm/reactive-systems \
  --namespace reactive-systems --create-namespace \
  --set orderServiceCs.enabled=false \
  --set orderServiceVt.enabled=true
```

## 3. Reach the app

The frontend calls `order-service`/`inventory-service` through relative
`/api/...` paths, which nginx proxies in-cluster to the `order-service` and
`inventory-service` Services - no port-forwarding needed. Just open the UI:

```bash
minikube service frontend -n reactive-systems
```

If nginx logs `502` on `/api/orders` or `/api/products`, your cluster's
CoreDNS ClusterIP likely differs from the default this chart assumes
(`frontend.dnsResolverIP`, see `values.yaml`) - override it with:

```bash
--set frontend.dnsResolverIP=$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')
```

## Seed product data

`inventory-service` doesn't load `src/main/resources/data.json` on its own
(no `CommandLineRunner`/Mongo import is wired up), so `product` starts out
empty regardless of deployment platform. Seed it once after Mongo comes up:

Mongo requires auth now (see #33), so pull the app user's password out of the
generated Secret first:

```bash
APP_PASSWORD=$(kubectl get secret mongo-credentials -n reactive-systems -o jsonpath='{.data.app-password}' | base64 -d)

kubectl exec -n reactive-systems mongo-db-0 -- mongo "mongodb://reactive-systems-app:${APP_PASSWORD}@localhost:27017/reactive-systems?authSource=admin" --eval '
db.product.insertMany([
  {_id: ObjectId("5edcbfd30717397ae8cfb7f0"), name: "Product A", price: NumberLong(12), stock: 100},
  {_id: ObjectId("5edcbfd30717397ae8cfb7f1"), name: "Product D", price: NumberLong(16), stock: 100}
]);'
```

## Notes

- MongoDB and Kafka Services are named `mongo-db` and `kafka-broker` to
  match the hostnames already baked into each service's
  `application-docker.properties` (the `docker` Spring profile is what the
  Dockerfiles activate) — no code changes needed.
- `mongo-db` runs as a 3-member replica set (`rs0`), started via
  `mongod --replSet rs0` and initiated by the `mongo-init` sidecar container
  in the `mongo-db-0` pod (see `mongodb.yaml`). This is required because
  `inventory-service` uses reactive MongoDB transactions, which MongoDB only
  allows on a replica set (a plain standalone `mongod`, as in
  `docker-compose.yml`, fails these with `Transaction numbers are only
  allowed on a replica set member or mongos`).
- `mongo-db` uses a PersistentVolumeClaim (`mongodb.persistence` in
  `values.yaml`); disable it for an ephemeral `emptyDir` instead.
- **Auth** (#33): `mongod` runs with `--keyFile` (internal replica-set auth)
  and requires client auth. Credentials are generated once per release into
  the `mongo-credentials` Secret - a `root` admin user and a shared
  least-privilege `reactive-systems-app` user (`readWrite` on the
  `reactive-systems` db only), both created by the `mongo-init` sidecar via
  MongoDB's "localhost exception" the first time `mongo-db-0` comes up. The
  three app services get the app user's password injected via
  `SPRING_MONGODB_URI` (see `_helpers.tpl`/`mongo-secret.yaml`) rather than
  it living in `application-docker.properties`. Retrieve the root password
  with:
  ```bash
  kubectl get secret mongo-credentials -n reactive-systems -o jsonpath='{.data.root-password}' | base64 -d
  ```
- `order-service`, `order-service-vt`, and `order-service-cs` are three
  mutually-exclusive alternatives (only one `orderService*.enabled` may be
  `true` at a time - each Deployment template `fail`s the chart render
  otherwise), mirroring the `order-service` / `order-service-vt` /
  `order-service-cs` docker-compose profiles — all three would otherwise
  consume/produce against the same Kafka topic and Mongo collection.
  `order-service-cs` is the chart's default enabled variant.
- `shipping-service` has no `spring-boot-starter-webflux` dependency (unlike
  the other two services), so it never opens an HTTP port — it's a pure
  Kafka consumer/producer. Its Deployment intentionally has no Service,
  ports, or probes.

## Backups (#36)

A `mongo-backup` CronJob runs `mongodump` against the replica set on the
schedule in `mongodb.backup.schedule` (`values.yaml`, daily at 02:00 by
default), writing a gzip archive per run to the `mongo-backup-data` PVC and
pruning archives older than `mongodb.backup.retentionDays` (default 7) on
every run. It authenticates as a dedicated `reactive-systems-backup` user
scoped to MongoDB's built-in `backup` role - not `readWrite`/root - so a
compromised backup credential can't write or delete application data.

> ⚠️ **Local PVC only, not off-cluster.** This protects against accidental
> deletes, bad writes, or replica-set corruption, but not against losing the
> node/cluster itself - archives live on the same cluster as the data
> they're backing up. Point this at real object storage (S3/GCS/etc.) before
> relying on it anywhere durability actually matters.

Trigger a backup manually instead of waiting for the schedule:

```bash
kubectl create job -n reactive-systems mongo-backup-manual --from=cronjob/mongo-backup
kubectl wait -n reactive-systems --for=condition=complete job/mongo-backup-manual --timeout=120s
```

List available archives:

```bash
kubectl run -n reactive-systems mongo-backup-shell --rm -it --restart=Never \
  --image=mongo:4.4 --overrides='{"spec":{"containers":[{"name":"mongo-backup-shell","image":"mongo:4.4","command":["ls","-la","/backup"],"volumeMounts":[{"name":"backup-data","mountPath":"/backup"}]}],"volumes":[{"name":"backup-data","persistentVolumeClaim":{"claimName":"mongo-backup-data"}}]}}'
```

### Restore runbook

MongoDB's built-in `backup` role (what the CronJob's credential holds) is
read-only by design and can't restore - `mongorestore` needs privileges
(create collections/indexes, bypass document validation) that only the
`restore` role or a full admin has. Rather than granting the automated
backup credential restore power too, this rare, human-triggered action uses
the `root` credential already documented above under Auth (#33):

```bash
ROOT_PASSWORD=$(kubectl get secret mongo-credentials -n reactive-systems -o jsonpath='{.data.root-password}' | base64 -d)
```

Restoring `--drop`s existing collections first, so this is destructive to
whatever's currently in `reactive-systems` - confirm you actually want to
overwrite it before running this against anything but a scratch/disaster-recovery
target:

```bash
kubectl run -n reactive-systems mongo-restore --rm -it --restart=Never \
  --image=mongo:4.4 --overrides='{"spec":{"containers":[{"name":"mongo-restore","image":"mongo:4.4","command":["sh","-c","mongorestore --uri=\"mongodb://root:'"$ROOT_PASSWORD"'@mongo-db:27017/reactive-systems?replicaSet=rs0\\u0026authSource=admin\" --gzip --archive=/backup/ARCHIVE_FILENAME.archive.gz --drop"],"volumeMounts":[{"name":"backup-data","mountPath":"/backup"}]}],"volumes":[{"name":"backup-data","persistentVolumeClaim":{"claimName":"mongo-backup-data"}}]}}'
```

Replace `ARCHIVE_FILENAME.archive.gz` with the archive from the "list
available archives" command above.

## Kafka HA (#40)

`kafka-broker` runs as a 3-replica StatefulSet (not a single Deployment
replica), mirroring `mongo-db`'s fix: each pod derives its `broker.id` and
`advertised.listeners` from its own stable per-pod name (`kafka-broker-0`,
`-1`, `-2`) at container start, rather than one hardcoded identity in
`values.yaml` (see `kafka.yaml`). Losing any one broker pod no longer stalls
every producer/consumer across all three services. Each broker also gets
its own PVC (`kafka.persistence` in `values.yaml`, like `mongodb.persistence`)
so a pod eviction or node drain doesn't wipe its committed log segments -
without that, losing more than one broker around the same time could still
lose data despite the replication settings below.

Two Services back the StatefulSet, not one: `kafka-broker` stays a normal
ClusterIP Service, unchanged from the single-broker version, and is what
`spring.kafka.bootstrap-servers=kafka-broker:9092` talks to. A second,
brand-new `kafka-broker-headless` Service (`clusterIP: None`) exists solely
to give the StatefulSet's pods their per-pod DNS names for
`advertised.listeners`. They're kept separate rather than turning
`kafka-broker` itself headless because `spec.clusterIP` is immutable -
flipping an already-assigned ClusterIP to `None` on `helm upgrade` would
fail the upgrade for any release installed before #40.

`kafka.defaultReplicationFactor` (3) and `kafka.minInsyncReplicas` (2) in
`values.yaml` are broker-level defaults applied to auto-created topics
(`auto.create.topics.enable` is on by default) - this covers the `orders`
topic, since nothing in this repo creates it explicitly. All three services'
Kafka producers also set `spring.kafka.producer.acks=all`, so a produce
blocks until 2 of 3 replicas have the write, not just the leader.

> ⚠️ **Only applies to a fresh topic.** `default.replication.factor` and
> `min.insync.replicas` only take effect when a topic is auto-created -
> upgrading an existing release whose `orders` topic was already created
> with replication factor 1 won't retroactively fix it. Check and fix it up
> manually instead:
>
> ```bash
> kubectl exec -n reactive-systems kafka-broker-0 -- kafka-topics \
>   --bootstrap-server localhost:9092 --describe --topic orders
> ```
>
> If `ReplicationFactor` is still `1`, reassign each partition across all
> three brokers (adjust the partition list to match `--describe`'s output)
> and then raise the topic's `min.insync.replicas`:
>
> ```bash
> kubectl exec -n reactive-systems kafka-broker-0 -- bash -c '
>   cat <<EOF > /tmp/reassign.json
> {"version":1,"partitions":[{"topic":"orders","partition":0,"replicas":[0,1,2]}]}
> EOF
>   kafka-reassign-partitions --bootstrap-server localhost:9092 \
>     --reassignment-json-file /tmp/reassign.json --execute'
>
> kubectl exec -n reactive-systems kafka-broker-0 -- kafka-configs \
>   --bootstrap-server localhost:9092 --entity-type topics --entity-name orders \
>   --alter --add-config min.insync.replicas=2
> ```

## Kafka KRaft migration (#41)

There is no `zookeeper` Deployment/Service in this chart anymore. `kafka-broker`
runs Zookeeper-less "KRaft" mode instead: each broker also acts as a
controller (`KAFKA_PROCESS_ROLES=broker,controller` - a real production
deployment would usually split those into a separate, smaller controller
quorum, but that's unwarranted complexity at 3 nodes) and the cluster
replicates its own metadata log via Raft rather than depending on an
external Zookeeper ensemble - one less stateful dependency, and one less
thing needing its own HA/backup story. The removed docker-compose setup
ran Zookeeper-mode Kafka and was left alone at the time, matching how #40's
broker HA fix also only touched this Helm chart.

A `kafka-cluster-id` ConfigMap (`kafka-cluster-id.yaml`) holds the
cluster's KRaft ID, generated once and persisted across `helm upgrade`
via `lookup` - the same pattern as `mongo-credentials` in
`mongo-secret.yaml`. This has to stay stable forever: once a broker has
formatted its log directory with a given cluster ID, starting it with a
different one makes it refuse to join, since it looks like an entirely
different cluster.

> ⚠️ **Not an in-place upgrade for an existing Zookeeper-mode release.**
> Zookeeper-mode brokers keep no metadata log on local disk at all (it all
> lives in Zookeeper); KRaft-mode brokers require one, formatted fresh via
> `kafka-storage.sh format`. The two are fundamentally incompatible on-disk
> - there's no config flag that converts one into the other in place, and
> this chart doesn't implement Kafka's own early-access ZooKeeper-to-KRaft
> online migration tooling (a much larger undertaking, and overkill for a
> demo project). Upgrading an existing release onto this version requires
> wiping the `kafka-broker` PVCs first, which drops whatever's currently
> in the `orders` topic (any in-flight order events) and `__consumer_offsets`
> (every service's consumer group progress):
>
> ```bash
> helm upgrade reactive-systems k8s/helm/reactive-systems -n reactive-systems  # rolls out the new StatefulSet/ConfigMap first
> kubectl scale statefulset kafka-broker -n reactive-systems --replicas=0
> kubectl delete pvc -n reactive-systems -l app=kafka-broker
> kubectl scale statefulset kafka-broker -n reactive-systems --replicas=3
> ```
>
> Do this during a lull in traffic - there's no way to preserve in-flight
> messages across the cutover.

## Kafka consumer lag monitoring (#44)

`kafka-lag-exporter` (a `Deployment`, see `kafka-lag-exporter.yaml`) polls
each consumer group's committed offsets against the brokers' own
log-end-offsets and exposes the difference as Prometheus metrics on port
8000. This covers every consumer group in the cluster - `orders`,
`orders-vt`, `inventory`, `shipping` - without any app-side changes, which
matters because `shipping-service` has no HTTP port of its own to scrape
(see the note above). `order-service`, `order-service-vt`, and
`inventory-service` additionally expose their own JVM/HTTP metrics at
`/actuator/prometheus` (via `spring-boot-starter-actuator` +
`micrometer-registry-prometheus`), behind the same shared HTTP Basic
credential as every other endpoint on those services.

A bare-bones single-replica `prometheus` `Deployment` originally scraped
both of these and evaluated one alert rule with nowhere to route it -
**replaced by kube-prometheus-stack in #55** (see "Centralized monitoring
and alerting" below), which is where Prometheus/Grafana/Alertmanager now
live in this chart.

Three things worth knowing, found by actually deploying this to a live
cluster rather than just rendering the chart:

- **`kafka-lag-exporter`'s bundled JVM crashes on some hosts without
  `-XX:-UseContainerSupport`** (see `kafkaLagExporter`'s env in
  `kafka-lag-exporter.yaml`) - a JDK bug where cgroup v2 detection NPEs on
  certain container runtime/kernel combinations. Without the flag, the JVM
  process stays alive (looks "Running" to Kubernetes) even though its
  actor system - and the metrics endpoint with it - already crashed on
  startup; the TCP readiness/liveness probes can pass transiently on a
  leftover socket before failing, so this failure mode is easy to miss from
  `kubectl get pods` alone. Check `kubectl logs` for "guardian failed,
  shutting down system" if lag metrics ever go missing.
- **`kafka-lag-exporter.yaml` sets a `checksum/config` pod annotation**
  hashing the values that feed its ConfigMap. Without it, `helm upgrade`
  updates the ConfigMap in place but nothing restarts the pod on that alone,
  so a running pod keeps serving its old config indefinitely after an
  upgrade that only touched `application.conf`.

## Centralized monitoring and alerting (#55)

`prometheus.yaml`'s hand-rolled, single-replica Prometheus (#44) scraped a
couple of targets and evaluated one alert rule with no Alertmanager to route
it anywhere. This issue replaces it with `kube-prometheus-stack` (Prometheus
Operator + Prometheus + Grafana + Alertmanager + kube-state-metrics +
node-exporter), added as this chart's first-ever Helm dependency (see
`Chart.yaml`). Custom scrape targets and alert rules are now expressed as
`ServiceMonitor`/`PrometheusRule` CRDs (`monitoring-servicemonitors.yaml`,
`monitoring-rules.yaml`) instead of hand-editing a `prometheus.yml`
ConfigMap - the Operator picks them up automatically, which is the standard
way any future service in this repo would opt into scraping.

What's scraped:

- Whichever `order-service`/`order-service-vt`/`order-service-cs` variant is
  currently enabled, plus `inventory-service`, via their existing
  `/actuator/prometheus` endpoints (unchanged from #44 for the Java
  variants; `order-service-cs` exposes its own equivalent endpoint at the
  same path), now through a `ServiceMonitor` with `basicAuth` pointed at the
  `api-credentials` Secret instead of a mounted `password_file`. All three
  order-service variants share one Service name and `monitoring:
  order-service` label (see `order-service-cs.yaml`), so this one
  `ServiceMonitor` covers whichever is active with no per-variant
  duplication.
- `kafka-lag-exporter` (#44, consumer-group lag - unchanged).
- `mongodb-exporter` (new) - one `percona/mongodb_exporter` instance
  covering the whole `rs0` replica set (connects via all three per-pod DNS
  names + `replicaSet=rs0`, so it doesn't need to run once per Mongo pod),
  authenticating as a new least-privilege `reactive-systems-monitor` Mongo
  user (`clusterMonitor` role only - see `mongo-secret.yaml`/`mongodb.yaml`'s
  `mongo-init` sidecar).
- `kafka-exporter` (new) - `danielqsj/kafka-exporter` talking the Kafka wire
  protocol directly against the existing `PLAINTEXT` listener, for
  broker-level metrics (under-replicated partitions, broker up/down) that
  `kafka-lag-exporter` doesn't cover.

Alert rules (`monitoring-rules.yaml`), covering the failure modes named in
this issue:

- `KafkaConsumerGroupLagHigh` - migrated unchanged from #44's retired
  `prometheus.yaml`.
- `MongoReplicaSetNoPrimary` - fires when no `rs0` member reports itself as
  `PRIMARY`, the exact `InvalidReplicaSetConfig`-style failure mode this
  issue calls out.
- `KafkaBrokerUnderReplicated` - fires on any sustained under-replicated
  partition.
- Pod restart loops need no custom rule - kube-prometheus-stack's bundled
  `defaultRules` already ships `KubePodCrashLooping`.

No Slack/PagerDuty/email credential exists anywhere in this repo, so
Alertmanager is deployed with a `null` default receiver: firing alerts are
visible in its own UI/API but not pushed anywhere until a real receiver is
configured (`kube-prometheus-stack.alertmanager.config` in `values.yaml`).

> ⚠️ **Install the CRDs manually before the first `helm install`/`upgrade`
> that adds this dependency** - `kube-prometheus-stack` ships its CRDs
> (`Prometheus`, `Alertmanager`, `ServiceMonitor`, `PrometheusRule`, etc.)
> inside a *nested* subchart (`charts/kube-prometheus-stack/charts/crds/
> crds/*.yaml`), and Helm's automatic CRD-first-install mechanism only
> looks at a chart's own top-level `crds/` directory, not
> subcharts-of-subcharts. Confirmed live: both a fresh `helm install` and a
> `helm upgrade` of a pre-existing release failed outright with `no matches
> for kind "Prometheus"/"Alertmanager"/"ServiceMonitor"/"PrometheusRule" in
> version "monitoring.coreos.com/v1", ensure CRDs are installed first` until
> the CRDs were applied by hand:
> ```bash
> helm dependency build k8s/helm/reactive-systems
> tar xzf k8s/helm/reactive-systems/charts/kube-prometheus-stack-*.tgz -C /tmp
> kubectl apply --server-side -f /tmp/kube-prometheus-stack/charts/crds/crds/
> ```
> This is a one-time step per cluster (CRDs are cluster-scoped, not
> per-release) - subsequent `helm upgrade`s against the same cluster don't
> need it repeated.

Reach the UIs with:

```bash
kubectl port-forward -n reactive-systems svc/reactive-systems-kube-prom-prometheus 9090:9090
kubectl port-forward -n reactive-systems svc/reactive-systems-kube-prom-alertmanager 9093:9093
kubectl port-forward -n reactive-systems svc/reactive-systems-grafana 3000:80
```

Grafana's admin password (generated once per release, persisted across
`helm upgrade` the same way as every other credential in this chart - see
`grafana-admin-secret.yaml`):

```bash
kubectl get secret grafana-admin -n reactive-systems -o jsonpath='{.data.admin-password}' | base64 -d
```

A single "reactive-systems overview" dashboard (`grafana-dashboards.yaml`,
auto-loaded via Grafana's ConfigMap sidecar) covers order-pipeline request
rate/latency, consumer lag, and Mongo replica-set state - infra-level
visibility (cluster/pod/node) comes from kube-prometheus-stack's own bundled
dashboards instead of duplicating that here.

> ⚠️ **`serviceMonitorSelectorNilUsesHelmValues`/`podMonitorSelectorNilUsesHelmValues`/`ruleSelectorNilUsesHelmValues`
> must all be `false`** (see `values.yaml`). By default the Operator only
> watches `ServiceMonitor`/`PodMonitor`/`PrometheusRule` objects carrying a
> `release: <kube-prometheus-stack's own release name>` label - the ones in
> this chart's own templates don't carry it. Without these three overrides,
> every custom ServiceMonitor/PrometheusRule above is silently ignored:
> nothing errors, the targets/alerts just never show up.

- **`mongodb_mongod_replset_member_state`/`kafka_topic_partition_under_replicated_partition`
  are the exact metric names as of `percona/mongodb_exporter:0.44` and
  `danielqsj/kafka-exporter:v1.7.0`** - both exporters have changed label
  /metric names across versions before. Confirm against the live
  `/metrics` output (`kubectl port-forward` to the exporter's own Service
  port, then `curl`) after any image bump, the same "don't trust an
  unverified metric name" discipline as everywhere else in this file.
- **This chart's resource footprint grew substantially once
  `kube-prometheus-stack`/`loki-stack` were added on top of the existing
  3-broker Kafka cluster, 3-member Mongo replica set, and app services.**
  Confirmed live on an 8-CPU minikube profile with the docker driver's
  memory limit set to ~11.4GB: bringing everything up together (a `helm
  upgrade` of an existing release, so every pod restarts/rolls at once
  rather than staggering) pushed memory to ~75% of that limit and load
  average to ~22, which was enough to destabilize `kafka-broker` StatefulSet
  pods - one had its container sandbox killed outright ("Pod sandbox
  changed, it will be killed and re-created"), and a second was killed by
  its own liveness probe mid-JVM-startup before it had a chance to bind its
  port. Both recovered cleanly on their own PVC once memory pressure eased
  (down to ~55%) - no data loss, just a rough few minutes during the
  transition. `minikube start --memory=16g --cpus=6` (or similar - use
  whatever headroom your machine has) is a safer floor for this chart's
  footprint than whatever default or pre-#55 allocation you were running
  with.

## Distributed tracing across the Kafka saga (#46)

`order-service`/`order-service-vt`/`order-service-cs` (whichever is
enabled), `inventory-service`, and `shipping-service` all export spans to a
single `jaeger` all-in-one Deployment (see `jaeger.yaml`) over OTLP -
`order-service-cs` does this via the OpenTelemetry .NET SDK's own OTLP
exporter rather than Spring's, but targets the same `jaeger` Service.
Nothing hand-wires the trace context through the "orders" record's headers
for the Java services - Spring Kafka's built-in
Observation support does it automatically once
`spring.kafka.template.observation-enabled` /
`spring.kafka.listener.observation-enabled` are on, because
`micrometer-tracing-bridge-otel` is on the classpath. That's what makes a
single order's journey - `order-service` publishes `INITIATION_SUCCESS` ->
its own consumer republishes `RESERVE_INVENTORY` -> `inventory-service`
consumes and publishes `INVENTORY_SUCCESS` -> back through `order-service`
to `shipping-service` and so on - show up as one connected trace instead of
requiring the order ID to be grepped across three separate log streams.

Reach the UI with:

```bash
kubectl port-forward -n reactive-systems svc/jaeger 16686:16686
```

Then open `http://localhost:16686`, pick a service (`order-service` for the
Java variants, `order-service-cs` if that's the enabled variant - its OTel
`service.name` resource attribute differs from the Kubernetes Service name
it shares with the Java variants - plus `inventory-service` and
`shipping-service`), and look for a trace with spans from more than one of
them - that's a saga crossing the Kafka topic.

This module (Spring Boot 4.0.7) turned out to have moved or renamed almost
everything tracing-related since the Spring Boot 3.x docs most guides are
written against, and every one of the following was found only by actually
deploying and checking Jaeger's `/api/services` / `/api/traces`, not by
reading logs or rendering the chart:

- **`spring-boot-starter-actuator` no longer pulls in tracing
  autoconfiguration at all**, and the module that does
  (`spring-boot-micrometer-tracing`) *itself* only wires a `NoopTracer` -
  the OTel bridge and `OtlpTracingAutoConfiguration` live in a further split,
  `spring-boot-micrometer-tracing-opentelemetry` (see each service's
  `pom.xml`). Skipping it produces no error and no log line; spans just
  silently go to a tracer that discards them, and Jaeger's `/api/services`
  stays permanently empty.
- **`management.otlp.tracing.endpoint` is deprecated (`level: error`) as of
  Boot 4.0.0** in favor of
  `management.opentelemetry.tracing.export.otlp.endpoint` - the old key
  isn't rejected or warned about, it's just silently unbound, so the
  exporter falls back to its own `localhost:4318` default instead of
  reaching the in-cluster `jaeger` Service. `actuator/beans` was what
  actually surfaced this (the exporter beans were present and correctly
  configured except for the endpoint).
- **`spring.reactor.context-propagation` defaults to `limited`, and `full`
  isn't a valid value in this version** (only `AUTO`/`LIMITED` - `full` fails
  binding at startup with a clear error, at least). `limited` doesn't bridge
  Micrometer's ThreadLocal-based Observation across the thread hops
  `order-service`/`inventory-service`/`shipping-service` all have between
  their WebFlux/`@KafkaListener` entry point, the reactive Mongo driver's own
  callback threads, and the eventual Kafka send - without `auto`, every
  producer span showed up in Jaeger as its own disconnected root trace
  instead of a child of whatever triggered it.
- **The hand-built `kafkaListenerContainerFactory` bean each service defines
  for dead-letter routing (#19) bypasses Spring Boot's property-driven
  configuration entirely.** `spring.kafka.listener.observation-enabled=true`
  has zero effect on a factory built with `new
  ConcurrentKafkaListenerContainerFactory<>()` directly - no consumer-side
  span is ever created, with no error anywhere. Fixed by injecting Boot's own
  `ConcurrentKafkaListenerContainerFactoryConfigurer` and calling
  `configurer.configure(factory, consumerFactory)` before applying the
  custom error handler and concurrency (see `KafkaConsumerConfig.java` in
  each service).
- **Without `spring.application.name` set, every pod's spans report
  `service.name=unknown_service`** (OTel's SDK-level default) - the trace
  itself is still correctly linked end-to-end once the above are fixed, but
  Jaeger can't tell which span came from which service, which defeats most
  of the point. One line per service (`spring.application.name=order-service`
  etc. in `application.properties`) fixes it.

## Structured, correlated logging (#47)

Prometheus metrics were already covered by #44 (`spring-boot-starter-actuator`
+ `micrometer-registry-prometheus` on `order-service`, `order-service-vt`, and
`inventory-service` - `shipping-service` still has no HTTP port, still
covered by `kafka-lag-exporter` instead), so this issue's remaining scope was
just the logging half: switch console output to structured JSON and
correlate every log line by order ID and trace ID.

All four services set `logging.structured.format.console=ecs` (Elastic
Common Schema, one of Spring Boot's built-in formats - no extra dependency).
Every line now looks like:

```json
{"@timestamp":"...","log":{"level":"INFO","logger":"com.baeldung.async.consumer.OrderConsumer"},"service":{"name":"order-service",...},"message":"Order received to process: ...","traceId":"...","spanId":"...","orderId":"6a7cc251dded54710494b0a9","ecs":{"version":"8.11"}}
```

`traceId`/`spanId` come for free once `micrometer-tracing` is on the
classpath (#46) - Boot's ECS formatter picks up whatever Micrometer's
current span put in MDC automatically. `orderId` doesn't have an equivalent
automatic source, so each service's `OrderConsumer.consume()` (and, for
`order-service`, the point in `OrderService.createOrder()` where a new
order's ID first becomes known) sets it explicitly via
`MDC.putCloseable("orderId", ...)`. The result: `kubectl logs | grep
<order-id>` (or Loki's field filter, see "Centralized logging" below)
returns every line touching that order, from every service, without
correlating by eyeballing free-text order IDs across three separate log
streams.

Getting the correlation to actually reach every line - not just the first,
synchronous one - took another live-deployment-only bug:

- **`spring.reactor.context-propagation=auto` (#46) bridges Micrometer's
  Observation across Reactor's thread hops, but it does NOT bridge MDC**,
  despite `io.micrometer:context-propagation` shipping a
  `Slf4jThreadLocalAccessor` seemingly built for exactly this. Registering it
  with `ContextRegistry.getInstance().registerThreadLocalAccessor(...)`
  didn't error and didn't help either: confirmed live, `orderId` set once
  before `.subscribe()` was reliably missing from every line the
  `.subscribe()`/`.doOnSuccess()`/`.doOnError()` callbacks below it emitted -
  including on `doOnSuccess`, a proper Reactor operator, not just the
  terminal `subscribe()`. The fix that actually worked (verified by grepping
  raw JSON output for a real order ID across all three services, zero
  missing fields): drop the propagation-based approach entirely and call
  `MDC.putCloseable("orderId", ...)` again inside every single callback that
  logs, using the order ID captured in the enclosing closure rather than
  relying on it being inherited from anywhere.

## Centralized logging (#54)

Before this, logs only existed as ephemeral container stdout, one pod at a
time via `kubectl logs` - no aggregation, retention, or full-text search
across the fleet. This issue adds `loki-stack` (single-binary Loki + a
Promtail `DaemonSet`) as this chart's second Helm dependency (see
`Chart.yaml`), tailing every pod's stdout cluster-wide by default.

Loki was picked over an ELK/EFK stack for two reasons specific to this
repo: logs are already flat ECS JSON (#47), so Promtail needs only a
trivial `json` pipeline stage - no grok/regex parsing, the kind of thing
Elasticsearch's ingest-pipeline machinery would otherwise be solving for a
problem that doesn't exist here - and #55 already brought in Grafana as
this chart's one dashboard UI, so Loki plugs into it as a second
datasource rather than standing up a whole separate Kibana.

Promtail's pipeline stage (`values.yaml`'s `loki-stack.promtail.config.
snippets.pipelineStages`) parses each JSON log line and promotes `service`
(from `service.name`) and `level` (from `log.level`) to Loki labels, so
they're filterable without a full-text scan; `traceId`, `spanId`, and
`orderId` stay as parsed fields (see the ECS log shape in "Structured,
correlated logging" above), queryable via LogQL's `| json` pipe. Loki
retains logs for 7 days (`table_manager.retention_period`), matching the
`mongodb.backup.retentionDays` precedent elsewhere in this chart rather
than picking an arbitrary new number.

Loki **self-registers** as a datasource on the one Grafana from #55: the
`loki-stack` subchart creates a ConfigMap labeled `grafana_datasource: "1"`
(`grafana.sidecar.datasources.enabled`, on by default in that subchart),
which kube-prometheus-stack's Grafana sidecar auto-discovers the same way
it auto-discovers `ServiceMonitor`/`PrometheusRule` objects for scraping
and alerting - no manually-configured datasource needed, and a
manually-added one would just create a duplicate (confirmed via `helm
template` while building this). `loki-stack.grafana.enabled` stays `false`
so loki-stack's own bundled Grafana never gets installed alongside it.

Reach Loki directly (mostly for debugging the pipeline itself - normal use
is through Grafana's Explore view once port-forwarded per #55 above):

```bash
kubectl port-forward -n reactive-systems svc/reactive-systems-loki 3100:3100
```

Example LogQL query for one order's full cross-service trail, replacing the
`kubectl logs | grep <order-id>` from #47 above:

```logql
{service=~"order-service|inventory-service|shipping-service"} | json | orderId="<order-id>"
```

The same two-Grafana-sidecars mechanism this section relies on is worth
calling out explicitly: **this only works because kube-prometheus-stack's
Grafana ships `sidecar.datasources.enabled: true` by default.** If that's
ever turned off, Loki's ConfigMap keeps rendering but silently stops being
picked up - same "no error anywhere" failure shape as the
`serviceMonitorSelectorNilUsesHelmValues` gotcha in #55 above.

> ⚠️ **`loki-stack` is deprecated upstream** (Grafana Labs points new
> deployments at the standalone `loki` chart's single-binary mode plus a
> separate `promtail`/`grafana-agent` chart instead). Still functional and
> the simplest fit for this chart's local-minikube scope as of this issue,
> but a future dependency bump may need to migrate off it rather than just
> bumping the version pin.

## CI/CD pipeline (#58)

Before this, deploys were entirely manual: `mvn package`, `docker build`,
`helm upgrade` run by hand from a laptop, no automated pipeline, no
deployment audit trail, no automated rollback - exactly how every image in
this repo has been built and every release installed so far (see "Point
Docker at minikube and build the images" above). `.github/workflows/ci.yml`
already ran `mvn -B test` and `npm run build` on every push/PR; this issue
extends it with three more jobs rather than adding a separate workflow file,
so `needs:` dependencies on the existing `java-tests`/`frontend-build` jobs
stay simple.

**`build-and-push`** (`needs: [java-tests, frontend-build]`, push to
`master` only - never on PRs) packages the four Java services
(`mvn -DskipTests package` - tests already ran in `java-tests`), then builds
and pushes all five images to `ghcr.io/<this repo>/<service>`, tagged with
the git SHA (a real unique tag per build - closes the exact gap
`values.yaml`'s own comment flags about `imagePullPolicy: IfNotPresent`
silently serving a stale cached image forever under a reused tag) plus a
`:latest` tag for convenience. Each image is then scanned with Trivy,
**report-only** (`exit-code 0`) - there's no existing lint/scan gate
anywhere else in this repo to calibrate a hard-fail severity threshold
against yet, and this repo's base images (`eclipse-temurin`, `nginx`)
haven't been triaged for known CVEs.

**`deploy-smoke-test`** (`needs: build-and-push`) spins up an ephemeral
[kind](https://kind.sigs.k8s.io/) cluster inside the CI job itself and
`helm upgrade --install`s this chart into it, pointed at the images
`build-and-push` just pushed. This is deliberately how "deploy" is answered
here: this chart's own `Chart.yaml` says "intended for local minikube use,"
and there is no cloud cluster, no `KUBECONFIG` secret, and no persistent
target environment configured anywhere in this repo - a GitHub-hosted
runner can't reach a laptop's minikube. `--atomic --wait --timeout 5m` is
the entire "rollback on failed health checks" mechanism, with zero custom
scripting: `--wait` blocks on the readinessProbes every Deployment/
StatefulSet already has, `--atomic` rolls the release back automatically if
they don't pass in time, and a failed `helm upgrade --atomic` exits
non-zero, failing the job - that failure *is* the deploy gate. One
follow-up curl smoke-checks `order-service`'s `/actuator/health` through
the cluster network, proving the deploy actually serves traffic, not just
that a TCP probe passed on an otherwise-unresponsive socket.

**`deploy-target`** (`needs: deploy-smoke-test`, gated on
`secrets.KUBE_CONFIG` being set) does the same `helm upgrade --install
--atomic --wait` against whatever a real `KUBECONFIG` points at, with a
longer timeout (a real cluster's first pull of five unfamiliar images plus
MongoDB's replica-set bootstrap both take longer than a warm kind cluster).
**This job always skips today** - no `KUBE_CONFIG` secret exists in this
repo, which is expected, not a bug. It exists so that wiring up a real
target later is "add one repo secret," not "write a new job." This is also
where the production overlay hooks in: #148 adds
`-f k8s/helm/reactive-systems/values-prod.yaml` to this job's
`helm upgrade` (see "Production overlay" below).

To activate real deploys, add a repo secret named `KUBE_CONFIG` containing
a base64-encoded kubeconfig for the target cluster:

```bash
kubectl config view --raw | base64 -w0 | gh secret set KUBE_CONFIG
```

- **GHCR packages default to private.** Since `deploy-smoke-test` needs to
  pull the images it just pushed right back down into a brand-new cluster
  in the same run, both deploy jobs explicitly create a
  `kubectl create secret docker-registry ghcr-pull` using the workflow's own
  `GITHUB_TOKEN` rather than relying on a manual "make the package public"
  step - this is also the same mechanism that makes a real external cluster
  (`deploy-target`) work without any different setup.
- **This proves the mechanism, not a true "revert an already-good release"
  rollback.** `deploy-smoke-test` runs against a fresh kind cluster every
  time, so every deploy there is a first install - `--atomic` genuinely
  reverts on a failed *upgrade* of an already-Ready release, but that
  specific scenario isn't exercised by this pipeline yet.

## Production overlay and the prod-like cluster (#59)

Production behaviour is opt-in, layered over the defaults by
`values-prod.yaml` (epic #131):

```bash
helm upgrade --install reactive-systems . -f values-prod.yaml
```

`values.yaml` alone stays the tutorial/dev configuration. Every key the
overlay sets must also exist in `values.yaml`, with a default that keeps
today's behaviour, and the CI Helm guardrail (#132,
`.github/workflows/helm-guardrail.yml`) enforces both halves of that on
every PR:

- it fails any PR that changes the **default** render, unless the PR has
  the `render-change-approved` label;
- it renders **with** `values-prod.yaml` and validates the result with
  `kubeconform -strict`.

To preview what the guardrail compares, run `k8s/ci/render-chart.sh .` and
`k8s/ci/render-chart.sh . -f values-prod.yaml` from the repository root.
The overlay starts empty: each overlay issue adds its own commented block,
and the file's header lists them in order.

### The prod-like cluster

Overlay changes are verified on a second minikube cluster, `prod-like`,
which has what production needs and the dev cluster lacks:

| Component | Why |
|---|---|
| Calico CNI | minikube's default CNI ignores NetworkPolicy (#56); Calico enforces it |
| Envoy Gateway | a Gateway API implementation (with the Gateway API CRDs) for the edge (#52) |
| cert-manager | issues the edge's TLS certificates (#52) |

```bash
k8s/prod-like/up.sh                    # create or start it, install the add-ons
skaffold run --kube-context prod-like  # build and deploy the chart + values-prod.yaml
minikube delete -p prod-like           # tear it down
```

`up.sh` pins the Kubernetes, Envoy Gateway and cert-manager versions and is
safe to re-run. It defaults to 6 CPUs and 12 GB of memory; override with
`CPUS=4 MEMORY=10g k8s/prod-like/up.sh`.

- **Select it with `--kube-context prod-like`, not `-p prod-like`.** The
  context activates the `prod-like` profile, which adds `values-prod.yaml`.
  Skaffold chooses its cluster, and which minikube Docker daemon to build
  into, only from `--kube-context` or kubectl's current context. A
  `kubeContext` set inside a profile is ignored for that choice, so
  `-p prod-like` alone builds into and deploys onto whatever cluster kubectl
  currently points at. The profile's pre-deploy hook refuses any context
  other than `prod-like`, so that mistake stops before anything deploys.
- **Your kubectl context is left alone.** `minikube start -p` switches the
  current context to the new cluster, and `up.sh` switches it back, so
  `skaffold dev` and plain `kubectl` keep targeting the dev cluster.
- **Stop the dev cluster while you use this one** (`minikube stop`; start it
  again later with `minikube start`). Each cluster runs the full stack, and
  Mongo, Kafka, etcd, Prometheus and Loki all write and fsync to disk, most
  heavily during a fresh install. On a spinning disk, two clusters at once
  saturate it (seen: 99.6% disk utilization, a load average near 30 from
  processes waiting on I/O, CPU mostly idle). The symptom is pods stuck in
  `CreateContainerError` with "failed to create pod sandbox: operation
  timeout", and Helm failing on whichever resource it waits on first,
  typically the `kube-prom-admission-patch` Job.
- **Expect a slow first install.** Even alone, a cold install of the full
  stack keeps a spinning disk busy for a while: liveness probes can restart
  Kafka and Mongo pods once or twice, and Skaffold may report the deploy as
  failed on the first container exit. If `skaffold run` fails that way, wait
  for the pods to settle (`kubectl --context prod-like get pods -n
  reactive-systems -w`) before judging the deploy.
- **Raise the host's inotify limits first (Linux).** Two clusters on one
  machine exceed the default `fs.inotify.max_user_instances` of 128, and
  the symptom is far from the cause: kube-proxy exits with "too many open
  files", so Service IPs don't route and Calico times out reaching
  `10.96.0.1`. `up.sh` checks this and stops with the fix:

  ```bash
  sudo sysctl -w fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288
  ```

  To keep them across reboots, put both settings in a file under
  `/etc/sysctl.d/`.

## Fixed: shipping-service Order.shippingDate bug

Previously, once an order reached `PREPARE_SHIPPING`, `shipping-service`
could fail to publish `SHIPPING_SUCCESS`/`SHIPPING_FAILURE` back to Kafka
with an `InvalidDefinitionException` on `Order.shippingDate`. The root
cause turned out to be more than a missing Jackson module: `shipping-service`'s
duplicated `Order.shippingDate` was typed `java.time.LocalDate` while
`order-service`'s copy is `java.util.Date` — once a real value flowed
through, the type mismatch broke deserialization on the `order-service`
side and permanently wedged its Kafka consumer, not just this one order.
Fixed in PR #12 by aligning both services' wire-facing type to `Date`.
See `analysis/ASSESSMENT.md` Technical Debt #12 for the full writeup.
