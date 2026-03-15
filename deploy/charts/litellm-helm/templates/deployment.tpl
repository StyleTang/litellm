{{/*
Shared Deployment template.
Accepts a dict with keys:
  - context: the root Helm context (always pass $ or .)
  - fullnameHelper: name of the helper for Deployment name (e.g. "litellm.fullname")
  - labelsHelper: name of the helper for common labels (e.g. "litellm.labels")
  - selectorLabelsHelper: name of the helper for selector labels (e.g. "litellm.selectorLabels")
  - containerNameSuffix: suffix appended to the container name ("" for API, "-ui" for UI)
  - component: the component-override values dict (e.g. .Values.ui), or empty dict for API
  - showMinReadySeconds: whether to render minReadySeconds (true for API, false for UI)
  - kedaEnabled: whether keda is factored into the replicas guard (true for API, false for UI)
*/}}
{{- define "litellm.deployment" -}}
{{- $ctx := .context -}}
{{- $comp := .component -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  annotations:
  {{- if $comp.deploymentAnnotations }}
  {{- toYaml $comp.deploymentAnnotations | nindent 4 }}
  {{- else }}
  {{- toYaml $ctx.Values.deploymentAnnotations | nindent 4 }}
  {{- end }}
  name: {{ include .fullnameHelper $ctx }}
  labels:
    {{- include .labelsHelper $ctx | nindent 4 }}
    {{- if $comp.deploymentLabels }}
    {{- toYaml $comp.deploymentLabels | nindent 4 }}
    {{- else if $ctx.Values.deploymentLabels }}
    {{- toYaml $ctx.Values.deploymentLabels | nindent 4 }}
    {{- end }}
spec:
  {{- if .kedaEnabled }}
  {{- if and (not $ctx.Values.keda.enabled) (not $ctx.Values.autoscaling.enabled) }}
  replicas: {{ $ctx.Values.replicaCount }}
  {{- end }}
  {{- else }}
  replicas: {{ $comp.replicaCount | default $ctx.Values.replicaCount }}
  {{- end }}
  {{- $strategy := $ctx.Values.strategy }}
  {{- if $comp.strategy }}
  {{- $strategy = $comp.strategy }}
  {{- end }}
  {{- with $strategy }}
  strategy:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  selector:
    matchLabels:
      {{- include .selectorLabelsHelper $ctx | nindent 6 }}
  {{- if .showMinReadySeconds }}
  {{- if $ctx.Values.deploymentMinReadySeconds }}
  minReadySeconds: {{ $ctx.Values.deploymentMinReadySeconds }}
  {{- end }}
  {{- end }}
  template:
    metadata:
      annotations:
        {{- if $ctx.Values.proxyConfigMap.create }}
        checksum/config: {{ include (print $ctx.Template.BasePath "/configmap-litellm.yaml") $ctx | sha256sum }}
        {{- end }}
        {{- $podAnnotations := $ctx.Values.podAnnotations }}
        {{- if $comp.podAnnotations }}
        {{- $podAnnotations = $comp.podAnnotations }}
        {{- end }}
        {{- with $podAnnotations }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      labels:
        {{- include .labelsHelper $ctx | nindent 8 }}
        {{- $podLabels := $ctx.Values.podLabels }}
        {{- if $comp.podLabels }}
        {{- $podLabels = $comp.podLabels }}
        {{- end }}
        {{- with $podLabels }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
    spec:
      {{- with $ctx.Values.imagePullSecrets }}
      imagePullSecrets:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      serviceAccountName: {{ include "litellm.serviceAccountName" $ctx }}
      securityContext:
        {{- toYaml $ctx.Values.podSecurityContext | nindent 8 }}
      {{- with $ctx.Values.extraInitContainers }}
      initContainers:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      containers:
        - name: {{ include "litellm.name" $ctx }}{{ .containerNameSuffix }}
          securityContext:
            {{- toYaml $ctx.Values.securityContext | nindent 12 }}
          image: "{{ $ctx.Values.image.repository }}:{{ $ctx.Values.image.tag | default (printf "main-%s" $ctx.Chart.AppVersion) }}"
          imagePullPolicy: {{ $ctx.Values.image.pullPolicy }}
          env:
            - name: HOST
              value: "{{ $ctx.Values.listen | default "0.0.0.0" }}"
            - name: PORT
              value: {{ $ctx.Values.service.port | quote}}
            {{- if $ctx.Values.db.deployStandalone }}
            - name: DATABASE_USERNAME
              valueFrom:
                secretKeyRef:
                  name: {{ include "litellm.fullname" $ctx }}-dbcredentials
                  key: username
            - name: DATABASE_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ include "litellm.fullname" $ctx }}-dbcredentials
                  key: password
            - name: DATABASE_HOST
              value: {{ $ctx.Release.Name }}-postgresql
            - name: DATABASE_NAME
              value: litellm
            {{- else if $ctx.Values.db.useExisting }}
            - name: DATABASE_USERNAME
              valueFrom:
                secretKeyRef:
                  name: {{ $ctx.Values.db.secret.name }}
                  key: {{ $ctx.Values.db.secret.usernameKey }}
            - name: DATABASE_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ $ctx.Values.db.secret.name }}
                  key: {{ $ctx.Values.db.secret.passwordKey }}
            - name: DATABASE_HOST
              {{- if $ctx.Values.db.secret.endpointKey }}
              valueFrom:
                secretKeyRef:
                  name: {{ $ctx.Values.db.secret.name }}
                  key: {{ $ctx.Values.db.secret.endpointKey }}
              {{- else }}
              value: {{ $ctx.Values.db.endpoint }}
              {{- end }}
            - name: DATABASE_NAME
              value: {{ $ctx.Values.db.database }}
            - name: DATABASE_URL
              value: {{ $ctx.Values.db.url | quote }}
            {{- end }}
            - name: PROXY_MASTER_KEY
              valueFrom:
                secretKeyRef:
                  name: {{ $ctx.Values.masterkeySecretName | default (printf "%s-masterkey" (include "litellm.fullname" $ctx)) }}
                  key: {{ $ctx.Values.masterkeySecretKey | default "masterkey" }}
            {{- if $ctx.Values.redis.enabled }}
            - name: REDIS_HOST
              value: {{ include "litellm.redis.serviceName" $ctx }}
            - name: REDIS_PORT
              value: {{ include "litellm.redis.port" $ctx | quote }}
            - name: REDIS_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ include "redis.secretName" $ctx.Subcharts.redis }}
                  key: {{include "redis.secretPasswordKey" $ctx.Subcharts.redis }}
            {{- end }}
            {{- if $ctx.Values.envVars }}
            {{- range $key, $val := $ctx.Values.envVars }}
            - name: {{ $key }}
              value: {{ $val | quote }}
            {{- end }}
            {{- end }}
            {{- if $ctx.Values.separateHealthApp }}
            - name: SEPARATE_HEALTH_APP
              value: "1"
            - name: SEPARATE_HEALTH_PORT
              value: {{ $ctx.Values.separateHealthPort | default "8081" | quote }}
            {{- end }}
            {{- with $ctx.Values.extraEnvVars }}
              {{- toYaml . | nindent 12 }}
            {{- end }}
          envFrom:
          {{- range $ctx.Values.environmentSecrets }}
            - secretRef:
                name: {{ . }}
          {{- end }}
          {{- range $ctx.Values.environmentConfigMaps }}
            - configMapRef:
                name: {{ . }}
          {{- end }}
          {{- if $ctx.Values.command }}
          command: {{ toYaml $ctx.Values.command | nindent 12 }}
          {{- end }}
          {{- if $ctx.Values.args }}
          args: {{ toYaml $ctx.Values.args | nindent 12 }}
          {{- else }}
          args:
            - --config
            - /etc/litellm/config.yaml
            {{ if $ctx.Values.numWorkers }}
            - --num_workers
            - {{ $ctx.Values.numWorkers | quote }}
            {{- end }}
          {{- end }}
          ports:
            - name: http
              containerPort: {{ $ctx.Values.service.port }}
              protocol: TCP
            {{- if $ctx.Values.separateHealthApp }}
            - name: health
              containerPort: {{ $ctx.Values.separateHealthPort | default 8081 }}
              protocol: TCP
            {{- end }}
          livenessProbe:
            httpGet:
              path: {{ $ctx.Values.livenessProbe.path | quote }}
              port: {{ if $ctx.Values.separateHealthApp }}"health"{{ else }}"http"{{ end }}
            initialDelaySeconds: {{ $ctx.Values.livenessProbe.initialDelaySeconds }}
            periodSeconds: {{ $ctx.Values.livenessProbe.periodSeconds }}
            timeoutSeconds: {{ $ctx.Values.livenessProbe.timeoutSeconds }}
            successThreshold: {{ $ctx.Values.livenessProbe.successThreshold }}
            failureThreshold: {{ $ctx.Values.livenessProbe.failureThreshold }}
          readinessProbe:
            httpGet:
              path: {{ $ctx.Values.readinessProbe.path | quote }}
              port: {{ if $ctx.Values.separateHealthApp }}"health"{{ else }}"http"{{ end }}
            initialDelaySeconds: {{ $ctx.Values.readinessProbe.initialDelaySeconds }}
            periodSeconds: {{ $ctx.Values.readinessProbe.periodSeconds }}
            timeoutSeconds: {{ $ctx.Values.readinessProbe.timeoutSeconds }}
            successThreshold: {{ $ctx.Values.readinessProbe.successThreshold }}
            failureThreshold: {{ $ctx.Values.readinessProbe.failureThreshold }}
          startupProbe:
            httpGet:
              path: {{ $ctx.Values.startupProbe.path | quote }}
              port: {{ if $ctx.Values.separateHealthApp }}"health"{{ else }}"http"{{ end }}
            initialDelaySeconds: {{ $ctx.Values.startupProbe.initialDelaySeconds }}
            periodSeconds: {{ $ctx.Values.startupProbe.periodSeconds }}
            timeoutSeconds: {{ $ctx.Values.startupProbe.timeoutSeconds }}
            successThreshold: {{ $ctx.Values.startupProbe.successThreshold }}
            failureThreshold: {{ $ctx.Values.startupProbe.failureThreshold }}
          resources:
            {{- $resources := $ctx.Values.resources }}
            {{- if $comp.resources }}
            {{- $resources = $comp.resources }}
            {{- end }}
            {{- toYaml $resources | nindent 12 }}
          volumeMounts:
            - name: litellm-config
              mountPath: /etc/litellm/config.yaml
              subPath: config.yaml
          {{ if $ctx.Values.securityContext.readOnlyRootFilesystem }}
            - name: tmp
              mountPath: /tmp
            - name: cache
              mountPath: /.cache
            - name: npm
              mountPath: /.npm
          {{- end }}
          {{- with $ctx.Values.volumeMounts }}
            {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with $ctx.Values.lifecycle }}
          lifecycle:
            {{- toYaml . | nindent 12 }}
          {{- end }}
      {{- with $ctx.Values.extraContainers }}
        {{- toYaml . | nindent 8 }}
      {{- end }}
      volumes:
        {{ if $ctx.Values.securityContext.readOnlyRootFilesystem }}
        - name: tmp
          emptyDir:
            sizeLimit: 500Mi
        - name: cache
          emptyDir:
            sizeLimit: 500Mi
        - name: npm
          emptyDir:
            sizeLimit: 500Mi
        {{- end }}
        - name: litellm-config
          configMap:
            {{- if $ctx.Values.proxyConfigMap.create }}
            name: {{ include "litellm.fullname" $ctx }}-config
            {{- else }}
            name: {{ $ctx.Values.proxyConfigMap.name }}
            {{- end }}
            items:
              - key: {{ $ctx.Values.proxyConfigMap.key | default "config.yaml" }}
                path: "config.yaml"
      {{- with $ctx.Values.volumes }}
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- $nodeSelector := $ctx.Values.nodeSelector }}
      {{- if $comp.nodeSelector }}
      {{- $nodeSelector = $comp.nodeSelector }}
      {{- end }}
      {{- with $nodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- $affinity := $ctx.Values.affinity }}
      {{- if $comp.affinity }}
      {{- $affinity = $comp.affinity }}
      {{- end }}
      {{- with $affinity }}
      affinity:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- $tolerations := $ctx.Values.tolerations }}
      {{- if $comp.tolerations }}
      {{- $tolerations = $comp.tolerations }}
      {{- end }}
      {{- with $tolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      terminationGracePeriodSeconds: {{ $ctx.Values.terminationGracePeriodSeconds | default 90 }}
      {{- if $ctx.Values.topologySpreadConstraints }}
      topologySpreadConstraints:
        {{- toYaml $ctx.Values.topologySpreadConstraints | nindent 8 }}
      {{- end }}
{{- end }}
