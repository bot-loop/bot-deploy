{
  "policy": {
    "description": "pgAudit 기록 13개월 보관",
    "default_state": "keep",
    "states": [
      {"name": "keep", "actions": [], "transitions": [{"state_name": "delete", "conditions": {"min_index_age": "428d"}}]},
      {"name": "delete", "actions": [{"delete": {}}], "transitions": []}
    ],
    "ism_template": [{"index_patterns": ["pg-audit-*"], "priority": 100}]
  }
}
