#!/usr/bin/env node
// CI consistency check: versions, critical-patch mappings, and Node floor
// behavior must agree across the shell scripts, prebuilt installer, docs and
// workflow. Run from the repository root (or any cwd):
//   DSH_VERSION=0.3.0-rc.4 TERMUX_VERSION=0.3.0-termux.N node scripts/check-consistency.js
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const DSH_VERSION = process.env.DSH_VERSION;
const TERMUX_VERSION = process.env.TERMUX_VERSION;

let failures = 0;

function read(rel) {
  return fs.readFileSync(path.join(ROOT, rel), "utf8");
}

function pass(msg) {
  console.log(`[OK] ${msg}`);
}

function fail(msg) {
  console.error(`[FAIL] ${msg}`);
  failures += 1;
}

function check(condition, okMsg, failMsg) {
  if (condition) pass(okMsg);
  else fail(failMsg);
}

function requireContains(rel, needle, label) {
  const text = read(rel);
  check(
    text.includes(needle),
    `${rel} contains ${label || JSON.stringify(needle)}`,
    `${rel} is missing ${label || JSON.stringify(needle)}`,
  );
}

function requireNotContains(rel, needle, label) {
  const text = read(rel);
  check(
    !text.includes(needle),
    `${rel} no longer contains ${label || JSON.stringify(needle)}`,
    `${rel} still contains stale ${label || JSON.stringify(needle)}`,
  );
}

if (!DSH_VERSION) {
  fail("DSH_VERSION env var is required");
}
if (!TERMUX_VERSION) {
  fail("TERMUX_VERSION env var is required");
}
if (failures > 0) process.exit(1);

// ── Pinned dsh version ──────────────────────────────────────────────────────
const targets = JSON.parse(read("patches/targets.json"));
check(
  targets.dshVersion === DSH_VERSION,
  `patches/targets.json dshVersion=${DSH_VERSION}`,
  `patches/targets.json dshVersion=${targets.dshVersion} != workflow DSH_VERSION=${DSH_VERSION}`,
);

const installSh = read("install.sh");
const prebuiltInstall = read("prebuilt/install.js");
requireContains("install.sh", `: "\${DSH_VERSION:=${DSH_VERSION}}"`, "pinned DSH_VERSION default");
requireContains("prebuilt/install.js", `|| "${DSH_VERSION}"`, "pinned DSH_VERSION default");
requireContains("README.md", DSH_VERSION, "pinned dsh version");
requireContains("README.en.md", DSH_VERSION, "pinned dsh version");
requireContains("troubleshooting.md", DSH_VERSION, "pinned dsh version");
requireContains("docs/comparison.md", DSH_VERSION, "pinned dsh version");

// ── Repository release version / docs ───────────────────────────────────────
const prebuiltPkg = JSON.parse(read("prebuilt/package.json"));
check(
  prebuiltPkg.version === TERMUX_VERSION,
  `prebuilt/package.json version=${TERMUX_VERSION}`,
  `prebuilt/package.json version=${prebuiltPkg.version} != workflow TERMUX_VERSION=${TERMUX_VERSION}`,
);
check(
  prebuiltPkg.engines && prebuiltPkg.engines.node === ">=26.13.1",
  "prebuilt/package.json engines.node is >=26.13.1",
  `prebuilt/package.json engines.node=${prebuiltPkg.engines && prebuiltPkg.engines.node} != >=26.13.1`,
);
requireContains(".github/ISSUE_TEMPLATE/bug_report.yml", `v${TERMUX_VERSION}`, "current release version");
requireContains("CHANGELOG.md", `v${TERMUX_VERSION}`, "changelog entry");
requireContains(".github/ISSUE_TEMPLATE/bug_report.yml", ">= 26.13.1", "Node floor");
requireNotContains(".github/ISSUE_TEMPLATE/bug_report.yml", "24.9.0", "old Node floor");

for (const f of [
  "README.md",
  "README.en.md",
  "prebuilt/README.md",
  "prebuilt/README.zh-CN.md",
]) {
  requireContains(f, "v26.15.1", "verified Node v26.15.1");
  requireNotContains(f, "v26.15.0", "stale verified Node v26.15.0");
}

