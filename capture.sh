#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL to capture.}"
: "${CAPTURE_DIR:?Set CAPTURE_DIR to an output directory outside the project.}"
export PROJECT_DIR

/usr/bin/time -p node --input-type=module - "$PROJECT_DIR" <<'NODE'
import { createRequire } from 'node:module'
import { mkdir, readFile } from 'node:fs/promises'
import { resolve, relative, isAbsolute, join } from 'node:path'
import { pathToFileURL } from 'node:url'

const started = Date.now()
const elapsed = label => console.log(`[timing] ${label}: ${((Date.now() - started) / 1000).toFixed(2)}s`)
const projectDir = resolve(process.argv[2])
const outputDir = resolve(process.env.CAPTURE_DIR)
let target
try { target = new URL(process.env.CAPTURE_URL) } catch { throw new Error('CAPTURE_URL must be an absolute HTTP(S) URL.') }
if (!['http:', 'https:'].includes(target.protocol)) throw new Error('CAPTURE_URL must use HTTP or HTTPS.')
const rel = relative(projectDir, outputDir)
if (!isAbsolute(process.env.CAPTURE_DIR) || rel === '' || (!rel.startsWith('..') && !isAbsolute(rel))) {
  throw new Error('CAPTURE_DIR must be an absolute path outside PROJECT_DIR.')
}
await mkdir(outputDir, { recursive: true })
elapsed('prepare output directory')

const browserRuntime = join(process.env.HOME, '.local/share/omgithub-playwright')
const require = createRequire(join(browserRuntime, 'package.json'))
let chromium, config
try {
  ({ chromium } = require('playwright'))
  const configPath = join(process.env.HOME, '.local/share/omgithub-playwright', process.platform === 'darwin' ? 'metal.json' : 'linux.json')
  config = JSON.parse(await readFile(configPath, 'utf8'))
  if (process.platform === 'linux') process.env.DISPLAY ||= ':' + (await readFile(join(process.env.HOME, '.local/share/omgithub-playwright/display'), 'utf8')).trim()
} catch (error) {
  console.error(`Browser setup unavailable: ${error.message}`)
  process.exitCode = 75
}
let browser
const infrastructure = error => {
  const wrapped = new Error(error?.message || String(error))
  wrapped.exitCode = 75
  return wrapped
}
const fail = (message, code = 1) => {
  const error = new Error(message)
  error.exitCode = code
  throw error
}
try {
  if (!chromium || !config) throw Object.assign(new Error('Browser runtime is not configured.'), { exitCode: 75 })
  try { browser = await chromium.launch({ ...config.browser.launchOptions, timeout: 30000 }) }
  catch (error) { throw infrastructure(error) }
  elapsed('launch browser')

  for (const [name, width, height] of [['desktop', 1280, 800], ['mobile', 390, 844]]) {
    const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: 1, isMobile: name === 'mobile', hasTouch: name === 'mobile' })
    const page = await context.newPage()
    page.setDefaultTimeout(30000)
    const pageErrors = []
    const responseErrors = []
    page.on('pageerror', error => pageErrors.push(error.message))
    page.on('response', response => {
      try {
        if (new URL(response.url()).origin === target.origin && response.status() >= 400) responseErrors.push(`HTTP ${response.status()} ${response.url()}`)
      } catch {}
    })

    let response
    try { response = await page.goto(target.href, { waitUntil: 'load', timeout: 45000 }) }
    catch (error) { await context.close().catch(() => {}); throw infrastructure(error) }
    if (!response?.ok()) {
      const status = response?.status()
      await context.close().catch(() => {})
      fail(`Preview navigation failed with HTTP ${status ?? 'no response'} (${target.href}).`, !status || [408, 429, 500, 502, 503, 504].includes(status) ? 75 : 1)
    }

    try {
      const selector = process.env.CAPTURE_READY_SELECTOR
      if (selector) {
        await page.locator(selector).waitFor({ state: 'visible', timeout: 30000 })
      } else {
        await page.locator('body').waitFor({ state: 'visible', timeout: 30000 })
        await page.waitForFunction(() => {
          const body = document.body
          return Boolean(body && body.children.length && (body.innerText.trim() || body.querySelector('canvas,svg,img,video,[role="application"]')))
        }, { timeout: 30000 })
      }
      await page.evaluate(() => document.fonts?.ready)
      await page.waitForTimeout(500)
    } catch (error) {
      await context.close().catch(() => {})
      if (error.name === 'TimeoutError') fail(`Rendered content did not become visible at ${target.href}.`, 1)
      throw error
    }
    elapsed(`${name} navigation and render`)

    if (pageErrors.length) {
      await context.close().catch(() => {})
      fail(`JavaScript rendering error (${name}): ${pageErrors.join('; ')}`)
    }
    if (responseErrors.length) {
      await context.close().catch(() => {})
      fail(`Preview assets failed to load (${name}): ${responseErrors.join('; ')}`)
    }

    try {
      await page.screenshot({ path: join(outputDir, `final-${name}.png`), fullPage: true, animations: 'disabled', timeout: 30000 })
    } catch (error) {
      await context.close().catch(() => {})
      if (error.name === 'TimeoutError' || !browser.isConnected()) throw infrastructure(error)
      throw error
    }
    await context.close()
    elapsed(`write final-${name}.png`)
    console.log(`Captured ${name} view (${width}x${height}) from ${target.href}`)
  }
} catch (error) {
  console.error(error)
  process.exitCode ||= error.exitCode || 1
} finally {
  if (browser) {
    try { await browser.close(); elapsed('close browser') }
    catch (error) { console.error(`Could not close capture browser: ${error.message}`); process.exitCode ||= 75 }
  }
}
NODE
