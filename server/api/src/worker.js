// Sundae's server: the contract in docs/API.md, on one Cloudflare Worker with one D1 database.
// Built for a dozen friends on Cloudflare's free plan. No dependencies, no build step.

import { b64url, hmac, newId, randomToken, sameString, sha256Hex, signToken, verifyAppleIdentityToken, verifyToken } from './crypto.js';
import { addDays, isSunday, isValidDay, lateWeek, recentWeekStarts, safeZone, weekClosesAt, weekStart, zonedMidnight, zonedParts } from './time.js';
import { ensureSchema } from './schema.js';
import { storage } from './storage.js';
import { PRIVACY_HTML } from './privacy.js';
import { stripJpegMetadata } from './jpeg.js';
import { mp4HasLocation, mp4Seconds } from './mp4.js';
import { pushConfigured, sendPush } from './push.js';

const ACCESS_SECONDS = 15 * 60;
const REFRESH_SECONDS = 30 * 24 * 3600;
const UPLOAD_SECONDS = 30 * 60;
// How long someone new has, after Sign in with Apple, to choose a username.
const SIGNUP_SECONDS = 60 * 60;
// A used refresh token still works this long, so a reply lost on a bad connection does not sign
// anyone out. After that, a second use means the token leaked.
const REFRESH_GRACE_SECONDS = 60;
// The app sends 2048 px JPEGs of about 1 MB. These bound what a buggy or misused client can store.
const MAX_UPLOAD_BYTES = 10 * 1024 * 1024;
// A clip: up to three a week, fifteen seconds each, made small on the phone first. A Live
// Photo's few seconds of movement don't count toward the three.
const MAX_VIDEO_BYTES = 20 * 1024 * 1024;
const MAX_CLIPS = 3;
const MAX_CLIP_SECONDS = 15;
const MAX_LIVE_SECONDS = 5;
const MAX_UPLOADS_PER_DAY = 150;
const MAX_PHOTOS = 15;
// A line or two under one photo, and the same under each photo of one idea.
const MAX_PHOTO_CAPTION = 200;
// The most people one followers or following list sends. A small group never comes near it.
const MAX_LISTED = 500;
const MAX_TAGS = 10;
const MAX_CAPTION = 300;
const MAX_COMMENT = 1000;
// Per person on each week, so nobody can bury a friend's week under comments.
const MAX_COMMENTS = 30;
// User ids are made by newId: 'u_' and twelve of its letters and digits.
const isUserId = (id) => typeof id === 'string' && /^u_[0-9a-hjkmnp-tv-z]{12}$/.test(id);

// A photo's width and height only lay it out before it loads: whole numbers of pixels, or 0 for
// none given. A fraction or a huge number would stop the app reading a whole feed.
const pixels = (value) => (Number.isInteger(value) && value > 0 && value <= 20_000 ? value : 0);

const DEFAULT_SETTINGS = {
  is_public: false, auto_approve_user_ids: [], comments_enabled: true, hide_challenges: false,
  notify_sunday_reminder: true, notify_last_call: true, notify_tags: true, notify_follow_requests: true,
  notify_likes_and_comments: true, notify_tag_approved: false, notify_friends_posted: true,
};

// MARK: - Responses

// On every response. Nothing here is meant for a browser: no scripts may run, no page may frame
// it, no address leaks in a Referer, and only HTTPS is spoken.
const SECURITY_HEADERS = {
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
  'content-security-policy': "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  'strict-transport-security': 'max-age=31536000',
};
// The privacy page's own styles are inline; it has no scripts and shows nothing anyone typed.
const PAGE_CSP = "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";

class HttpError extends Error {
  constructor(status, code, message) {
    super(message ?? code);
    this.status = status;
    this.code = code;
  }
}

const fail = (status, code, message) => { throw new HttpError(status, code, message); };

function json(data, status = 200, headers = {}) {
  return new Response(JSON.stringify(data), {
    status, headers: { ...SECURITY_HEADERS, 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...headers },
  });
}

const empty = () => new Response(null, { status: 204, headers: { ...SECURITY_HEADERS, 'cache-control': 'no-store' } });

async function body(request) {
  try {
    return await request.json();
  } catch {
    fail(400, 'bad_request', 'Expected a JSON body.');
  }
}

// MARK: - Entry

export default {
  async fetch(request, env, context) {
    return handle(request, env, context);
  },
  // Hourly, from the cron in the repository's wrangler.jsonc: the 6 pm roundup wherever it is
  // 6 pm, and once a day, at 9 UTC, the cleanup.
  async scheduled(event, env, context) {
    const now = new Date(event?.scheduledTime ?? Date.now());
    context.waitUntil(sundayRoundup(env, now));
    if (now.getUTCHours() === 9) context.waitUntil(cleanUp(env));
  },
};

export async function handle(request, env, context = null) {
  try {
    const url = new URL(request.url);
    if (request.method === 'GET' && (url.pathname === '/privacy' || url.pathname === '/privacy/')) {
      return new Response(PRIVACY_HTML, {
        headers: { ...SECURITY_HEADERS, 'content-security-policy': PAGE_CSP, 'content-type': 'text/html; charset=utf-8', 'cache-control': 'public, max-age=3600' },
      });
    }
    if (request.method === 'GET' && url.pathname === '/') {
      return new Response('Sundae\n', { headers: { ...SECURITY_HEADERS, 'content-type': 'text/plain; charset=utf-8' } });
    }
    if (!url.pathname.startsWith('/v1/')) fail(404, 'not_found');
    await ensureSchema(env.DB);
    // env.CLOCK exists only in tests, to stand on a Sunday or a Wednesday.
    const now = typeof env.CLOCK === 'function' ? env.CLOCK() : new Date();
    // `after` runs work once the reply is on its way (telling Apple about a like, say), where the
    // platform offers that; in tests, which pass no context, it runs before the reply instead.
    const after = context && typeof context.waitUntil === 'function' ? (promise) => context.waitUntil(promise) : null;
    const ctx = { env, db: env.DB, url, origin: url.origin, request, now, me: null, blocked: null, secret: await tokenSecret(env), media: new Map(), after, newTags: [] };
    return await route(ctx, request.method, url.pathname.slice(4).split('/').filter(Boolean));
  } catch (error) {
    if (error instanceof HttpError) return json({ error: { code: error.code, message: error.message } }, error.status);
    console.error('unhandled', error?.stack || error);
    return json({ error: { code: 'server_error', message: 'Something went wrong.' } }, 500);
  }
}

const secrets = new WeakMap();

/** TOKEN_SECRET when set; otherwise one generated on first use and kept in the database. */
async function tokenSecret(env) {
  if (env.TOKEN_SECRET) return env.TOKEN_SECRET;
  if (secrets.has(env.DB)) return secrets.get(env.DB);
  const read = () => env.DB.prepare(`SELECT value FROM config WHERE key = 'token_secret'`).first('value');
  let value = await read();
  if (!value) {
    await env.DB.prepare(`INSERT OR IGNORE INTO config (key, value) VALUES ('token_secret', ?)`).bind(randomToken(48)).run();
    value = await read();
  }
  secrets.set(env.DB, value);
  return value;
}

// MARK: - Routing

async function route(ctx, method, parts) {
  const [a, b, c, d] = parts;
  const key = `${method} ${parts.map((p, i) => (isParam(parts, i) ? ':' : p)).join('/')}`;
  switch (key) {
    // Session
    case 'POST auth/apple': return signInWithApple(ctx);
    case 'POST auth/apple/signup': return finishAppleSignUp(ctx);
    case 'POST auth/phone/start':
    case 'POST auth/phone/verify': fail(400, 'not_supported', 'Phone sign-in is not available. Use Sign in with Apple.');
    case 'POST auth/refresh': return refresh(ctx);
    case 'POST auth/signout': await auth(ctx); return signOut(ctx);

    // Uploads and photos carry their own signatures: no bearer token.
    case 'PUT uploads/:': return receiveUpload(ctx, b);
    case 'GET media/:': return serveMedia(ctx, b);
    case 'GET ideas/local': return json([], 200, { 'cache-control': 'public, max-age=86400' });
  }

  await auth(ctx);
  switch (key) {
    // Every day
    case 'GET me': return json(await meJSON(ctx, ctx.me));
    case 'PATCH me': return updateMe(ctx);
    case 'DELETE me': return deleteMe(ctx);
    case 'GET me/settings': return json(settingsOf(ctx.me));
    case 'PUT me/settings': return updateSettings(ctx);
    case 'GET me/taggable': return json(await usersJSON(ctx, await taggable(ctx)));
    case 'GET me/follow-requests': return followRequests(ctx);
    case 'POST me/follow-requests/:': return respondToFollow(ctx, c);
    case 'GET me/followers': return followers(ctx);
    case 'GET me/following': return following(ctx);
    case 'DELETE me/followers/:': return removeFollower(ctx, c);
    case 'GET me/tag-requests': return tagRequests(ctx);
    case 'GET me/activity': return activity(ctx);
    case 'PUT me/fingerprints': return setFingerprints(ctx);
    case 'PUT me/devices': return registerDevice(ctx);
    case 'DELETE me/devices/:': return removeDevice(ctx, c);
    case 'GET me/suggestions/done': return suggestionsDone(ctx);
    case 'PUT me/suggestions/:/done': return markDone(ctx, c);
    case 'POST tags/:/respond': return respondToTag(ctx, b);
    case 'DELETE tags/:': return removeTag(ctx, b);
    case 'POST uploads': return createUpload(ctx);
    case 'DELETE dumps/:': return deleteDump(ctx, b);
    case 'POST users/:/block': return block(ctx, b);
    case 'DELETE users/:/block': return unblock(ctx, b);
    case 'GET me/blocked': return blockedPeople(ctx);
    case 'GET me/export': return exportMe(ctx);
    // Your own week, any day; saving it is open on Sunday, and on Monday morning for the week
    // that just ended (saveDump).
    case 'GET me/dumps/:': return myDump(ctx, c);
    case 'PUT me/dumps/:': return saveDump(ctx, c);
    case 'POST reports': return report(ctx);
  }

  requireSunday(ctx);
  switch (key) {
    case 'GET feed': return feed(ctx);
    case 'GET dumps/:': return json(await dumpJSON(ctx, await readableDump(ctx, b)));
    case 'PUT dumps/:/like': return likeDump(ctx, b);
    case 'PUT photos/:/reaction': return reactToPhoto(ctx, b);
    case 'DELETE photos/:/reaction': return unreactToPhoto(ctx, b);
    case 'GET dumps/:/comments': return listComments(ctx, b);
    case 'POST dumps/:/comments': return addComment(ctx, b);
    case 'PATCH comments/:': return editComment(ctx, b);
    case 'DELETE comments/:': return deleteComment(ctx, b);
    case 'PUT comments/:/like': return likeComment(ctx, b, true);
    case 'DELETE comments/:/like': return likeComment(ctx, b, false);
    case 'GET users/search': return search(ctx);
    case 'GET users/suggested': return suggested(ctx);
    case 'GET users/:/profile': return profile(ctx, b);
    case 'GET users/:/followers': return followList(ctx, b, 'followers');
    case 'GET users/:/following': return followList(ctx, b, 'following');
    case 'POST users/:/follow': return follow(ctx, b);
    case 'DELETE users/:/follow': return unfollow(ctx, b);
  }
  void a; void d;
  fail(404, 'not_found');
}

/** Which path segments are ids. Everything after a known collection name is one. */
function isParam(parts, i) {
  const before = parts[i - 1];
  if (i === 0) return false;
  if (['me', 'auth', 'ideas'].includes(before) && i === 1) return false;
  if (before === 'users' && ['search', 'suggested'].includes(parts[i])) return false;
  if (before === 'suggestions' && parts[i] === 'done') return false;
  return ['uploads', 'media', 'dumps', 'photos', 'comments', 'users', 'tags', 'follow-requests', 'followers', 'suggestions', 'devices'].includes(before);
}

// MARK: - Auth

// The user row, plus whether their Apple id is an admin's, in one query.
const USER_WITH_ADMIN = 'SELECT users.*, EXISTS (SELECT 1 FROM admin_apple_ids WHERE admin_apple_ids.apple_sub = users.apple_sub) AS is_admin FROM users';

async function auth(ctx) {
  const header = ctx.request.headers.get('authorization') || '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : null;
  const payload = token && (await verifyToken(token, ctx.secret, ctx.now.getTime()));
  if (!payload || payload.typ !== 'a') fail(401, 'unauthorized', 'Sign in again.');
  const me = await ctx.db.prepare(`${USER_WITH_ADMIN} WHERE users.id = ?`).bind(payload.sub).first();
  if (!me) fail(401, 'unauthorized', 'Sign in again.');
  ctx.me = me;
  ctx.family = payload.fam;
}

function requireSunday(ctx) {
  // Admins can try the Sunday screens any day; nobody else sees a week before its Sunday.
  if (ctx.env.SUNDAY_EVERY_DAY === 'true' || ctx.me.is_admin) return;
  if (!isSunday(ctx.now, ctx.me.timezone)) fail(423, 'sunday_closed', 'Come back on Sundae.');
}

/** A new pair. Given the refresh token being swapped, the new one is written only while that one
 * is still live, in one statement, so a sign-out that lands mid-refresh catches it too. */
async function issueSession(ctx, userId, family = newId('fam'), parentHash = null) {
  const refreshToken = randomToken(32);
  const hash = await sha256Hex(refreshToken);
  const expires = Math.floor(ctx.now.getTime() / 1000) + REFRESH_SECONDS;
  if (parentHash) {
    const child = await ctx.db.prepare(`INSERT INTO refresh_tokens (hash, user_id, family, expires_at)
      SELECT ?1, user_id, family, ?2 FROM refresh_tokens WHERE hash = ?3 AND revoked = 0`).bind(hash, expires, parentHash).run();
    if (!child.meta?.changes) fail(401, 'unauthorized', 'Sign in again.');
  } else {
    await ctx.db.prepare('INSERT INTO refresh_tokens (hash, user_id, family, expires_at) VALUES (?, ?, ?, ?)')
      .bind(hash, userId, family, expires).run();
  }
  const accessToken = await signToken({ sub: userId, fam: family, typ: 'a', exp: Math.floor(ctx.now.getTime() / 1000) + ACCESS_SECONDS }, ctx.secret);
  return { access_token: accessToken, refresh_token: refreshToken, expires_in: ACCESS_SECONDS };
}

