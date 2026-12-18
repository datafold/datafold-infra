{{/*
Every check fails the render (`helm template`, `helm install`, Flux) with a
message that says what to change. Included once, from serviceaccounts.yaml.
No check reads the cluster (no `lookup`): the chart renders the same way in
`helm template`, Argo CD or any other GitOps tool as in `helm install`.
The worker rules are the Terraform modules' butterfly_config.workers rules.
*/}}
{{- define "butterfly.validate" -}}
{{- $v := .Values -}}

{{- if not $v.image.repository -}}
{{- fail "image.repository is required: <registry host>/<repository> without a tag, e.g. registry.example.com/datafold/butterfly" -}}
{{- end -}}
{{- if and (not $v.image.tag) (not $v.image.digest) -}}
{{- fail "image.tag or image.digest is required: an immutable build tag (<yyyymmdd-HHMMSS>-<sha10>) or sha256:<digest>, never `master`" -}}
{{- end -}}
{{- if and $v.image.digest (not (regexMatch "^sha256:[0-9a-f]{64}$" $v.image.digest)) -}}
{{- fail "image.digest must be sha256:<64 hex characters>" -}}
{{- end -}}

{{- if not $v.secrets.existingSecret -}}
{{- fail "secrets.existingSecret is required: the name of a Secret in the namespace with the database URL, the encryption key and the install password (README → Secrets)" -}}
{{- end -}}

{{- if not (regexMatch "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,}$" (toString $v.butterfly.hostname)) -}}
{{- fail "butterfly.hostname must be a lowercase DNS name such as butterfly.apps.example.com (no scheme, no path)" -}}
{{- end -}}
{{- if not (has $v.butterfly.environment (list "dev" "test" "stag" "prod")) -}}
{{- fail "butterfly.environment must be one of dev, test, stag, prod (the app raises on anything else)" -}}
{{- end -}}
{{- if not $v.butterfly.forwardedAllowIps -}}
{{- fail "butterfly.forwardedAllowIps is required: the CIDRs the router connects to the server from, comma-separated. With the default router: oc get network.config cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}'" -}}
{{- end -}}
{{- if has "*" (splitList "," (nospace $v.butterfly.forwardedAllowIps)) -}}
{{- fail "butterfly.forwardedAllowIps must not be `*`: any pod could then set the client address and scheme the app sees" -}}
{{- end -}}
{{- if $v.butterfly.sudo -}}
{{- if not $v.butterfly.sudo.allowedEmails -}}
{{- fail "butterfly.sudo.allowedEmails must list at least one address; leave sudo null to disable the admin panel" -}}
{{- end -}}
{{- end -}}

{{- $s := $v.butterfly.server -}}
{{- if or (lt (int $s.instances) 1) (ne (float64 $s.instances) (float64 (int $s.instances))) -}}
{{- fail "butterfly.server.instances must be a whole number ≥ 1: the server boots in 40–60 s, so zero replicas would time out every request" -}}
{{- end -}}

