// Chrome is sara here, with picture and sound. The command line tool of LiveKit has no sound
// and cannot call without UDP.
// Before: npm install puppeteer-core livekit-client, in the folder this runs in.
import { createHmac } from 'node:crypto';
import { createRequire } from 'node:module';

const { launch } = createRequire(`${process.cwd()}/`)('puppeteer-core');
const text = (x) => Buffer.from(JSON.stringify(x)).toString('base64url');
const body = `${text({ alg: 'HS256', typ: 'JWT' })}.${text({ iss: 'devkey', sub: 'sara', exp: Math.floor(Date.now() / 1000) + 3600, video: { roomJoin: true, room: 'test' } })}`;
const pass = `${body}.${createHmac('sha256', 'secret').update(body).digest('base64url')}`;
const browser = await launch({
  executablePath: process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
});
const page = await browser.newPage();
await page.goto('http://localhost:7880/');
await page.addScriptTag({ path: 'node_modules/livekit-client/dist/livekit-client.umd.js' });
await page.evaluate(async (pass) => {
  window.room = new LivekitClient.Room();
  await room.connect('ws://localhost:7880', pass);
  await room.localParticipant.setCameraEnabled(true);
  await room.localParticipant.setMicrophoneEnabled(true);
}, pass);
console.log('sara is there');
