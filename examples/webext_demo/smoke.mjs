import assert from 'node:assert/strict'
import path from 'node:path'

import { chromium } from 'playwright-core'

const [dir = '_build/packages/webext', label = 'webext_demo'] = process.argv.slice(2)
if (!process.env.CHROME_BIN) throw Error('Set CHROME_BIN to a Chrome for Testing executable')
const root = path.resolve(dir)
const browser = await chromium.launchPersistentContext('', {
  executablePath: process.env.CHROME_BIN,
  headless: true,
  args: [
    '--headless=new',
    '--use-mock-keychain',
    '--no-first-run',
    '--disable-background-networking',
    '--disable-extensions-except=' + root,
    '--load-extension=' + root,
  ],
})
try {
  const logs = []
  const errors = []
  browser.on('console', (message) => {
    logs.push(message.text())
    if (message.type() === 'error') errors.push(message.text())
  })
  browser.on('weberror', (event) => errors.push(event.error().message))
  const worker = browser.serviceWorkers()[0] ?? (await browser.waitForEvent('serviceworker', { timeout: 10000 }))
  const base = new URL('.', worker.url()).href
  const page = await browser.newPage()
  for (const entry of ['popup', 'sidepanel', 'options']) {
    await page.goto(base + entry + '.html')
    await page.waitForFunction((text) => document.querySelector('#app')?.textContent === text, label + ' ' + entry, {
      timeout: 8000,
    })
    console.log(entry, await page.locator('#app').textContent())
  }
  await page.route('https://example.com/**', (route) =>
    route.fulfill({
      contentType: 'text/html',
      body: '<!doctype html><p>Local extension test</p>',
    }),
  )
  const ready = browser.waitForEvent('console', {
    predicate: (message) => message.text() === label + ' content ready',
    timeout: 10000,
  })
  await Promise.all([ready, page.goto('https://example.com/')])
  assert.deepEqual(errors, [])
  assert(logs.includes(label + ' background ready'), 'Missing service worker startup log')
  console.log(label, 'background and content ready')
} finally {
  await browser.close()
}