{{- $workers := $v.butterfly.workers | default dict -}}
{{- if eq (len $workers) 0 -}}
{{- fail "butterfly.workers needs at least one class" -}}
{{- end -}}
{{- $allQueues := list -}}
{{- $ioClasses := list -}}
{{- range $class, $w := $workers -}}
{{- if not (regexMatch "^[a-z][a-z0-9-]{0,14}$" $class) -}}
{{- fail (printf "butterfly.workers: class name %q must be lowercase letters, digits and hyphens, 1–15 characters, starting with a letter (it becomes `<release>-worker-<class>` and DATAFOLD_WORKER_POOL)" $class) -}}
{{- end -}}
{{- if or (lt (int $w.instances) 1) (ne (float64 $w.instances) (float64 (int $w.instances))) -}}
{{- fail (printf "butterfly.workers.%s.instances must be a whole number ≥ 1: a class with no pod serves nothing. To retire a class, set it to null and move its queues to another class" $class) -}}
{{- end -}}
{{- if not $w.scratch -}}
{{- fail (printf "butterfly.workers.%s.scratch needs data and lib sizes, e.g. { data: 20Gi, lib: 10Gi }" $class) -}}
{{- end -}}
{{- if or (not $w.scratch.data) (not $w.scratch.lib) -}}
{{- fail (printf "butterfly.workers.%s.scratch needs data and lib sizes, e.g. { data: 20Gi, lib: 10Gi }" $class) -}}
{{- end -}}
{{- if $w.queues -}}
{{- $names := list -}}
{{- range $e := splitList "," $w.queues -}}
{{- $e = trim $e -}}
{{- if not (regexMatch "^[a-z][a-z-]*(:[1-9][0-9]*)?$" $e) -}}
{{- fail (printf "butterfly.workers.%s.queues is a comma-separated list of `queue` or `queue:slots` (slots ≥ 1); %q is neither" $class $e) -}}
{{- end -}}
{{- $names = append $names (first (splitList ":" $e)) -}}
{{- end -}}
{{- $allQueues = concat $allQueues $names -}}
{{- if has "io" $names -}}
{{- $ioClasses = append $ioClasses $class -}}
{{- if not (has "orchestration" $names) -}}
{{- fail (printf "butterfly.workers.%s names `io`, so it must also name `orchestration` (its parents start their children on `io`)" $class) -}}
{{- end -}}
{{- end -}}
{{- else -}}
{{- if gt (len $workers) 1 -}}
{{- fail (printf "butterfly.workers.%s: with more than one class every class must set `queues` (empty means every non-explicit queue, which would overlap another class)" $class) -}}
{{- end -}}
{{- $ioClasses = append $ioClasses $class -}}
{{- end -}}
{{- end -}}
{{- if ne (len $allQueues) (len (uniq $allQueues)) -}}
{{- fail "butterfly.workers: a queue may be served by one class only (and listed once); two classes dequeuing the same queue would each run it with their own slots and size" -}}
{{- end -}}
{{- if ne (len $ioClasses) 1 -}}
{{- fail "butterfly.workers: exactly one class (the scheduler class) must serve `io`, by leaving `queues` empty or by naming it together with `orchestration`" -}}
{{- end -}}

{{- if not (has (toString ($v.butterfly.migrate | default dict).hook) (list "true" "false" "<nil>")) -}}
{{- fail "butterfly.migrate.hook must be true (a Helm hook: helm install, Flux's helm-controller, Argo CD) or false (an ordinary Job that the server and the workers wait for: helm template with oc apply, README → Install without Helm)" -}}
{{- end -}}

{{- if not (has $v.expose.type (list "route" "ingress" "none")) -}}
{{- fail "expose.type must be route, ingress or none" -}}
{{- end -}}
{{- if and (eq $v.expose.type "route") (ne $v.expose.route.termination "edge") -}}
{{- fail "expose.route.termination must be edge: the server listens on plain HTTP inside the pod, so passthrough and reencrypt have no TLS to reach" -}}
{{- end -}}
{{- if and (eq $v.expose.type "ingress") (not $v.expose.ingress.tlsSecret) -}}
{{- fail "expose.ingress.tlsSecret is required with expose.type = ingress: there is no plain-HTTP path" -}}
{{- end -}}

{{- if not (or (kindIs "bool" $v.readOnlyRootFilesystem) (kindIs "invalid" $v.readOnlyRootFilesystem)) -}}
{{- fail "readOnlyRootFilesystem must be true or false" -}}
{{- end -}}
{{- if and (include "butterfly.readOnlyRoot" $) (not $v.writableHome.enabled) -}}
{{- fail "readOnlyRootFilesystem needs writableHome.enabled: the image's HOME is on the root filesystem, and gunicorn and git write there. Set writableHome.enabled=true (and writableHome.path to the image's HOME if it has one), or readOnlyRootFilesystem=false" -}}
{{- end -}}

