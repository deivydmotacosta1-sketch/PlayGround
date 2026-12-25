#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$PROJECT_DIR"
PORT="${PORT:-3000}"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT > 0 && PORT < 65536 )) || { echo "PORT must be between 1 and 65535." >&2; exit 1; }
export PORT PROJECT_DIR

run() { /usr/bin/time -p "$@"; }
BUILD_DIR="$PROJECT_DIR/dist"
PACKAGE="$PROJECT_DIR/package.json"

if [[ -f "$PACKAGE" ]]; then
  if [[ -f "$PROJECT_DIR/package-lock.json" || -f "$PROJECT_DIR/npm-shrinkwrap.json" ]]; then
    run npm ci --no-audit --no-fund
  else
    run npm install --no-audit --no-fund
  fi

  HAS_BUILD="$(run node -e 'const p=require(process.argv[1]); process.stdout.write(p.scripts?.build ? "yes" : "no")' "$PACKAGE")"
  if [[ "$HAS_BUILD" == yes ]]; then
    run npm run build
    BUILD_DIR=""
    for candidate in dist build out; do
      if [[ -f "$PROJECT_DIR/$candidate/index.html" ]]; then BUILD_DIR="$PROJECT_DIR/$candidate"; break; fi
    done
    [[ -n "$BUILD_DIR" ]] || { echo "Build completed but no dist/, build/, or out/ index.html was produced." >&2; exit 1; }
  elif [[ -f "$PROJECT_DIR/index.html" ]]; then
    run rm -rf "$BUILD_DIR"
    run mkdir -p "$BUILD_DIR"
    run tar -C "$PROJECT_DIR" --exclude='./.git' --exclude='./.agents' --exclude='./.omgithub' --exclude='./node_modules' --exclude='./dist' --exclude='./build' --exclude='./out' -cf - . | run tar -C "$BUILD_DIR" -xf -
  else
    echo "package.json exists, but there is no build script or root index.html." >&2
    exit 1
  fi
elif [[ -f "$PROJECT_DIR/index.html" ]]; then
  run rm -rf "$BUILD_DIR"
  run mkdir -p "$BUILD_DIR"
  run tar -C "$PROJECT_DIR" --exclude='./.git' --exclude='./.agents' --exclude='./.omgithub' --exclude='./node_modules' --exclude='./dist' --exclude='./build' --exclude='./out' -cf - . | run tar -C "$BUILD_DIR" -xf -
else
  # Keep a broken/empty checkout previewable and make the missing app source explicit.
  run mkdir -p "$BUILD_DIR"
  run tee "$BUILD_DIR/index.html" >/dev/null <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="theme-color" content="#111827">
  <title>PlayGround · Preview</title>
  <style>
    :root{color-scheme:dark;font-family:Inter,ui-sans-serif,system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#0b1020;color:#edf2ff}
    *{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;padding:24px;background:radial-gradient(ellipse at 50% 0%,#20335d 0,transparent 55%),#0b1020}
    main{width:min(680px,100%);padding:clamp(28px,7vw,56px);border:1px solid #33466d;border-radius:24px;background:linear-gradient(145deg,#17233beF,#111a2fee);box-shadow:0 28px 90px #020617aa}
    .tag{display:inline-flex;align-items:center;gap:9px;padding:8px 12px;border:1px solid #385581;border-radius:999px;color:#a9c7ff;font-size:12px;letter-spacing:.12em;text-transform:uppercase}
    .dot{width:8px;height:8px;border-radius:50%;background:#65e6b4;box-shadow:0 0 14px #65e6b4}h1{margin:24px 0 12px;font-size:clamp(38px,8vw,64px);line-height:1;letter-spacing:-.055em}p{color:#b6c2d9;font-size:17px;line-height:1.7}code{color:#d5b7ff;background:#251e3b;border-radius:5px;padding:2px 6px}.note{margin-top:28px;padding:16px;border-left:3px solid #ffbc70;border-radius:4px;background:#282332;color:#e7d9c7;font-size:14px;line-height:1.6}
  </style>
</head>
<body><main><span class="tag"><span class="dot"></span> Preview server online</span><h1>PlayGround</h1><p>The project preview is running, but this checkout does not currently contain an application entry point.</p><div class="note">Add a root <code>index.html</code> or a <code>package.json</code> with a build script that outputs <code>dist/index.html</code> to replace this setup diagnostic.</div></main></body>
</html>
HTML
fi

[[ "$BUILD_DIR" == "$PROJECT_DIR"/* && -f "$BUILD_DIR/index.html" ]] || { echo "Built static directory is missing an index.html inside PROJECT_DIR." >&2; exit 1; }
export BUILD_DIR
WEB_DIR="${OPENCODE_WEB_DIR:-/home/runner/work/_temp/omgithub-web}"
run mkdir -p "$WEB_DIR"
run node -e 'const fs=require("node:fs"),path=require("node:path"); const project=process.env.PROJECT_DIR, directory=process.env.BUILD_DIR, target=path.join(process.env.OPENCODE_WEB_DIR||"/home/runner/work/_temp/omgithub-web","deployment-output.json"); fs.mkdirSync(path.dirname(target),{recursive:true}); fs.writeFileSync(target,JSON.stringify({project,directory},null,2)+"\n")'

# A small dependency-free static server keeps the built output inside the project and
# leaves this process in the foreground for the controller's tmux session.
run node --input-type=module - "$BUILD_DIR" "$PORT" <<'NODE'
import { createServer } from 'node:http'
import { readFile, stat } from 'node:fs/promises'
import { extname, resolve, sep } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const root = resolve(process.argv[2])
const port = Number(process.argv[3])
const types = { '.html':'text/html; charset=utf-8', '.js':'text/javascript; charset=utf-8', '.mjs':'text/javascript; charset=utf-8', '.css':'text/css; charset=utf-8', '.json':'application/json; charset=utf-8', '.svg':'image/svg+xml', '.png':'image/png', '.jpg':'image/jpeg', '.jpeg':'image/jpeg', '.webp':'image/webp', '.ico':'image/x-icon', '.woff':'font/woff', '.woff2':'font/woff2' }
const server = createServer(async (request, response) => {
  try {
    const pathname = decodeURIComponent(new URL(request.url, 'http://localhost').pathname)
    let file = resolve(root, `.${pathname}`)
    if (file !== root && !file.startsWith(root + sep)) { response.writeHead(403).end('Forbidden'); return }
    try { if ((await stat(file)).isDirectory()) file = resolve(file, 'index.html') }
    catch { file = resolve(root, 'index.html') }
    const body = await readFile(file)
    response.writeHead(200, { 'content-type': types[extname(file).toLowerCase()] || 'application/octet-stream', 'content-length': body.length, 'cache-control': 'no-store' })
    response.end(request.method === 'HEAD' ? undefined : body)
  } catch (error) {
    response.writeHead(error.code === 'ENOENT' ? 404 : 500, { 'content-type':'text/plain; charset=utf-8' })
    response.end(error.code === 'ENOENT' ? 'Not found' : 'Preview server error')
    if (error.code !== 'ENOENT') console.error(error)
  }
})
server.listen(port, '0.0.0.0', () => console.log(`Serving ${root} on http://0.0.0.0:${port}`))
for (const signal of ['SIGINT','SIGTERM']) process.on(signal, () => server.close(() => process.exit(0)))
NODE
