# 보관 정책은 색인을 만들 때 붙으므로 첫 기록을 보내기 전에 등록함. 이미 있으면 덮어씀
set -eu
url=https://opensearch-cluster-master:9200
policy=$url/_plugins/_ism/policies/pg-audit

# 비밀번호를 명령 인자에 남기지 않음
call() {
  printf 'Authorization: Basic %s\n' \
    "$( (printf admin: && cat /run/secrets/opensearch/password) | base64 -w0)" |
    curl -sSk --max-time 30 -H @- "$@"
}
put() { call --fail-with-body -X PUT -H 'Content-Type: application/json' --data-binary "@$1" "$2"; }

version=$(call --retry 60 --retry-delay 5 --retry-all-errors "$policy" |
  sed -n 's/.*"_seq_no":\([0-9]*\),"_primary_term":\([0-9]*\).*/?if_seq_no=\1\&if_primary_term=\2/p')
put /etc/pg-audit/retention.json "$policy$version"
put /etc/pg-audit/index.json "$url/_index_template/pg-audit"
