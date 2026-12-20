import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const read = file => readFileSync(new URL('../MM2T/MeetExtension/' + file, import.meta.url), 'utf8');

test('permission stays on Meet and only the meeting code goes to the Mac', () => {
  const manifest = JSON.parse(read('manifest.json'));
  assert.equal(manifest.manifest_version, 3);
  assert.deepEqual(manifest.content_scripts[0].matches, ['https://meet.google.com/*']);
  assert.deepEqual(manifest.permissions ?? [], []);
  const location = { pathname: '/', search: '?authuser=2&source=private' };
  const elements = {};
  let refresh;
  const context = {
    document: {
      body: { append(host) { host.isConnected = true; } },
      createElement(tag) {
        return elements[tag] = {
          isConnected: false, attachShadow() { return { append() {} }; },
          remove() { this.isConnected = false; },
          addEventListener(action, handler) { this[action] = handler; },
        };
      }
    },
    location,
    window: { addEventListener() {} },
    setInterval(callback) { refresh = callback; }
  };
  vm.runInNewContext(read(manifest.content_scripts[0].js[0]), context);
  assert.equal(elements.div.isConnected, false);
  location.pathname = '/abc-defg-hij';
  refresh();
  assert.equal(elements.div.isConnected, true);
  assert.equal(elements.a.textContent, 'Add the Mbot');
  assert.equal(elements.a.href, 'mm2t://mbot/meet/abc-defg-hij');
  const blocked = isTrusted => {
    let prevented = false;
    elements.a.click({ isTrusted, preventDefault() { prevented = true; } });
    return prevented;
  };
  assert.equal(blocked(false), true);
  assert.equal(blocked(true), false);
  location.pathname = '/xyz-abcd-efg/';
  assert.equal(blocked(true), true);
  refresh();
  assert.equal(elements.a.href, 'mm2t://mbot/meet/xyz-abcd-efg');
  location.pathname = '/landing';
  refresh();
  assert.equal(elements.div.isConnected, false);
});
