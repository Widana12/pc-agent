import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const gradlePath = path.join(root, 'pc-control-android-app', 'app', 'build.gradle.kts');
const gradle = fs.readFileSync(gradlePath, 'utf8');
const versionName = (gradle.match(/versionName\s*=\s*"([^"]+)"/) || [])[1];
const versionCode = Number((gradle.match(/versionCode\s*=\s*(\d+)/) || [])[1]);
if (!versionName || !Number.isInteger(versionCode) || versionCode <= 0) {
  console.error('Could not read versionCode/versionName from app/build.gradle.kts');
  process.exit(1);
}

let apkArg = '';
let notes = process.env.NOTES || '';
for (const arg of process.argv.slice(2)) {
  if (/\.apk$/i.test(arg)) apkArg = arg;
  else if (arg && !arg.startsWith('--')) notes = arg;
}
const apkPath = apkArg ? path.resolve(apkArg) : path.join(root, 'output', `PC-Remote-${versionName}-debug.apk`);
if (!fs.existsSync(apkPath)) {
  console.error(`APK not found: ${apkPath}`);
  process.exit(1);
}

const appDir = path.join(__dirname, 'app');
fs.mkdirSync(appDir, { recursive: true });
const data = fs.readFileSync(apkPath);
const dest = path.join(appDir, 'pc-remote.apk');
const tmp = `${dest}.tmp`;
fs.writeFileSync(tmp, data);
fs.renameSync(tmp, dest);

const manifest = {
  versionCode,
  versionName,
  sha256: crypto.createHash('sha256').update(data).digest('hex'),
  publishedAt: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
  notes,
};
fs.writeFileSync(path.join(appDir, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`Published PC Remote ${versionName} (build ${versionCode}) — ${data.length} bytes`);
console.log(`sha256 ${manifest.sha256}`);
console.log(`Notes: ${notes || '(none)'}`);
