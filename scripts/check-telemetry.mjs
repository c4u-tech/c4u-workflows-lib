#!/usr/bin/env node
// Confere a telemetria de um serviço contra o padrão de observabilidade, pelo lado de
// fora: lê o que um coletor gravou em arquivo e o que o serviço escreveu na saída
// padrão. Não sabe em que linguagem o serviço foi escrito.
//
// uso: check-telemetry.mjs [--profile=service|static] <diretório> <service.name esperado>
//        [atributo=valor ...]
//
// O perfil vem como primeiro argumento; sem ele, vale service. O perfil static é o de
// um contêiner que só serve arquivos e não tem SDK: só o registro, a saúde e o
// traceparent que o workflow enviou são conferidos, e os atributos de recurso são
// aceitos e ignorados (não há recurso para comparar).
//
// Cada atributo=valor é um atributo de recurso que tem de vir com exatamente esse
// valor: é como quem roda o serviço confere que a identidade foi lida do ambiente, e
// não escrita no código.
//
// O diretório tem:
//   traces.jsonl   o que o exportador de arquivo do coletor gravou dos traces
//   metrics.jsonl  o mesmo, das métricas
//   stdout.log     a saída padrão do serviço
//   healthz        o código HTTP que /healthz devolveu
//   readyz         o código HTTP que /readyz devolveu
//   traceparent    só no perfil static: o cabeçalho traceparent que o workflow enviou
//                  (traces.jsonl e metrics.jsonl não são lidos nesse perfil)
//
// Sai com 0 se tudo confere, com 1 e uma linha por achado se algo falta, e com 2 se
// falta argumento ou arquivo.

import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const name = "check-telemetry";
const fail = (code, message) => {
  console.error(`${name}: ${message}`);
  process.exit(code);
};

const usage =
  "uso: check-telemetry.mjs [--profile=service|static] <diretório> <service.name esperado> [atributo=valor ...]";
const args = process.argv.slice(2);
let profile = "service";
if (args[0]?.startsWith("--profile=")) {
  profile = args.shift().slice("--profile=".length);
  if (!["service", "static"].includes(profile)) fail(2, usage);
}
const isStatic = profile === "static";
const [directory, service, ...pairs] = args;
if (!directory || !service) fail(2, usage);
const expected = new Map([["service.name", service]]);
for (const pair of pairs) {
  const at = pair.indexOf("=");
  if (at < 1 || at === pair.length - 1) fail(2, usage);
  expected.set(pair.slice(0, at), pair.slice(at + 1));
}

const files = isStatic
  ? ["stdout.log", "healthz", "readyz", "traceparent"]
  : ["traces.jsonl", "metrics.jsonl", "stdout.log", "healthz", "readyz"];
for (const file of files) {
  if (!existsSync(join(directory, file))) fail(2, `falta o arquivo ${file} em ${directory}`);
}
const read = (file) => readFileSync(join(directory, file), "utf8");
// No perfil static o traceparent que o workflow enviou tem de estar na forma antes de
// qualquer achado: arquivo ruim é erro de uso (2), não achado.
const traceparent = isStatic ? /^00-([0-9a-f]{32})-([0-9a-f]{16})-01$/.exec(read("traceparent").trim()) : null;
if (isStatic && !traceparent) fail(2, "traceparent: fora da forma 00-<32 hex>-<16 hex>-01");
const lines = (file) => read(file).split("\n").filter((line) => line.trim() !== "");

// O que todo recurso de trace e de métrica carrega.
const required = [
  "service.name",
  "service.namespace",
  "service.version",
  "service.instance.id",
  "deployment.environment.name",
];
const environments = ["production", "staging", "test", "development"];
const healthRoutes = ["/healthz", "/readyz"];
// Nomes que não aparecem em span, em métrica nem no registro: credencial de quem
// pediu e valor de parâmetro de consulta ao banco.
const refused = [
  "http.request.header.authorization",
  "http.request.header.cookie",
  "http.response.header.set-cookie",
  "pgx.query.parameters",
];
const refusedPrefixes = ["db.query.parameter."];
// No registro, que sai do serviço direto para o armazenamento, também não entram o
// endereço de quem pediu nem a consulta da URL.
const refusedInLog = ["client.address", "url.query", "url.full"];

const isRefused = (key, extra = []) =>
  refused.includes(key) || extra.includes(key) || refusedPrefixes.some((prefix) => key.startsWith(prefix));

const findings = [];
const found = (message) => {
  if (!findings.includes(message)) findings.push(message);
};

