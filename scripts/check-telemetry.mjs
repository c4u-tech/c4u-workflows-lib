#!/usr/bin/env node
// Confere a telemetria de um serviço contra o padrão de observabilidade, pelo lado de
// fora: lê o que um coletor gravou em arquivo e o que o serviço escreveu na saída
// padrão. Não sabe em que linguagem o serviço foi escrito.
//
// uso: check-telemetry.mjs <diretório> <service.name esperado> [atributo=valor ...]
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

const usage = "uso: check-telemetry.mjs <diretório> <service.name esperado> [atributo=valor ...]";
const [directory, service, ...pairs] = process.argv.slice(2);
if (!directory || !service) fail(2, usage);
const expected = new Map([["service.name", service]]);
for (const pair of pairs) {
  const at = pair.indexOf("=");
  if (at < 1 || at === pair.length - 1) fail(2, usage);
  expected.set(pair.slice(0, at), pair.slice(at + 1));
}

const files = ["traces.jsonl", "metrics.jsonl", "stdout.log", "healthz", "readyz"];
for (const file of files) {
  if (!existsSync(join(directory, file))) fail(2, `falta o arquivo ${file} em ${directory}`);
}
const read = (file) => readFileSync(join(directory, file), "utf8");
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

const checkResource = (signal, resource) => {
  const attributes = toMap(resource?.attributes);
  for (const key of required) {
    if (!attributes.get(key)) found(`${signal}: falta ${key} no recurso`);
  }
  for (const [key, want] of expected) {
    const got = attributes.get(key);
    if (got !== undefined && got !== "" && got !== want) found(`${signal}: ${key} é "${got}", esperado "${want}"`);
    if ((got === undefined || got === "") && !required.includes(key)) found(`${signal}: falta ${key} no recurso`);
  }
  const environment = attributes.get("deployment.environment.name");
  if (environment && !environments.includes(environment)) {
    found(`${signal}: deployment.environment.name é "${environment}", fora de ${environments.join(", ")}`);
  }
};

const checkNames = (where, attributes, extra) => {
  for (const key of attributes.keys()) {
    if (isRefused(key, extra)) found(`${where}: o atributo ${key} não pode sair do serviço`);
  }
};

// Traces.
const traceIds = new Set();
let serverSpans = 0;
for (const request of parse("traces.jsonl")) {
  for (const resourceSpans of request.resourceSpans ?? []) {
    checkResource("traces", resourceSpans.resource);
    for (const scope of resourceSpans.scopeSpans ?? []) {
      for (const span of scope.spans ?? []) {
        if (span.traceId) traceIds.add(String(span.traceId).toLowerCase());
        if (span.kind === 2 || span.kind === "SPAN_KIND_SERVER") serverSpans += 1;
        const attributes = toMap(span.attributes);
        checkNames(`span "${span.name}"`, attributes);
        for (const key of ["http.route", "url.path"]) {
          if (healthRoutes.includes(attributes.get(key))) {
            found(`span "${span.name}": pedido de saúde (${attributes.get(key)}) não gera span`);
          }
        }
        for (const event of span.events ?? []) checkNames(`span "${span.name}"`, toMap(event.attributes));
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
          checkNames(`métrica ${metric.name}`, attributes);
          if (healthRoutes.includes(attributes.get("http.route"))) {
            found(`métrica ${metric.name}: pedido de saúde (${attributes.get("http.route")}) não gera ponto`);
          }
        }
      }
    }
  }
}
if (durationPoints === 0) found("métricas: nenhum ponto de http.server.request.duration chegou ao coletor");

// Registro.
const hex32 = /^[0-9a-f]{32}$/;
const hex16 = /^[0-9a-f]{16}$/;
let correlated = false;
lines("stdout.log").forEach((line, index) => {
  const where = `stdout.log, linha ${index + 1}`;
  let record;
  try {
    record = JSON.parse(line);
  } catch {
    record = null;
  }
  if (record === null || typeof record !== "object" || Array.isArray(record)) {
    found(`${where}: não é um objeto JSON`);
    return;
  }
  for (const key of ["time", "level", "msg"]) {
    if (!(key in record)) found(`${where}: falta o campo ${key}`);
  }
  for (const key of Object.keys(record)) {
    if (isRefused(key, refusedInLog)) found(`${where}: o campo ${key} não pode sair do serviço`);
  }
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

// Saúde.
for (const probe of ["healthz", "readyz"]) {
  const code = read(probe).trim();
  if (code !== "200") found(`saúde: ${probe} respondeu ${code || "nada"}, esperado 200`);
}

if (findings.length > 0) {
  for (const finding of findings) console.error(`${name}: ${finding}`);
  process.exit(1);
}
console.log(`${name}: a telemetria de ${service} segue o padrão`);
