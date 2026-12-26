#!/usr/bin/env bash
# local/secrets.sh와 secrets.schema.yaml, 차트와 Compose의 Secret 참조 대조. 값은 매번 만드는 가짜 값
# 클러스터와 네트워크를 쓰지 않음. kubectl apply는 가로채고 create --dry-run=client는 실제 kubectl을 씀
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# 작은따옴표 안의 $는 yq 변수이거나 글자 그대로 쓰는 값
# shellcheck disable=SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit

chart=charts/bot-platform
for tool in helm yq kubectl python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 가짜 kubectl: apply는 인자와 매니페스트를 남기고 성공함
mkdir "$tmp/bin"
real_kubectl=$(command -v kubectl)
cat >"$tmp/bin/kubectl" <<STUB
#!/usr/bin/env bash
case " \$* " in
  *' apply '*)
    printf '%s\n' "\$*" >"$tmp/apply.args"
    while [ \$# -gt 1 ]; do [ "\$1" = -f ] && cp "\$2" "$tmp/apply.yaml"; shift; done
    echo 'secret/fake serverside-applied' ;;
  *) exec "$real_kubectl" "\$@" ;;
esac
STUB
chmod +x "$tmp/bin/kubectl"
PATH=$tmp/bin:$PATH

# 값에 셸과 JSON의 특수문자를 섞어 글자 그대로 옮기는지 봄
vars=$(yq -r '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep .)
for var in $vars; do
  printf '%s=fake-%s$(x)"\\ %s%s\n' "$var" "$var" "$RANDOM" "$RANDOM"
done >"$tmp/good.env"
chmod 600 "$tmp/good.env"
value() { sed -n "s/^$1=//p" "$tmp/good.env"; }

secrets() { local/secrets.sh "$@"; }
generate() { rm -rf "$tmp/out"; secrets files --env "$tmp/good.env" --out "$tmp/out" >/dev/null; }

# fails '<stderr에 있어야 하는 문자열>' <secrets.sh 인자>...
fails() {
  local wanted=$1
  shift
  if secrets "$@" >"$tmp/stdout" 2>"$tmp/err"; then
    echo "성공함: $*"
    return 1
  fi
  grep -qF -- "$wanted" "$tmp/err" || { echo "stderr에 없음: $wanted"; cat "$tmp/err"; return 1; }
}

same() {
  diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") || { echo "$3"; return 1; }
}

# <Secret>/<키> 목록. $1은 yq 조건
schema_keys() {
  yq -r ".secrets[] | $1 | .name as \$s | .keys[] | \$s + \"/\" + .key" secrets.schema.yaml | sort
}
file_keys() { (cd "$tmp/out" && find . -type f | sed 's|^\./||' | sort); }
k8s_keys() { yq -N -r '.metadata.name as $s | .data | keys | .[] | $s + "/" + .' "$tmp/apply.yaml" | sort; }
external_keys() {
  yq -N -r '.metadata.name as $s | (.spec.target.template.data // ([.spec.data[] |
    {"key": .secretKey, "value": 1}] | from_entries)) | keys | .[] | $s + "/" + .' "$1" | sort
}

files_hold_every_schema_key() {
  generate || return 1
  same "$(schema_keys '.')" "$(file_keys)" "파일 목록이 스키마와 다름"
}

files_hold_env_values() {
  generate || return 1
  local s k var
  while read -r s k var; do
    # 끝 줄바꿈까지 바이트 단위로 비교
    printf '%s' "$(value "$var")" | cmp -s - "$tmp/out/$s/$k" || { echo "값이 다름: $s/$k"; return 1; }
  done < <(yq -r '.secrets[] | .name as $s | .keys[] | select(has("env")) | $s + " " + .key + " " + .env' secrets.schema.yaml)
}

