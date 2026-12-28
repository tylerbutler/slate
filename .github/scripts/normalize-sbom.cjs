// Syft writes a random serialNumber and the wall-clock time, and has no option
// to fix either. Derive both from the source so one commit gives the same bytes.
// Usage: node normalize-sbom.cjs <bom.json> <commit time in Unix seconds>
const { createHash } = require("node:crypto");
const { readFileSync, writeFileSync } = require("node:fs");

const [path, epoch] = process.argv.slice(2);
if (!/^\d+$/.test(epoch || "")) throw new Error(`Invalid commit time: ${JSON.stringify(epoch)}`);

const bom = JSON.parse(readFileSync(path, "utf8"));
bom.metadata.timestamp = new Date(Number(epoch) * 1000).toISOString().replace(".000Z", "Z");

// RFC 9562 version 8 UUID from the SHA-256 of everything except the serial.
const { serialNumber: _, ...content } = bom;
const bytes = createHash("sha256").update(JSON.stringify(content)).digest().subarray(0, 16);
bytes[6] = (bytes[6] & 0x0f) | 0x80;
bytes[8] = (bytes[8] & 0x3f) | 0x80;
bom.serialNumber = "urn:uuid:" + bytes.toString("hex")
  .replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5");

writeFileSync(path, `${JSON.stringify(bom, null, 2)}\n`);
