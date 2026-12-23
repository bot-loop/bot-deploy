// Langfuse의 보관 기간·대시보드를 맞추고 개인정보 가림과 LLM 연결을 확인하는 일일 작업
// 사용법: node daily.mjs        바로 한 번, 뒤로는 하루 한 번. 실패하면 한 시간 뒤 다시
//         node daily.mjs once   한 번. 실패하면 종료 코드 1
// Helm과 Compose가 이 파일 하나를 함께 씀(docs/design/obs.md)
import { createHash, createHmac, randomBytes, randomInt } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { setTimeout as sleep } from "node:timers/promises";

const DAY = 24 * 60 * 60 * 1000;
const HOUR = 60 * 60 * 1000;
const MASK = "****";
// 대시보드와 집계에서 뺄 수 있게 확인용 trace에 붙이는 환경 이름
const CANARY_ENVIRONMENT = "canary";
const OK_FILE = "/tmp/obs-daily.ok";

function env(name) {
  const value = process.env[name];
  if (!value) throw new Error(`환경 변수 없음: ${name}`);
  return value;
}

const config = {
  langfuse: env("LANGFUSE_URL"),
  publicKey: env("LANGFUSE_PUBLIC_KEY"),
  secretKey: env("LANGFUSE_SECRET_KEY"),
  collector: env("OTEL_COLLECTOR_URL"),
  clickhouse: env("CLICKHOUSE_URL"),
  clickhouseUser: env("CLICKHOUSE_USER"),
  clickhousePassword: env("CLICKHOUSE_PASSWORD"),
  s3: env("S3_URL"),
  s3Bucket: env("S3_BUCKET"),
  s3AccessKey: env("S3_ACCESS_KEY"),
  s3SecretKey: env("S3_SECRET_KEY"),
  retentionDays: Number(env("RETENTION_DAYS")),
  dashboards: env("DASHBOARDS_FILE"),
  webhook: env("ALERT_WEBHOOK_URL"),
  readySeconds: Number(env("READY_TIMEOUT_SECONDS")),
  arriveSeconds: Number(env("ARRIVE_TIMEOUT_SECONDS")),
};
if (!Number.isInteger(config.retentionDays) || config.retentionDays < 1) {
  throw new Error("RETENTION_DAYS가 1 이상의 정수가 아님");
}

const log = (message) => console.log(`${new Date().toISOString()} ${message}`);

async function request(url, options = {}) {
  const res = await fetch(url, { signal: AbortSignal.timeout(60_000), ...options });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`${options.method ?? "GET"} ${new URL(url).pathname}: HTTP ${res.status} ${text.slice(0, 300)}`);
  }
  return text;
}

async function api(method, path, body) {
  const auth = Buffer.from(`${config.publicKey}:${config.secretKey}`).toString("base64");
  const headers = { authorization: `Basic ${auth}`, "content-type": "application/json" };
  const text = await request(config.langfuse + path, { method, headers, body: body && JSON.stringify(body) });
  return text ? JSON.parse(text) : null;
}

async function clickhouse(sql, params = {}) {
  const url = new URL(config.clickhouse);
  for (const [name, value] of Object.entries(params)) url.searchParams.set(`param_${name}`, value);
  const text = await request(url, {
    method: "POST",
    headers: {
      "X-ClickHouse-User": config.clickhouseUser,
      "X-ClickHouse-Key": config.clickhousePassword,
    },
    body: sql,
  });
  return text.split("\n").filter(Boolean);
}

// AWS 서명 버전 4의 GET. path는 /버킷/객체, query의 값은 문자열
async function s3(path, query = {}) {
  const url = new URL(path, config.s3);
  url.search = Object.keys(query).sort().map((k) => `${k}=${encodeURIComponent(query[k])}`).join("&");
  const sha256 = (text) => createHash("sha256").update(text).digest("hex");
  const hmac = (key, text) => createHmac("sha256", key).update(text).digest();
  const time = new Date().toISOString().replace(/[-:]|\.\d+/g, "");
  const scope = [time.slice(0, 8), "us-east-1", "s3", "aws4_request"];
  const signed = { host: url.host, "x-amz-content-sha256": sha256(""), "x-amz-date": time };
  const names = Object.keys(signed).join(";");
  const canonical = ["GET", url.pathname, url.search.slice(1),
    ...Object.entries(signed).map(([name, value]) => `${name}:${value}`), "", names, sha256("")].join("\n");
  const key = scope.reduce(hmac, `AWS4${config.s3SecretKey}`);
  const signature = hmac(key, ["AWS4-HMAC-SHA256", time, scope.join("/"), sha256(canonical)].join("\n")).toString("hex");
  const { host, ...headers } = signed;
  headers.authorization =
    `AWS4-HMAC-SHA256 Credential=${config.s3AccessKey}/${scope.join("/")}, SignedHeaders=${names}, Signature=${signature}`;
  return request(url, { headers });
}

