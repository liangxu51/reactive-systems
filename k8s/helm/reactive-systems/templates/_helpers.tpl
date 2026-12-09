{{- define "reactive-systems.labels" -}}
app.kubernetes.io/part-of: reactive-systems
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
imagePullSecrets for pulling app-service images from a real registry (#58)
- empty by default (values.yaml), zero behavior change for the local-
minikube flow where images are built straight into minikube's own Docker
daemon and never need a pull secret. Only CI's ephemeral-cluster smoke test
and a real deploy-target cluster set this, via
--set imagePullSecrets[0].name=....
*/}}
{{- define "reactive-systems.imagePullSecrets" -}}
{{- if .Values.imagePullSecrets -}}
imagePullSecrets:
  {{- toYaml .Values.imagePullSecrets | nindent 0 }}
{{- end }}
{{- end -}}

{{/*
Env vars for the shared app-service Mongo user (see mongodb.yaml/mongo-secret.yaml,
issue #33). SPRING_MONGODB_URI overrides application-docker.properties'
credential-free default via Spring's relaxed env-var binding. MONGO_APP_PASSWORD
must come first in the list so Kubernetes' $(VAR) expansion can reference it.
authSource=admin because the app user is created in the admin db with roles
scoped to reactive-systems, not created inside reactive-systems itself.
*/}}
{{- define "reactive-systems.mongoUriEnv" -}}
- name: MONGO_APP_PASSWORD
  valueFrom:
    secretKeyRef:
      name: mongo-credentials
      key: app-password
- name: SPRING_MONGODB_URI
  value: "mongodb://{{ .Values.mongodb.auth.appUsername }}:$(MONGO_APP_PASSWORD)@{{ .Values.mongodb.serviceName }}:{{ .Values.mongodb.port }}/reactive-systems?replicaSet=rs0&authSource=admin"
{{- end -}}

{{/*
Env vars for the shared HTTP Basic API credential (SEC-001, PR #72) - without
this, Spring Boot's default security auto-config generates a new random
password every boot, logged once and unrecoverable after. Setting these two
env vars overrides that default with a stable identity shared across
order-service/order-service-vt/inventory-service (see MODERNIZATION_BRIEF.md's
target architecture note on a shared operator credential). See
templates/api-secret.yaml for how the password is generated and persisted.
*/}}
{{- define "reactive-systems.apiAuthEnv" -}}
- name: SPRING_SECURITY_USER_NAME
  value: {{ .Values.api.auth.username | quote }}
- name: SPRING_SECURITY_USER_PASSWORD
  valueFrom:
    secretKeyRef:
      name: api-credentials
      key: password
{{- end -}}

{{/*
.NET-flavored equivalent of reactive-systems.mongoUriEnv above, for
order-service-cs - same mongo-credentials Secret/app user/replica set, just
env var names matching .NET's config binder convention (double-underscore
section separator) instead of Spring's relaxed binding, and a connection
string the MongoDB C# driver's MongoUrl.Create can parse the database name
out of directly (see order-service-cs/Program.cs). Still needs
replicaSet=rs0&authSource=admin to actually reach the 3-member replica set
and authenticate as the admin-db-scoped app user, same as the Spring variant.
*/}}
{{- define "reactive-systems.mongoUriEnvDotnet" -}}
- name: MONGO_APP_PASSWORD
  valueFrom:
    secretKeyRef:
      name: mongo-credentials
      key: app-password
- name: Mongo__ConnectionString
  value: "mongodb://{{ .Values.mongodb.auth.appUsername }}:$(MONGO_APP_PASSWORD)@{{ .Values.mongodb.serviceName }}:{{ .Values.mongodb.port }}/reactive-systems?replicaSet=rs0&authSource=admin"
{{- end -}}

{{/*
.NET-flavored equivalent of reactive-systems.apiAuthEnv above, for
order-service-cs - same shared api-credentials Secret/identity, just env var
names matching .NET's config binder convention (ApiAuth:Username/
ApiAuth:Password -> ApiAuth__Username/ApiAuth__Password) instead of Spring's
SPRING_SECURITY_USER_*.
*/}}
{{- define "reactive-systems.apiAuthEnvDotnet" -}}
- name: ApiAuth__Username
  value: {{ .Values.api.auth.username | quote }}
- name: ApiAuth__Password
  valueFrom:
    secretKeyRef:
      name: api-credentials
      key: password
{{- end -}}

{{/*
Readiness and liveness probes for the JVM services (order-service,
order-service-vt, inventory-service), plus the opt-in startupProbe (#136).
Call with (dict "port" <containerPort> "root" $).

The JVM services took 35-53 s to start on minikube, so without a startup
probe the liveness probe must wait long enough for the slowest start, and a
slower one (a busy node, a saturated disk) still gets killed mid-boot and
restarted. With startupProbe.enabled the kubelet runs neither readiness nor
liveness until the startup probe passes, so both drop their initial delays
and liveness can react quickly once the service is up.
*/}}
{{- define "reactive-systems.jvmProbes" -}}
{{- $sp := .root.Values.startupProbe -}}
{{- if $sp.enabled -}}
startupProbe:
  tcpSocket:
    port: {{ .port }}
  periodSeconds: {{ $sp.periodSeconds }}
  failureThreshold: {{ $sp.failureThreshold }}
readinessProbe:
  tcpSocket:
    port: {{ .port }}
livenessProbe:
  tcpSocket:
    port: {{ .port }}
  periodSeconds: {{ $sp.liveness.periodSeconds }}
  failureThreshold: {{ $sp.liveness.failureThreshold }}
{{- else -}}
readinessProbe:
  tcpSocket:
    port: {{ .port }}
  initialDelaySeconds: 15
livenessProbe:
  tcpSocket:
    port: {{ .port }}
  initialDelaySeconds: 30
{{- end }}
{{- end -}}