async function signInWithApple(ctx) {
  const input = await body(ctx.request);
  const sub = await verifyAppleIdentityToken(String(input.identity_token || ''), {
    bundleId: ctx.env.APPLE_BUNDLE_ID || 'com.jonmooreai.sundae',
    nonce: input.nonce,
    ...(ctx.env.APPLE_KEYS ? { fetchKeys: ctx.env.APPLE_KEYS } : {}),
    now: ctx.now.getTime(),
  });
  if (!sub) fail(401, 'unauthorized', 'Sign in with Apple did not go through. Try again.');
  // Apple's tokens last ten minutes; a day comfortably outlives any of them.
  const fresh = await ctx.db.prepare('INSERT INTO used_nonces (hash, expires_at) VALUES (?, ?) ON CONFLICT (hash) DO NOTHING')
    .bind(await sha256Hex(String(input.nonce)), Math.floor(ctx.now.getTime() / 1000) + 24 * 3600).run();
  if (!fresh.meta?.changes) fail(401, 'unauthorized', 'Sign in with Apple did not go through. Try again.');
  const timezone = safeZone(String(input.timezone || 'UTC'));
  const user = await ctx.db.prepare(`${USER_WITH_ADMIN} WHERE users.apple_sub = ?`).bind(sub).first();
  if (user) {
    // Someone coming back: straight in, with everything they set up before.
    await ctx.db.prepare('UPDATE users SET timezone = ? WHERE id = ?').bind(timezone, user.id).run();
    user.timezone = timezone;
    return json({ ...(await issueSession(ctx, user.id)), user: await meJSON(ctx, user) });
  }
  // SIGNUPS "closed" keeps out anyone new once everyone invited has joined. People with an
  // account still sign in.
  if (ctx.env.SIGNUPS === 'closed') fail(403, 'signups_closed', 'Sundae is invite only right now. Ask the person who invited you.');
  if (input.profile_first === true) {
    // The app asks a new person for a username before there is an account. This ticket is all
    // it holds meanwhile: it can create this Apple ID's account once, and do nothing else.
    const exp = Math.floor(ctx.now.getTime() / 1000) + SIGNUP_SECONDS;
    return json({ signup_ticket: await signToken({ typ: 'signup', apple: sub, exp }, ctx.secret), expires_in: SIGNUP_SECONDS });
  }
  // Builds from before profile_first send the username with the first request.
  const name = cleanName(input.name || input.full_name || '');
  const username = await uniqueUsername(ctx, input.username || name || 'friend');
  const created = await createAccount(ctx, { sub, username, name, timezone });
  if (!created) fail(409, 'username_taken', 'That username was just taken. Sign in with Apple again.');
  return json({ ...(await issueSession(ctx, created.id)), user: await meJSON(ctx, created) });
}

/** A new person's account, from the ticket Sign in with Apple gave them and the username they
 * chose. A username someone has already is refused rather than changed, so they choose again. */
async function finishAppleSignUp(ctx) {
  const input = await body(ctx.request);
  const ticket = await verifyToken(String(input.signup_ticket || ''), ctx.secret, ctx.now.getTime());
  if (!ticket || ticket.typ !== 'signup' || typeof ticket.apple !== 'string') {
    fail(401, 'unauthorized', 'That took a while. Sign in with Apple again.');
  }
  if (ctx.env.SIGNUPS === 'closed') fail(403, 'signups_closed', 'Sundae is invite only right now. Ask the person who invited you.');
  const username = normalizeUsername(input.username);
  if (username.length < 2) fail(400, 'invalid_username', 'Usernames are 2 to 24 letters, numbers, dots or underscores.');
  const taken = await ctx.db.prepare('SELECT apple_sub FROM users WHERE apple_sub = ? OR username = ?').bind(ticket.apple, username).all();
  // A ticket never signs in to an account that exists, so once it has made one it is spent.
  if (taken.results.some((row) => row.apple_sub === ticket.apple)) {
    fail(409, 'account_exists', 'This Apple ID has an account already. Sign in with Apple again.');
  }
  if (taken.results.length) fail(409, 'username_taken', 'That username is taken.');
  const created = await createAccount(ctx, {
    sub: ticket.apple, username, name: cleanName(input.name || ''), timezone: safeZone(String(input.timezone || 'UTC')),
  });
  if (!created) fail(409, 'username_taken', 'That username is taken.');
  return json({ ...(await issueSession(ctx, created.id)), user: await meJSON(ctx, created) });
}

/** The new row, or null when the Apple ID or the username was claimed a moment earlier. */
async function createAccount(ctx, { sub, username, name, timezone }) {
  const id = newId('u');
  const inserted = await ctx.db.prepare('INSERT OR IGNORE INTO users (id, apple_sub, username, name, timezone, created_at) VALUES (?, ?, ?, ?, ?, ?)')
    .bind(id, sub, username, name, timezone, ctx.now.toISOString()).run();
  if (!inserted.meta?.changes) return null;
  return ctx.db.prepare('SELECT * FROM users WHERE id = ?').bind(id).first();
}

/** Rotates the refresh token. A token used again after the grace period means it leaked: the
 * whole family is revoked. `used` holds when it was first used, in seconds. */
async function refresh(ctx) {
  const input = await body(ctx.request);
  const hash = await sha256Hex(String(input.refresh_token || ''));
  const row = await ctx.db.prepare('SELECT * FROM refresh_tokens WHERE hash = ?').bind(hash).first();
  const nowSeconds = Math.floor(ctx.now.getTime() / 1000);
  if (!row || row.revoked || row.expires_at <= nowSeconds) fail(401, 'unauthorized', 'Sign in again.');
  if (row.used && nowSeconds - row.used > REFRESH_GRACE_SECONDS) {
    await ctx.db.prepare('UPDATE refresh_tokens SET revoked = 1 WHERE family = ?').bind(row.family).run();
    fail(401, 'unauthorized', 'Sign in again.');
  }
  if (!row.used) await ctx.db.prepare('UPDATE refresh_tokens SET used = ? WHERE hash = ? AND used = 0').bind(nowSeconds, hash).run();
  return json(await issueSession(ctx, row.user_id, row.family, hash));
}

/** This device, or with {"everywhere": true} every device. Access tokens elsewhere run out within
 * 15 minutes, since nothing can renew them. */
async function signOut(ctx) {
  const input = await ctx.request.json().catch(() => ({}));
  const db = ctx.db;
  // A phone signed out hears nothing more: its push token goes with its session.
  if (input?.everywhere === true) {
    await db.batch([
      db.prepare('UPDATE refresh_tokens SET revoked = 1 WHERE user_id = ?').bind(ctx.me.id),
      db.prepare('DELETE FROM devices WHERE user_id = ?').bind(ctx.me.id),
    ]);
  } else {
    await db.batch([
      db.prepare('UPDATE refresh_tokens SET revoked = 1 WHERE family = ?').bind(ctx.family || ''),
      db.prepare('DELETE FROM devices WHERE family = ?').bind(ctx.family || ''),
    ]);
  }
  return empty();
}

// MARK: - Push notifications

// Apple's device tokens are 32 bytes as hex; room is left for longer ones.
const DEVICE_TOKEN = /^[0-9a-f]{64,200}$/i;

/** The phone's push token, kept with the session that sent it. Sent on every open, so a token
 * Apple changed, or a phone signed in by someone else, is always the one on file. */
async function registerDevice(ctx) {
  const input = await body(ctx.request);
  const token = String(input.token || '').toLowerCase();
  if (!DEVICE_TOKEN.test(token)) fail(400, 'bad_request', 'That device token does not look right.');
  const environment = input.environment === 'sandbox' ? 'sandbox' : 'production';
  const now = ctx.now.toISOString();
  await ctx.db.prepare(`INSERT INTO devices (token, user_id, family, environment, created_at, seen_at) VALUES (?1, ?2, ?3, ?4, ?5, ?5)
    ON CONFLICT (token) DO UPDATE SET user_id = excluded.user_id, family = excluded.family, environment = excluded.environment, seen_at = excluded.seen_at`)
    .bind(token, ctx.me.id, ctx.family || '', environment, now).run();
  return empty();
}

async function removeDevice(ctx, token) {
  await ctx.db.prepare('DELETE FROM devices WHERE token = ? AND user_id = ?').bind(String(token).toLowerCase(), ctx.me.id).run();
  return empty();
}

// Which switch in Settings each kind of notification answers to.
const PUSH_SWITCH = {
  like: 'notify_likes_and_comments', comment: 'notify_likes_and_comments', reply: 'notify_likes_and_comments',
  mention: 'notify_likes_and_comments', comment_like: 'notify_likes_and_comments', reaction: 'notify_likes_and_comments',
  tag: 'notify_tags', tag_approved: 'notify_tag_approved',
  friend_posted: 'notify_friends_posted', friends_roundup: 'notify_friends_posted',
  follow_request: 'notify_follow_requests', follow: 'notify_follow_requests', follow_accepted: 'notify_follow_requests',
};

const whoName = (user) => user.name || user.username;

/** A comment on one line, short enough for a banner. */
function snippet(text) {
  const line = String(text || '').replace(/\s+/g, ' ').trim();
  return line.length > 140 ? `${line.slice(0, 139)}…` : line;
}

/** Tells each of these people (user rows) about one thing, on every phone they have signed in,
 * when their settings say so. Never the person who did it. Where the platform allows, Apple is
 * told after the reply has gone, so nobody waits on it; a token Apple says is gone is dropped. */
async function notify(ctx, recipients, kind, alert, data = {}) {
  const wanted = [];
  for (const user of [recipients].flat()) {
    if (!user || user.id === ctx.me.id || wanted.some((u) => u.id === user.id)) continue;
    if (settingsOf(user)[PUSH_SWITCH[kind]]) wanted.push(user);
  }
  if (!wanted.length || !pushConfigured(ctx.env)) return;
  const { results: devices } = await ctx.db.prepare('SELECT user_id, token, environment FROM devices WHERE user_id IN (SELECT value FROM json_each(?))')
    .bind(JSON.stringify(wanted.map((u) => u.id))).all();
  if (!devices.length) return;
  const thread = kind.startsWith('follow') ? 'follows' : data.dump_id || kind;
  // A like given again after being taken back replaces its earlier banner instead of adding one.
  const collapse = kind === 'like' || kind === 'comment_like' || kind === 'reaction'
    ? `${kind}:${data.photo_id || data.comment_id || data.dump_id}:${ctx.me.id}` : null;
  const work = (async () => {
    const gone = await sendPush(ctx.env, devices, { alert, data: { kind, ...data }, thread, collapse }, ctx.now.getTime());
    if (gone.length) await ctx.db.prepare('DELETE FROM devices WHERE token IN (SELECT value FROM json_each(?))').bind(JSON.stringify(gone)).run();
  })();
  if (ctx.after) ctx.after(work); else await work;
}

/** The same, for people known only by id. */
async function notifyIds(ctx, ids, kind, alert, data = {}) {
  const unique = [...new Set([ids].flat().filter((id) => id && id !== ctx.me.id))];
  if (!unique.length || !pushConfigured(ctx.env)) return;
  const people = await usersById(ctx, unique);
  await notify(ctx, [...people.values()], kind, alert, data);
}

/** People named with an @ in a comment who can see the week it is on: the poster and the
 * poster's followers. */
async function mentioned(ctx, text, dump) {
  const handles = [...new Set((String(text).match(/@([a-z0-9._]{2,24})/gi) || []).map((h) => h.slice(1).toLowerCase()))];
  if (!handles.length) return [];
  const { results } = await ctx.db.prepare(`SELECT * FROM users WHERE lower(username) IN (SELECT value FROM json_each(?1))
      AND (id = ?2 OR id IN (SELECT follower_id FROM follows WHERE followee_id = ?2 AND status = 'accepted'))`)
    .bind(JSON.stringify(handles), dump.author_id).all();
  return results;
}

// MARK: - People

function clean(value, max) {
  // Line breaks stay; every other control character becomes a space.
  return String(value ?? '').replace(/[\u0000-\u0009\u000b-\u001f]/g, ' ').trim().slice(0, max);
}

/** A name, on one line, without the invisible characters that make two names look alike but
 * search differently. The zero width joiner stays, since emoji are built with it, and so do the
 * tag characters right after a black flag, which make the England, Scotland and Wales flags. */
function cleanName(value) {
  return clean(String(value ?? '').replace(/\p{Cc}/gu, ' ')
    .replace(/(?!\u200d|(?<=\u{1f3f4}[\u{e0020}-\u{e007e}]*)[\u{e0020}-\u{e007f}])[\p{Cf}\u2028\u2029]/gu, ''), 60);
}

function normalizeUsername(raw) {
  return String(raw || '').toLowerCase().normalize('NFKD').replace(/[^a-z0-9._]/g, '').slice(0, 24);
}

async function uniqueUsername(ctx, raw) {
  let base = normalizeUsername(raw);
  if (base.length < 2) base = 'friend';
  for (let i = 0; i < 50; i++) {
    const candidate = i === 0 ? base : `${base}${i + 1}`;
    const taken = await ctx.db.prepare('SELECT 1 FROM users WHERE username = ?').bind(candidate).first();
    if (!taken) return candidate;
  }
  return `${base}${Math.floor(Math.random() * 100000)}`;
}

async function mediaUrl(ctx, key) {
  if (ctx.media.has(key)) return ctx.media.get(key);
  // Expiry six to seven hours out, on a whole hour, so the same photo keeps one address for an
  // hour and the phone's image cache works.
  const exp = (Math.floor(ctx.now.getTime() / 3600_000) + 7) * 3600;
  const url = `${ctx.origin}/v1/media/${encodeURIComponent(key)}?e=${exp}&s=${await hmac(ctx.secret, `m|${key}|${exp}`)}`;
  ctx.media.set(key, url);
  return url;
}

async function userJSON(ctx, row) {
  return {
    id: row.id, username: row.username, name: row.name || null, bio: row.bio || null,
    avatar_url: row.avatar_key ? await mediaUrl(ctx, row.avatar_key) : null,
    // Nobody's time zone goes to anyone else: it says roughly where they are.
    is_public: Boolean(row.is_public), timezone: null, birthday: null, invited_by_me: null,
  };
}

/** Someone's own account, with their time zone. Only an admin's says so; nobody else's mentions it. */
async function meJSON(ctx, row) {
  return { ...(await userJSON(ctx, row)), timezone: row.timezone, ...(row.is_admin ? { is_admin: true } : {}) };
}

async function usersJSON(ctx, rows) {
  return Promise.all(rows.map((row) => userJSON(ctx, row)));
}

