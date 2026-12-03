import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { gunzipSync, zstdDecompressSync } from 'node:zlib';

const repository = 'https://build.cachyos.org/repo/x86_64/cachyos/';
const sourceFile = new URL('./sources.json', import.meta.url);
const configFile = new URL('./kernel.config', import.meta.url);

async function download(filename) {
  const response = await fetch(new URL(filename, repository), { signal: AbortSignal.timeout(120_000) });
  if (!response.ok) throw new Error(`${filename}: HTTP ${response.status}`);
  return Buffer.from(await response.arrayBuffer());
}

function readArchive(archive, ...args) {
  return execFileSync('tar', args, {
    input: zstdDecompressSync(archive),
    maxBuffer: 32 * 1024 * 1024,
  });
}

function parseRecord(record) {
  return Object.fromEntries(record.trim().split('\n\n').map(field => {
    const [header, ...values] = field.split('\n');
    return [header.slice(1, -1), values];
  }));
}

const names = {
  kernel: 'linux-cachyos-eac',
  nvidiaOpen: 'linux-cachyos-eac-nvidia-open',
  nvidia580: 'linux-cachyos-eac-nvidia-580xx',
  bootloader: 'systemd-boot-cachyos-signed',
  certificate: 'cachyos-eac-signing-key',
};

const database = await download('cachyos.db');
const files = readArchive(database, '-tf', '-').toString().split('\n');
const records = {};
const sources = {};
for (const [key, name] of Object.entries(names)) {
  const pattern = new RegExp(`^${name}-[0-9][^/]*/desc$`);
  const matches = files.filter(path => pattern.test(path));
  if (matches.length !== 1) throw new Error(`Expected one repository entry for ${name}`);

  const record = parseRecord(readArchive(database, '-xOf', '-', matches[0]).toString());
  if (record.NAME?.[0] !== name || !/^[a-f0-9]{64}$/.test(record.SHA256SUM?.[0])) {
    throw new Error(`Invalid repository metadata for ${name}`);
  }
  records[key] = record;
  sources[key] = {
    filename: record.FILENAME[0],
    sha256: record.SHA256SUM[0],
    version: record.VERSION[0],
  };
}

for (const [key, dependency] of [['nvidiaOpen', 'nvidia-utils'], ['nvidia580', 'nvidia-580xx-utils']]) {
  const dependencies = records[key].DEPENDS;
  if (!dependencies?.includes(`linux-cachyos-eac=${sources.kernel.version}`)) {
    throw new Error(`${names[key]} requires a different EAC kernel build`);
  }
  const driver = dependencies.find(item => item.startsWith(`${dependency}=`));
  if (!driver) throw new Error(`${names[key]} has no exact userspace dependency`);
  sources[key].version = driver.slice(dependency.length + 1);
}

const archive = await download(sources.kernel.filename);
const hash = createHash('sha256').update(archive).digest('hex');
if (hash !== sources.kernel.sha256) throw new Error('Kernel archive checksum differs from the repository index');

const kernelPaths = readArchive(archive, '-tf', '-').toString().split('\n')
  .filter(path => /^usr\/lib\/modules\/[^/]+\/vmlinuz$/.test(path));
if (kernelPaths.length !== 1) throw new Error('Expected one signed kernel image in the archive');
sources.kernel.modDirVersion = kernelPaths[0].split('/')[3];
sources.kernel.version = sources.kernel.version.replace(/^\d+:/, '').replace(/-[^-]+$/, '');

const kernel = readArchive(archive, '-xOf', '-', kernelPaths[0]);
const start = kernel.indexOf('IKCFG_ST');
const end = kernel.indexOf('IKCFG_ED', start + 8);
if (start < 0 || end < 0) throw new Error('No embedded kernel configuration found');
const kernelConfig = gunzipSync(kernel.subarray(start + 8, end));
for (const option of ['EFI_STUB', 'MODULE_SIG_FORCE', 'SECURITY_LOCKDOWN_LSM', 'BPF_LSM']) {
  if (!kernelConfig.includes(Buffer.from(`\nCONFIG_${option}=y\n`))) {
    throw new Error(`Kernel lacks CONFIG_${option}=y`);
  }
}

const previous = JSON.parse(readFileSync(sourceFile, 'utf8'));
if (previous.certificate.sha256 !== sources.certificate.sha256) {
  console.error('The certificate package changed. Review the CA before deploying these pins.');
}
writeFileSync(configFile, kernelConfig);
writeFileSync(sourceFile, JSON.stringify(sources, null, 2) + '\n');
console.log(`Pinned CachyOS EAC ${sources.kernel.modDirVersion}`);