seaweedfs_config_matches_keys() {
  generate || return 1
  AK=$(value LANGFUSE_S3_ACCESS_KEY) SK=$(value LANGFUSE_S3_SECRET_KEY) python3 -c '
import json, os, sys
c = json.load(open(sys.argv[1]))["identities"]
assert len(c) == 1 and c[0]["name"] == os.environ["AK"]
assert c[0]["credentials"] == [{"accessKey": os.environ["AK"], "secretKey": os.environ["SK"]}]
assert c[0]["actions"] == ["Admin", "Read", "Write", "List", "Tagging"]
' "$tmp/out/langfuse-s3/seaweedfs_s3_config" || return 1
  [ "$(tail -c1 "$tmp/out/langfuse-s3/seaweedfs_s3_config")" = '}' ] || { echo "끝에 줄바꿈이 있음"; return 1; }
}

files_and_folders_are_private() {
  generate || return 1
  [ -z "$(find "$tmp/out" -type f ! -perm 600)$(find "$tmp/out" -type d ! -perm 700)" ] ||
    { echo "권한이 넓은 것이 있음"; return 1; }
  # 다시 만들면 넓어진 권한이 남지 않음
  chmod 644 "$tmp/out/langfuse-app/salt"
  chmod 755 "$tmp/out" "$tmp/out/langfuse-app"
  secrets files --env "$tmp/good.env" --out "$tmp/out" >/dev/null &&
    secrets check --out "$tmp/out" >/dev/null &&
    [ -z "$(find "$tmp/out" -type d ! -perm 700)" ]
}

k8s_and_files_hold_same_keys() {
  generate || return 1
  rm -f "$tmp/apply.yaml"
  secrets k8s --context fake --env "$tmp/good.env" >/dev/null || return 1
  same "$(file_keys)" "$( (k8s_keys; schema_keys 'select(has("k8s"))') | sort)" \
    "Secret 목록이 비밀값 파일과 다름" || return 1
  grep -qF -- '--context fake apply --server-side' "$tmp/apply.args" || { cat "$tmp/apply.args"; return 1; }
  local s k
  while IFS=/ read -r s k; do
    [ "$k" != seaweedfs_s3_config ] || continue
    S=$s K=$k yq -r 'select(.metadata.name == strenv(S)) | .data[strenv(K)]' "$tmp/apply.yaml" |
      base64 -d | cmp -s - "$tmp/out/$s/$k" || { echo "값이 다름: $s/$k"; return 1; }
  done < <(k8s_keys)
  [ "$(yq -N -r '.metadata.namespace' "$tmp/apply.yaml" | sort -u)" = bot-platform ]
}

# 로컬 쿠버네티스의 SeaweedFS에만 백업 버킷만 쓰는 계정이 더 있음
k8s_s3_config_adds_backup_account() {
  generate && secrets k8s --context fake --env "$tmp/good.env" >/dev/null || return 1
  yq -r 'select(.metadata.name == "langfuse-s3") | .data.seaweedfs_s3_config' "$tmp/apply.yaml" |
    base64 -d >"$tmp/k8s-s3.json"
  AK=$(value POSTGRES_BACKUP_S3_ACCESS_KEY) SK=$(value POSTGRES_BACKUP_S3_SECRET_KEY) python3 -c '
import json, os, sys
files, k8s = (json.load(open(p))["identities"] for p in sys.argv[1:])
assert k8s[:-1] == files, k8s
assert k8s[-1] == {
    "name": "postgres-backup",
    "credentials": [{"accessKey": os.environ["AK"], "secretKey": os.environ["SK"]}],
    "actions": [f"{a}:postgres-backup" for a in ("Read", "Write", "List", "Tagging")],
}
' "$tmp/out/langfuse-s3/seaweedfs_s3_config" "$tmp/k8s-s3.json"
}