async function usersById(ctx, ids) {
  const unique = [...new Set(ids)].filter(Boolean);
  if (!unique.length) return new Map();
  const { results } = await ctx.db.prepare('SELECT * FROM users WHERE id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(unique)).all();
  return new Map(results.map((r) => [r.id, r]));
}

function settingsOf(user) {
  let stored = {};
  try { stored = JSON.parse(user.settings || '{}'); } catch { stored = {}; }
  return { ...DEFAULT_SETTINGS, ...stored, is_public: Boolean(user.is_public) };
}

async function updateMe(ctx) {
  const input = await body(ctx.request);
  const me = ctx.me;
  if (input.avatar_upload_id) {
    const upload = await ownUpload(ctx, String(input.avatar_upload_id));
    if (isMovie(upload.object_key)) fail(400, 'invalid_photo', 'A profile picture is a photo.');
    const old = me.avatar_key;
    await ctx.db.prepare('UPDATE users SET avatar_key = ? WHERE id = ?').bind(upload.object_key, me.id).run();
    if (old && old !== upload.object_key) await storage(ctx.env).deleteMany([old]);
  }
  if ('username' in input || 'name' in input || 'bio' in input) {
    const username = 'username' in input ? normalizeUsername(input.username) : me.username;
    if (username.length < 2) fail(400, 'invalid_username', 'Usernames are 2 to 24 letters, numbers, dots or underscores.');
    if (username !== me.username) {
      const taken = await ctx.db.prepare('SELECT 1 FROM users WHERE username = ? AND id != ?').bind(username, me.id).first();
      if (taken) fail(409, 'username_taken', 'That username is taken.');
    }
    const name = 'name' in input ? cleanName(input.name) : me.name;
    const bio = 'bio' in input ? clean(input.bio, 160) : me.bio;
    await ctx.db.prepare('UPDATE users SET username = ?, name = ?, bio = ? WHERE id = ?').bind(username, name, bio, me.id).run();
  }
  const fresh = await ctx.db.prepare('SELECT * FROM users WHERE id = ?').bind(me.id).first();
  return json(await meJSON(ctx, { ...fresh, is_admin: me.is_admin }));
}

async function updateSettings(ctx) {
  const input = await body(ctx.request);
  const next = { ...settingsOf(ctx.me) };
  for (const [k, v] of Object.entries(DEFAULT_SETTINGS)) {
    if (!(k in input)) continue;
    // The one list, auto_approve_user_ids, keeps only user ids, each once, so it stays small.
    if (Array.isArray(v)) next[k] = Array.isArray(input[k]) ? [...new Set(input[k].filter(isUserId))].slice(0, 500) : v;
    else next[k] = Boolean(input[k]);
  }
  const db = ctx.db;
  // Going public says yes to everyone still waiting, as anyone can follow a public account
  // straight away. Going private keeps the followers there are; new ones ask first.
  await db.batch([
    db.prepare('UPDATE users SET settings = ?, is_public = ? WHERE id = ?').bind(JSON.stringify(next), next.is_public ? 1 : 0, ctx.me.id),
    ...(next.is_public ? [db.prepare(`UPDATE follows SET status = 'accepted', accepted_at = ? WHERE followee_id = ? AND status = 'requested'`)
      .bind(ctx.now.toISOString(), ctx.me.id)] : []),
  ]);
  return empty();
}

/** Everything about the account, now, in one transaction. Tags of them on other people's photos
 * are removed, and so are reports they sent and reports about them. Their uploads rows are kept
 * with no owner, so the daily cleanup deletes any photo that could not be deleted here, or that
 * was still arriving. A handful of queries however many weeks they posted. */
async function deleteMe(ctx) {
  const me = ctx.me.id;
  const db = ctx.db;
  const mine = '(SELECT id FROM dumps WHERE author_id = ?1)';
  const { results } = await db.prepare(`
    SELECT object_key FROM uploads WHERE user_id = ?1
    UNION SELECT object_key FROM photos WHERE dump_id IN ${mine}
    UNION SELECT video_key FROM photos WHERE dump_id IN ${mine} AND video_key IS NOT NULL`).bind(me).all();
  const keys = new Set(results.map((r) => r.object_key));
  if (ctx.me.avatar_key) keys.add(ctx.me.avatar_key);
  await db.batch([
    // First, while their weeks, photos and comments are still there to match.
    db.prepare(`DELETE FROM reports WHERE reporter_id = ?1
      OR (target_type = 'profile' AND target_id = ?1)
      OR (target_type = 'dump' AND target_id IN ${mine})
      OR (target_type = 'photo' AND target_id IN (SELECT id FROM photos WHERE dump_id IN ${mine}))
      OR (target_type = 'comment' AND target_id IN (SELECT id FROM comments WHERE author_id = ?1))`).bind(me),
    db.prepare(`DELETE FROM tags WHERE tagged_user_id = ?1 OR tagger_id = ?1 OR photo_id IN (SELECT id FROM photos WHERE dump_id IN ${mine})`).bind(me),
    db.prepare(`DELETE FROM comment_likes WHERE user_id = ?1 OR comment_id IN (SELECT id FROM comments WHERE author_id = ?1 OR dump_id IN ${mine})`).bind(me),
    db.prepare(`DELETE FROM comments WHERE author_id = ?1 OR dump_id IN ${mine}`).bind(me),
    db.prepare(`DELETE FROM likes WHERE user_id = ?1 OR dump_id IN ${mine}`).bind(me),
    db.prepare(`DELETE FROM photo_reactions WHERE user_id = ?1 OR photo_id IN (SELECT id FROM photos WHERE dump_id IN ${mine})`).bind(me),
    db.prepare(`DELETE FROM photos WHERE dump_id IN ${mine}`).bind(me),
    db.prepare('DELETE FROM dumps WHERE author_id = ?1').bind(me),
    db.prepare('DELETE FROM follows WHERE follower_id = ?1 OR followee_id = ?1').bind(me),
    db.prepare('DELETE FROM blocks WHERE blocker_id = ?1 OR blocked_id = ?1').bind(me),
    db.prepare('DELETE FROM refresh_tokens WHERE user_id = ?1').bind(me),
    db.prepare('DELETE FROM devices WHERE user_id = ?1').bind(me),
    db.prepare("UPDATE uploads SET user_id = '', expires_at = 0 WHERE user_id = ?1").bind(me),
    db.prepare('DELETE FROM suggestions_done WHERE user_id = ?1').bind(me),
    db.prepare('DELETE FROM users WHERE id = ?1').bind(me),
  ]);
  try {
    await storage(ctx.env).deleteMany([...keys]);
  } catch (error) {
    // The account is gone either way; the daily cleanup deletes these photos.
    console.error('photos left for cleanup', error?.stack || error);
  }
  return empty();
}

/** Everyone the caller has blocked or been blocked by. One query a request, however often it is asked. */
function blockedIds(ctx) {
  ctx.blocked ??= ctx.db.prepare('SELECT blocker_id, blocked_id FROM blocks WHERE blocker_id = ?1 OR blocked_id = ?1').bind(ctx.me.id).all()
    .then(({ results }) => new Set(results.map((r) => (r.blocker_id === ctx.me.id ? r.blocked_id : r.blocker_id))));
  return ctx.blocked;
}

/** Of these authors, the ones whose weeks the caller can read: themselves, public people and people
 * they follow, never anyone blocked either way. One query for any number. */
async function readableAuthors(ctx, authorIds) {
  const unique = [...new Set(authorIds)];
  if (!unique.length) return new Set();
  const { results } = await ctx.db.prepare(`
    SELECT id FROM users WHERE id IN (SELECT value FROM json_each(?2)) AND (id = ?1 OR (${NOT_BLOCKED} AND (
      is_public = 1 OR id IN (SELECT followee_id FROM follows WHERE follower_id = ?1 AND status = 'accepted'))))`)
    .bind(ctx.me.id, JSON.stringify(unique)).all();
  return new Set(results.map((r) => r.id));
}

async function isBlockedBetween(ctx, a, b) {
  return Boolean(await ctx.db.prepare('SELECT 1 FROM blocks WHERE (blocker_id = ? AND blocked_id = ?) OR (blocker_id = ? AND blocked_id = ?)')
    .bind(a, b, b, a).first());
}

async function followStatus(ctx, follower, followee) {
  const row = await ctx.db.prepare('SELECT status FROM follows WHERE follower_id = ? AND followee_id = ?').bind(follower, followee).first();
  return row?.status ?? null;
}

async function relationship(ctx, user) {
  if (user.id === ctx.me.id) return 'me';
  if (await isBlockedBetween(ctx, ctx.me.id, user.id)) return 'blocked';
  const status = await followStatus(ctx, ctx.me.id, user.id);
  return status === 'accepted' ? 'following' : status === 'requested' ? 'requested' : 'none';
}

const NOT_BLOCKED = `id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?1) AND id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?1)`;

/** Columns for a list of people, beside users.*: how the caller (?1) stands with each one. */
const HOW_THEY_STAND = `(SELECT status FROM follows WHERE follower_id = ?1 AND followee_id = users.id) AS my_status,
  EXISTS (SELECT 1 FROM follows WHERE follower_id = users.id AND followee_id = ?1 AND status = 'accepted') AS follows_me`;

/** A person in a list, with how the caller stands with them, for Follow, Follow back, Requested
 * and Following. Needs the HOW_THEY_STAND columns. */
async function listedJSON(ctx, row) {
  return {
    ...(await userJSON(ctx, row)),
    relationship: row.id === ctx.me.id ? 'me' : row.my_status === 'accepted' ? 'following' : row.my_status === 'requested' ? 'requested' : 'none',
    follows_you: Boolean(row.follows_me),
  };
}

/** People the caller follows or who follow them, both accepted. The only people they can tag. */
async function taggable(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT * FROM users WHERE id != ?1 AND ${NOT_BLOCKED} AND (
      id IN (SELECT followee_id FROM follows WHERE follower_id = ?1 AND status = 'accepted') OR
      id IN (SELECT follower_id FROM follows WHERE followee_id = ?1 AND status = 'accepted'))
    ORDER BY username`).bind(ctx.me.id).all();
  return results;
}

/** People waiting on the caller, each with how the caller stands with them, so the app can offer
 * Follow back once a request is accepted without guessing. Accepting never follows back. */
async function followRequests(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT users.*, ${HOW_THEY_STAND}
    FROM users WHERE ${NOT_BLOCKED} AND id IN (SELECT follower_id FROM follows WHERE followee_id = ?1 AND status = 'requested')
    ORDER BY username`).bind(ctx.me.id).all();
  return json(await Promise.all(results.map((row) => listedJSON(ctx, row))));
}

async function respondToFollow(ctx, userId) {
  const input = await body(ctx.request);
  if (input.accept) {
    const accepted = await ctx.db.prepare(`UPDATE follows SET status = 'accepted', accepted_at = ? WHERE follower_id = ? AND followee_id = ? AND status = 'requested'`)
      .bind(ctx.now.toISOString(), userId, ctx.me.id).run();
    if (accepted.meta?.changes) await notifyIds(ctx, userId, 'follow_accepted', { title: `${whoName(ctx.me)} said yes`, body: 'You follow them now.' }, { user_id: ctx.me.id });
  } else {
    await ctx.db.prepare(`DELETE FROM follows WHERE follower_id = ? AND followee_id = ? AND status = 'requested'`).bind(userId, ctx.me.id).run();
  }
  return empty();
}

/** People who follow the caller, accepted, never anyone blocked either way. */
async function followers(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT * FROM users WHERE ${NOT_BLOCKED} AND id IN (SELECT follower_id FROM follows WHERE followee_id = ?1 AND status = 'accepted')
    ORDER BY username`).bind(ctx.me.id).all();
  return json(await usersJSON(ctx, results));
}

/** The people the caller follows, accepted, by username: their own list, for their profile. */
async function following(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT * FROM users WHERE ${NOT_BLOCKED} AND id IN (SELECT followee_id FROM follows WHERE follower_id = ?1 AND status = 'accepted')
    ORDER BY username`).bind(ctx.me.id).all();
  return json(await usersJSON(ctx, results));
}

/** A copy of everything the caller has shared, for Settings, Export my data: their account and
 * settings, every week they posted with its photos (addresses good for six hours, for the phone
 * to fetch at once), captions, tags, reactions, likes and the comments on it, the comments they
 * wrote on other weeks, and who they follow and who follows them. Nothing anyone blocked either
 * way wrote. */
async function exportMe(ctx) {
  const me = ctx.me;
  const db = ctx.db;
  const [{ results: dumps }, { results: comments }, { results: written }, { results: follows }] = await Promise.all([
    db.prepare('SELECT * FROM dumps WHERE author_id = ? ORDER BY week_start DESC').bind(me.id).all(),
    db.prepare(`
      SELECT c.*, u.username FROM comments c JOIN dumps d ON d.id = c.dump_id JOIN users u ON u.id = c.author_id
      WHERE d.author_id = ?1 AND c.author_id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?1)
        AND c.author_id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?1)
      ORDER BY c.created_at`).bind(me.id).all(),
    db.prepare(`
      SELECT c.*, d.week_start, u.username AS week_of FROM comments c JOIN dumps d ON d.id = c.dump_id JOIN users u ON u.id = d.author_id
      WHERE c.author_id = ?1 AND d.author_id != ?1 ORDER BY c.created_at`).bind(me.id).all(),
    db.prepare(`
      SELECT f.follower_id, f.followee_id, u.username FROM follows f
      JOIN users u ON u.id = CASE WHEN f.follower_id = ?1 THEN f.followee_id ELSE f.follower_id END
      WHERE (f.follower_id = ?1 OR f.followee_id = ?1) AND f.status = 'accepted' ORDER BY u.username`).bind(me.id).all(),
  ]);
  const weeks = await dumpsJSON(ctx, dumps);
  const commentJSON = (c) => ({ by: c.username, body: c.body, created_at: c.created_at, ...(c.edited_at ? { edited_at: c.edited_at } : {}) });
  return json({
    exported_at: ctx.now.toISOString(),
    account: { ...(await meJSON(ctx, me)), joined_at: me.created_at, settings: settingsOf(me) },
    weeks: weeks.map((week) => ({
      week_start: week.week_start, shared_at: week.created_at, caption: week.caption, posted_late: week.posted_late,
      comments_enabled: week.comments_enabled,
      photos: week.photos.map((p) => ({
        order: p.order, url: p.url, width: p.width, height: p.height, caption: p.caption, alt_text: p.alt_text,
        made_with_ai: p.made_with_ai, video_url: p.video_url, video_seconds: p.video_seconds, live: p.live,
        tagged: p.tags.filter((t) => t.status === 'approved' && !t.shared).map((t) => t.tagged_user.username),
        reactions: p.reactions.map((r) => ({ emoji: r.emoji, by: r.user.username })),
      })),
      liked_by: week.liked_by.map((u) => u.username),
      comments: comments.filter((c) => c.dump_id === week.id).map(commentJSON),
    })),
    comments_you_wrote: written.map((c) => ({ week_of: c.week_of, week_start: c.week_start, body: c.body, created_at: c.created_at })),
    following: follows.filter((f) => f.follower_id === me.id).map((f) => f.username),
    followers: follows.filter((f) => f.followee_id === me.id).map((f) => f.username),
  });
}

