// Regenerate the bundled offline renderer and small icon frames from the app's JSON.
// NODE_PATH=/path/to/node_modules node Tools/mbot/build.cjs
// Requires open-bot-avatar@0.5.2, esbuild@0.27.7, playwright-core@1.57.0 and Chrome.
const fs = require('node:fs')
const path = require('node:path')
const { buildSync } = require('esbuild')
const { chromium } = require('playwright-core')
const { pathToFileURL } = require('node:url')
const resources = path.resolve(__dirname, '../../App/MM2T')
const pkg = path.dirname(require.resolve('open-bot-avatar/package.json'))
if (require(path.join(pkg, 'package.json')).version !== '0.5.2') throw Error('Unexpected avatar version')
buildSync({
  entryPoints: [path.join(__dirname, 'avatar.js')],
  nodePaths: [path.dirname(pkg)], bundle: true, minify: true, target: 'safari17',
  banner: { js: '/*! open-bot-avatar 0.5.2 | MIT | see OpenBotAvatar-LICENSE.txt and Tools/mbot/build.cjs */' },
  outfile: path.join(resources, 'OpenBotAvatar.js'),
})

// Keep menu, sidebar and recording indicators lightweight. Export the original
// renderer's frames at 2x instead of running a browser process for each icon.
async function icons() {
  const { renderAvatarSvg, validateAvatar, STATES } = await import(pathToFileURL(require.resolve('open-bot-avatar')))
  const result = validateAvatar(JSON.parse(fs.readFileSync(path.join(resources, 'mm2t-bot-avatar.json'))))
  if (!result.ok) throw Error('Invalid definition')
  const browser = await chromium.launch({ channel: 'chrome', headless: true })
  try {
    const page = await browser.newPage()
    for (const state of STATES) {
      const frames = []
      for (let i = 0; i <= 96; i++) {
        const time = i / 12
        frames.push(renderAvatarSvg(result.value, {
          size: 64, time, stateAge: time, color: '#f0700f', state, mood: state === 'done' ? 'happy' : 'neutral',
          reducedMotion: i === 96,
        }))
      }
      const png = await page.evaluate(async frames => {
        const sheet = document.createElement('canvas')
        sheet.width = 12 * 64
        sheet.height = 9 * 64
        const ctx = sheet.getContext('2d')
        for (const [i, svg] of frames.entries()) {
          const img = new Image()
          img.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg)
          await img.decode()
          ctx.drawImage(img, i % 12 * 64, Math.floor(i / 12) * 64, 64, 64)
        }
        return sheet.toDataURL().split(',')[1]
      }, frames)
      fs.writeFileSync(path.join(resources, 'Mbot-' + state + '.png'), Buffer.from(png, 'base64'))
    }
  } finally { await browser.close() }
}
icons().catch(error => { console.error(error); process.exitCode = 1 })
