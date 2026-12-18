import { validateAvatar } from 'open-bot-avatar'
import { mountAvatar, setPointer } from 'open-bot-avatar/dom'

const host = document.getElementById('avatar')
const result = validateAvatar(window.definition)
if (!result.ok) throw Error('Invalid Mbot definition')
const avatar = mountAvatar(host, {
  definition: result.value,
  color: '#f0700f',
  followPointer: true,
  label: '',
})
let previous
// A reaction (a click, a fresh connection) asks for the happy mood on any state.
window.updateMbot = (state, happy, reducedMotion, x, y) => {
  const mood = happy || state === 'done' ? 'happy' : 'neutral'
  if (previous !== state + mood + reducedMotion) {
    avatar.update({ state, mood, reducedMotion })
    previous = state + mood + reducedMotion
  }
  // SwiftUI supplies points relative to the center even outside the WebView.
  setPointer(x == null || reducedMotion ? null : { x: x + innerWidth / 2, y: y + innerHeight / 2 })
}
window.addEventListener('pagehide', () => avatar.destroy(), { once: true })