/** Takes away someone's follow of the caller, or their request. Asking again is a new request
 * while the caller is private. Photos they already saw, and photo addresses already sent, stay
 * with them until those run out. */
async function removeFollower(ctx, userId) {
  await ctx.db.prepare('DELETE FROM follows WHERE follower_id = ? AND followee_id = ?').bind(userId, ctx.me.id).run();
  return empty();
}

/** Follows straight away when the account is public, and asks when it is private. Asking again
 * changes nothing; a request still waiting on someone who has since gone public goes through. */
async function follow(ctx, userId) {
  if (userId === ctx.me.id) fail(400, 'bad_request', 'That is you.');
  const user = await ctx.db.prepare('SELECT * FROM users WHERE id = ?').bind(userId).first();
  if (!user || (await isBlockedBetween(ctx, ctx.me.id, userId))) fail(404, 'not_found');
  const now = ctx.now.toISOString();
  const before = await followStatus(ctx, ctx.me.id, userId);
  await ctx.db.prepare(`
    INSERT INTO follows (follower_id, followee_id, status, created_at) VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT (follower_id, followee_id) DO UPDATE SET status = 'accepted', accepted_at = excluded.created_at
      WHERE follows.status = 'requested' AND excluded.status = 'accepted'`)
    .bind(ctx.me.id, userId, user.is_public ? 'accepted' : 'requested', now).run();
  const status = await followStatus(ctx, ctx.me.id, userId);
  if (status !== before) {
    const name = whoName(ctx.me);
    if (status === 'accepted') await notify(ctx, user, 'follow', { title: `${name} follows you now` }, { user_id: ctx.me.id });
    else await notify(ctx, user, 'follow_request', { title: `${name} asked to follow you`, body: 'Say yes, or not now, whenever you like.' }, { user_id: ctx.me.id });
  }
  return json({ relationship: status === 'accepted' ? 'following' : 'requested' });
}

async function unfollow(ctx, userId) {
  await ctx.db.prepare('DELETE FROM follows WHERE follower_id = ? AND followee_id = ?').bind(ctx.me.id, userId).run();
  return empty();
}

/** Hides the two people from each other for good, and takes away everything between them that
 * others could still see: follows, tags, and each one's comments and likes on the other's weeks
 * and comments. There is no unblock, so nothing is kept to bring back. */
async function block(ctx, userId) {
  if (userId === ctx.me.id) fail(400, 'bad_request', 'That is you.');
  const db = ctx.db;
  // Rows one of them left on the other's weeks; ?1 is the caller, ?2 the person blocked.
  const onEachOthers = (person) => `(${person} = ?2 AND dump_id IN (SELECT id FROM dumps WHERE author_id = ?1))
    OR (${person} = ?1 AND dump_id IN (SELECT id FROM dumps WHERE author_id = ?2))`;
  const comments = `SELECT id FROM comments WHERE ${onEachOthers('author_id')}`;
  await db.batch([
    // Only someone who exists, so made-up ids never fill the database.
    db.prepare('INSERT OR IGNORE INTO blocks (blocker_id, blocked_id) SELECT ?1, id FROM users WHERE id = ?2').bind(ctx.me.id, userId),
    db.prepare('DELETE FROM follows WHERE (follower_id = ?1 AND followee_id = ?2) OR (follower_id = ?2 AND followee_id = ?1)').bind(ctx.me.id, userId),
    db.prepare('DELETE FROM tags WHERE (tagger_id = ?1 AND tagged_user_id = ?2) OR (tagger_id = ?2 AND tagged_user_id = ?1)').bind(ctx.me.id, userId),
    db.prepare(`DELETE FROM comment_likes WHERE comment_id IN (${comments})
      OR (user_id = ?2 AND comment_id IN (SELECT id FROM comments WHERE author_id = ?1))
      OR (user_id = ?1 AND comment_id IN (SELECT id FROM comments WHERE author_id = ?2))`).bind(ctx.me.id, userId),
    db.prepare(`DELETE FROM comments WHERE id IN (${comments})`).bind(ctx.me.id, userId),
    db.prepare(`DELETE FROM likes WHERE ${onEachOthers('user_id')}`).bind(ctx.me.id, userId),
    db.prepare(`DELETE FROM photo_reactions
      WHERE (user_id = ?2 AND photo_id IN (SELECT p.id FROM photos p JOIN dumps d ON d.id = p.dump_id WHERE d.author_id = ?1))
         OR (user_id = ?1 AND photo_id IN (SELECT p.id FROM photos p JOIN dumps d ON d.id = p.dump_id WHERE d.author_id = ?2))`)
      .bind(ctx.me.id, userId),
  ]);
  return empty();
}

/** Takes a block back. What the block removed (follows, tags, comments, likes) stays removed. */
async function unblock(ctx, userId) {
  await ctx.db.prepare('DELETE FROM blocks WHERE blocker_id = ? AND blocked_id = ?').bind(ctx.me.id, userId).run();
  return empty();
}

/** The people the caller has blocked, by username, so any of them can be unblocked. */
async function blockedPeople(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT u.* FROM users u JOIN blocks b ON b.blocked_id = u.id WHERE b.blocker_id = ? ORDER BY u.username`).bind(ctx.me.id).all();
  return json(await usersJSON(ctx, results));
}

async function report(ctx) {
  const input = await body(ctx.request);
  const targetType = clean(input.target_type, 20);
  const targetId = clean(input.target_id, 80);
  if (!targetType || !targetId) fail(400, 'bad_request', 'What are you reporting?');
  await ctx.db.prepare('INSERT INTO reports (id, reporter_id, target_type, target_id, reason, note, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
    .bind(newId('r'), ctx.me.id, targetType, targetId, clean(input.reason, 40) || 'other', input.note ? clean(input.note, 1000) : null, ctx.now.toISOString()).run();
  return empty();
}

async function search(ctx) {
  const q = clean(ctx.url.searchParams.get('q'), 40).toLowerCase().replace(/[%_\\]/g, '');
  if (!q) return json([]);
  const { results } = await ctx.db.prepare(`
    SELECT users.*, ${HOW_THEY_STAND} FROM users WHERE id != ?1 AND ${NOT_BLOCKED} AND (username LIKE ?2 OR lower(name) LIKE ?3)
    ORDER BY username LIMIT 20`).bind(ctx.me.id, `${q}%`, `%${q}%`).all();
  return json(await Promise.all(results.map((row) => listedJSON(ctx, row))));
}

/** Public accounts the caller has not followed or asked to follow yet, newest first. Never built
 * from who anyone follows: that is for the person to look at on a profile, not for Sundae to use. */
async function suggested(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT users.*, ${HOW_THEY_STAND} FROM users WHERE id != ?1 AND is_public = 1 AND ${NOT_BLOCKED}
      AND id NOT IN (SELECT followee_id FROM follows WHERE follower_id = ?1)
    ORDER BY created_at DESC, username LIMIT 50`).bind(ctx.me.id).all();
  return json(await Promise.all(results.map((row) => listedJSON(ctx, row))));
}

// MARK: - Uploads and photos

async function createUpload(ctx) {
  const input = await body(ctx.request);
  const video = input.content_type === 'video/mp4';
  if (input.content_type !== 'image/jpeg' && !video) fail(400, 'invalid_photo', 'Photos are uploaded as JPEG, clips as MP4.');
  const size = Number(input.byte_size);
  if (!Number.isInteger(size) || size <= 0 || size > (video ? MAX_VIDEO_BYTES : MAX_UPLOAD_BYTES)) {
    fail(400, video ? 'invalid_video' : 'invalid_photo', video ? 'That clip is too large.' : 'That photo is too large.');
  }
  const exp = Math.floor(ctx.now.getTime() / 1000) + UPLOAD_SECONDS;
  const id = newId('up');
  // Counted and written in one statement, so requests sent together cannot all see room for one
  // more. Every ticket expires UPLOAD_SECONDS after it is made, so this counts the last 24 hours.
  const inserted = await ctx.db.prepare(`
    INSERT INTO uploads (id, user_id, object_key, byte_size, width, height, expires_at)
      SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7 WHERE (SELECT COUNT(*) FROM uploads WHERE user_id = ?2 AND expires_at > ?8) < ?9`)
    .bind(id, ctx.me.id, `${id}.${video ? 'mp4' : 'jpg'}`, size, pixels(input.width), pixels(input.height), exp, exp - 24 * 3600, MAX_UPLOADS_PER_DAY).run();
  if (!inserted.meta?.changes) fail(429, 'too_many_uploads', 'That is a lot of photos for one day. Try again tomorrow.');
  const url = `${ctx.origin}/v1/uploads/${id}?e=${exp}&s=${await hmac(ctx.secret, `u|${id}|${exp}`)}`;
  return json({ upload_id: id, url, headers: {}, expires_at: new Date(exp * 1000).toISOString() });
}

async function receiveUpload(ctx, id) {
  const exp = Number(ctx.url.searchParams.get('e'));
  const sig = ctx.url.searchParams.get('s') || '';
  if (!exp || exp * 1000 < ctx.now.getTime() || !sameString(sig, await hmac(ctx.secret, `u|${id}|${exp}`))) fail(403, 'forbidden');
  const upload = await ctx.db.prepare('SELECT * FROM uploads WHERE id = ?').bind(id).first();
  if (!upload || !upload.user_id) fail(404, 'not_found');
  if (upload.uploaded) return empty();
  const bytes = new Uint8Array(await ctx.request.arrayBuffer());
  const video = isMovie(upload.object_key);
  if (!bytes.length || bytes.length > Math.min(video ? MAX_VIDEO_BYTES : MAX_UPLOAD_BYTES, upload.byte_size + 1024)) fail(400, 'invalid_photo', 'Unexpected size.');
  let clean = bytes;
  let seconds = null;
  if (video) {
    // Movies are kept as the phone made them, so they are checked instead: an MP4, short, and
    // with no place in it.
    seconds = mp4Seconds(bytes);
    if (seconds === null) fail(400, 'invalid_video', 'Not an MP4 movie.');
    if (seconds > MAX_CLIP_SECONDS + 0.5) fail(400, 'video_too_long', 'Clips are up to 15 seconds.');
    if (mp4HasLocation(bytes)) fail(400, 'invalid_video', 'That clip still has where it was filmed in it.');
  } else {
    clean = stripJpegMetadata(bytes);
    if (!clean) fail(400, 'invalid_photo', 'Not a JPEG, or over 4096 pixels a side.');
  }
  // Claimed before anything is written, so a second PUT on the same ticket, however long its
  // body took, or one still arriving after the account was deleted, writes nothing.
  const claim = await ctx.db.prepare("UPDATE uploads SET uploaded = 1, seconds = ? WHERE id = ? AND uploaded = 0 AND user_id != ''").bind(seconds, id).run();
  if (!claim.meta?.changes) return empty();
  try {
    await storage(ctx.env).put(upload.object_key, clean, video ? 'video/mp4' : 'image/jpeg');
  } catch (error) {
    await ctx.db.prepare('UPDATE uploads SET uploaded = 0 WHERE id = ?').bind(id).run();
    throw error;
  }
  // An account deleted while the photo was being stored takes the photo with it.
  const kept = await ctx.db.prepare("UPDATE uploads SET uploaded = 1 WHERE id = ? AND user_id != ''").bind(id).run();
  if (!kept.meta?.changes) {
    await storage(ctx.env).deleteMany([upload.object_key]);
    fail(404, 'not_found');
  }
  return empty();
}

async function serveMedia(ctx, encodedKey) {
  const key = decodeURIComponent(encodedKey);
  const exp = Number(ctx.url.searchParams.get('e'));
  const sig = ctx.url.searchParams.get('s') || '';
  if (!exp || exp * 1000 < ctx.now.getTime() || !sameString(sig, await hmac(ctx.secret, `m|${key}|${exp}`))) fail(403, 'forbidden');
  const bytes = await storage(ctx.env).get(key);
  if (!bytes) fail(404, 'not_found');
  const headers = { ...SECURITY_HEADERS, 'content-type': isMovie(key) ? 'video/mp4' : 'image/jpeg', 'cache-control': 'private, max-age=3600', 'accept-ranges': 'bytes' };
  // A player asks for a movie a piece at a time.
  const range = /^bytes=(\d*)-(\d*)$/.exec(ctx.request.headers.get('range') || '');
  if (range && (range[1] || range[2])) {
    let start = range[1] ? Number(range[1]) : Math.max(bytes.length - Number(range[2]), 0);
    let end = range[1] && range[2] ? Math.min(Number(range[2]), bytes.length - 1) : bytes.length - 1;
    if (start >= bytes.length || start > end) {
      return new Response(null, { status: 416, headers: { ...headers, 'content-range': `bytes */${bytes.length}` } });
    }
    return new Response(bytes.subarray(start, end + 1), {
      status: 206, headers: { ...headers, 'content-range': `bytes ${start}-${end}/${bytes.length}` },
    });
  }
  return new Response(bytes, { headers });
}

function isMovie(key) {
  return key.endsWith('.mp4');
}

async function ownUpload(ctx, uploadId) {
  const upload = await ctx.db.prepare('SELECT * FROM uploads WHERE id = ? AND user_id = ?').bind(uploadId, ctx.me.id).first();
  if (!upload || !upload.uploaded) fail(400, 'invalid_photo', 'That photo did not finish uploading.');
  return upload;
}

// MARK: - Dumps

/** Null while the week can still be changed: this week, and the week that just ended until
 * noon on Monday. Afterwards, that noon. */
function lockedAt(dump, author, now) {
  if (dump.week_start >= weekStart(now, author.timezone) || dump.week_start === lateWeek(now, author.timezone)) return null;
  return weekClosesAt(dump.week_start, author.timezone).toISOString();
}

/** Shared after its Sunday had ended, on the Monday morning. */
function postedLate(dump, author) {
  return dump.created_at >= zonedMidnight(addDays(dump.week_start, 7), author.timezone).toISOString();
}