// O arquivo do coletor tem um pedido de exportação por linha.
const parse = (file) =>
  lines(file).map((line, index) => {
    try {
      return JSON.parse(line);
    } catch {
      fail(2, `${file}, linha ${index + 1}: não é JSON`);
    }
  });

const value = (attribute) => {
  const v = attribute?.value ?? {};
  return v.stringValue ?? v.intValue ?? v.doubleValue ?? v.boolValue ?? "";
};
const toMap = (attributes) => new Map((attributes ?? []).map((a) => [a.key, String(value(a))]));

// Um valor lido do produto vai para um achado entre aspas, na forma de uma string JSON:
// a quebra de linha, o \r e os outros caracteres de controle saem escapados, e o achado
// é sempre uma linha só. O que o JSON deixa passar e o log do job ainda lê também sai
// escapado: os controles de 0x7f a 0x9f, os separadores de linha do Unicode e o ##[, que
// o log do job formata. A string mostrada decodifica para o valor exato.
const quote = (value) =>
  JSON.stringify(String(value))
    .replace(/[\u007f-\u009f\u2028\u2029]/g, (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`)
    .replace(/##\[/g, "#\\u0023[");

// Um nome que veio da telemetria do produto vai para um achado: o nome comum sai como
// está; um que traz quebra de linha ou outro caractere estranho sai escapado, para que
// não forje uma linha de comando do workflow no log do job.
const show = (key) => (/^[\w.\-]+$/.test(key) ? key : quote(key));

const checkResource = (signal, resource) => {
  const attributes = toMap(resource?.attributes);
  for (const key of required) {
    if (!attributes.get(key)) found(`${signal}: falta ${key} no recurso`);
  }
  for (const [key, want] of expected) {
    const got = attributes.get(key);
    if (got !== undefined && got !== "" && got !== want) found(`${signal}: ${key} é ${quote(got)}, esperado ${quote(want)}`);
    if ((got === undefined || got === "") && !required.includes(key)) found(`${signal}: falta ${key} no recurso`);
  }
  const environment = attributes.get("deployment.environment.name");
  if (environment && !environments.includes(environment)) {
    found(`${signal}: deployment.environment.name é ${quote(environment)}, fora de ${environments.join(", ")}`);
  }
};

const checkNames = (where, attributes, extra) => {
  for (const key of attributes.keys()) {
    if (isRefused(key, extra)) found(`${where}: o atributo ${show(key)} não pode sair do serviço`);
  }
};

const traceIds = new Set();
const checkCollector = () => {
  // Traces.
  let serverSpans = 0;
  for (const request of parse("traces.jsonl")) {
    for (const resourceSpans of request.resourceSpans ?? []) {
      checkResource("traces", resourceSpans.resource);
      for (const scope of resourceSpans.scopeSpans ?? []) {
        for (const span of scope.spans ?? []) {
          if (span.traceId) traceIds.add(String(span.traceId).toLowerCase());
          if (span.kind === 2 || span.kind === "SPAN_KIND_SERVER") serverSpans += 1;
          const attributes = toMap(span.attributes);
          checkNames(`span ${quote(span.name)}`, attributes);
          for (const key of ["http.route", "url.path"]) {
            if (healthRoutes.includes(attributes.get(key))) {
              found(`span ${quote(span.name)}: pedido de saúde (${attributes.get(key)}) não gera span`);
            }
          }
          for (const event of span.events ?? []) checkNames(`span ${quote(span.name)}`, toMap(event.attributes));
        }
      }
    }
  }
  if (serverSpans === 0) found("traces: nenhum span de servidor chegou ao coletor");

  // Métricas.
  let durationPoints = 0;
  for (const request of parse("metrics.jsonl")) {
    for (const resourceMetrics of request.resourceMetrics ?? []) {
      checkResource("métricas", resourceMetrics.resource);
      for (const scope of resourceMetrics.scopeMetrics ?? []) {
        for (const metric of scope.metrics ?? []) {
          const data = metric.histogram ?? metric.exponentialHistogram ?? metric.sum ?? metric.gauge ?? metric.summary;
          const points = data?.dataPoints ?? [];
          if (metric.name === "http.server.request.duration") durationPoints += points.length;
          for (const point of points) {
            const attributes = toMap(point.attributes);
            checkNames(`métrica ${show(metric.name)}`, attributes);
            if (healthRoutes.includes(attributes.get("http.route"))) {
              found(`métrica ${show(metric.name)}: pedido de saúde (${attributes.get("http.route")}) não gera ponto`);
            }
          }
        }
      }
    }
  }
  if (durationPoints === 0) found("métricas: nenhum ponto de http.server.request.duration chegou ao coletor");
};

// Registro.
const hex32 = /^[0-9a-f]{32}$/;
const hex16 = /^[0-9a-f]{16}$/;

// Confere o que as duas formas de registro têm em comum: a linha é um objeto JSON, tem
// os campos pedidos e nenhum nome recusado. Devolve o objeto, ou null se a linha não é um.
const checkRecord = (line, index, requiredKeys) => {
  const where = `stdout.log, linha ${index + 1}`;
  let record;
  try {
    record = JSON.parse(line);
  } catch {
    record = null;
  }
  if (record === null || typeof record !== "object" || Array.isArray(record)) {
    found(`${where}: não é um objeto JSON`);
    return null;
  }
  for (const key of requiredKeys) {
    if (!(key in record)) found(`${where}: falta o campo ${show(key)}`);
  }
  for (const key of Object.keys(record)) {
    if (isRefused(key, refusedInLog)) found(`${where}: o campo ${show(key)} não pode sair do serviço`);
  }
  return record;
};

const checkServiceLog = () => {
  let correlated = false;
  lines("stdout.log").forEach((line, index) => {
    const record = checkRecord(line, index, ["time", "level", "msg"]);
    if (record === null) return;
    if (
      typeof record.trace_id === "string" &&
      hex32.test(record.trace_id) &&
      traceIds.has(record.trace_id) &&
      typeof record.span_id === "string" &&
      hex16.test(record.span_id)
    ) {
      correlated = true;
    }
  });
  if (!correlated) found("registro: nenhuma linha do registro tem o trace_id de um trace recebido, com o span_id");
};

// Perfil static: o registro é a única telemetria do serviço.
const requestKeys = ["time", "level", "msg", "http.request.method", "url.path", "http.response.status_code", "duration_ms"];
const checkStaticLog = () => {
  const [, sentTrace, sentSpan] = traceparent;
  // Zeros em todos os dígitos não é um id válido.
  const validTrace = (id) => typeof id === "string" && hex32.test(id) && !/^0+$/.test(id);
  const validSpan = (id) => typeof id === "string" && hex16.test(id) && !/^0+$/.test(id);
  let requests = 0;
  let matched = false;
  let withoutId = false;
  lines("stdout.log").forEach((line, index) => {
    const where = `stdout.log, linha ${index + 1}`;
    let isRequest = false;
    try {
      isRequest = JSON.parse(line)?.msg === "request";
    } catch {
      // checkRecord acha a linha que não é JSON.
    }
    const record = checkRecord(line, index, isRequest ? requestKeys : ["time", "level", "msg"]);
    if (record === null) return;
    if ("trace_id" in record && !validTrace(record.trace_id)) found(`${where}: trace_id fora da forma`);
    if ("span_id" in record && !validSpan(record.span_id)) found(`${where}: span_id fora da forma`);
    if (!isRequest) return;
    requests += 1;
    if ("trace_id" in record !== "span_id" in record) found(`${where}: trace_id e span_id vêm juntos`);
    if ("duration_ms" in record && typeof record.duration_ms !== "number") {
      found(`${where}: duration_ms não é um número`);
    }
    if ("http.response.status_code" in record && typeof record["http.response.status_code"] !== "number") {
      found(`${where}: http.response.status_code não é um número`);
    }
    const path = String(record["url.path"] ?? "");
    if (path.includes("?")) found(`${where}: url.path traz a consulta da URL`);
    const route = path.split("?")[0];
    if (healthRoutes.includes(route)) found(`${where}: pedido de saúde (${route}) não gera linha`);
    if (record.trace_id === sentTrace && record.span_id === sentSpan) matched = true;
    if (!("trace_id" in record)) withoutId = true;
  });
  if (requests === 0) {
    found("registro: nenhuma linha com msg igual a request");
    return;
  }
  if (!matched) found("registro: nenhuma linha traz o trace_id e o span_id do traceparent enviado");
  if (!withoutId) found("registro: nenhuma linha de pedido sem trace_id");
};

if (isStatic) {
  checkStaticLog();
} else {
  checkCollector();
  checkServiceLog();
}

// Saúde.
for (const probe of ["healthz", "readyz"]) {
  const code = read(probe).trim();
  if (code !== "200") found(`saúde: ${probe} respondeu ${code ? show(code) : "nada"}, esperado 200`);
}

if (findings.length > 0) {
  for (const finding of findings) console.error(`${name}: ${finding}`);
  process.exit(1);
}
console.log(`${name}: a telemetria de ${show(service)} segue o padrão`);
