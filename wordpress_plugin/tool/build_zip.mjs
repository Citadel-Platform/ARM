// Builds citadel-arm.zip, the WordPress plugin as WordPress installs it: one
// top-level `citadel-arm/` directory, with the ARM PHP SDK bundled under
// `citadel-arm/sdk/` from ../php_sdk — one copy of the SDK in the source, the
// same files a hand-built PHP app downloads as arm-php.zip.
//
//   node tool/build_zip.mjs <output.zip>
//
// Deterministic — sorted files, one fixed timestamp — so the ingest's ETag
// changes only when the plugin or the SDK does. Served by the ARM ingest at
// /sdk/v1/citadel-arm.zip (cloudbuild.arm.yaml).
import { readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { deflateRawSync } from 'node:zlib';

const plugin = fileURLToPath(new URL('../citadel-arm', import.meta.url));
const sdk = fileURLToPath(new URL('../../php_sdk', import.meta.url));
const output = process.argv[2];
if (!output) {
  console.error('usage: node tool/build_zip.mjs <output.zip>');
  process.exit(2);
}

function walk(path) {
  return statSync(path).isDirectory()
    ? readdirSync(path).filter((n) => !n.startsWith('.')).sort().flatMap((n) => walk(join(path, n)))
    : [path];
}
const inZip = (base, prefix) => (file) => ({
  file,
  name: `${prefix}${relative(base, file).split(sep).join('/')}`,
});

const entries = [
  ...walk(plugin).map(inZip(plugin, 'citadel-arm/')),
  ...[join(sdk, 'autoload.php'), ...walk(join(sdk, 'src'))].map(inZip(sdk, 'citadel-arm/sdk/')),
].sort((a, b) => (a.name < b.name ? -1 : 1));

const crcTable = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
const crc32 = (bytes) => {
  let c = 0xffffffff;
  for (const b of bytes) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
};
const dosDate = ((2026 - 1980) << 9) | (1 << 5) | 1;

const locals = [];
const centrals = [];
let offset = 0;
for (const { file, name: entryName } of entries) {
  const name = Buffer.from(entryName);
  const data = readFileSync(file);
  const packed = deflateRawSync(data, { level: 9 });
  const crc = crc32(data);

  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(20, 4);
  local.writeUInt16LE(0x0800, 6);
  local.writeUInt16LE(8, 8);
  local.writeUInt16LE(0, 10);
  local.writeUInt16LE(dosDate, 12);
  local.writeUInt32LE(crc, 14);
  local.writeUInt32LE(packed.length, 18);
  local.writeUInt32LE(data.length, 22);
  local.writeUInt16LE(name.length, 26);
  locals.push(local, name, packed);

  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50, 0);
  central.writeUInt16LE(0x0314, 4);
  central.writeUInt16LE(20, 6);
  central.writeUInt16LE(0x0800, 8);
  central.writeUInt16LE(8, 10);
  central.writeUInt16LE(0, 12);
  central.writeUInt16LE(dosDate, 14);
  central.writeUInt32LE(crc, 16);
  central.writeUInt32LE(packed.length, 20);
  central.writeUInt32LE(data.length, 24);
  central.writeUInt16LE(name.length, 28);
  central.writeUInt32LE((0o100644 << 16) >>> 0, 38);
  central.writeUInt32LE(offset, 42);
  centrals.push(central, name);
  offset += local.length + name.length + packed.length;
}

const centralSize = centrals.reduce((n, b) => n + b.length, 0);
const end = Buffer.alloc(22);
end.writeUInt32LE(0x06054b50, 0);
end.writeUInt16LE(entries.length, 8);
end.writeUInt16LE(entries.length, 10);
end.writeUInt32LE(centralSize, 12);
end.writeUInt32LE(offset, 16);

const zip = Buffer.concat([...locals, ...centrals, end]);
writeFileSync(output, zip);
const version = /Version:\s*([0-9.]+)/.exec(readFileSync(join(plugin, 'citadel-arm.php'), 'utf8'))?.[1];
console.log(`${output}  citadel-arm ${version}  ${entries.length} files  ${zip.length} B`);