async function until(seconds, what, probe) {
  const deadline = Date.now() + seconds * 1000;
  let last = "";
  for (;;) {
    try {
      const found = await probe();
      if (found) return found;
    } catch (error) {
      last = ` (${error.message})`;
    }
    if (Date.now() >= deadline) throw new Error(`${seconds}초 안에 ${what}${last}`);
    await sleep(Math.min(3000, seconds * 200));
  }
}

const ready = () => until(config.readySeconds, "Langfuse가 준비되지 않음", async () => {
  await request(`${config.langfuse}/api/public/ready`);
  return true;
});

// Langfuse의 보관 기간 기능은 유료 라이선스에서만 동작하므로 ClickHouse TTL을 직접 둠
const TTL_COLUMNS = {
  events_full: "start_time", events_core: "start_time", observations: "start_time",
  traces: "timestamp", scores: "timestamp",
};

async function retention() {
  const engines = async () => new Map((await clickhouse(
    "SELECT name, engine_full FROM system.tables WHERE database = currentDatabase() FORMAT JSONEachRow",
  )).map((line) => JSON.parse(line)).map((row) => [row.name, row.engine_full]));
  const wrong = async () => {
    const found = await engines();
    return Object.entries(TTL_COLUMNS)
      .filter(([table, column]) =>
        !(found.get(table) ?? "").includes(`TTL toDate(${column}) + toIntervalDay(${config.retentionDays})`))
      .map(([table]) => table);
  };
  // 값이 같은 TTL을 다시 적으면 전체 파트를 다시 계산하므로 다른 테이블만 바꿈
  for (const table of await wrong()) {
    await clickhouse(
      `ALTER TABLE ${table} MODIFY TTL toDate(${TTL_COLUMNS[table]}) + INTERVAL ${config.retentionDays} DAY DELETE`);
    log(`${table}: 보관 ${config.retentionDays}일로 바꿈`);
  }
  // 여러 대면 다른 복제본이 답할 수 있어 잠깐 기다림
  let left = [];
  await until(config.arriveSeconds, "보관 기간이 적용되지 않은 테이블이 있음", async () => {
    left = await wrong();
    if (left.length) throw new Error(left.join(", "));
    return true;
  });
}

async function byName(path) {
  const found = new Map();
  for (let page = 1; ; page++) {
    const { data, meta } = await api("GET", `${path}?page=${page}&limit=100`);
    for (const item of data) found.set(item.name, item.id);
    if (page >= meta.totalPages) return found;
  }
}

async function upsert(path, existing, body) {
  const id = existing.get(body.name);
  if (id) await api("PATCH", `${path}/${id}`, body);
  return id ?? (await api("POST", path, body)).id;
}

async function dashboards() {
  const base = "/api/public/unstable";
  const files = JSON.parse(await readFile(config.dashboards, "utf8"));
  const oldWidgets = await byName(`${base}/dashboard-widgets`);
  const oldDashboards = await byName(`${base}/dashboards`);
  for (const { widgets, ...dashboard } of files) {
    const placed = [];
    for (const [i, { place: [x, y, width, height], ...widget }] of widgets.entries()) {
      const widgetId = await upsert(`${base}/dashboard-widgets`, oldWidgets, widget);
      placed.push({ type: "widget", id: `w${i + 1}`, widgetId, x, y, width, height });
    }
    await upsert(`${base}/dashboards`, oldDashboards, { ...dashboard, definition: { widgets: placed } });
  }
}

// 모델 호출은 게이트웨이만 하고 공급사 API 키는 Langfuse에 두지 않음
async function llmConnections() {
  const { meta } = await api("GET", "/api/public/llm-connections?limit=1");
  if (meta.totalItems !== 0) throw new Error(`Langfuse에 저장된 LLM 연결이 ${meta.totalItems}개 있음. 공급사 키를 지움`);
}

// 속성값이 아니거나 redaction이 건너뛰는 자리. 값이 자리마다 달라 알림에서 어디가 샜는지 보임
const OTHER_PLACES = [
  "scopeVersion", "traceState", "linkTraceState", "linkAttribute", "attributeName", "summaryAttribute", "schemaUrl", "entityRef",
];

