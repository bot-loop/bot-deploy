{
  "index_patterns": ["pg-audit-*"],
  "template": {
    "settings": {"number_of_shards": 1, "auto_expand_replicas": "0-1"},
    "mappings": {"date_detection": false, "properties": {"ts": {"type": "date"}}}
  }
}
