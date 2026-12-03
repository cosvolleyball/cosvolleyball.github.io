// Run npm ci --ignore-scripts and npm run build in this directory.
// npm verifies each downloaded package against the committed lockfile.
import { build } from "esbuild";
import { mkdir, readFile, readdir, writeFile } from "node:fs/promises";
import path from "node:path";

const root = import.meta.dirname;
const out = path.resolve(root, "../../website/vendor");
await mkdir(out, { recursive: true });
const result = await build({
  absWorkingDir: root,
  stdin: { contents: 'export { createClient } from "@supabase/supabase-js";', resolveDir: root },
  outfile: path.join(out, "supabase-js-2.119.2.mjs"),
  bundle: true, minify: true, format: "esm", platform: "browser", target: "es2022",
  metafile: true, legalComments: "inline"
});

const packages = new Set(Object.keys(result.metafile.inputs)
  .map(file => file.match(/^node_modules\/((?:@[^/]+\/)?[^/]+)/)?.[1]).filter(Boolean));
const notices = [];
for (const name of [...packages].sort()) {
  const dir = path.join(root, "node_modules", name);
  const license = (await readdir(dir)).find(file => /^license(\.|$)/i.test(file));
  notices.push(name + "\n" + await readFile(path.join(dir, license), "utf8"));
}
await writeFile(path.join(out, "supabase-licenses.txt"), notices.join("\n"));
