import { test } from 'node:test';
import assert from 'node:assert/strict';
import { server, r2, friends, uploadPhoto, refresh } from './harness.mjs';
import { mp4HasLocation, mp4Seconds } from '../src/mp4.js';
import { cleanUp } from '../src/worker.js';

const ascii = (text) => Uint8Array.from([...text].map((c) => c.charCodeAt(0)));

function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

function box(type, ...parts) {
  const body = concat(parts);
  const out = new Uint8Array(8 + body.length);
  new DataView(out.buffer).setUint32(0, out.length);
  out.set(ascii(type), 4);
  out.set(body, 8);
  return out;
}

/** A small MP4: a header that says how long it runs, a little movie data, and maybe a place. */
export function mp4(seconds, { location = false, version = 0 } = {}) {
  const mvhd = new Uint8Array(version === 1 ? 112 : 100);
  const v = new DataView(mvhd.buffer);
  mvhd[0] = version;
  if (version === 1) {
    v.setUint32(20, 600);
    v.setBigUint64(24, BigInt(Math.round(seconds * 600)));
  } else {
    v.setUint32(12, 1000);
    v.setUint32(16, Math.round(seconds * 1000));
  }
  const udta = location ? box('udta', box('\u00a9xyz', ascii('+40.7128-074.0060/'))) : new Uint8Array(0);
  return concat([box('ftyp', ascii('isom'), new Uint8Array(4), ascii('isomavc1')), box('moov', box('mvhd', mvhd), udta), box('mdat', new Uint8Array(3000).fill(7))]);
}

async function uploadMovie(s, who, bytes) {
  const ticket = await s.call('POST', 'v1/uploads', { token: who.token, json: { content_type: 'video/mp4', byte_size: bytes.length, width: 960, height: 540 } });
  assert.equal(ticket.status, 200, JSON.stringify(ticket.body));
  const put = await s.call('PUT', ticket.body.url, { bytes });
  return { id: ticket.body.upload_id, status: put.status, body: put.body };
}

test('an MP4 header says how long the movie runs and whether a place is still in it', () => {
  assert.equal(mp4Seconds(mp4(12.5)), 12.5);
  assert.equal(mp4Seconds(mp4(3, { version: 1 })), 3);
  assert.equal(mp4Seconds(ascii('not a movie at all')), null);
  assert.equal(mp4HasLocation(mp4(3)), false);
  assert.equal(mp4HasLocation(mp4(3, { location: true })), true);
});

test('a clip goes with its first frame, plays from its own address a piece at a time, and goes when the photo does', async () => {
  const photos = r2();
  const s = await server({ photos });
  const { jon, maya } = await friends(s);
  const movie = await uploadMovie(s, jon, mp4(12));
  assert.equal(movie.status, 204, JSON.stringify(movie.body));
  const poster = await uploadPhoto(s, jon);
  const saved = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos: [{ upload_id: poster, video_upload_id: movie.id }] } });
  assert.equal(saved.status, 200, JSON.stringify(saved.body));
  const [photo] = saved.body.photos;
  assert.equal(photo.video_seconds, 12);
  assert.equal(photo.live, false);
  assert.ok(photo.video_url.includes('.mp4'));
  assert.equal(photos.objects.get(`${movie.id}.mp4`).length, mp4(12).length, 'kept in R2 as it came');

  // Friends see it, and a player can ask for any part.
  const seen = (await s.call('GET', 'v1/feed', { token: maya.token })).body[0].photos[0];
  const path = seen.video_url.replace(/^https?:\/\/[^/]+\//, '');
  const whole = await s.call('GET', path, { raw: true });
  assert.equal(whole.headers.get('content-type'), 'video/mp4');
  assert.equal(whole.headers.get('accept-ranges'), 'bytes');
  const part = await s.call('GET', path, { raw: true, headers: { range: 'bytes=0-99' } });
  assert.equal(part.status, 206);
  assert.equal(part.headers.get('content-range'), `bytes 0-99/${mp4(12).length}`);
  assert.equal((await part.arrayBuffer()).byteLength, 100);
  const tail = await s.call('GET', path, { raw: true, headers: { range: 'bytes=-10' } });
  assert.equal((await tail.arrayBuffer()).byteLength, 10);
  assert.equal((await s.call('GET', path, { raw: true, headers: { range: 'bytes=999999-' } })).status, 416);

  // Kept when the week is saved again by id; gone, file and all, when the photo is taken out.
  const again = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: 'Hi', photos: [{ id: photo.id }, { upload_id: await uploadPhoto(s, jon) }] } });
  assert.ok(again.body.photos[0].video_url);
  await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: 'Hi', photos: [{ id: again.body.photos[1].id }] } });
  assert.equal(photos.objects.has(`${movie.id}.mp4`), false);
});

