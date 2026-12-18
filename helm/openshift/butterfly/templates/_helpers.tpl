{{/* ---- names and labels ------------------------------------------------- */}}

{{- define "butterfly.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Release name, or fullnameOverride. Worker names add `-worker-<class>`
     (up to 22 characters), so the base is kept to 40. */}}
{{- define "butterfly.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 40 | trimSuffix "-" -}}
{{- else if contains (include "butterfly.name" .) .Release.Name -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "butterfly.name" .) | trunc 40 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "butterfly.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "butterfly.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: butterfly
{{- end -}}

{{/* Selector labels for one component: pass (dict "ctx" $ "component" "server"). */}}
{{- define "butterfly.selectorLabels" -}}
app.kubernetes.io/name: {{ include "butterfly.name" .ctx }}
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{- define "butterfly.componentLabels" -}}
{{ include "butterfly.labels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{- define "butterfly.serviceAccountName" -}}
{{- printf "%s-%s" (include "butterfly.fullname" .ctx) .component -}}
{{- end -}}

{{/* ---- image -------------------------------------------------------------- */}}

{{- define "butterfly.image" -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository .Values.image.tag -}}
{{- end -}}
{{- end -}}

{{/* ---- environment -------------------------------------------------------- */}}

{{/* OTEL_RESOURCE_ATTRIBUTES: the deployment's attributes, which the app
     leaves to a collector, set here so they are there either way. */}}
{{- define "butterfly.otelResourceAttributes" -}}
{{- $attrs := merge (deepCopy .Values.otel.resourceAttributes) (dict "deployment.environment.name" .Values.butterfly.environment "datafold.deployment" (include "butterfly.fullname" .)) -}}
{{- $pairs := list -}}
{{- range $k := keys $attrs | sortAlpha -}}
{{- $pairs = append $pairs (printf "%s=%s" $k (get $attrs $k)) -}}
{{- end -}}
{{- join "," $pairs -}}
{{- end -}}

{{/* Plain env shared by every role, as a map. extraEnv wins over everything,
     otel.env over the chart's OTEL_* values. */}}
{{- define "butterfly.envCommonMap" -}}
{{- $env := dict
  "DATAFOLD_HOST" (printf "https://%s" .Values.butterfly.hostname)
  "DATAFOLD_ENFORCE_HTTPS" "true"
  "DATAFOLD_FORWARDED_ALLOW_IPS" .Values.butterfly.forwardedAllowIps
  "DATAFOLD_ENV" .Values.butterfly.environment
  "DATAFOLD_LOG_LEVEL" .Values.butterfly.logLevel
  "OTEL_RESOURCE_ATTRIBUTES" (include "butterfly.otelResourceAttributes" .)
-}}
{{- if .Values.butterfly.sudo -}}
{{- $_ := set $env "DATAFOLD_SUDO_ALLOWED_EMAILS" (join "," .Values.butterfly.sudo.allowedEmails) -}}
{{- end -}}
{{- if .Values.otel.endpoint -}}
{{- $_ := set $env "OTEL_EXPORTER_OTLP_ENDPOINT" .Values.otel.endpoint -}}
{{- end -}}
{{- if .Values.writableHome.enabled -}}
{{- $_ := set $env "HOME" .Values.writableHome.path -}}
{{- end -}}
{{- range $k, $v := .Values.otel.env -}}
{{- $_ := set $env $k (toString $v) -}}
{{- end -}}
{{- range $k, $v := .Values.butterfly.extraEnv -}}
{{- $_ := set $env $k (toString $v) -}}
{{- end -}}
{{- toYaml $env -}}
{{- end -}}

{{/* env: for one role. Pass (dict "ctx" $ "extra" (dict ...)). The role's
     own values come after the common ones and win. */}}
{{- define "butterfly.env" -}}
{{- $ctx := .ctx -}}
{{- $env := include "butterfly.envCommonMap" $ctx | fromYaml -}}
{{- range $k, $v := .extra -}}
{{- if not (hasKey $ctx.Values.butterfly.extraEnv $k) -}}
{{- $_ := set $env $k (toString $v) -}}
{{- end -}}
{{- end -}}
{{- range $k := keys $env | sortAlpha }}
- name: {{ $k }}
  value: {{ get $env $k | quote }}
{{- end }}
{{- $s := $ctx.Values.secrets }}
- name: DATAFOLD_DATABASE_URL
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.databaseUrl | quote }} }
- name: DATAFOLD_DB_ENCRYPTION_KEY
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.encryptionKey | quote }} }
- name: DATAFOLD_INSTALL_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.installPassword | quote }} }
{{- if $ctx.Values.butterfly.sudo }}
- name: DATAFOLD_SUDO_GOOGLE_CLIENT_ID
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.sudoGoogleClientId | quote }} }
- name: DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.sudoGoogleClientSecret | quote }} }
{{- end }}
{{- if $ctx.Values.otel.headersFromSecret }}
- name: OTEL_EXPORTER_OTLP_HEADERS
  valueFrom:
    secretKeyRef: { name: {{ $s.existingSecret | quote }}, key: {{ $s.keys.otelHeaders | quote }} }
{{- end }}
{{- end -}}