requireContains("docs/comparison.md", "11 个问题", "11 known issues");
requireContains("README.md", "11 个问题", "11 known issues");
requireContains("README.en.md", "11 problems", "11 known issues");
for (const f of ["docs/comparison.md", "README.md", "README.en.md"]) {
  requireNotContains(f, "16 个问题", "stale 16-issue count");
  requireNotContains(f, "16 problems", "stale 16-issue count");
}

// ── Critical patch mapping ──────────────────────────────────────────────────
const patches = targets.patches;
const critical = Object.entries(patches)
  .filter(([, meta]) => meta.critical === true)
  .map(([name]) => name)
  .sort();

function quotedPatchNames(source) {
  return [...source.matchAll(/["']([^"']+\.patch)["']/g)].map((m) => m[1]);
}

const criticalBlock = prebuiltInstall.match(/const CRITICAL = new Set\(\[([\s\S]*?)\]\);/);
if (!criticalBlock) {
  fail("prebuilt/install.js: could not find CRITICAL set");
} else {
  const prebuiltCritical = [...new Set(quotedPatchNames(criticalBlock[1]))].sort();
  check(
    JSON.stringify(prebuiltCritical) === JSON.stringify(critical),
    `prebuilt/install.js CRITICAL matches targets.json (${critical.length} patches)`,
    `prebuilt/install.js CRITICAL=${JSON.stringify(prebuiltCritical)} != targets.json critical=${JSON.stringify(critical)}`,
  );
}

const installCritical = [...installSh.matchAll(/apply_critical_patch "\$REPO_DIR\/patches\/([^"]+)"/g)]
  .map((m) => m[1])
  .sort();
const expectedShellCritical = critical.filter((name) => name !== "koffi-statx.patch");
check(
  JSON.stringify(installCritical) === JSON.stringify(expectedShellCritical),
  `install.sh apply_critical_patch matches targets.json critical (${expectedShellCritical.length} + koffi)`,
  `install.sh apply_critical_patch=${JSON.stringify(installCritical)} != expected ${JSON.stringify(expectedShellCritical)}`,
);
if (critical.includes("koffi-statx.patch")) {
  const koffiHandled =
    installSh.includes('apply_patch "$REPO_DIR/patches/koffi-statx.patch"') &&
    /KOFFI_RC" -eq 2[\s\S]*?exit 1/.test(installSh);
  check(koffiHandled, "install.sh aborts when critical koffi-statx.patch cannot apply", "install.sh does not abort on koffi-statx patch failure");
}

// ── Node floor (>=26.13.1) ──────────────────────────────────────────────────
const prebuilt = require(path.join(ROOT, "prebuilt/install.js"));
check(
  JSON.stringify(prebuilt.MIN_NODE) === JSON.stringify([26, 13, 1]),
  "prebuilt/install.js MIN_NODE is [26, 13, 1]",
  `prebuilt/install.js MIN_NODE=${JSON.stringify(prebuilt.MIN_NODE)} != [26,13,1]`,
);
const nodeCases = [
  ["26.13.0", false],
  ["26.13.1", true],
  ["26.15.1", true],
  ["26.12.9", false],
  ["27.0.0", true],
  ["24.22.3", false],
];
for (const [version, expected] of nodeCases) {
  const got = prebuilt.nodeVersionSatisfies(version);
  check(
    got === expected,
    `prebuilt nodeVersionSatisfies(${version}) === ${expected}`,
    `prebuilt nodeVersionSatisfies(${version}) === ${got}, expected ${expected}`,
  );
}
requireContains("install.sh", '[ "$patch" -lt 1 ]', "Node patch-level check");
requireContains("healthcheck.sh", 'NODE_PATCH:-0}" -ge 1', "Node patch-level check");

if (failures > 0) {
  console.error(`\n${failures} consistency check(s) failed.`);
  process.exit(1);
}
console.log("\nAll consistency checks passed.");
