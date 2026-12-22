{{- /* trace 보관 일수. 값은 langfuse-events 버킷의 ttl 한 곳에만 둠 */ -}}
{{- define "bot-platform.obs.retentionDays" -}}
{{- $ttl := "" -}}
{{- range .Values.langfuse.s3.allInOne.s3.createBuckets -}}
{{- if eq .name $.Values.langfuse.s3.eventUpload.bucket -}}{{- $ttl = toString .ttl -}}{{- end -}}
{{- end -}}
{{- /* SeaweedFS의 ttl은 단위마다 255까지 */ -}}
{{- if not (and (regexMatch "^[1-9][0-9]{0,2}d$" $ttl) (le (atoi (trimSuffix "d" $ttl)) 255)) -}}
{{- fail (printf "bot-platform: 버킷 %q의 ttl %q: 1d부터 255d까지만 됨" .Values.langfuse.s3.eventUpload.bucket $ttl) -}}
{{- end -}}
{{- trimSuffix "d" $ttl -}}
{{- end -}}

{{- /* 공급사 키를 저장하지 않는 구성과 마스킹 동작을 확인한 최소 버전 */ -}}
{{- define "bot-platform.obs.validateLangfuseVersion" -}}
{{- range $name := list "web" "worker" -}}
{{- $tag := toString (index $.Values.langfuse.langfuse $name).image.tag -}}
{{- if not (semverCompare ">=3.167.0" (regexReplaceAll "@.*$" $tag "")) -}}
{{- fail (printf "bot-platform: langfuse.langfuse.%s.image.tag %q: 3.167.0 이상만 씀" $name $tag) -}}
{{- end -}}
{{- end -}}
{{- end -}}