/** Photos with their visible tags, keyed by photo id. Nobody blocked either way shows up tagged. */
async function photosJSON(ctx, photos) {
  if (!photos.length) return new Map();
  const ids = JSON.stringify(photos.map((p) => p.id));
  const [{ results: tags }, { results: shared }, { results: reactions }, blocked] = await Promise.all([
    ctx.db.prepare(`
      SELECT * FROM tags WHERE photo_id IN (SELECT value FROM json_each(?)) AND status IN ('pending', 'approved') ORDER BY created_at`)
      .bind(ids).all(),
    // The same picture, posted by a friend who tagged this photo's author in it: their tag
    // shows here, on the author's own copy, which is the only one shown to them.
    ctx.db.prepare(`
      SELECT * FROM tags WHERE duplicate_of IN (SELECT value FROM json_each(?)) AND status = 'approved' ORDER BY responded_at`)
      .bind(ids).all(),
    ctx.db.prepare('SELECT * FROM photo_reactions WHERE photo_id IN (SELECT value FROM json_each(?)) ORDER BY created_at').bind(ids).all(),
    blockedIds(ctx),
  ]);
  const people = await usersById(ctx, [...tags.map((t) => t.tagged_user_id), ...shared.map((t) => t.tagger_id), ...reactions.map((r) => r.user_id)]);
  const out = new Map();
  for (const photo of photos) {
    const photoTags = [];
    for (const tag of tags.filter((t) => t.photo_id === photo.id)) {
      const tagged = !blocked.has(tag.tagged_user_id) && people.get(tag.tagged_user_id);
      if (tagged) photoTags.push(await tagJSON(ctx, tag, tagged));
    }
    for (const tag of shared.filter((t) => t.duplicate_of === photo.id)) {
      const from = !blocked.has(tag.tagger_id) && people.get(tag.tagger_id);
      if (from && !photoTags.some((t) => t.tagged_user.id === from.id)) {
        photoTags.push({ ...(await tagJSON(ctx, { ...tag, photo_id: photo.id }, from)), shared: true });
      }
    }
    out.set(photo.id, {
      id: photo.id, dump_id: photo.dump_id, order: photo.ord, url: await mediaUrl(ctx, photo.object_key),
      width: pixels(photo.width) || 1, height: pixels(photo.height) || 1, alt_text: photo.alt_text || null,
      caption: photo.caption || null, tags: photoTags, has_fingerprint: Boolean(photo.fingerprint),
      made_with_ai: Boolean(photo.made_with_ai),
      video_url: photo.video_key ? await mediaUrl(ctx, photo.video_key) : null,
      video_seconds: photo.video_key ? Math.round((photo.video_seconds || 0) * 10) / 10 : null,
      live: Boolean(photo.video_key && photo.live),
      reactions: await Promise.all(reactions
        .filter((r) => r.photo_id === photo.id && !blocked.has(r.user_id) && people.has(r.user_id))
        .map(async (r) => ({ emoji: r.emoji, user: await userJSON(ctx, people.get(r.user_id)) }))),
    });
  }
  return out;
}

async function tagJSON(ctx, tag, taggedUser) {
  return {
    id: tag.id, photo_id: tag.photo_id, tagger_id: tag.tagger_id, tagged_user: await userJSON(ctx, taggedUser),
    status: tag.status, responded_at: tag.responded_at || null,
  };
}

async function dumpsJSON(ctx, dumps) {
  if (!dumps.length) return [];
  const ids = JSON.stringify(dumps.map((d) => d.id));
  const db = ctx.db;
  // Likes and comments from anyone blocked either way are left out, as the comment list leaves them out.
  const [{ results: photos }, { results: likes }, { results: counts }, { results: firsts }, blocked] = await Promise.all([
    db.prepare('SELECT * FROM photos WHERE dump_id IN (SELECT value FROM json_each(?)) ORDER BY ord').bind(ids).all(),
    db.prepare('SELECT dump_id, user_id FROM likes WHERE dump_id IN (SELECT value FROM json_each(?)) ORDER BY created_at DESC').bind(ids).all(),
    db.prepare(`
      SELECT dump_id, COUNT(*) AS n FROM comments WHERE dump_id IN (SELECT value FROM json_each(?1))
        AND author_id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?2)
        AND author_id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?2)
      GROUP BY dump_id`).bind(ids, ctx.me.id).all(),
    db.prepare('SELECT author_id, MIN(week_start) AS first FROM dumps WHERE author_id IN (SELECT value FROM json_each(?)) GROUP BY author_id')
      .bind(JSON.stringify(dumps.map((d) => d.author_id))).all(),
    blockedIds(ctx),
  ]);
  const photoMap = await photosJSON(ctx, photos);
  const people = await usersById(ctx, [...dumps.map((d) => d.author_id), ...likes.map((l) => l.user_id)]);
  const out = [];
  for (const dump of dumps) {
    const author = people.get(dump.author_id);
    if (!author) continue;
    const likers = likes.filter((l) => l.dump_id === dump.id && !blocked.has(l.user_id)).map((l) => people.get(l.user_id)).filter(Boolean);
    out.push({
      id: dump.id, author: await userJSON(ctx, author), week_start: dump.week_start, caption: dump.caption || null,
      created_at: dump.created_at, locked_at: lockedAt(dump, author, ctx.now), posted_late: postedLate(dump, author),
      photos: photos.filter((p) => p.dump_id === dump.id).map((p) => photoMap.get(p.id)),
      comments_enabled: Boolean(dump.comments_enabled),
      liked_by: await usersJSON(ctx, likers),
      liked_by_me: likes.some((l) => l.dump_id === dump.id && l.user_id === ctx.me.id),
      comment_count: counts.find((c) => c.dump_id === dump.id)?.n ?? 0,
      is_authors_first: firsts.find((f) => f.author_id === dump.author_id)?.first === dump.week_start,
    });
  }
  return out;
}

async function dumpJSON(ctx, dump) {
  return (await dumpsJSON(ctx, [dump]))[0];
}

/** A week the caller can open: by someone whose weeks they can read, or with a photo of them in
 * it, tagged and not turned down, so a tag can be looked at before it is answered and still opens
 * once it is. Never from anyone blocked either way. */
async function readableDump(ctx, id) {
  const { tags_me: tagsMe, ...dump } = await ctx.db.prepare(`
    SELECT d.*, EXISTS (SELECT 1 FROM tags t JOIN photos p ON p.id = t.photo_id
      WHERE p.dump_id = d.id AND t.tagged_user_id = ?2 AND t.status IN ('pending', 'approved')) AS tags_me
    FROM dumps d WHERE d.id = ?1`).bind(id, ctx.me.id).first() ?? {};
  if (!dump.id) fail(404, 'not_found');
  if ((await readableAuthors(ctx, [dump.author_id])).has(dump.author_id)) return dump;
  if (!tagsMe || (await blockedIds(ctx)).has(dump.author_id)) fail(404, 'not_found');
  return dump;
}

/** Their own weeks, the weeks of people they follow, and weeks with a photo of them they said yes
 * to, whoever posted them; never anyone blocked either way. */
async function feed(ctx) {
  const limit = Math.min(Math.max(Number(ctx.url.searchParams.get('limit')) || 10, 1), 30);
  const before = ctx.url.searchParams.get('before');
  const { results } = await ctx.db.prepare(`
    SELECT d.* FROM dumps d
    WHERE (d.author_id = ?1 OR d.author_id IN (SELECT followee_id FROM follows WHERE follower_id = ?1 AND status = 'accepted')
        OR d.id IN (SELECT p.dump_id FROM tags t JOIN photos p ON p.id = t.photo_id
          WHERE t.tagged_user_id = ?1 AND t.status = 'approved' AND t.duplicate = 0))
      AND d.author_id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?1)
      AND d.author_id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?1)
      AND (?2 IS NULL OR d.created_at < ?2)
      AND EXISTS (SELECT 1 FROM photos p WHERE p.dump_id = d.id)
    ORDER BY d.created_at DESC LIMIT ?3`).bind(ctx.me.id, before || null, limit).all();
  return json(await dumpsJSON(ctx, results));
}

async function myDump(ctx, week) {
  if (!isValidDay(week)) fail(400, 'bad_request', 'Expected YYYY-MM-DD.');
  const dump = await ctx.db.prepare('SELECT * FROM dumps WHERE author_id = ? AND week_start = ?').bind(ctx.me.id, week).first();
  if (!dump) fail(404, 'not_found');
  return json(await dumpJSON(ctx, dump));
}

/** Creates or edits this week's dump. Reads everything first, then writes it all in one
 * transaction: about twenty queries whether the week has one photo or fifteen. */