external_and_k8s_hold_same_keys() {
  secrets external --store site >"$tmp/external.yaml" || return 1
  same "$(schema_keys 'select(has("k8s") | not)')" "$(external_keys "$tmp/external.yaml")" \
    "ExternalSecret의 키가 다름" || return 1
  [ "$(yq -N -r '.spec.secretStoreRef.kind + " " + .spec.secretStoreRef.name' "$tmp/external.yaml" | sort -u)" = "ClusterSecretStore site" ] &&
    [ "$(yq -N -r '.spec.data[].remoteRef.key' "$tmp/external.yaml" | sed 's|^bot-platform/||' | sort -u)" = \
      "$(yq -N -r '.metadata.name' "$tmp/external.yaml" | sort)" ]
}

# External Secrets의 템플릿 문법은 Helm과 같은 Go template + sprig. 같은 값이면 비밀값 파일과 같은 JSON이 나와야 함
external_template_builds_same_s3_config() {
  local t=$tmp/template-chart
  generate || return 1
  secrets external --store site >"$tmp/external.yaml" || return 1
  mkdir -p "$t/templates"
  printf 'apiVersion: v2\nname: t\nversion: 0.1.0\n' >"$t/Chart.yaml"
  { echo '{{ with .Values }}'
    yq -r 'select(.metadata.name == "langfuse-s3") | .spec.target.template.data.seaweedfs_s3_config' "$tmp/external.yaml"
    echo '{{ end }}'; } >"$t/templates/out.yaml"
  AK=$(value LANGFUSE_S3_ACCESS_KEY) SK=$(value LANGFUSE_S3_SECRET_KEY) \
    yq -n -o=json '{"accessKey": strenv(AK), "secretKey": strenv(SK)}' >"$tmp/template-values.json"
  helm template t "$t" -f "$tmp/template-values.json" | yq -o=json -I0 >"$tmp/rendered.json" || return 1
  python3 -c 'import json, sys
assert json.load(open(sys.argv[1])) == json.load(open(sys.argv[2]))' \
    "$tmp/rendered.json" "$tmp/out/langfuse-s3/seaweedfs_s3_config"
}

external_options_apply() {
  secrets external --store ns-store --store-kind SecretStore --remote-prefix team/ >"$tmp/external.yaml" || return 1
  [ "$(yq -N -r '.spec.secretStoreRef.kind' "$tmp/external.yaml" | sort -u)" = SecretStore ] &&
    [ "$(yq -r 'select(.metadata.name == "langfuse-app") | .spec.data[0].remoteRef.key' "$tmp/external.yaml")" = team/langfuse-app ]
}

# 렌더링 결과가 참조하는 "<Secret> <키>". 볼륨처럼 Secret 전체를 쓰면 키는 *
chart_refs() {
  local out=$tmp/render.yaml
  helm template bot-platform "$chart" -n bot-platform "$@" >"$out" || return 1
  yq 'select(.kind != "CustomResourceDefinition")' "$out" >"$tmp/no-crd.yaml"
  {
    yq -N -r '.. | select(tag == "!!map" and has("secretKeyRef")) | .secretKeyRef | .name + " " + .key' "$tmp/no-crd.yaml"
    yq -N -r '.. | select(tag == "!!map" and has("secretRef")) | .secretRef.name + " *"' "$tmp/no-crd.yaml"
    yq -N -r 'select(.kind == "ObjectStore") | .spec.configuration.s3Credentials[] | .name + " " + .key' "$tmp/no-crd.yaml"
    yq -N -r 'select(.kind == "ClickHouseCluster") | .spec.settings.defaultUserPassword.secret | .name + " " + .key' "$tmp/no-crd.yaml"
    yq -N -r '.. | select(tag == "!!map" and has("volumes")) | .volumes[] | select(has("secret")) | .secret.secretName + " *"' "$tmp/no-crd.yaml"
    yq -N -r 'select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "Job") |
      .spec.template.spec.volumes[] | select(has("projected")) | .projected.sources[] | select(has("secret")) | .secret.name + " *"' "$tmp/no-crd.yaml"
  } | sort -u >"$tmp/refs"
  # 차트 안에서 생기는 Secret(Certificate, Secret 리소스)과 CNPG 운영자가 스스로 만드는 webhook 인증서는 뺌
  {
    yq -N -r 'select(.kind == "Certificate") | .spec.secretName' "$tmp/no-crd.yaml"
    yq -N -r 'select(.kind == "Secret") | .metadata.name' "$tmp/no-crd.yaml"
    echo cnpg-webhook-cert
  } >"$tmp/internal"
  awk 'NR == FNR { internal[$1] = 1; next } $1 != "" && !($1 in internal)' "$tmp/internal" "$tmp/refs"
}

