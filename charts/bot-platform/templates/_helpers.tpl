{{- define "bot-platform.image" -}}
{{- $tag := toString .tag -}}
{{- if or (not .repository) (hasPrefix "latest@" $tag) (not (regexMatch "^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}@sha256:[0-9a-f]{64}$" $tag)) -}}
{{- fail (printf "bot-platform: 이미지 %q 태그 %q: <태그>@sha256:<64자리 16진수> 형식이 아님" (toString .repository) $tag) -}}
{{- end -}}
{{- printf "%s:%s" .repository $tag -}}
{{- end -}}

{{- define "bot-platform.validate" -}}
{{- if and .Release.IsUpgrade (not .Values.tags.data) -}}
{{- fail "bot-platform: tags.data=false는 첫 설치에만 씀. 업그레이드에 쓰면 데이터 구성요소가 지워짐" -}}
{{- end -}}
{{- $left := regexFindAll "[A-Za-z0-9-]+\\.invalid" (toJson .Values) -1 | uniq -}}
{{- if $left -}}
{{- fail (printf "bot-platform: 채우지 않은 자리표시자: %s. 회사 값 파일을 -f로 함께 줌" (join ", " $left)) -}}
{{- end -}}
{{- $_ := include "bot-platform.image" .Values.postgres.image -}}
{{- include "bot-platform.pg-replica.validate" . -}}
{{- end -}}
