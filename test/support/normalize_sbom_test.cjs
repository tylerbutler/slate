const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { test } = require("node:test");

const script = join(__dirname, "../../.github/scripts/normalize-sbom.cjs");

function normalize(t, bom, epoch) {
  const directory = mkdtempSync(join(tmpdir(), "slate-sbom-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const path = join(directory, "bom.json");
  const input = JSON.stringify(bom);
  writeFileSync(path, input);
  const result = spawnSync(process.execPath, [script, path, epoch], { encoding: "utf8" });
  return { result, input, output: readFileSync(path, "utf8") };
}

const scan = (serial, timestamp, name = "rustix") => ({
  bomFormat: "CycloneDX",
  serialNumber: `urn:uuid:${serial}`,
  metadata: { timestamp, component: { name: "source" } },
  components: [{ name }],
});
const first = scan("c946b051-94c7-41f7-a19f-5d145c84d114", "2026-12-27T22:44:43-08:00");
const second = scan("8521876f-983d-46fc-ab7d-02a79a800044", "2026-12-28T01:00:00Z");

test("scans that differ only in serial and time normalize to the same bytes", t => {
  const a = normalize(t, first, "1700000000");
  const b = normalize(t, second, "1700000000");
  assert.equal(a.result.status, 0, a.result.stderr);
  assert.equal(b.result.status, 0, b.result.stderr);
  assert.equal(a.output, b.output);
  const bom = JSON.parse(a.output);
  assert.equal(bom.metadata.timestamp, "2023-11-14T22:13:20Z");
  assert.match(bom.serialNumber,
    /^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.deepEqual(bom.components, first.components);
});

test("the serial changes with the inventory and the timestamp", t => {
  const serial = (bom, epoch) => JSON.parse(normalize(t, bom, epoch).output).serialNumber;
  const base = serial(first, "1700000000");
  assert.notEqual(serial(scan("x", "y", "rustler"), "1700000000"), base);
  assert.notEqual(serial(first, "1700000001"), base);
});

test("a missing or invalid commit time fails without changing the document", t => {
  for (const epoch of ["", "yesterday", "-1"]) {
    const { result, input, output } = normalize(t, first, epoch);
    assert.notEqual(result.status, 0, `accepted ${JSON.stringify(epoch)}`);
    assert.equal(output, input);
  }
});
