// A small imitation of AmarWave for the tests in the emulator and the simulator.
import http from 'node:http';
import { createHmac } from 'node:crypto';

const host = process.env.MEDIA_HOST ?? 'localhost';
const log = [], states = {};
let mode = 'all';
const b64 = (x) => Buffer.from(JSON.stringify(x)).toString('base64url');
/** A pass for `livekit-server --dev`. */
function pass(user) {
  const body = `${b64({ alg: 'HS256', typ: 'JWT' })}.${b64({ iss: 'devkey', sub: user, exp: Math.floor(Date.now() / 1000) + 600, video: { roomJoin: true, room: 'test' } })}`;
  return { url: `ws://${host}:7880`, token: `${body}.${createHmac('sha256', 'secret').update(body).digest('base64url')}` };
}

http.createServer((req, res) => {
  let text = '';
  req.on('data', (d) => { text += d; });
  req.on('end', () => {
    const send = (status, json) => { res.writeHead(status, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(json)); };
    const body = text ? JSON.parse(text) : {};
    if (req.url === '/log') return send(200, log);
    if (req.url === '/mode') { if (body.mode) mode = body.mode; return send(200, { mode }); }
    if (req.url === '/note') { log.push(body.note); console.log(body.note); return send(200, {}); }
    if (req.url === '/set') { states[body.id] = body.state; return send(200, {}); }
    if (req.url === '/auth') return send(200, { auth: 'YOUR_APP_KEY:signed', call: Buffer.from(text).toString('base64url') });
    if (req.url === '/api/v1/calls') {
      const { video } = JSON.parse(Buffer.from(body.call, 'base64url'));
      return send(200, { data: { call: { id: 'out', video, by: 'ali', version: 1, key: 'KEY', people: { ali: 'in', sara: 'in' } }, pass: pass('ali') } });
    }
    const [, id, what] = req.url.match(/^\/api\/v1\/calls\/([^/]+)\/(\w+)$/) ?? [];
    if (!id) return send(404, {});
    log.push(`server: ${what} ${id} ${body.user_id} ${body.key}`);
    console.log(log.at(-1));
    const state = states[id] ?? 'ringing';
    if (state === 'over') return send(410, { message: 'This call is over' });
    const call = { id, video: id.startsWith('video'), by: 'sara', version: 2, people: { sara: 'in', [body.user_id]: what === 'accept' ? 'in' : state } };
    send(200, { data: { call, pass: what === 'accept' ? pass(body.user_id) : null } });
  });
}).listen(4500, () => console.log('server ready'));