async function saveDump(ctx, week) {
  const me = ctx.me;
  // Monday morning is for the week that just ended, for anyone who missed its Sunday.
  const late = isValidDay(week) && week === lateWeek(ctx.now, me.timezone);
  if (!late) requireSunday(ctx);
  if (!isValidDay(week) || (!late && week !== weekStart(ctx.now, me.timezone))) fail(423, 'dump_locked', 'That week is closed.');
  const input = await body(ctx.request);
  const caption = clean(input.caption, 10_000);
  if (caption.length > MAX_CAPTION) fail(400, 'caption_too_long', 'Captions are up to 300 characters.');
  const inputs = Array.isArray(input.photos) ? input.photos : [];
  if (inputs.length > MAX_PHOTOS) fail(400, 'too_many_photos', 'Up to 15 photos.');
  if (!inputs.length) fail(400, 'bad_request', 'Add at least one photo.');
  if (inputs.some((p) => Array.isArray(p.tagged_user_ids) && p.tagged_user_ids.length > MAX_TAGS)) fail(400, 'too_many_tags', 'Up to 10 people per photo.');

  const db = ctx.db;
  const nowIso = ctx.now.toISOString();
  const commentsEnabled = input.comments_enabled === false ? 0 : 1;
  const uploadIds = [...new Set(inputs.map((p) => p.upload_id).filter(Boolean).map(String))];
  const videoIds = [...new Set(inputs.map((p) => p.video_upload_id).filter(Boolean).map(String))];
  const found = await db.prepare('SELECT * FROM dumps WHERE author_id = ? AND week_start = ?').bind(me.id, week).first();
  const dumpId = found?.id ?? newId('d');
  const weekDump = '(SELECT id FROM dumps WHERE author_id = ? AND week_start = ?)';
  const [{ results: existing }, { results: uploads }, { results: claimed }, people, { results: moviesInUse }] = await Promise.all([
    db.prepare('SELECT * FROM photos WHERE dump_id = ?').bind(dumpId).all(),
    db.prepare('SELECT * FROM uploads WHERE user_id = ? AND uploaded = 1 AND id IN (SELECT value FROM json_each(?))')
      .bind(me.id, JSON.stringify([...uploadIds, ...videoIds])).all(),
    db.prepare(`SELECT photos.*, dumps.author_id AS claim_author, dumps.week_start AS claim_week FROM photos JOIN dumps ON dumps.id = photos.dump_id
      WHERE photos.upload_id IN (SELECT value FROM json_each(?))`).bind(JSON.stringify(uploadIds)).all(),
    taggable(ctx),
    videoIds.length
      ? db.prepare(`SELECT p.id, p.video_key FROM photos p JOIN uploads u ON u.object_key = p.video_key WHERE u.id IN (SELECT value FROM json_each(?))`)
        .bind(JSON.stringify(videoIds)).all()
      : { results: [] },
  ]);
  const { results: currentTags } = existing.length
    ? await db.prepare('SELECT * FROM tags WHERE photo_id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(existing.map((p) => p.id))).all()
    : { results: [] };
  const allowed = new Map(people.map((u) => [u.id, u]));

  const writes = [];
  const kept = [];
  for (const [index, photo] of inputs.entries()) {
    const width = pixels(photo.width);
    const height = pixels(photo.height);
    const alt = photo.alt_text ? clean(photo.alt_text, 500) : null;
    const caption = photo.caption ? clean(photo.caption, MAX_PHOTO_CAPTION) || null : null;
    let row = (photo.id && existing.find((p) => p.id === photo.id)) || null;
    if (!row && photo.upload_id) {
      const uploadId = String(photo.upload_id);
      row = existing.find((p) => p.upload_id === uploadId) || null;
      if (!row) {
        const upload = uploads.find((u) => u.id === uploadId);
        if (!upload || isMovie(upload.object_key)) fail(400, 'invalid_photo', 'That photo did not finish uploading.');
        const claim = claimed.find((c) => c.upload_id === uploadId);
        if (claim && (claim.claim_author !== me.id || claim.claim_week !== week)) fail(400, 'invalid_photo', 'That photo is already in another week.');
        if (claim) {
          // A save sent at the same time made this week first and put the photo in it: this one
          // was read before that week existed. The photo is already where it belongs.
          row = claim;
        } else {
          // The photo's id comes from its upload's, so saves sent together that each add this
          // upload add one photo, and none of them takes the others' away.
          row = { id: `p_${uploadId.replace(/^up_/, '')}`, object_key: upload.object_key, width: pixels(upload.width) || 1, height: pixels(upload.height) || 1, upload_id: uploadId, isNew: true };
          // A clip, or a Live Photo's movement: the photo is its first frame.
          if (photo.video_upload_id) {
            const movie = uploads.find((u) => u.id === String(photo.video_upload_id));
            if (!movie || !isMovie(movie.object_key)) fail(400, 'invalid_video', 'That clip did not finish uploading.');
            if (moviesInUse.some((p) => p.video_key === movie.object_key && p.id !== row.id)) fail(400, 'invalid_video', 'That clip is already in a week.');
            row.live = photo.live === true ? 1 : 0;
            if (row.live && (movie.seconds ?? 0) > MAX_LIVE_SECONDS + 0.5) fail(400, 'video_too_long', 'A Live Photo moves for a few seconds at most.');
            row.video_key = movie.object_key;
            row.video_seconds = movie.seconds ?? 0;
          }
          // Made with AI: what the poster's phone read in the file before it was stripped.
          writes.push(db.prepare(`INSERT OR IGNORE INTO photos (id, dump_id, ord, object_key, width, height, alt_text, upload_id, caption, fingerprint, made_with_ai, video_key, video_seconds, live) VALUES (?, ${weekDump}, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
            .bind(row.id, me.id, week, index, row.object_key, width || row.width, height || row.height, alt, uploadId, caption,
              fingerprintOf(photo.fingerprint), photo.made_with_ai === true ? 1 : 0, row.video_key ?? null, row.video_seconds ?? null, row.live ?? 0));
        }
        existing.push(row);
      }
    }
    if (!row || kept.includes(row.id)) continue;
    kept.push(row.id);
    if (!row.isNew) {
      // A build without captions sends none: it keeps what the photo has rather than clearing it.
      writes.push(db.prepare(`UPDATE photos SET ord = ?, alt_text = ?, width = ?, height = ?${'caption' in photo ? ', caption = ?' : ''} WHERE id = ?`)
        .bind(...[index, alt, width || row.width, height || row.height, ...('caption' in photo ? [caption] : []), row.id]));
    }
    let current = currentTags.filter((t) => t.photo_id === row.id);
    // An edited photo comes back as a new upload in place of the one already posted. Its tags,
    // and each person's answer, move onto it, so nobody is asked again about the same moment.
    const replaced = row.isNew && photo.replaces ? existing.find((p) => p.id === String(photo.replaces) && !p.isNew) : null;
    if (replaced) {
      const wanted = new Set((Array.isArray(photo.tagged_user_ids) ? photo.tagged_user_ids : []).map(String));
      current = currentTags.filter((t) => t.photo_id === replaced.id && wanted.has(t.tagged_user_id) && allowed.has(t.tagged_user_id))
        .map((t) => ({ ...t, id: newId('t'), photo_id: row.id }));
      for (const tag of current) {
        writes.push(db.prepare('INSERT OR IGNORE INTO tags (id, photo_id, tagger_id, tagged_user_id, status, responded_at, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
          .bind(tag.id, tag.photo_id, tag.tagger_id, tag.tagged_user_id, tag.status, tag.responded_at, tag.created_at));
      }
      // Reactions to the moment stay with it too.
      writes.push(db.prepare('UPDATE OR IGNORE photo_reactions SET photo_id = ? WHERE photo_id = ?').bind(row.id, replaced.id));
    }
    writes.push(...tagWrites(ctx, row.id, current, photo.tagged_user_ids, allowed));
  }
  if (!kept.length) fail(400, 'bad_request', 'None of those photos finished uploading.');
  const clips = kept.map((id) => existing.find((p) => p.id === id)).filter((p) => p?.video_key && !p.live).length;
  if (clips > MAX_CLIPS) fail(400, 'too_many_videos', 'Up to three clips a week.');

  // Whatever in the week this save does not keep goes before any photo is added, chosen by what
  // is kept rather than by what was read: saves sent together cannot each add fifteen, as the
  // last to land leaves only its own. Files of photos it never read go with the daily cleanup.
  // Every write finds the week by author and day, so first saves sent together share one week.
  const keptIds = JSON.stringify(kept);
  const removed = existing.filter((p) => !kept.includes(p.id) && !p.isNew);
  await db.batch([
    db.prepare('INSERT OR IGNORE INTO dumps (id, author_id, week_start, caption, comments_enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .bind(dumpId, me.id, week, caption, commentsEnabled, nowIso, nowIso),
    db.prepare(`DELETE FROM tags WHERE photo_id IN (SELECT id FROM photos WHERE dump_id = ${weekDump} AND id NOT IN (SELECT value FROM json_each(?)))`).bind(me.id, week, keptIds),
    db.prepare(`DELETE FROM photos WHERE dump_id = ${weekDump} AND id NOT IN (SELECT value FROM json_each(?))`).bind(me.id, week, keptIds),
    ...writes,
    db.prepare('UPDATE dumps SET caption = ?, comments_enabled = ?, updated_at = ? WHERE author_id = ? AND week_start = ?').bind(caption, commentsEnabled, nowIso, me.id, week),
    // After the writes, which move an edited photo's reactions onto its new copy.
    db.prepare('DELETE FROM photo_reactions WHERE photo_id NOT IN (SELECT id FROM photos) AND photo_id IN (SELECT value FROM json_each(?))')
      .bind(JSON.stringify(existing.filter((p) => !p.isNew).map((p) => p.id))),
  ]);
  await storage(ctx.env).deleteMany(photoKeys(removed));
  await markDuplicates(ctx, week);
  await notifyNewTags(ctx, dumpId);
  if (!found && !late) await notifyFirstShare(ctx, week);
  return json(await dumpJSON(ctx, await db.prepare('SELECT * FROM dumps WHERE author_id = ? AND week_start = ?').bind(me.id, week).first()));
}

/** A first week shared this Sunday tells each follower, when nobody else they follow has shared
 * yet: one banner a Sunday for the first friend, not one for every friend. The 6 pm roundup
 * (sundayRoundup) tells them about the rest. */
async function notifyFirstShare(ctx, week) {
  if (!pushConfigured(ctx.env)) return;
  const { results } = await ctx.db.prepare(`
    SELECT u.* FROM users u JOIN follows f ON f.follower_id = u.id
    WHERE f.followee_id = ?1 AND f.status = 'accepted'
      AND u.id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?1)
      AND u.id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?1)
      AND NOT EXISTS (SELECT 1 FROM dumps d JOIN follows g ON g.followee_id = d.author_id
        WHERE g.follower_id = u.id AND g.status = 'accepted' AND d.week_start = ?2 AND d.author_id != ?1
          AND EXISTS (SELECT 1 FROM photos p WHERE p.dump_id = d.id))`).bind(ctx.me.id, week).all();
  await notify(ctx, results, 'friend_posted',
    { title: `${whoName(ctx.me)}'s week is here`, body: 'The first of your friends to share this Sundae.' },
    { user_id: ctx.me.id });
}

const firstName = (user) => whoName(user).split(' ')[0];

/** "Maya and Theo shared their weeks", "Maya, Theo and Sam ...", "Maya, Theo and 3 others ...". */
export function roundupTitle(people) {
  const names = people.map(firstName);
  if (names.length === 2) return `${names[0]} and ${names[1]} shared their weeks`;
  if (names.length === 3) return `${names[0]}, ${names[1]} and ${names[2]} shared their weeks`;
  return `${names[0]}, ${names[1]} and ${names.length - 2} others shared their weeks`;
}

/** At 6 pm on Sunday, wherever each person is: the friends who have shared this week, when there
 * are at least two of them. Run every hour by the cron; it is 6 pm somewhere only once an hour,
 * so each person hears once. Everyone due at one hour is on the same Sunday, so one query finds
 * who shared for all of them, and one more finds their phones. */
export async function sundayRoundup(env, now = new Date()) {
  if (!pushConfigured(env)) return;
  await ensureSchema(env.DB);
  const db = env.DB;
  const { results: people } = await db.prepare('SELECT * FROM users WHERE id IN (SELECT user_id FROM devices)').all();
  const due = people.filter((user) => {
    const p = zonedParts(now, user.timezone);
    return p.weekday === 0 && p.hour === 18 && settingsOf(user).notify_friends_posted;
  });
  if (!due.length) return;
  const week = weekStart(now, due[0].timezone);
  const ids = JSON.stringify(due.map((u) => u.id));
  const { results: shared } = await db.prepare(`
    SELECT f.follower_id AS for_id, u.name, u.username FROM follows f
      JOIN users u ON u.id = f.followee_id
      JOIN dumps d ON d.author_id = u.id AND d.week_start = ?2
    WHERE f.follower_id IN (SELECT value FROM json_each(?1)) AND f.status = 'accepted'
      AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.blocker_id = f.follower_id AND b.blocked_id = u.id)
        OR (b.blocker_id = u.id AND b.blocked_id = f.follower_id))
      AND EXISTS (SELECT 1 FROM photos p WHERE p.dump_id = d.id)
    ORDER BY d.created_at, u.username`).bind(ids, week).all();
  const { results: devices } = await db.prepare('SELECT user_id, token, environment FROM devices WHERE user_id IN (SELECT value FROM json_each(?))').bind(ids).all();
  const gone = [];
  for (const user of due) {
    const friends = shared.filter((r) => r.for_id === user.id);
    const phones = devices.filter((d) => d.user_id === user.id);
    if (friends.length < 2 || !phones.length) continue;
    gone.push(...await sendPush(env, phones, {
      alert: { title: roundupTitle(friends), body: "Come see how everyone's week went." },
      data: { kind: 'friends_roundup', week_start: week }, thread: 'friends_roundup',
    }, now.getTime()));
  }
  if (gone.length) await db.prepare('DELETE FROM devices WHERE token IN (SELECT value FROM json_each(?))').bind(JSON.stringify(gone)).run();
}

/** Fingerprints for photos the caller posted before the app sent them: only their own, only
 * ones without one. Then the weeks they are in are looked at again for the same picture. */
async function setFingerprints(ctx) {
  const input = await body(ctx.request);
  const given = (Array.isArray(input.photos) ? input.photos : []).slice(0, MAX_PHOTOS * 4)
    .map((p) => ({ id: clean(p?.id, 80), fingerprint: fingerprintOf(p?.fingerprint) }))
    .filter((p) => p.id && p.fingerprint);
  if (!given.length) return empty();
  const { results: mine } = await ctx.db.prepare(`
    SELECT p.id, d.week_start FROM photos p JOIN dumps d ON d.id = p.dump_id
    WHERE d.author_id = ? AND p.fingerprint IS NULL AND p.id IN (SELECT value FROM json_each(?))`)
    .bind(ctx.me.id, JSON.stringify(given.map((p) => p.id))).all();
  if (!mine.length) return empty();
  await ctx.db.batch(mine.map((row) => ctx.db.prepare('UPDATE photos SET fingerprint = ? WHERE id = ? AND fingerprint IS NULL')
    .bind(given.find((p) => p.id === row.id).fingerprint, row.id)));
  for (const week of new Set(mine.map((r) => r.week_start))) await markDuplicates(ctx, week);
  return empty();
}

/** A photo's fingerprint as the app sends it: 64 bits of a tiny grey version, in hex. A flat
 * picture (all one way) says nothing, so it counts as none. */
function fingerprintOf(value) {
  const hex = typeof value === 'string' ? value.toLowerCase() : '';
  if (!/^[0-9a-f]{16}$/.test(hex) || /^(0{16}|f{16})$/.test(hex)) return null;
  return hex;
}

/** How many of the 64 bits differ. */
function bitsApart(a, b) {
  let x = BigInt(`0x${a}`) ^ BigInt(`0x${b}`);
  let n = 0;
  while (x) { n += Number(x & 1n); x >>= 1n; }
  return n;
}

const SAME_PHOTO_BITS = 6;

/** Someone tagged in a photo they posted themselves that week (the same picture, shared between
 * friends) keeps the tag, but the photo is not added to their week or their feed a second time.
 * Worked out again for the week whenever the caller saves it: the tags on their photos, and the
 * tags of them on anyone's. A few queries. */
async function markDuplicates(ctx, week) {
  const db = ctx.db;
  const { results: tags } = await db.prepare(`
    SELECT t.id, t.tagged_user_id, t.duplicate, t.duplicate_of, p.fingerprint FROM tags t
      JOIN photos p ON p.id = t.photo_id JOIN dumps d ON d.id = p.dump_id
    WHERE d.week_start = ?2 AND (d.author_id = ?1 OR t.tagged_user_id = ?1)`).bind(ctx.me.id, week).all();
  if (!tags.length) return;
  const people = [...new Set(tags.map((t) => t.tagged_user_id))];
  const { results: own } = await db.prepare(`
    SELECT d.author_id, p.id, p.fingerprint FROM photos p JOIN dumps d ON d.id = p.dump_id
    WHERE d.week_start = ?1 AND p.fingerprint IS NOT NULL AND d.author_id IN (SELECT value FROM json_each(?2))`)
    .bind(week, JSON.stringify(people)).all();
  const changes = [];
  for (const tag of tags) {
    // Their own photo closest to this one, if it is the same picture.
    let match = null;
    let best = SAME_PHOTO_BITS + 1;
    for (const o of own) {
      if (!tag.fingerprint || o.author_id !== tag.tagged_user_id) continue;
      const apart = bitsApart(o.fingerprint, tag.fingerprint);
      if (apart < best) { best = apart; match = o.id; }
    }
    if (Number(tag.duplicate) !== (match ? 1 : 0) || (tag.duplicate_of || null) !== match) {
      changes.push(db.prepare('UPDATE tags SET duplicate = ?, duplicate_of = ? WHERE id = ?').bind(match ? 1 : 0, match, tag.id));
    }
  }
  if (changes.length) await db.batch(changes);
}

/** The writes that bring one photo's tags in line with who is tagged now. Someone still tagged
 * keeps their answer, including a no; new tags wait unless that person auto-approves the tagger.
 * Only people the author can tag count. */
function tagWrites(ctx, photoId, current, requested, allowed) {
  const wanted = [...new Set((Array.isArray(requested) ? requested : []).map(String))].filter((id) => allowed.has(id));
  const writes = [];
  for (const tag of current) {
    if (!wanted.includes(tag.tagged_user_id) && (tag.status === 'pending' || tag.status === 'approved')) {
      writes.push(ctx.db.prepare('DELETE FROM tags WHERE id = ?').bind(tag.id));
    }
  }
  for (const userId of wanted) {
    if (current.some((t) => t.tagged_user_id === userId)) continue;
    const auto = settingsOf(allowed.get(userId)).auto_approve_user_ids.includes(ctx.me.id);
    writes.push(ctx.db.prepare('INSERT OR IGNORE INTO tags (id, photo_id, tagger_id, tagged_user_id, status, responded_at, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .bind(newId('t'), photoId, ctx.me.id, userId, auto ? 'approved' : 'pending', auto ? ctx.now.toISOString() : null, ctx.now.toISOString()));
    ctx.newTags.push({ user: allowed.get(userId), auto });
  }
  return writes;
}

/** Everyone newly tagged by this save, once each, however many photos they are in: told the
 * tag is in their week, or waiting for their yes. */
async function notifyNewTags(ctx, dumpId) {
  if (!ctx.newTags.length) return;
  const name = whoName(ctx.me);
  const seen = new Set();
  const waiting = [];
  const added = [];
  for (const { user, auto } of ctx.newTags) {
    if (!user || seen.has(user.id)) continue;
    seen.add(user.id);
    (auto ? added : waiting).push(user);
  }
  ctx.newTags = [];
  await notify(ctx, added, 'tag', { title: `${name} tagged you in a photo`, body: 'It is in your week now.' }, { dump_id: dumpId });
  await notify(ctx, waiting, 'tag', { title: `${name} tagged you in a photo`, body: 'Have a look, and say yes if you would like it in your week.' }, { dump_id: dumpId });
}

async function deleteDump(ctx, id) {
  const dump = await ctx.db.prepare('SELECT * FROM dumps WHERE id = ?').bind(id).first();
  if (!dump || dump.author_id !== ctx.me.id) fail(404, 'not_found');
  const db = ctx.db;
  const { results: photos } = await db.prepare('SELECT object_key, video_key FROM photos WHERE dump_id = ?').bind(id).all();
  await db.batch([
    db.prepare('DELETE FROM tags WHERE photo_id IN (SELECT id FROM photos WHERE dump_id = ?)').bind(id),
    db.prepare('DELETE FROM photo_reactions WHERE photo_id IN (SELECT id FROM photos WHERE dump_id = ?)').bind(id),
    db.prepare('DELETE FROM photos WHERE dump_id = ?').bind(id),
    db.prepare('DELETE FROM comment_likes WHERE comment_id IN (SELECT id FROM comments WHERE dump_id = ?)').bind(id),
    db.prepare('DELETE FROM comments WHERE dump_id = ?').bind(id),
    db.prepare('DELETE FROM likes WHERE dump_id = ?').bind(id),
    db.prepare('DELETE FROM dumps WHERE id = ?').bind(id),
  ]);
  await storage(ctx.env).deleteMany(photoKeys(photos));
  return empty();
}

/** A photo's files: the picture, and its movie when it has one. */
function photoKeys(photos) {
  return photos.flatMap((p) => (p.video_key ? [p.object_key, p.video_key] : [p.object_key]));
}

async function likeDump(ctx, id) {
  const dump = await readableDump(ctx, id);
  const input = await body(ctx.request);
  if (input.liked) {
    const added = await ctx.db.prepare('INSERT OR IGNORE INTO likes (dump_id, user_id, created_at) VALUES (?, ?, ?)').bind(dump.id, ctx.me.id, ctx.now.toISOString()).run();
    // A like already there (a tap that landed twice) says nothing more.
    if (added.meta?.changes) await notifyIds(ctx, dump.author_id, 'like', { title: `${whoName(ctx.me)} liked your week` }, { dump_id: dump.id });
  } else {
    await ctx.db.prepare('DELETE FROM likes WHERE dump_id = ? AND user_id = ?').bind(dump.id, ctx.me.id).run();
  }
  return json(await dumpJSON(ctx, dump));
}

// MARK: - Comments

async function commentsJSON(ctx, rows) {
  if (!rows.length) return [];
  const ids = JSON.stringify(rows.map((r) => r.id));
  const [{ results: counts }, { results: mine }] = await Promise.all([
    ctx.db.prepare('SELECT comment_id, COUNT(*) AS n FROM comment_likes WHERE comment_id IN (SELECT value FROM json_each(?)) GROUP BY comment_id').bind(ids).all(),
    ctx.db.prepare('SELECT comment_id FROM comment_likes WHERE user_id = ? AND comment_id IN (SELECT value FROM json_each(?))').bind(ctx.me.id, ids).all(),
  ]);
  const people = await usersById(ctx, rows.map((r) => r.author_id));
  const out = [];
  for (const row of rows) {
    const author = people.get(row.author_id);
    if (!author) continue;
    out.push({
      id: row.id, dump_id: row.dump_id, parent_id: row.parent_id || null, author: await userJSON(ctx, author), body: row.body,
      created_at: row.created_at, edited_at: row.edited_at || null,
      like_count: counts.find((c) => c.comment_id === row.id)?.n ?? 0,
      liked_by_me: mine.some((m) => m.comment_id === row.id),
    });
  }
  return out;
}

async function listComments(ctx, dumpId) {
  const dump = await readableDump(ctx, dumpId);
  const { results } = await ctx.db.prepare(`
    SELECT * FROM comments WHERE dump_id = ?1
      AND author_id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?2)
      AND author_id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?2)
    ORDER BY created_at`).bind(dump.id, ctx.me.id).all();
  return json(await commentsJSON(ctx, results));
}

async function addComment(ctx, dumpId) {
  const dump = await readableDump(ctx, dumpId);
  if (!dump.comments_enabled) fail(403, 'forbidden', 'Comments are off for this week.');
  const input = await body(ctx.request);
  const text = clean(input.body, MAX_COMMENT + 1);
  if (!text) fail(400, 'bad_request', 'Say something first.');
  if (text.length > MAX_COMMENT) fail(400, 'bad_request', 'That comment is too long.');
  // A reply goes under the comment it answers; a reply to a reply goes under the same one, so
  // there is only ever one level.
  let parentId = null;
  let answered = null;
  if (input.parent_id) {
    const parent = await ctx.db.prepare('SELECT id, parent_id, author_id FROM comments WHERE id = ? AND dump_id = ?').bind(clean(input.parent_id, 80), dump.id).first();
    if (!parent) fail(400, 'bad_request', 'That comment is gone.');
    parentId = parent.parent_id || parent.id;
    answered = parent.author_id;
  }
  const id = newId('c');
  // Counted and written in one statement, so comments sent together cannot pass the limit.
  const inserted = await ctx.db.prepare(`
    INSERT INTO comments (id, dump_id, author_id, body, created_at, parent_id)
      SELECT ?1, ?2, ?3, ?4, ?5, ?7 WHERE (SELECT COUNT(*) FROM comments WHERE dump_id = ?2 AND author_id = ?3) < ?6`)
    .bind(id, dump.id, ctx.me.id, text, ctx.now.toISOString(), MAX_COMMENTS, parentId).run();
  if (!inserted.meta?.changes) fail(429, 'too_many_comments', 'That is a lot of comments for one week. Up to 30 each.');
  const row = await ctx.db.prepare('SELECT * FROM comments WHERE id = ?').bind(id).first();
  // The week's poster hears of every comment, the person answered of the reply, and anyone
  // named with an @ of the mention; each person once, by the closest of those.
  const name = whoName(ctx.me);
  const where = { dump_id: dump.id, comment_id: id };
  await notifyIds(ctx, dump.author_id, 'comment', { title: `${name} commented on your week`, body: snippet(text) }, where);
  if (answered && answered !== dump.author_id) await notifyIds(ctx, answered, 'reply', { title: `${name} replied to your comment`, body: snippet(text) }, where);
  const named = (await mentioned(ctx, text, dump)).filter((u) => u.id !== dump.author_id && u.id !== answered);
  await notify(ctx, named, 'mention', { title: `${name} mentioned you`, body: snippet(text) }, where);
  return json((await commentsJSON(ctx, [row]))[0]);
}

async function commentFor(ctx, id) {
  const row = await ctx.db.prepare('SELECT * FROM comments WHERE id = ?').bind(id).first();
  if (!row) fail(404, 'not_found');
  const dump = await readableDump(ctx, row.dump_id);
  return { row, dump };
}

async function editComment(ctx, id) {
  const { row } = await commentFor(ctx, id);
  if (row.author_id !== ctx.me.id) fail(403, 'forbidden', 'Only the author can edit a comment.');
  const text = clean((await body(ctx.request)).body, MAX_COMMENT + 1);
  if (!text || text.length > MAX_COMMENT) fail(400, 'bad_request', 'Comments are 1 to 1000 characters.');
  await ctx.db.prepare('UPDATE comments SET body = ?, edited_at = ? WHERE id = ?').bind(text, ctx.now.toISOString(), id).run();
  const fresh = await ctx.db.prepare('SELECT * FROM comments WHERE id = ?').bind(id).first();
  return json((await commentsJSON(ctx, [fresh]))[0]);
}

async function deleteComment(ctx, id) {
  const row = await ctx.db.prepare('SELECT * FROM comments WHERE id = ?').bind(id).first();
  if (!row) fail(404, 'not_found');
  // Anyone can take back their own comment, even on a week they can no longer open.
  if (row.author_id !== ctx.me.id && (await readableDump(ctx, row.dump_id)).author_id !== ctx.me.id) fail(403, 'forbidden');
  // Its replies go with it, as they answer something no longer there.
  await ctx.db.batch([
    ctx.db.prepare('DELETE FROM comment_likes WHERE comment_id = ?1 OR comment_id IN (SELECT id FROM comments WHERE parent_id = ?1)').bind(id),
    ctx.db.prepare('DELETE FROM comments WHERE id = ?1 OR parent_id = ?1').bind(id),
  ]);
  return empty();
}

/** The reactions a photo can have: a small set, so each reads at a glance. */
export const REACTIONS = ['❤️', '😂', '😮', '🥹', '🔥', '👏'];

/** The photo, if the caller may see its week, with that week. */
async function readablePhoto(ctx, id) {
  const photo = await ctx.db.prepare('SELECT * FROM photos WHERE id = ?').bind(id).first();
  if (!photo) fail(404, 'not_found');
  const dump = await readableDump(ctx, photo.dump_id);
  return { photo, dump };
}

/** One reaction a person a photo: a new one replaces the old. Only the first tells the poster. */
async function reactToPhoto(ctx, id) {
  const { photo, dump } = await readablePhoto(ctx, id);
  const input = await body(ctx.request);
  const emoji = REACTIONS.includes(input.emoji) ? input.emoji : null;
  if (!emoji) fail(400, 'bad_request', 'That reaction is not one of the six.');
  const before = await ctx.db.prepare('SELECT emoji FROM photo_reactions WHERE photo_id = ? AND user_id = ?').bind(photo.id, ctx.me.id).first();
  await ctx.db.prepare(`INSERT INTO photo_reactions (photo_id, user_id, emoji, created_at) VALUES (?, ?, ?, ?)
    ON CONFLICT (photo_id, user_id) DO UPDATE SET emoji = excluded.emoji`).bind(photo.id, ctx.me.id, emoji, ctx.now.toISOString()).run();
  // Changing your mind from one reaction to another says nothing more.
  if (!before) {
    await notifyIds(ctx, dump.author_id, 'reaction', { title: `${whoName(ctx.me)} reacted ${emoji} to your photo` },
      { dump_id: dump.id, photo_id: photo.id });
  }
  return json((await photosJSON(ctx, [photo])).get(photo.id));
}

async function unreactToPhoto(ctx, id) {
  const { photo } = await readablePhoto(ctx, id);
  await ctx.db.prepare('DELETE FROM photo_reactions WHERE photo_id = ? AND user_id = ?').bind(photo.id, ctx.me.id).run();
  return json((await photosJSON(ctx, [photo])).get(photo.id));
}

async function likeComment(ctx, id, liked) {
  const { row } = await commentFor(ctx, id);
  if (liked) {
    const added = await ctx.db.prepare('INSERT OR IGNORE INTO comment_likes (comment_id, user_id, created_at) VALUES (?, ?, ?)').bind(id, ctx.me.id, ctx.now.toISOString()).run();
    if (added.meta?.changes) await notifyIds(ctx, row.author_id, 'comment_like', { title: `${whoName(ctx.me)} liked your comment`, body: snippet(row.body) }, { dump_id: row.dump_id, comment_id: id });
  } else {
    await ctx.db.prepare('DELETE FROM comment_likes WHERE comment_id = ? AND user_id = ?').bind(id, ctx.me.id).run();
  }
  return json((await commentsJSON(ctx, [row]))[0]);
}

// MARK: - Tags

async function tagRequests(ctx) {
  const { results } = await ctx.db.prepare(`
    SELECT t.*, d.week_start AS week_start, p.dump_id AS dump_id FROM tags t
      JOIN photos p ON p.id = t.photo_id JOIN dumps d ON d.id = p.dump_id
    WHERE t.tagged_user_id = ? AND t.status = 'pending' ORDER BY t.created_at DESC`).bind(ctx.me.id).all();
  if (!results.length) return json([]);
  const { results: photos } = await ctx.db.prepare('SELECT * FROM photos WHERE id IN (SELECT value FROM json_each(?))')
    .bind(JSON.stringify(results.map((r) => r.photo_id))).all();
  const photoMap = await photosJSON(ctx, photos);
  const people = await usersById(ctx, results.map((r) => r.tagger_id));
  const blocked = await blockedIds(ctx);
  const out = [];
  for (const tag of results) {
    const tagger = people.get(tag.tagger_id);
    const photo = photoMap.get(tag.photo_id);
    if (!tagger || !photo || blocked.has(tagger.id)) continue;
    out.push({ tag: await tagJSON(ctx, tag, ctx.me), photo, tagger: await userJSON(ctx, tagger), week_start: tag.week_start });
  }
  return json(out);
}

async function ownTag(ctx, id) {
  const tag = await ctx.db.prepare('SELECT * FROM tags WHERE id = ?').bind(id).first();
  if (!tag || tag.tagged_user_id !== ctx.me.id) fail(404, 'not_found');
  return tag;
}

async function respondToTag(ctx, id) {
  const tag = await ownTag(ctx, id);
  const input = await body(ctx.request);
  await ctx.db.prepare('UPDATE tags SET status = ?, responded_at = ? WHERE id = ?')
    .bind(input.approve ? 'approved' : 'declined', ctx.now.toISOString(), tag.id).run();
  if (input.approve && tag.status === 'pending') await notifyIds(ctx, tag.tagger_id, 'tag_approved', { title: `${whoName(ctx.me)} said yes to your tag` });
  return empty();
}

async function removeTag(ctx, id) {
  const tag = await ownTag(ctx, id);
  await ctx.db.prepare(`UPDATE tags SET status = 'removed', responded_at = ? WHERE id = ?`).bind(ctx.now.toISOString(), tag.id).run();
  return empty();
}

// MARK: - Activity

// One page of the log; the app asks for the next with ?before= as it scrolls.
const MAX_ACTIVITY = 60;

/** Everything that happened around the caller, newest first, all the way back, a page at a time:
 * likes and comments on their weeks, replies to their comments, mentions, likes on their comments,
 * tags of them (once answered: a tag waiting for a yes is in tag-requests), new followers,
 * requests to follow them that they said yes to, requests of theirs that were accepted, and tags
 * of theirs that were said yes to. Never from anyone blocked either way, and only on weeks the
 * caller can still open. `before` (an ISO time) gives the page ending there, that moment
 * included, so nothing tied with the last item of a page is skipped; the app drops what it
 * already has. Seven queries however much there is. */
async function activity(ctx) {
  const me = ctx.me.id;
  const raw = ctx.url.searchParams.get('before');
  const parsed = raw ? new Date(raw) : null;
  const before = parsed && !Number.isNaN(parsed.getTime()) ? parsed.toISOString() : '9999-12-31T00:00:00.000Z';
  const { results: found } = await ctx.db.prepare(`
    SELECT * FROM (
      SELECT 'like' AS kind, l.user_id AS actor_id, l.dump_id AS dump_id, NULL AS comment_id, NULL AS photo_id, NULL AS status, l.created_at AS at
        FROM likes l JOIN dumps d ON d.id = l.dump_id WHERE d.author_id = ?1 AND l.user_id != ?1
      UNION ALL
      SELECT 'comment', c.author_id, c.dump_id, c.id, NULL, NULL, c.created_at
        FROM comments c JOIN dumps d ON d.id = c.dump_id WHERE d.author_id = ?1 AND c.author_id != ?1
      UNION ALL
      SELECT 'reply', c.author_id, c.dump_id, c.id, NULL, NULL, c.created_at
        FROM comments c JOIN comments parent ON parent.id = c.parent_id JOIN dumps d ON d.id = c.dump_id
        WHERE parent.author_id = ?1 AND c.author_id != ?1 AND d.author_id != ?1
      UNION ALL
      SELECT 'mention', c.author_id, c.dump_id, c.id, NULL, NULL, c.created_at
        FROM comments c JOIN dumps d ON d.id = c.dump_id
        WHERE instr(lower(c.body), '@' || ?3) > 0 AND c.author_id != ?1 AND d.author_id != ?1
          AND (c.parent_id IS NULL OR c.parent_id NOT IN (SELECT id FROM comments WHERE author_id = ?1))
      UNION ALL
      SELECT 'comment_like', cl.user_id, c.dump_id, c.id, NULL, NULL, cl.created_at
        FROM comment_likes cl JOIN comments c ON c.id = cl.comment_id
        WHERE c.author_id = ?1 AND cl.user_id != ?1
      UNION ALL
      SELECT 'reaction', r.user_id, p.dump_id, NULL, r.photo_id, r.emoji, r.created_at
        FROM photo_reactions r JOIN photos p ON p.id = r.photo_id JOIN dumps d ON d.id = p.dump_id
        WHERE d.author_id = ?1 AND r.user_id != ?1
      UNION ALL
      SELECT 'tag', t.tagger_id, p.dump_id, NULL, t.photo_id, t.status, t.created_at
        FROM tags t JOIN photos p ON p.id = t.photo_id WHERE t.tagged_user_id = ?1 AND t.tagger_id != ?1 AND t.status != 'pending'
      UNION ALL
      SELECT 'follow', f.follower_id, NULL, NULL, NULL, NULL, f.created_at FROM follows f
        WHERE f.followee_id = ?1 AND f.status = 'accepted' AND f.accepted_at IS NULL
      UNION ALL
      SELECT 'follow_request', f.follower_id, NULL, NULL, NULL, NULL, f.created_at FROM follows f
        WHERE f.followee_id = ?1 AND f.status = 'accepted' AND f.accepted_at IS NOT NULL
      UNION ALL
      SELECT 'follow_accepted', f.followee_id, NULL, NULL, NULL, NULL, f.accepted_at FROM follows f
        WHERE f.follower_id = ?1 AND f.status = 'accepted' AND f.accepted_at IS NOT NULL
      UNION ALL
      SELECT 'tag_approved', t.tagged_user_id, p.dump_id, NULL, t.photo_id, NULL, t.responded_at
        FROM tags t JOIN photos p ON p.id = t.photo_id WHERE t.tagger_id = ?1 AND t.status = 'approved' AND t.responded_at IS NOT NULL
    ) WHERE at <= ?2
        AND actor_id NOT IN (SELECT blocked_id FROM blocks WHERE blocker_id = ?1)
        AND actor_id NOT IN (SELECT blocker_id FROM blocks WHERE blocked_id = ?1)
    ORDER BY at DESC, kind, actor_id LIMIT ?4`).bind(me, before, ctx.me.username.toLowerCase(), MAX_ACTIVITY).all();
  // One line for a week someone tagged you in, or said yes to tags on, however many photos.
  const once = new Set();
  const rows = found.filter((r) => {
    if (r.kind !== 'tag' && r.kind !== 'tag_approved') return true;
    const key = `${r.kind}:${r.actor_id}:${r.dump_id}`;
    if (once.has(key)) return false;
    once.add(key);
    return true;
  });
  if (!rows.length) return json([]);
  // "@jo" is in "@jon": a mention is the whole username, then something that cannot be part of one.
  const mention = new RegExp(`@${ctx.me.username.replace(/[.]/g, '\\.')}(?![a-z0-9._])`, 'i');
  const dumpIds = [...new Set(rows.map((r) => r.dump_id).filter(Boolean))];
  const commentIds = [...new Set(rows.map((r) => r.comment_id).filter(Boolean))];
  const [{ results: dumps }, { results: photos }, { results: comments }, { results: mine }] = await Promise.all([
    ctx.db.prepare('SELECT id, author_id, week_start FROM dumps WHERE id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(dumpIds)).all(),
    ctx.db.prepare('SELECT id, dump_id, ord, object_key FROM photos WHERE dump_id IN (SELECT value FROM json_each(?)) ORDER BY ord')
      .bind(JSON.stringify(dumpIds)).all(),
    ctx.db.prepare('SELECT id, body FROM comments WHERE id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(commentIds)).all(),
    ctx.db.prepare('SELECT followee_id, status FROM follows WHERE follower_id = ? AND followee_id IN (SELECT value FROM json_each(?))')
      .bind(me, JSON.stringify([...new Set(rows.map((r) => r.actor_id))])).all(),
  ]);
  const dumpMap = new Map(dumps.map((d) => [d.id, d]));
  const readable = await readableAuthors(ctx, dumps.map((d) => d.author_id));
  const people = await usersById(ctx, rows.map((r) => r.actor_id));
  const out = [];
  for (const row of rows) {
    const actor = people.get(row.actor_id);
    if (!actor) continue;
    const dump = row.dump_id ? dumpMap.get(row.dump_id) : null;
    // A tag said yes to opens its week even from someone whose other weeks the caller can't read.
    const opens = dump && (readable.has(dump.author_id) || (row.kind === 'tag' && row.status === 'approved'));
    if (row.dump_id && !opens) continue;
    const body = row.comment_id ? comments.find((c) => c.id === row.comment_id)?.body : null;
    if (row.comment_id && body == null) continue;
    if (row.kind === 'mention' && !mention.test(body)) continue;
    const dumpPhotos = dump ? photos.filter((p) => p.dump_id === dump.id) : [];
    const photo = dumpPhotos.find((p) => p.id === row.photo_id) || dumpPhotos[0];
    const status = mine.find((f) => f.followee_id === row.actor_id)?.status;
    out.push({
      id: [row.kind, row.actor_id, row.dump_id, row.comment_id, row.kind === 'reaction' ? row.photo_id : null].filter(Boolean).join(':'),
      kind: row.kind, actor: await userJSON(ctx, actor), at: row.at,
      ...(row.kind === 'reaction' ? { emoji: row.status } : {}),
      dump_id: dump?.id ?? null, week_start: dump?.week_start ?? null,
      photo_url: photo ? await mediaUrl(ctx, photo.object_key) : null,
      comment_id: row.comment_id || null, comment_body: body == null ? null : body.slice(0, 160),
      relationship: status === 'accepted' ? 'following' : status === 'requested' ? 'requested' : 'none',
    });
  }
  return json(out);
}

// MARK: - Profiles

async function profile(ctx, userId) {
  const user = await ctx.db.prepare('SELECT * FROM users WHERE id = ?').bind(userId).first();
  if (!user) fail(404, 'not_found');
  const rel = await relationship(ctx, user);
  if (rel === 'blocked') fail(404, 'not_found');
  const canSee = rel === 'me' || rel === 'following' || Boolean(user.is_public);
  const weeks = [];
  if (canSee) {
    const starts = recentWeekStarts(ctx.now, ctx.me.timezone, 12);
    const oldest = starts[starts.length - 1];
    const { results: own } = await ctx.db.prepare('SELECT * FROM dumps WHERE author_id = ? AND week_start >= ?').bind(user.id, oldest).all();
    const ownJSON = await dumpsJSON(ctx, own);
    const { results: taggedRows } = await ctx.db.prepare(`
      SELECT t.*, d.week_start AS week_start, d.author_id AS author_id, d.id AS dump_id FROM tags t
        JOIN photos p ON p.id = t.photo_id JOIN dumps d ON d.id = p.dump_id
      WHERE t.tagged_user_id = ? AND t.status = 'approved' AND t.duplicate = 0 AND d.author_id != ? AND d.week_start >= ?
      ORDER BY t.responded_at`).bind(user.id, user.id, oldest).all();
    // Someone looking at their own profile sees every tag of them, even on a week they cannot
    // open, so they can remove it; never from anyone blocked either way.
    const blocked = rel === 'me' ? await blockedIds(ctx) : null;
    const readable = rel === 'me' ? null : await readableAuthors(ctx, taggedRows.map((r) => r.author_id));
    const visible = taggedRows.filter((r) => (rel === 'me' ? !blocked.has(r.author_id) : readable.has(r.author_id)));
    const { results: taggedPhotos } = visible.length
      ? await ctx.db.prepare('SELECT * FROM photos WHERE id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(visible.map((r) => r.photo_id))).all()
      : { results: [] };
    const photoMap = await photosJSON(ctx, taggedPhotos);
    const people = await usersById(ctx, visible.map((r) => r.author_id));
    for (const [i, start] of starts.entries()) {
      const dump = ownJSON.find((d) => d.week_start === start) || null;
      const tagged = [];
      for (const row of visible.filter((r) => r.week_start === start)) {
        const from = people.get(row.author_id);
        const photo = photoMap.get(row.photo_id);
        if (from && photo) tagged.push({ photo, from: await userJSON(ctx, from), tag: await tagJSON(ctx, row, user) });
      }
      const isEmpty = !dump && !tagged.length;
      if (i === 0 && rel !== 'me' && isEmpty) continue;
      weeks.push({ week_start: start, dump, tagged });
    }
    while (weeks.length > 1 && !weeks[weeks.length - 1].dump && !weeks[weeks.length - 1].tagged.length) weeks.pop();
  }
  const out = { user: await userJSON(ctx, user), relationship: rel === 'none' ? 'none' : rel, weeks, follower_count: null, following_count: null };
  // Whoever can see the profile sees its counts and can open both lists (followList), counted
  // the same way: accepted follows, leaving out anyone blocked by or blocking the viewer.
  if (canSee) {
    const counts = await ctx.db.prepare(`SELECT
        (SELECT COUNT(*) FROM users WHERE ${NOT_BLOCKED} AND id IN (SELECT follower_id FROM follows WHERE followee_id = ?2 AND status = 'accepted')) AS followers,
        (SELECT COUNT(*) FROM users WHERE ${NOT_BLOCKED} AND id IN (SELECT followee_id FROM follows WHERE follower_id = ?2 AND status = 'accepted')) AS following`)
      .bind(ctx.me.id, user.id).first();
    out.follower_count = counts.followers;
    out.following_count = counts.following;
  }
  return json(out);
}

/** Someone's followers or the people they follow, for whoever can see their profile: anyone when
 * the account is public, its followers when it is private, and its owner. Never anyone blocked by
 * or blocking the viewer. Each person comes with how the viewer stands with them, for the Follow,
 * Follow back and Following buttons. */
async function followList(ctx, userId, direction) {
  const user = await ctx.db.prepare('SELECT * FROM users WHERE id = ?').bind(userId).first();
  if (!user) fail(404, 'not_found');
  const rel = await relationship(ctx, user);
  // A private account's lists are as closed as its weeks; saying so would say it exists.
  if (rel === 'blocked' || !(rel === 'me' || rel === 'following' || user.is_public)) fail(404, 'not_found');
  const [listed, owner] = direction === 'followers' ? ['follower_id', 'followee_id'] : ['followee_id', 'follower_id'];
  const { results } = await ctx.db.prepare(`
    SELECT users.*, ${HOW_THEY_STAND}
    FROM users WHERE ${NOT_BLOCKED}
      AND id IN (SELECT ${listed} FROM follows WHERE ${owner} = ?2 AND status = 'accepted')
    ORDER BY username LIMIT ${MAX_LISTED}`).bind(ctx.me.id, user.id).all();
  return json(await Promise.all(results.map((row) => listedJSON(ctx, row))));
}

// MARK: - Suggestions done

async function suggestionsDone(ctx) {
  const week = ctx.url.searchParams.get('week_start');
  if (!isValidDay(week || '')) fail(400, 'bad_request', 'Expected week_start=YYYY-MM-DD.');
  const from = zonedMidnight(week, ctx.me.timezone).toISOString();
  const to = zonedMidnight(addDays(week, 7), ctx.me.timezone).toISOString();
  const { results } = await ctx.db.prepare('SELECT suggestion_id, done_on FROM suggestions_done WHERE user_id = ? AND done_on >= ? AND done_on < ?')
    .bind(ctx.me.id, from, to).all();
  return json(results.map((r) => ({ suggestion_id: r.suggestion_id, done_on: r.done_on })));
}

async function markDone(ctx, suggestionId) {
  const input = await body(ctx.request);
  const day = new Date(input.done_on);
  const doneOn = Number.isNaN(day.getTime()) ? ctx.now.toISOString() : day.toISOString();
  await ctx.db.prepare(`INSERT INTO suggestions_done (user_id, suggestion_id, done_on) VALUES (?, ?, ?)
    ON CONFLICT (user_id, suggestion_id) DO UPDATE SET done_on = excluded.done_on`).bind(ctx.me.id, clean(suggestionId, 80), doneOn).run();
  return empty();
}

// MARK: - Daily cleanup

/** Photos uploaded but never posted or left by a deleted account, and sign-ins long expired.
 * Runs once a day; each run clears up to 500 uploads, far more than a dozen friends leave behind. */
export async function cleanUp(env, now = new Date()) {
  await ensureSchema(env.DB);
  const nowSeconds = Math.floor(now.getTime() / 1000);
  const { results } = await env.DB.prepare(`
    SELECT id, object_key FROM uploads WHERE expires_at < ?
      AND object_key NOT IN (SELECT object_key FROM photos)
      AND object_key NOT IN (SELECT video_key FROM photos WHERE video_key IS NOT NULL)
      AND object_key NOT IN (SELECT avatar_key FROM users WHERE avatar_key IS NOT NULL)
    LIMIT 500`).bind(nowSeconds - 2 * 24 * 3600).all();
  // Photos first: if that fails, the rows stay for tomorrow's run.
  await storage(env).deleteMany(results.map((r) => r.object_key));
  await env.DB.batch([
    env.DB.prepare('DELETE FROM uploads WHERE id IN (SELECT value FROM json_each(?))').bind(JSON.stringify(results.map((r) => r.id))),
    env.DB.prepare('DELETE FROM refresh_tokens WHERE expires_at < ?').bind(nowSeconds),
    env.DB.prepare('DELETE FROM used_nonces WHERE expires_at < ?').bind(nowSeconds),
    // A phone not heard from in three months: the app registers again on every open.
    env.DB.prepare('DELETE FROM devices WHERE seen_at < ?').bind(new Date(now.getTime() - 90 * 24 * 3600 * 1000).toISOString()),
  ]);
  return { uploads: results.length };
}

export const _internal = { b64url, isParam };