// group은 0이나 1. 묶음끼리 값이 겹치지 않게 번호의 앞부분에 넣음
function fakePersonalData(group) {
  const digits = (n) => Array.from({ length: n }, () => randomInt(10)).join("");
  const tail = digits(4);
  const card = digits(4);
  const rrn = digits(6);
  return {
    phone: `010-00${group}0-${tail}`,
    phoneDigits: `01000${group}0${tail}`,
    phoneNational: `10-00${group}0-${tail}`,
    rrn: `00010${group + 1}-3${rrn}`,
    email: `canary-${randomBytes(4).toString("hex")}@example.com`,
    card: `4000-000${group}-0000-${card}`,
    cardDigits: `4000000${group}0000${card}`,
    ...Object.fromEntries(OTHER_PLACES.map((place, i) => [place, `010-00${group}${i + 1}-${digits(4)}`])),
    // 개인 키 본문의 마지막 줄. JSON으로 저장되면 줄바꿈이 \n으로 바뀌므로 한 줄만 찾고, /가 \/로 바뀌지 않게 16진수로 둠
    privateKey: randomBytes(32).toString("hex"),
  };
}

const pem = (lastLine) =>
  ["-----BEGIN PRIVATE KEY-----", `MIIE${"A".repeat(60)}`, lastLine, "-----END PRIVATE KEY-----"].join("\n");

// 값에는 가릴 형식이 없고 속성 이름 때문에 가려져야 하는 값. 이름마다 달라 알림에서 어느 이름이 샜는지 보임
const SENSITIVE_NAMES = ["password", "secret", "api_key", "authorization"];
const fakeNamedSecrets = () =>
  Object.fromEntries(SENSITIVE_NAMES.map((name) => [name, `plain-${randomBytes(4).toString("hex")}`]));

const attributes = (values) => Object.entries(values).map(([key, value]) => ({
  key, value: typeof value === "string" ? { stringValue: value } : value,
}));

// 이벤트가 있는 span과 없는 span. Collector가 이벤트마다 처리하면 뒤의 것만 가려지지 않으므로 값도 따로 둠
const canarySpans = () => [true, false].map((withEvent, group) => ({
  withEvent,
  marker: `canary-${randomBytes(6).toString("hex")}`,
  fake: fakePersonalData(group),
  named: fakeNamedSecrets(),
}));

// SDK 마스킹을 거치지 않은 trace. 지나갈 수 있는 자리마다 가짜 개인정보를 둠
function canaryTrace(traceId, spans) {
  const now = BigInt(Date.now()) * 1_000_000n;
  return {
    resourceSpans: spans.map(({ withEvent, marker, fake, named }) => {
      const oddAttributes = {
        [`contact ${fake.attributeName}`]: "이름에 번호가 든 속성",
        // redaction이 자기가 쓴 요약으로 보고 건너뛰는 이름
        "redaction.masked.keys": fake.summaryAttribute,
      };
      return {
        schemaUrl: `https://example.com/${fake.schemaUrl}`,
        resource: {
          attributes: attributes({ "service.name": "obs-daily", "canary.owner": fake.phone }),
          entityRefs: [{ type: "service", idKeys: [fake.entityRef] }],
        },
        scopeSpans: [{
          schemaUrl: `https://example.com/${fake.schemaUrl}`,
          scope: { name: `obs-daily ${fake.email}`, version: `1.0 ${fake.scopeVersion}` },
          spans: [{
            traceId,
            spanId: randomBytes(8).toString("hex"),
            traceState: `canary=${fake.traceState}`,
            name: `obs-daily ${fake.phone}`,
            kind: 1,
            startTimeUnixNano: String(now - 1_000_000n),
            endTimeUnixNano: String(now),
            attributes: attributes({
              "langfuse.environment": CANARY_ENVIRONMENT,
              "langfuse.observation.input": JSON.stringify({ marker, text: `연락처\n${fake.phone}\n${fake.phoneDigits}\n${pem(fake.privateKey)}` }),
              "langfuse.observation.output": `${marker} ${fake.email} ${fake.rrn} +82 ${fake.phoneNational}`,
              "langfuse.observation.metadata.contact": fake.phone,
              "langfuse.observation.metadata.pem": pem(fake.privateKey),
              "canary.card": { intValue: fake.cardDigits },
              "canary.list": { arrayValue: { values: [{ stringValue: fake.card }] } },
              ...Object.fromEntries(Object.entries(named).map(([name, value]) => [`canary.${name}`, value])),
              ...(withEvent ? {} : oddAttributes),
            }),
            status: { code: 2, message: `실패 ${fake.phone}` },
            events: withEvent ? [{
              timeUnixNano: String(now),
              name: `문의 ${fake.phone}`,
              attributes: attributes({ email: fake.email, ...oddAttributes }),
            }] : [],
            links: [{
              traceId: randomBytes(16).toString("hex"),
              spanId: randomBytes(8).toString("hex"),
              traceState: `canary=${fake.linkTraceState}`,
              attributes: attributes({ contact: fake.linkAttribute }),
            }],
          }],
        }],
      };
    }),
  };
}

