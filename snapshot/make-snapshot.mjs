// make-snapshot.mjs DISTRO PAYLOAD OUT: boot unkernel's Alpine with PAYLOAD
// as a read-only second disk (/dev/wdb), wait until the console shell
// answers, sync, and write a snapshot ndrun can restore to OUT. The machine
// is the one ndrun models: one CPU, 1 GiB of memory, no network, no vsock.
// The boot runs on real time, so two snapshots of the same inputs differ;
// every run restored from one snapshot is deterministic.
import { renameSync, writeFileSync } from "node:fs";
import { createKernel, encodeSnapshot, openDisk } from "unkernel";

const memoryMiB = 1024;
const bootTimeoutMs = 300_000;
const syncTimeoutMs = 10_000;
// The console echoes what is typed, so the answer must differ from the command.
const command = "printf 'moonletter %s\\n' ready; uname -r\n";
const answer = "moonletter ready";

const [distro, payload, out] = process.argv.slice(2);
if (out === undefined) {
  process.stderr.write("usage: make-snapshot.mjs DISTRO PAYLOAD OUT\n");
  process.exit(2);
}

let consoleText = "";
let markReady;
const ready = new Promise((resolve) => {
  markReady = resolve;
});
const decoder = new TextDecoder();
const vm = await createKernel({
  distro,
  memoryMiB,
  disks: [await openDisk(payload, { readOnly: true })],
  vsock: false,
  onOutput: (bytes) => {
    process.stderr.write(bytes);
    consoleText += decoder.decode(bytes, { stream: true });
    if (consoleText.includes(answer)) markReady();
  },
});
vm.write(command);

const timeout = setTimeout(() => {
  process.stderr.write(`\nmake-snapshot: no "${answer}" within ${bootTimeoutMs / 1000} s\n`);
  process.exit(1);
}, bootTimeoutMs);
await ready;
clearTimeout(timeout);

if (!(await vm.sync({ timeout: syncTimeoutMs }))) {
  process.stderr.write("\nmake-snapshot: the guest did not flush its disks\n");
  process.exit(1);
}
const snapshot = await vm.snapshot({ stop: true });
const bytes = encodeSnapshot(snapshot);
writeFileSync(`${out}.part`, bytes);
renameSync(`${out}.part`, out);
process.stderr.write(`\nmake-snapshot: ${out}, ${(bytes.length / 1048576).toFixed(1)} MiB\n`);
process.exit(0);