{{/* ---- pod pieces --------------------------------------------------------- */}}

{{/* ---- cells ---------------------------------------------------------------- */}}

{{/* "true" when this worker class builds cells: cells.enabled, and the class's
     own `cells` when it sets one, else whether it serves a queue whose work
     runs in a cell (`orchestration`: agent environments run on the class that
     serves it; `thunderbolt` and `ci`: agent runs, quality gates, hooks and
     custom tools). A class with no queues serves every queue. Pass
     (dict "ctx" $ "worker" $w). */}}
{{- define "butterfly.workerCells" -}}
{{- $w := .worker -}}
{{- if (.ctx.Values.cells | default dict).enabled -}}
{{- if and (hasKey $w "cells") (not (kindIs "invalid" $w.cells)) -}}
{{- if $w.cells }}true{{ end -}}
{{- else if not $w.queues -}}
true
{{- else -}}
{{- $names := list -}}
{{- range $e := splitList "," $w.queues -}}
{{- $names = append $names (first (splitList ":" (trim $e))) -}}
{{- end -}}
{{- if or (has "orchestration" $names) (has "thunderbolt" $names) (has "ci" $names) }}true{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* The SCC the cell classes run under: cells.scc, or the mode's own. */}}
{{- define "butterfly.cellsScc" -}}
{{- if .Values.cells.scc -}}
{{- .Values.cells.scc -}}
{{- else if eq (toString .Values.cells.mode) "custom-scc" -}}
butterfly-cells
{{- else -}}
nested-container
{{- end -}}
{{- end -}}

{{/* "true" when the cell classes run in a pod user namespace (mode
     nested-container). With custom-scc they keep the host's user namespace
     and the project's UID, and run under a ServiceAccount of their own. */}}
{{- define "butterfly.cellsUserNamespace" -}}
{{- if ne (toString .Values.cells.mode) "custom-scc" }}true{{ end -}}
{{- end -}}

{{/* The ServiceAccount of a cell class: the worker's, or with custom-scc
     `<fullname>-worker-cells`, the only account that may use that SCC.
     The SCC asks nothing a restricted-v2 pod lacks, and has no capability
     to add, so OpenShift ranks it before restricted-v2 for any pod of an
     account that may use it: a shared account would put the other worker
     classes under it too. */}}
{{- define "butterfly.cellsComponent" -}}
{{- if include "butterfly.cellsUserNamespace" . }}worker{{ else }}worker-cells{{ end -}}
{{- end -}}

{{/* "true" when any worker class builds cells. */}}
{{- define "butterfly.anyCells" -}}
{{- $ctx := . -}}
{{- $any := false -}}
{{- range $class, $w := .Values.butterfly.workers -}}
{{- if and $w (include "butterfly.workerCells" (dict "ctx" $ctx "worker" $w)) -}}
{{- $any = true -}}
{{- end -}}
{{- end -}}
{{- if $any }}true{{ end -}}
{{- end -}}

{{/* No runAsUser, runAsGroup or fsGroup: the SCC assigns them from the
     namespace's range. What is left is what restricted-v2 requires anyway.
     The one exception is a worker that builds cells (cellPodSecurityContext). */}}
{{- define "butterfly.podSecurityContext" -}}
runAsNonRoot: true
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* "true" unless readOnlyRootFilesystem is false. Stored values of a release
     from a chart before the key (`helm upgrade --reuse-values`) have none:
     the default, true. Not `default true`, which turns an explicit false
     into true. */}}
{{- define "butterfly.readOnlyRoot" -}}
{{- if ne (toString .Values.readOnlyRootFilesystem) "false" }}true{{ end -}}
{{- end -}}