// Langfuse가 받은 그대로 올려 둔 원본. ClickHouse에 옮기지 않는 자리까지 들어 있음
// 이름이 otel/<프로젝트>/<UTC로 분까지>/<임의 값>.json이라 보낸 때부터 지금까지를 훑어 표시로 찾음
async function received(projectId, markers, since) {
  const seen = new Set();
  return until(config.arriveSeconds, `확인용 trace가 ${config.s3Bucket}에 저장되지 않음`, async () => {
    for (let minute = Math.floor(since / 60_000); minute <= Date.now() / 60_000; minute++) {
      const at = new Date(minute * 60_000).toISOString().slice(0, 16).replace(/[-T:]/g, "/");
      const query = { "list-type": "2", prefix: `otel/${projectId}/${at}/` };
      for (;;) {
        const page = await s3(`/${config.s3Bucket}`, query);
        for (const [, key] of page.matchAll(/<Key>([^<]+)<\/Key>/g)) {
          if (seen.has(key)) continue;
          const text = await s3(`/${config.s3Bucket}/${key}`);
          if (markers.every((marker) => text.includes(marker))) return text;
          seen.add(key);
        }
        const next = page.match(/<NextContinuationToken>([^<]+)</);
        if (!next) break;
        query["continuation-token"] = next[1];
      }
    }
    return false;
  });
}

async function masking() {
  const traceId = randomBytes(16).toString("hex");
  const spans = canarySpans();
  const markers = spans.map(({ marker }) => marker);
  const sent = Date.now();
  await request(`${config.collector}/v1/traces`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(canaryTrace(traceId, spans)),
  });
  const check = (place, text) => {
    const leaked = spans.flatMap(({ withEvent, fake, named }) => {
      const kinds = Object.entries({ ...fake, ...named }).filter(([, value]) => text.includes(value)).map(([kind]) => kind);
      return kinds.length ? [`${withEvent ? "" : "이벤트 없는 span: "}${kinds.join(", ")}`] : [];
    });
    if (leaked.length) throw new Error(`가려지지 않은 개인정보가 ${place}에 저장됨: ${leaked.join("; ")} (trace ${traceId})`);
  };
  const stored = {};
  for (const table of ["events_full", "events_core"]) {
    stored[table] = await until(config.arriveSeconds, `확인용 trace가 ${table}에 저장되지 않음`, async () => {
      const rows = await clickhouse(
        `SELECT * FROM ${table} WHERE trace_id = {trace:String} FORMAT JSONEachRow`, { trace: traceId });
      return new Set(rows.map((row) => JSON.parse(row).span_id)).size === spans.length && rows;
    });
    check(table, stored[table].join("\n"));
  }
  // 내용이 통째로 빠진 것을 가려진 것으로 읽지 않음
  if (!markers.every((marker) => stored.events_full.some((row) => row.includes(marker) && row.includes(MASK)))) {
    throw new Error(`확인용 trace의 내용이 저장되지 않음 (trace ${traceId})`);
  }
  check(config.s3Bucket, await received(JSON.parse(stored.events_full[0]).project_id, markers, sent));
  await api("DELETE", `/api/public/traces/${traceId}`);
}

async function alert(failures) {
  const text = [`[bot-platform] Langfuse 일일 확인 실패 ${failures.length}건`, ...failures].join("\n");
  if (config.webhook === "none") {
    log("ALERT_WEBHOOK_URL이 none이라 알림을 보내지 않음");
    return;
  }
  // 웹훅 주소가 곧 비밀값이라 오류에 적지 않음
  const res = await fetch(config.webhook, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ text }),
    signal: AbortSignal.timeout(30_000),
  }).catch((error) => { throw new Error(`알림 전송 실패: ${error.cause?.code ?? error.name}`); });
  if (!res.ok) throw new Error(`알림 전송 실패: HTTP ${res.status}`);
  log("알림 보냄");
}

const CHECKS = { "보관 기간": retention, "대시보드": dashboards, "LLM 연결": llmConnections, "개인정보 가림": masking };

async function run() {
  const failures = [];
  try {
    await ready();
    for (const [name, check] of Object.entries(CHECKS)) {
      try {
        await check();
        log(`ok ${name}`);
      } catch (error) {
        failures.push(`${name}: ${error.message}`);
      }
    }
  } catch (error) {
    failures.push(error.message);
  }
  for (const line of failures) log(`FAIL ${line}`);
  if (failures.length) await alert(failures).catch((error) => log(`FAIL ${error.message}`));
  return failures.length === 0;
}

if (process.argv[2] === "once") {
  process.exitCode = (await run()) ? 0 : 1;
} else {
  for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, () => process.exit(0));
  for (;;) {
    const ok = await run();
    // 헬스체크는 이 파일이 25시간 안에 바뀌었는지 봄
    if (ok) await writeFile(OK_FILE, "");
    await sleep(ok ? DAY : HOUR);
  }
}
