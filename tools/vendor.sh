#!/bin/sh
# shellcheck shell=dash
# Re-copies the gateway runtime from a gemini-app2api checkout into vendor/.
# Usage: tools/vendor.sh /path/to/gemini-app2api
set -eu
cd "$(dirname "$0")/.."
src=$1
rm -rf vendor
mkdir -p vendor
files=$(node --input-type=module - "$src" <<'EOF'
import fs from "node:fs";
import path from "node:path";
const [root] = process.argv.slice(2);
const seen = new Set();
const stack = ["src/gateway/state.mjs", "src/gateway/app.mjs", "src/gateway/cli-login.mjs", "src/gateway/accounts.mjs"];
while (stack.length) {
  const file = stack.pop();
  if (seen.has(file)) continue;
  seen.add(file);
  for (const match of fs.readFileSync(path.join(root, file), "utf8").matchAll(/(?:from\s+|import\s*\(\s*|import\s+)["'](\.{1,2}\/[^"']+)["']/g)) {
    stack.push(path.normalize(path.join(path.dirname(file), match[1])));
  }
}
console.log([...seen].join("\n"));
EOF
)
for file in $files; do
  mkdir -p "vendor/$(dirname "$file")"
  cp "$src/$file" "vendor/$file"
done
cp -r "$src/src/admin-v2" vendor/src/
cp "$src/package.json" "$src/LICENSE" vendor/
git -C "$src" log -1 --format='gemini-app2api %H (%cs)' > vendor/UPSTREAM