{{- define "butterfly.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: {{ include "butterfly.readOnlyRoot" . | eq "true" }}
runAsNonRoot: true
capabilities:
  drop: ["ALL"]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* A worker that builds cells in mode nested-container runs in a user
     namespace (`hostUsers: false`) under its SCC, which needs a UID in its
     own range: the image's user. In mode custom-scc the pod keeps the
     project's UID (podSecurityContext); its SCC sets the SELinux type. */}}
{{- define "butterfly.cellPodSecurityContext" -}}
{{ include "butterfly.podSecurityContext" . }}
runAsUser: {{ int .Values.cells.uid }}
runAsGroup: {{ int .Values.cells.uid }}
fsGroup: {{ int .Values.cells.uid }}
{{- end -}}

{{/* The worker container of a class that builds cells: the runtime's seccomp
     filter off, because it refuses the namespaces a cell is made of. Bubblewrap
     puts its own filter on every command it runs. Nothing else changes; the
     init containers keep RuntimeDefault. */}}
{{- define "butterfly.cellContainerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: {{ include "butterfly.readOnlyRoot" . | eq "true" }}
runAsNonRoot: true
capabilities:
  drop: ["ALL"]
seccompProfile:
  type: Unconfined
{{- end -}}

{{/* Pod metadata annotations for every workload. A worker that builds cells
     asks for cells.scc (pass "cells" true). */}}
{{- define "butterfly.podAnnotations" -}}
{{- $ctx := default . .ctx -}}
{{- $a := deepCopy $ctx.Values.podAnnotations -}}
{{- if and $ctx.Values.scc.name $ctx.Values.scc.requirePodAnnotation -}}
{{- $_ := set $a "openshift.io/required-scc" $ctx.Values.scc.name -}}
{{- end -}}
{{- if .cells -}}
{{- $_ := set $a "openshift.io/required-scc" (include "butterfly.cellsScc" $ctx) -}}
{{- end -}}
{{- if $a }}
{{- toYaml $a }}
{{- end -}}
{{- end -}}

{{/* The parts of a pod spec every workload shares. Pass (dict "ctx" $ "component" "server").
     "spread" (the selector's dict "ctx" "component", e.g. worker-diffs) adds a
     soft pod anti-affinity: the pods of that component
     prefer different nodes (weight 100), and still schedule on one node when
     the cluster has no other. An `affinity.podAntiAffinity` in the values
     replaces it. */}}
{{- define "butterfly.podSpecCommon" -}}
{{- $ctx := .ctx -}}
{{- $component := .component -}}
{{- if .cells }}{{ $component = include "butterfly.cellsComponent" $ctx }}{{ end -}}
serviceAccountName: {{ include "butterfly.serviceAccountName" (dict "ctx" $ctx "component" $component) }}
automountServiceAccountToken: false
enableServiceLinks: false
{{- if and .cells (include "butterfly.cellsUserNamespace" $ctx) }}
hostUsers: false
securityContext:
  {{- include "butterfly.cellPodSecurityContext" $ctx | nindent 2 }}
{{- else }}
securityContext:
  {{- include "butterfly.podSecurityContext" $ctx | nindent 2 }}
{{- end }}
{{- with $ctx.Values.image.pullSecrets }}
imagePullSecrets:
  {{- range . }}
  - name: {{ . }}
  {{- end }}
{{- end }}
{{- with $ctx.Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $ctx.Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- $affinity := deepCopy ($ctx.Values.affinity | default dict) -}}
{{- if and .spread (not (hasKey $affinity "podAntiAffinity")) -}}
{{- $_ := set $affinity "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict
      "weight" 100
      "podAffinityTerm" (dict
        "topologyKey" "kubernetes.io/hostname"
        "labelSelector" (dict "matchLabels" (include "butterfly.selectorLabels" .spread | fromYaml)))))) -}}
{{- end -}}
{{- with $affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/* ---- writable paths ----------------------------------------------------- */}}

{{/* The writable directories of every container besides a worker's scratch:
     HOME (writableHome), and with a read-only root `/tmp` (tempfile, the
     entrypoint's role file, Python environments, the worker's cells). Both
     emptyDirs on the node's disk, never `medium: Memory`: that would count
     against the memory limit the app sizes its work from. */}}
{{- define "butterfly.writableMounts" -}}
{{- if .Values.writableHome.enabled }}
- name: home
  mountPath: {{ .Values.writableHome.path }}
{{- end }}
{{- if include "butterfly.readOnlyRoot" . }}
- name: tmp
  mountPath: /tmp
{{- end }}
{{- end -}}

{{/* Pass (dict "ctx" $ "tmp" "<size>"): `/tmp`'s size limit. */}}
{{- define "butterfly.writableVolumes" -}}
{{- if .ctx.Values.writableHome.enabled }}
- name: home
  emptyDir:
    sizeLimit: 1Gi
{{- end }}
{{- if include "butterfly.readOnlyRoot" .ctx }}
- name: tmp
  emptyDir:
    sizeLimit: {{ .tmp }}
{{- end }}
{{- end -}}

{{/* Memory: requests default to the limit. */}}
{{- define "butterfly.resources" -}}
requests:
  cpu: {{ .cpu | quote }}
  memory: {{ include "butterfly.quantityMiB" (default .memoryMiB .memoryRequestMiB) }}
limits:
  memory: {{ include "butterfly.quantityMiB" .memoryMiB }}
{{- end -}}

{{/*
A MiB count as Kubernetes writes it back (8192 -> 8Gi, 1536 -> 1536Mi), so a
rendered manifest equals the stored object and `oc apply` or a GitOps tool
sees no difference on every sync.
*/}}
{{- define "butterfly.quantityMiB" -}}
{{- $m := int . -}}
{{- if and (gt $m 0) (eq (mod $m 1048576) 0) -}}
{{ div $m 1048576 }}Ti
{{- else if and (gt $m 0) (eq (mod $m 1024) 0) -}}
{{ div $m 1024 }}Gi
{{- else -}}
{{ $m }}Mi
{{- end -}}
{{- end -}}

{{- define "butterfly.memoryBytes" -}}
{{- mul (int .) 1048576 -}}
{{- end -}}

{{/* ---- migration ---------------------------------------------------------- */}}

{{/* "true" when the migrate Job is a Helm hook (butterfly.migrate.hook, the
     default; stored values from a chart before the switch have no key). */}}
{{- define "butterfly.migrateHook" -}}
{{- if ne (toString (.Values.butterfly.migrate | default dict).hook) "false" }}true{{ end -}}
{{- end -}}

{{/* Helm-hook annotations for what the migrate Job needs before the first
     install (its ServiceAccount, and with scc.name the Role and its binding).
     Pass (dict "ctx" $ "weight" "-10"). The same with butterfly.migrate.hook
     false: only the Job changes form, so a Helm release moved between the two
     modes neither adopts a former hook (Helm refuses objects it does not own)
     nor deletes a current one (Helm deletes what left its manifest). `oc
     apply` ignores the annotations. */}}
{{- define "butterfly.migrateHookAnnotations" -}}
helm.sh/hook: pre-install,pre-upgrade
helm.sh/hook-weight: {{ .weight | quote }}
helm.sh/hook-delete-policy: before-hook-creation
{{- end -}}

{{/* Without the hook, nothing orders the migrate Job before the server and
     the workers: each pod waits in this init container until the database
     schema is at the head of its own image (`manage.py database
     is-up-to-date`: exit 0 at head, 1 before; it waits up to 60 s for the
     database itself). An empty init container list when the Job is a hook. */}}
{{- define "butterfly.waitForSchema" -}}
{{- if not (include "butterfly.migrateHook" .) }}
- name: wait-for-schema
  image: {{ include "butterfly.image" . }}
  imagePullPolicy: {{ .Values.image.pullPolicy }}
  command:
    - /bin/sh
    - -c
    - until /app/manage.py database is-up-to-date; do echo "waiting for the migrate Job"; sleep 10; done
  env:
    {{- include "butterfly.env" (dict "ctx" . "extra" (dict
        "DATAFOLD_MEMORY_LIMIT_BYTES" (include "butterfly.memoryBytes" .Values.butterfly.migrate.memoryMiB))) | trim | nindent 4 }}
  securityContext:
    {{- include "butterfly.containerSecurityContext" . | nindent 4 }}
  {{- /* It only polls: a small request, so a pod smaller than the migrate Job
         is not scheduled (and charged to quota) at the Job's size; the Job's
         memory limit, which `manage.py` is told about. */}}
  resources:
    requests:
      cpu: 50m
      memory: 256Mi
    limits:
      memory: {{ include "butterfly.quantityMiB" .Values.butterfly.migrate.memoryMiB }}
  {{- with include "butterfly.writableMounts" . }}
  volumeMounts:
    {{- . | trim | nindent 4 }}
  {{- end }}
{{- end }}
{{- end -}}
