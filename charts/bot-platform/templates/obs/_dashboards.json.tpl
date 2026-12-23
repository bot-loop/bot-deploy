[
  {
    "name": "봇 실행",
    "filters": [{"column": "environment", "type": "stringOptions", "operator": "none of", "value": ["canary"]}],
    "widgets": [
      {
        "name": "봇 실행: 봇별 실행 수",
        "view": "observations",
        "dimensions": [{"field": "traceName"}],
        "metrics": [{"measure": "count", "agg": "count"}],
        "filters": [{"column": "isRootObservation", "type": "boolean", "operator": "=", "value": true}],
        "chartType": "BAR_TIME_SERIES",
        "place": [0, 0, 6, 5]
      },
      {
        "name": "봇 실행: 봇별 실행 시간 p95",
        "view": "observations",
        "dimensions": [{"field": "traceName"}],
        "metrics": [{"measure": "latency", "agg": "p95"}],
        "filters": [{"column": "isRootObservation", "type": "boolean", "operator": "=", "value": true}],
        "chartType": "LINE_TIME_SERIES",
        "place": [6, 0, 6, 5]
      },
      {
        "name": "봇 실행: 봇별 오류 수",
        "view": "observations",
        "dimensions": [{"field": "traceName"}],
        "metrics": [{"measure": "count", "agg": "count"}],
        "filters": [{"column": "level", "type": "stringOptions", "operator": "any of", "value": ["ERROR"]}],
        "chartType": "BAR_TIME_SERIES",
        "place": [0, 5, 6, 5]
      },
      {
        "name": "봇 실행: 도구별 실행 수",
        "view": "observations",
        "dimensions": [{"field": "name"}],
        "metrics": [{"measure": "count", "agg": "count"}],
        "filters": [{"column": "type", "type": "stringOptions", "operator": "any of", "value": ["TOOL"]}],
        "chartType": "HORIZONTAL_BAR",
        "place": [6, 5, 6, 5]
      },
      {
        "name": "봇 실행: 모델별 토큰",
        "view": "observations",
        "dimensions": [{"field": "providedModelName"}],
        "metrics": [{"measure": "totalTokens", "agg": "sum"}],
        "filters": [{"column": "type", "type": "stringOptions", "operator": "any of", "value": ["GENERATION"]}],
        "chartType": "BAR_TIME_SERIES",
        "place": [0, 10, 6, 5]
      },
      {
        "name": "봇 실행: 모델별 비용(USD)",
        "view": "observations",
        "dimensions": [{"field": "providedModelName"}],
        "metrics": [{"measure": "totalCost", "agg": "sum"}],
        "filters": [{"column": "type", "type": "stringOptions", "operator": "any of", "value": ["GENERATION"]}],
        "chartType": "BAR_TIME_SERIES",
        "place": [6, 10, 6, 5]
      }
    ]
  }
]