test('clips are short, MP4, placeless, three a week, and never a profile picture', async () => {
  const s = await server({ photos: r2() });
  const { jon } = await friends(s);
  assert.equal((await uploadMovie(s, jon, mp4(16.2))).status, 400, 'over fifteen seconds');
  assert.equal((await uploadMovie(s, jon, mp4(15.3))).status, 204, 'a hair over, from rounding, is fine');
  const placed = await uploadMovie(s, jon, mp4(5, { location: true }));
  assert.equal(placed.status, 400);
  assert.match(placed.body.error.message, /where it was filmed/);
  assert.equal((await uploadMovie(s, jon, ascii('GIF89a, not a movie, more bytes here'))).status, 400);
  const big = await s.call('POST', 'v1/uploads', { token: jon.token, json: { content_type: 'video/quicktime', byte_size: 100 } });
  assert.equal(big.status, 400);

  // Four clips is one too many; Live Photos don't count.
  const photos = [];
  for (let i = 0; i < 4; i++) photos.push({ upload_id: await uploadPhoto(s, jon), video_upload_id: (await uploadMovie(s, jon, mp4(10))).id });
  const four = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos } });
  assert.equal(four.status, 400);
  assert.equal(four.body.error.code, 'too_many_videos');
  photos[3].live = true;
  const tooLongForLive = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos } });
  assert.equal(tooLongForLive.status, 400, 'a Live Photo moves for a few seconds');
  photos[3].video_upload_id = (await uploadMovie(s, jon, mp4(3))).id;
  const ok = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos } });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  assert.deepEqual(ok.body.photos.map((p) => p.live), [false, false, false, true]);

  // A clip's upload is not a photo, and one clip goes in one photo.
  const clipOnly = (await uploadMovie(s, jon, mp4(4))).id;
  assert.equal((await s.call('PATCH', 'v1/me', { token: jon.token, json: { avatar_upload_id: clipOnly } })).status, 400);
  const asPhoto = await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos: [{ upload_id: clipOnly }] } });
  assert.equal(asPhoto.status, 400);
  const reused = await s.call('PUT', 'v1/me/dumps/2026-10-19', {
    token: jon.token, json: { caption: '', photos: [...ok.body.photos.map((p) => ({ id: p.id })).slice(0, 2), { upload_id: await uploadPhoto(s, jon), video_upload_id: photos[0].video_upload_id }] },
  });
  assert.equal(reused.status, 400, 'already in a photo');
});

test('a clip in use stays through the daily cleanup; one never posted goes', async () => {
  const photos = r2();
  const s = await server({ photos });
  const { jon } = await friends(s);
  const used = await uploadMovie(s, jon, mp4(6));
  const unused = await uploadMovie(s, jon, mp4(6));
  await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos: [{ upload_id: await uploadPhoto(s, jon), video_upload_id: used.id }] } });
  await cleanUp(s.env, new Date(Date.parse('2026-10-25T16:00:00Z') + 5 * 24 * 3600 * 1000));
  assert.equal(photos.objects.has(`${used.id}.mp4`), true);
  assert.equal(photos.objects.has(`${unused.id}.mp4`), false);
});

test('deleting a week or the account takes its clips', async () => {
  const photos = r2();
  const s = await server({ photos });
  const { jon } = await friends(s);
  const movie = await uploadMovie(s, jon, mp4(6));
  const week = (await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos: [{ upload_id: await uploadPhoto(s, jon), video_upload_id: movie.id }] } })).body;
  assert.equal((await s.call('DELETE', `v1/dumps/${week.id}`, { token: jon.token })).status, 204);
  assert.equal(photos.objects.has(`${movie.id}.mp4`), false);

  const second = await uploadMovie(s, jon, mp4(6));
  await s.call('PUT', 'v1/me/dumps/2026-10-19', { token: jon.token, json: { caption: '', photos: [{ upload_id: await uploadPhoto(s, jon), video_upload_id: second.id }] } });
  await refresh(s, jon);
  assert.equal((await s.call('DELETE', 'v1/me', { token: jon.token })).status, 204);
  assert.equal(photos.objects.has(`${second.id}.mp4`), false);
});