{{- if not (has $v.scratch.type (list "ephemeral" "emptyDir")) -}}
{{- fail "scratch.type must be ephemeral (a PVC per pod) or emptyDir" -}}
{{- end -}}
{{- if and $v.scc.name (not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" $v.scc.name)) -}}
{{- fail "scc.name must be the name of an existing SecurityContextConstraints object" -}}
{{- end -}}

{{- if not (kindIs "map" $v.cells) -}}
{{- fail "cells is missing from the values: this release's stored values come from a chart without cells, and `helm upgrade --reuse-values` keeps them. Upgrade with --reset-then-reuse-values (the chart's defaults, then your values), or set cells.enabled explicitly (README → Cells)" -}}
{{- end -}}
{{- if $v.cells.enabled -}}
{{- /* No mode: stored values from a chart before modes (--reuse-values). */ -}}
{{- $mode := toString (default "nested-container" $v.cells.mode) -}}
{{- if not (has $mode (list "nested-container" "custom-scc")) -}}
{{- fail (printf "cells.mode must be nested-container (OpenShift 4.20 or newer: a user namespace per pod) or custom-scc (an SCC a cluster administrator creates from scc/butterfly-cells.yaml, for clusters without pod user namespaces), not %q (README → Cells)" $mode) -}}
{{- end -}}
{{- $cellsScc := include "butterfly.cellsScc" . -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" $cellsScc) -}}
{{- fail "cells.scc must be the name of an existing SecurityContextConstraints object that allows an unconfined seccomp profile: OpenShift's nested-container with cells.mode nested-container, or the one made from scc/butterfly-cells.yaml with cells.mode custom-scc" -}}
{{- end -}}
{{- if include "butterfly.cellsUserNamespace" . -}}
{{- if or (not (or (kindIs "float64" $v.cells.uid) (kindIs "int64" $v.cells.uid) (kindIs "int" $v.cells.uid))) (lt (float64 $v.cells.uid) 1.0) (gt (float64 $v.cells.uid) 65534.0) (ne (float64 $v.cells.uid) (float64 (int $v.cells.uid))) -}}
{{- fail "cells.uid must be a whole number from 1 to 65534: a non-root UID inside the user namespace, in the range of nested-container (the image's user is 1000)" -}}
{{- end -}}
{{- else if eq $cellsScc "nested-container" -}}
{{- fail "cells.mode is custom-scc, and cells.scc names nested-container, which requires a user namespace that this mode does not use. Leave cells.scc empty (butterfly-cells) or name the SCC your cluster administrator created from scc/butterfly-cells.yaml (README → Cells)" -}}
{{- end -}}
{{- /* The version check reads no cluster object (no `lookup`, which
       `helm template`, Argo CD and other GitOps renderers cannot answer): it
       runs when the render knows it targets OpenShift, that is when
       security.openshift.io/v1 is among the API versions (`helm install` and
       `upgrade`, Flux's helm-controller, Argo CD, or `helm template
       --api-versions security.openshift.io/v1 --kube-version <version>`).
       Plain `helm template` uses Helm's built-in versions and skips it. */ -}}
{{- if and (include "butterfly.anyCells" .) (include "butterfly.cellsUserNamespace" .) (.Capabilities.APIVersions.Has "security.openshift.io/v1") (semverCompare "<1.33.0-0" .Capabilities.KubeVersion.Version) -}}
{{- fail (printf "cells are on (cells.enabled, the default) in mode nested-container, and this cluster runs Kubernetes %s: that mode needs OpenShift 4.20 or newer (Kubernetes 1.33), the first with the nested-container SCC and user namespaces. Use cells.mode=custom-scc with the SCC in scc/butterfly-cells.yaml, set cells.enabled=false, or upgrade the cluster (README → Cells)" .Capabilities.KubeVersion.Version) -}}
{{- end -}}
{{- end -}}
{{- end -}}