all_refs() {
  chart_refs -f values-local.yaml && chart_refs -f values-company.yaml -f tests/fixtures/values/company-site.yaml
}

known_keys() {
  schema_keys '.'
  yq -r '(.generated[], .certificates[]) | .name as $s | .keys[] | $s + "/" + .' secrets.schema.yaml
}

# Compose가 읽는 비밀값 파일의 "<Secret>/<키>"
compose_refs() {
  yq -N -r '.secrets // {} | .[].file' compose/*.yaml | sed -n 's|^${BOT_SECRETS_DIR:?}/||p' | sort -u
}

compose_refs_are_in_schema() {
  compose_refs >"$tmp/compose"
  [ -s "$tmp/compose" ] || { echo "참조를 하나도 찾지 못함"; return 1; }
  [ "$(wc -l <"$tmp/compose")" -eq "$(yq -N -r '.secrets // {} | .[].file' compose/*.yaml | sort -u | wc -l)" ] ||
    { echo "BOT_SECRETS_DIR 밖의 비밀값 파일이 있음"; return 1; }
  known_keys | sort >"$tmp/known"
  comm -23 "$tmp/compose" "$tmp/known" >"$tmp/unknown"
  [ ! -s "$tmp/unknown" ] || { echo "스키마에 없는 키:"; cat "$tmp/unknown"; return 1; }
}

chart_refs_are_in_schema() {
  local s k n=0 known
  known=$(known_keys)
  all_refs >"$tmp/all" || return 1
  while read -r s k; do
    n=$((n + 1))
    if [ "$k" = '*' ]; then
      grep -q "^$s/" <<<"$known" || { echo "스키마에 없는 Secret: $s"; return 1; }
    else
      grep -qxF "$s/$k" <<<"$known" || { echo "스키마에 없는 키: $s/$k"; return 1; }
    fi
  done <"$tmp/all"
  [ "$n" -gt 0 ] || { echo "참조를 하나도 찾지 못함"; return 1; }
}

schema_keys_are_read_by_chart() {
  local s k
  all_refs >"$tmp/all" || return 1
  while IFS=/ read -r s k; do
    grep -qxF "$s $k" "$tmp/all" && continue
    # 볼륨으로 통째로만 읽는 Secret은 키를 대조할 수 없음. 키를 골라 읽는 곳이 있으면 모든 키가 거기 있어야 함
    # seaweedfs_s3_config만 SeaweedFS가 볼륨으로 읽음
    if grep -qxF "$s *" "$tmp/all" && { [ "$k" = seaweedfs_s3_config ] || ! grep "^$s " "$tmp/all" | grep -qv ' \*$'; }; then
      continue
    fi
    # CNPG가 만드는 Secret은 서비스 템플릿이 들어오기 전까지 Compose만 읽음
    if schema_keys 'select(has("k8s"))' | grep -qxF "$s/$k" && compose_refs | grep -qxF "$s/$k"; then
      continue
    fi
    echo "차트가 읽지 않음: $s/$k"
    return 1
  done < <(schema_keys 'select(has("pending") | not)')
  # pending인데 차트가 읽기 시작했으면 지워야 함
  while IFS=/ read -r s k; do
    ! grep -q "^$s " "$tmp/all" || { echo "pending을 지워야 함: $s"; return 1; }
  done < <(schema_keys 'select(has("pending"))')
}

# CNPG가 만드는 Secret은 쿠버네티스의 파드가 읽지 않으면 남겨 둘 이유가 없음
generated_keys_are_made_and_read_by_chart() {
  local s k n=0
  all_refs >"$tmp/all" || return 1
  while read -r s k; do
    n=$((n + 1))
    grep -qxF "$s $k" "$tmp/all" || { echo "차트가 읽지 않음: $s/$k"; return 1; }
    [ "$(S=$s yq -N 'select(.kind == "DatabaseRole" and .spec.password.secret == strenv(S)) | .spec.password.mode' "$tmp/no-crd.yaml")" = generate ] ||
      { echo "비밀번호를 만드는 DatabaseRole이 없음: $s"; return 1; }
  done < <(yq -r '.generated[] | .name as $s | .keys[] | $s + " " + .' secrets.schema.yaml)
  [ "$n" -gt 0 ] || { echo "generated가 비어 있음"; return 1; }
}

# 빠진 키는 이름을 모두 알리고 아무것도 만들지 않음
missing_keys_are_rejected() {
  { grep -v '^LANGFUSE_SALT=\|^OPENSEARCH_ADMIN_PASSWORD=' "$tmp/good.env"; echo LANGFUSE_SALT=; } >"$tmp/missing.env"
  chmod 600 "$tmp/missing.env"
  rm -rf "$tmp/out" "$tmp/apply.args"
  fails '없거나 빈 키: LANGFUSE_SALT OPENSEARCH_ADMIN_PASSWORD' files --env "$tmp/missing.env" --out "$tmp/out" || return 1
  fails '없거나 빈 키' k8s --context fake --env "$tmp/missing.env" || return 1
  if [ -e "$tmp/out" ] || [ -e "$tmp/apply.args" ]; then echo "일부를 만듦"; return 1; fi
}

env_file_must_be_0600() {
  local mode
  rm -rf "$tmp/out" "$tmp/apply.args"
  cp "$tmp/good.env" "$tmp/wide.env"
  for mode in 644 640 604 400 700; do
    chmod "$mode" "$tmp/wide.env"
    fails '권한이 0600이 아님' files --env "$tmp/wide.env" --out "$tmp/out" || return 1
    fails '권한이 0600이 아님' k8s --context fake --env "$tmp/wide.env" || return 1
    chmod 600 "$tmp/wide.env"
  done
  if [ -e "$tmp/out" ] || [ -e "$tmp/apply.args" ]; then echo "일부를 만듦"; return 1; fi
  fails '비밀값 파일이 없음' files --env "$tmp/none.env" --out "$tmp/out"
}

check_rejects_bad_files() {
  local f=$tmp/out/langfuse-app/salt mode
  generate || return 1
  for mode in 644 640 400; do
    chmod "$mode" "$f"
    fails "권한 0600인 일반 파일이 아님: $f" check --out "$tmp/out" || return 1
  done
  rm -f "$f"
  fails '빠진 키: langfuse-app/salt' check --out "$tmp/out" || return 1
  : >"$f"
  chmod 600 "$f"
  fails "빈 파일: $f" check --out "$tmp/out" || return 1
  rm -f "$f"
  ln -s "$tmp/good.env" "$f"
  fails "일반 파일이 아님: $f" check --out "$tmp/out"
}

check_rejects_open_folders() {
  local d mode
  generate || return 1
  for d in "$tmp/out" "$tmp/out/langfuse-app"; do
    for mode in 755 750 701 500; do
      chmod "$mode" "$d"
      fails "권한 0700인 폴더가 아님: $d" check --out "$tmp/out" || { chmod 700 "$d"; return 1; }
      chmod 700 "$d"
    done
  done
  chmod g+s "$tmp/out" "$tmp/out/langfuse-app"
  secrets check --out "$tmp/out" >/dev/null
}

# 비밀값 파일마다 "<체크섬> <크기> <경로>"
snapshot() { (cd "$tmp/out" && find . -type f -exec cksum {} + | sort -k3); }

# 마지막 대상이 막혀 있어도 앞의 파일이 바뀌지 않음
blocked_target_changes_nothing() {
  local last before
  last=$(yq -r '.secrets[] | .name as $s | .keys[] | $s + "/" + .key' secrets.schema.yaml | tail -n 1)
  sed 's/$/-new/' "$tmp/good.env" >"$tmp/new.env"
  chmod 600 "$tmp/new.env"

  # 파일 자리에 폴더
  generate || return 1
  rm "$tmp/out/$last" && mkdir "$tmp/out/$last" || return 1
  before=$(snapshot)
  fails '파일 자리에 폴더가 있음' files --env "$tmp/new.env" --out "$tmp/out" || return 1
  same "$before" "$(snapshot)" "파일이 바뀜" || return 1

  # 폴더 자리에 파일
  generate || return 1
  rm -rf "$tmp/out/${last%/*}" && : >"$tmp/out/${last%/*}" || return 1
  before=$(snapshot)
  fails "${last%/*}" files --env "$tmp/new.env" --out "$tmp/out" || return 1
  same "$before" "$(snapshot)" "파일이 바뀜"
}

# 저장소 복사본에서 돌려 실제 작업 폴더에는 아무것도 만들지 않음
out_inside_repo_must_be_ignored() {
  local repo=$tmp/repo msg='git이 무시하는 경로로 확인되지 않음'
  rm -rf "$repo" "$tmp/link" "$tmp/outer" "$tmp/repolink"
  mkdir -p "$repo/local" "$repo/docs" "$repo/out" "$tmp/outer"
  cp local/secrets.sh "$repo/local/"
  cp secrets.schema.yaml .gitignore "$repo/"
  git init -q "$repo" || return 1
  ln -s "$repo/docs" "$tmp/link"
  ln -s "$repo/docs" "$tmp/outer/langfuse-app"
  ln -s "$repo" "$tmp/repolink"
  (
    cd "$repo" || exit 1
    for out in leak "$repo/leak" "$repo" leak/ out/../leak "$tmp/link" "$tmp/link/new" "$tmp/outer"; do
      fails "$msg" files --env "$tmp/good.env" --out "$out" || exit 1
      fails "$msg" check --out "$out" || exit 1
    done
    fails '없는 폴더 뒤에 ..이 있음' files --env "$tmp/good.env" --out out/none/../../leak || exit 1
    # 링크 경로로 실행해 저장소 루트와 --out의 표기가 달라도 거부
    (cd "$tmp/repolink" && fails "$msg" files --env "$tmp/good.env" --out "$repo/leak") || exit 1
    [ -z "$(find "$repo" "$tmp/outer" -name salt)" ] || { echo "거부하고도 파일을 만듦"; exit 1; }
    for out in out/secrets "$repo/out/new/" ./out/./dot; do
      if ! secrets files --env "$tmp/good.env" --out "$out" >/dev/null ||
        ! secrets check --out "$out" >/dev/null; then
        echo "무시하는 경로를 거부함: $out"
        exit 1
      fi
    done
    # 무시 규칙에 걸려도 이미 추적 중인 파일이면 커밋됨
    git add -f out/secrets/langfuse-app/salt || exit 1
    fails "$msg" files --env "$tmp/good.env" --out out/secrets || exit 1
    # git 저장소가 아닌 복사본은 커밋될 곳이 없어 막지 않음
    rm -rf .git
    secrets files --env "$tmp/good.env" --out leak >/dev/null
  )
}

# bad_line <줄> <메시지>
bad_line() {
  { cat "$tmp/good.env"; printf '%s\n' "$1"; } >"$tmp/bad.env"
  chmod 600 "$tmp/bad.env"
  fails "$2" files --env "$tmp/bad.env" --out "$tmp/out" || return 1
  ! grep -qF leak-me "$tmp/err" "$tmp/stdout" || { echo "값이 출력됨: $1"; return 1; }
}

malformed_env_is_rejected() {
  rm -rf "$tmp/out"
  bad_line 'leak-me-no-equals' '이름=값 형식이 아님' &&
    bad_line 'export A=leak-me' '이름=값 형식이 아님' &&
    bad_line 'A="leak-me"' '따옴표 없이' &&
    bad_line "A='leak-me'" '따옴표 없이' &&
    bad_line 'A=leak-me ' '공백이나 CR' &&
    bad_line 'A= leak-me' '공백이나 CR' &&
    bad_line "A=leak-me$(printf '\r')" '공백이나 CR' &&
    bad_line 'LANGFUSE_SALT=leak-me' '두 번 나옴' &&
    [ ! -e "$tmp/out" ]
}

# 성공과 실패 경로의 화면 출력에 값, base64 값, 조립한 S3 설정이 없음. bash -x로 불러도 같음
output_never_contains_values() {
  local log=$tmp/log var v
  generate || return 1
  cp "$tmp/good.env" "$tmp/dup.env"
  head -1 "$tmp/good.env" >>"$tmp/dup.env"
  grep -v '^LANGFUSE_SALT=' "$tmp/good.env" >"$tmp/missing.env"
  chmod 600 "$tmp/dup.env" "$tmp/missing.env"
  : >"$log"
  run() { bash -x local/secrets.sh "$@" >>"$log" 2>&1; }
  run files --env "$tmp/good.env" --out "$tmp/out" || return 1
  run check --out "$tmp/out" || return 1
  run k8s --context fake --env "$tmp/good.env" || return 1
  run external --store site || return 1
  run files --env "$tmp/dup.env" --out "$tmp/out" && return 1
  run k8s --context fake --env "$tmp/missing.env" && return 1
  chmod 644 "$tmp/out/langfuse-app/salt"
  run check --out "$tmp/out" && return 1
  grep -q '비밀값 파일' "$log" || { echo "출력을 모으지 못함"; return 1; }
  for var in $vars; do
    v=$(value "$var")
    # 무작위 꼬리, 값 전체의 base64
    if grep -qF -e "${v##* }" -e "$(printf '%s' "$v" | base64 | tr -d '\n')" "$log"; then
      echo "값이 출력됨: $var"
      return 1
    fi
  done
}

bad_arguments_are_rejected() {
  fails '--context가 필요함' k8s --env "$tmp/good.env" &&
    fails '--store가 필요함' external &&
    fails '인자가 있음' check --env "$tmp/good.env" &&
    fails '값이 없음' files --env &&
    fails '사용법' unknown
}

secret_files_are_ignored_by_git() {
  git check-ignore -q .env && git check-ignore -q out/secrets/langfuse-app/salt
}

ran=0 failed=0
for t in files_hold_every_schema_key files_hold_env_values seaweedfs_config_matches_keys \
  files_and_folders_are_private k8s_and_files_hold_same_keys k8s_s3_config_adds_backup_account external_and_k8s_hold_same_keys \
  external_template_builds_same_s3_config external_options_apply chart_refs_are_in_schema \
  compose_refs_are_in_schema schema_keys_are_read_by_chart generated_keys_are_made_and_read_by_chart \
  missing_keys_are_rejected env_file_must_be_0600 check_rejects_bad_files \
  check_rejects_open_folders blocked_target_changes_nothing out_inside_repo_must_be_ignored \
  malformed_env_is_rejected output_never_contains_values \
  bad_arguments_are_rejected secret_files_are_ignored_by_git; do
  ran=$((ran + 1))
  if "$t"; then echo "ok $t"; else echo "FAIL $t"; failed=$((failed + 1)); fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
