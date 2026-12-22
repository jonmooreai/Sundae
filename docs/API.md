# Sundae API contract (client view)

What the iOS client in `Sundae/Services/Live/` expects from the backend. The server is the
authority for every rule in the PRD; the client only decides what to draw.

## Conventions

- Base URL from `SUNDAE_API_BASE_URL`; all paths below are relative and start with `v1/`.
- JSON, snake_case keys. Timestamps are ISO 8601 with fractional seconds, UTC.
- `week_start` is a plain `YYYY-MM-DD` date (the Monday) in the user's stored time zone.
- Errors: `{"error": {"code": "sunday_closed", "message": "..."}}` with the HTTP status. Codes the client maps: `sunday_closed`, `dump_locked`, `too_many_photos`, `too_many_videos`, `invalid_video`, `video_too_long`, `too_many_tags`, `caption_too_long`, `invalid_code`, `not_found`, `forbidden`, `username_taken`, `invalid_username`, `signups_closed`, `account_exists`. Anything else (`too_many_uploads` and `too_many_comments`, both 429, among them) falls back on the status.
- Auth: `Authorization: Bearer <access_token>`. Access tokens last 15 minutes; refresh tokens 30 days, rotated on every use, family revoked on reuse more than a minute later (a retry within the minute, after a lost reply, gets a fresh pair). The client refreshes once on expiry or 401 and signs out locally if the refresh answers 401. A server error or a rate limit on the refresh keeps the session for a later try.
- Photo URLs in responses are signed, bound to the requesting account, and expire in 10 minutes.
- Every write is checked against the user's stored time zone and server time. Tag approvals and settings are exempt from the Sunday gate; everything under "Sunday only" returns `sunday_closed` (HTTP 423) off-Sunday.

## Auth

| Method | Path | Body | Returns |
| --- | --- | --- | --- |
| POST | `auth/apple` | `identity_token`, `nonce`, `full_name?`, `timezone`, `profile_first: true` | session for an Apple ID with an account. For a new one, `{signup_ticket, expires_in}` and no account yet. 403 `signups_closed` for someone new while sign-ups are closed |
| POST | `auth/apple/signup` | `signup_ticket`, `username`, `name?`, `timezone` | session for the new account. 409 `username_taken` (choose again, the ticket still works), 409 `account_exists` (the ticket is spent: sign in again), 400 `invalid_username`, 401 once the hour is up |
| POST | `auth/phone/start` | `phone` | 204 |
| POST | `auth/phone/verify` | `phone`, `code`, `username?`, `name?`, `timezone` | session |
| POST | `auth/refresh` | `refresh_token` | `access_token`, `refresh_token`, `expires_in` |
| POST | `auth/signout` | `everywhere?` | 204, revokes this device's refresh token, or with `everywhere: true` every device's (their access tokens lapse within 15 minutes) |

`nonce` is the value whose SHA-256 (lowercase hex) the app set as the request's nonce, which Apple signs into the token. The server checks the pair and accepts each nonce once, so a captured token cannot be replayed.

Someone signing back in is signed straight in, and their account comes back as they left it. Someone new chooses a username before any account exists: the signup ticket is signed by the server, lasts an hour, and can only ever create that Apple ID's account, never sign in to one. Builds from before `profile_first` send `username?` and `name?` with the first request instead, and get an account at once.

A session is `{access_token, refresh_token, expires_in, user}`. App Attest assertions ride along on token issuance once the server supports them (header to be defined).

## Me

| Method | Path | Notes |
| --- | --- | --- |
| GET | `me` | user, plus `is_admin: true` for an admin only (never on anyone else's user) |
| PATCH | `me` | any of `name`, `username`, `bio`, or `avatar_upload_id` from an upload ticket (a square JPEG, 600 px). A name is kept on one line, without invisible formatting characters (the zero width joiner in emoji stays) |
| GET / PUT | `me/settings` | settings object below |
| DELETE | `me` | starts the 30-day deletion |
| GET | `me/taggable` | users the caller follows or who follow them |
| GET | `me/follow-requests` | `[user + {relationship: following|requested|none}]`, people waiting on the caller and how the caller stands with each, every day |
| POST | `me/follow-requests/{user_id}` | `{accept: bool}`. Accepting never follows them back |
| GET | `me/followers` | users who follow the caller, accepted, by username, never anyone blocked either way |
| GET | `me/following` | users the caller follows, accepted, by username, never anyone blocked either way |
| DELETE | `me/followers/{user_id}` | removes that person's follow of the caller, or their request; 204, and 204 again if there is nothing to remove. Following again is a new request while the caller is private. Photos they already loaded, and photo addresses already sent (up to seven hours), are not taken back |
| GET | `me/tag-requests` | pending tag requests, every day |
| PUT | `me/fingerprints` | `{photos: [{id, fingerprint}]}`: fingerprints for the caller's own photos posted without one (see Saving a dump); a photo that has one keeps it, anyone else's is ignored. 204. The app sends them for this week's post when it opens |
| PUT | `me/devices` | `{token, environment?}`: this phone's push token (hex), with `environment` `production` (the default: TestFlight and the App Store) or `sandbox` (a build Xcode installed). 204. Kept with the session that sent it, so signing out stops that phone's notifications; `everywhere` stops every phone's. The app sends it on every open |
| DELETE | `me/devices/{token}` | forgets that token. 204 |
| GET | `me/activity?before=` | `[activity]`, newest first, every day, all the way back, 60 a page: `before` (an ISO time) gives the page ending at that moment, included, so the client drops what it already has and asks again until a page brings nothing new. Never from anyone blocked either way, and only about weeks the caller can still open (a tag said yes to always opens its week). Kinds: `like`, `comment`, `reply`, `mention`, `comment_like`, `tag` (once answered; one line for a week however many photos), `follow` (no yes needed), `follow_request` (asked, and the caller said yes), `follow_accepted`, `tag_approved`, `reaction` (with `emoji`, and the photo reacted to as `photo_url`). 404 from a server older than this, which the app treats as nothing yet |
| GET | `me/suggestions/done?week_start=` | `[{suggestion_id, done_on}]` |
| PUT | `me/suggestions/{id}/done` | `{done_on}` |

Going public (`is_public: true`) accepts every request still waiting. Going private keeps the followers there are; anyone new asks first.

Settings: `is_public`, `auto_approve_user_ids`, `comments_enabled`, `hide_challenges`, `notify_sunday_reminder`, `notify_last_call`, `notify_tags`, `notify_follow_requests`, `notify_likes_and_comments`, `notify_tag_approved`, `notify_friends_posted`. `auto_approve_user_ids` keeps only user ids, each once; anything else in the list is dropped.

Push notifications go to every device registered for a person, when their settings allow: `notify_likes_and_comments` covers a like on their week, a comment on it, a reply to their comment, an @mention in a comment on a week they can see,, a like on their comment, and a reaction to one of their photos; `notify_tags` a tag in a photo (whether it waits for their yes or is in their week already); `notify_tag_approved` a yes to a tag they made; `notify_follow_requests` a request to follow them, a new follower while public, and a yes to a request of theirs; `notify_friends_posted` (on unless turned off) the first week shared each Sunday by someone they follow (`friend_posted`, with `user_id`: only when nobody else they follow has shared yet, and never for a week shared late), and at 6 pm on Sunday in their own time zone a roundup naming the people they follow who have shared, when there are two or more (`friends_roundup`, with `week_start`; the hourly cron sends it). Never the person who did it, and each person once per thing; a like given again after being taken back replaces its earlier banner (`apns-collapse-id`) rather than adding one. Each carries `kind` and, where there is one, `dump_id`, `comment_id` or `user_id`. The server sends them only once it has an APNs key (docs/SERVER.md).

`PUT me/settings` changes only the fields it is sent and keeps the rest. The client loads them fresh whenever Settings opens, sends only the fields that changed, one save at a time, keeps a change only once the server has taken it, and puts the switch back when a save fails. `auto_approve_user_ids` is replaced whole, so two devices editing that list at the same moment keep whichever saved last.

The client signs out after `DELETE me` only on a 2xx, or when the server says the session is gone (401 or 403), which then means an earlier try deleted the account and its reply was lost. Otherwise it stays signed in and asks the person to try again.

## Sunday only

| Method | Path | Notes |
| --- | --- | --- |
| GET | `feed?before=<iso>&limit=` | the caller's own dumps, dumps from accepted follows, and dumps with a photo of the caller they approved a tag on, newest first, no ranking |
| GET | `dumps/{id}` | authorization on every read: owner, accepted follower, public author, or someone tagged in one of its photos whose tag is pending or approved (so a tag can be looked at before it is answered). Never anyone blocked either way. The same goes for liking and commenting |
| GET | `me/dumps/{week_start}` | 404 when nothing posted. Any day |
| PUT | `me/dumps/{week_start}` | create or update; see below. On Sunday for that week; also on Monday before noon, in the caller's time zone, for the week that ended at midnight, so someone who missed Sunday can still share it (it comes back with `posted_late: true`; nobody is told it was shared, though anyone tagged hears about their tag) |
| DELETE | `dumps/{id}` | allowed any day |
| PUT | `photos/{id}/reaction` | `{emoji}`, one of ❤️ 😂 😮 🥹 🔥 👏, else 400. One a person a photo: a new one replaces theirs. Returns the photo. The first from someone tells the poster (`reaction`, under `notify_likes_and_comments`); changing it says nothing more. Who may: whoever may read its week. Reactions go with the photo, its week, a block (both ways) and a deleted account, and follow an edited photo onto its new copy |
| DELETE | `photos/{id}/reaction` | takes the caller's back. Returns the photo |
| PUT | `dumps/{id}/like` | `{liked: bool}`, returns the dump |
| GET / POST | `dumps/{id}/comments` | POST body `{body, parent_id?}`; `parent_id` makes it a reply, kept one level deep (a reply to a reply goes under the same comment), on the same week or 400. Up to 30 comments a person on each week, then 429 `too_many_comments`. Deleting a comment deletes its replies |
| PATCH | `comments/{id}` | `{body}`; author only; sets `edited_at` |
| DELETE | `comments/{id}` | author, even on a week they can no longer open, or the dump's author |
| PUT / DELETE | `comments/{id}/like` | returns the comment with `like_count` and `liked_by_me` |
| GET | `users/{id}/profile` | profile object below |
| GET | `users/{id}/followers` | `[user + {relationship: me|following|requested|none, follows_you}]`, accepted follows of that person, by username, at most 500. For whoever can see the profile: anyone when it is public, its followers when it is private, its owner; 404 otherwise. Never anyone blocked by or blocking the caller |
| GET | `users/{id}/following` | the same, for the people that person follows |
| GET | `users/search?q=` | `[user + {relationship, follows_you}]`, by name or username only, with how the caller stands with each |
| GET | `users/suggested` | `[user + {relationship, follows_you}]`, public accounts the caller has not followed or asked to follow, newest first, up to 50; never built from who anyone follows |
| POST / DELETE | `users/{id}/follow` | POST returns `{relationship}`: `following` for a public account, `requested` for a private one. Sending it again changes nothing, except that a request still waiting on an account that has since gone public goes through |

### Saving a dump

`PUT me/dumps/{week_start}` with:

```json
{
  "caption": "Bikes and a very long lunch.",
  "comments_enabled": true,
  "photos": [
    {"id": "p_123", "order": 0, "width": 2048, "height": 1536, "alt_text": null, "caption": "", "tagged_user_ids": ["u_maya"]},
    {"upload_id": "up_9f2", "order": 1, "width": 1536, "height": 2048, "alt_text": "Theo's bread", "caption": "Bread at Juniper Bakery.", "tagged_user_ids": []}
  ]
}
```

Server rules: `week_start` must be the caller's current week and today must be Sunday in their zone, else `dump_locked` (or `sunday_closed` on another day); the one exception is Monday before noon in their zone, for the week that ended at midnight. 1 to 15 photos. Up to 10 `tagged_user_ids` per photo, each someone in `me/taggable`, else `too_many_tags` / dropped. Caption up to 300 characters. Each photo may have its own `caption`, up to 200 characters; empty clears it, and a photo sent without the key keeps the caption it has, so builds from before photo captions never wipe one. `width` and `height` are whole pixels from 1 to 20000; anything else is ignored, and every photo in a response has whole, positive sizes. A save leaves the week with exactly the photos it lists, so saves sent together never add up to more than 15. Existing tags on an existing photo keep their status when the same user is still tagged; new tags are `pending` unless the tagged user auto-approves the caller. The same `upload_id` sent twice must resolve to the same photo (idempotent), because the client retries after dropped connections. A new photo may carry `made_with_ai: true` when the poster's phone found an AI label in the original file (Content Credentials, or the IPTC digital source type) before stripping it; it is kept with the photo and every photo says `made_with_ai`. A new photo may carry `fingerprint`, 16 hex digits: a difference hash of a 9 by 8 grey copy, made on the phone. When someone is tagged in a photo whose fingerprint is within 6 bits of one they posted themselves that week, the tag stands (requested, answered, shown on the photo) but the photo is not added to their week on their profile, and is no reason for that week to be in their feed. The tag shows instead on their own copy, as a tag with `shared: true` naming the friend who posted it too: for showing only, never to be sent back as a tag. Photos say `has_fingerprint`. A photo edited after it was posted comes back as a new `upload_id` with `replaces` set to the old photo's `id`: the old photo goes, and its tags move onto the new one with their answers, for whoever is still tagged.

Clips and Live Photos: a new photo may carry `video_upload_id`, an uploaded MP4, with `live: true` for a Live Photo's movement. The photo's own `upload_id` is the movie's first frame. Up to three clips a week (`too_many_videos`); a Live Photo's movement is up to five seconds and doesn't count toward the three. One movie goes in one photo. Every photo says `video_url` (null for a still), `video_seconds` and `live`; the movie goes with its photo, its week and a deleted account. A movie is served as `video/mp4` and answers `Range` requests with 206, so a player can stream it.

### Uploads

`POST uploads` with `{content_type, byte_size, width, height}` returns `{upload_id, url, headers?, expires_at}`: a single-use pre-signed PUT for one object of that size and type. Once one PUT has stored a photo, any other on that ticket, even one sent earlier and still arriving, writes nothing. The client has already re-encoded to a 2048 px JPEG with metadata stripped; the server strips EXIF, XMP, IPTC and comments again, and refuses with 400 `invalid_photo` anything that is not a JPEG of one frame up to 4096 px a side. Up to 10 MB a photo and 150 tickets a person in any 24 hours, however many are asked for at once. A clip asks with `content_type: "video/mp4"`, up to 20 MB: it is kept as sent, so the server checks it instead, refusing (400 `invalid_video` or `video_too_long`) anything that is not an MP4 movie, longer than 15 seconds, or still holding where it was filmed (a QuickTime location key or a `©xyz` box). The phone makes it 960 by 540 at most, H.264, with only the details Apple marks safe to share. A movie upload is never a photo or a profile picture. The friends-and-family server (`server/api`, docs/SERVER.md) stops there; a public launch adds hash matching and the nudity model before a photo becomes visible.

## Ideas near you (opt in, weekdays only, anonymous)

| Method | Path | Notes |
| --- | --- | --- |
| GET | `ideas/local?cell=&day=` | `[local_idea]`, sent with **no** `Authorization` header; `sunday_closed` (423) when `day` is a Sunday |

`cell` is a geohash of 5 or 6 characters computed on the phone (about 5 km or about 1 km across). The phone never sends coordinates, and the client sends this request without a bearer token so the server cannot tie an area to an account. The answer depends only on `(cell, day)` and comes back with `Cache-Control: public, max-age=86400`, so every phone in a cell shares one cached answer. The server must not log `cell` next to an IP address or any other identifier, and must not add per-caller content. Ideas carry `id: "local:YYYY-MM-DD:n"`, which names the day and a slot and nothing about where; the client sends that id to `me/suggestions/{id}/done` like any other. See `docs/LOCAL_IDEAS.md` for the design and `server/local-ideas/` for a reference implementation.

## Tags (every day)

| Method | Path | Notes |
| --- | --- | --- |
| POST | `tags/{id}/respond` | `{approve: bool}`; only the tagged user; decline notifies nobody |
| DELETE | `tags/{id}` | tagged user removes the photo from their profile; status `removed` |

## Safety

| Method | Path | Notes |
| --- | --- | --- |
| POST | `users/{id}/block` | removes follows and tags both ways, and each one's comments and likes on the other's weeks and comments |
| DELETE | `users/{id}/block` | unblocks. What the block removed stays removed. Fine for someone not blocked. Any day |
| GET | `me/blocked` | `[user]`, everyone the caller blocked, by username. Any day |
| GET | `me/export` | Everything the caller has shared, for Settings, Export my data. Any day. `{exported_at, account: {...me, joined_at, settings}, weeks: [{week_start, shared_at, caption, posted_late, comments_enabled, photos: [{order, url, width, height, caption, alt_text, made_with_ai, tagged: [username], reactions: [{emoji, by}]}], liked_by: [username], comments: [{by, body, created_at, edited_at?}]}], comments_you_wrote: [{week_of, week_start, body, created_at}], following: [username], followers: [username]}`, newest week first. Photo addresses last six hours; the phone fetches them at once and zips everything with data.json and a page to look through. Nothing from anyone blocked either way |
| POST | `reports` | `{target_type: photo|dump|comment|profile, target_id, reason, note?}` |

## Shapes

```
user:     {id, username, name?, bio?, avatar_url?, is_public, timezone?,
           birthday?: "MM-DD" (friends only, never a year), invited_by_me?}
                                                   timezone only on the caller's own account (me, sign-in), null for anyone else
tag:      {id, photo_id, tagger_id, tagged_user: user, status: pending|approved|declined|removed, responded_at?, shared?}
photo:    {id, dump_id, order, url, width, height, alt_text?, caption?, tags: [tag],
           video_url, video_seconds, live,                  a clip or a Live Photo's movement; null for a still
           reactions: [{emoji, user: user}]}         one a person, oldest first, never anyone blocked either way
dump:     {id, author: user, week_start, caption?, created_at, locked_at?, photos: [photo],
           comments_enabled, liked_by: [user], liked_by_me, comment_count, is_authors_first?,
           posted_late}                            posted_late: shared on the Monday morning after its Sunday.
                                                   locked_at: null while the week can still change (its Sunday, and
                                                   for the week just ended, Monday until noon), then that noon
comment:  {id, dump_id, parent_id?, author: user, body, created_at, edited_at?, like_count, liked_by_me}
profile:  {user, relationship: me|following|requested|none|blocked, weeks: [week],
           follower_count?, following_count?}      counts for whoever can see the profile (its lists open to them too), null otherwise
week:     {week_start, dump?, tagged: [{photo, from: user, tag}]}
tag_request: {tag, photo, tagger: user, week_start}
activity: {id, kind, actor: user, at, dump_id?, week_start?, photo_url?, comment_id?, comment_body?,
           relationship: following|requested|none}
                                                   kind: like (on the caller's week), comment (on it), reply (to the caller's
                                                   comment elsewhere), mention (@username elsewhere), comment_like, follow (a new
                                                   follower who needed no yes), follow_accepted (the caller's request said yes to),
                                                   tag_approved (someone the caller tagged said yes). relationship is how the
                                                   caller stands with the actor
local_idea: {id, text, reason, time_of_day: morning|afternoon|evening|any,
           place?: {name, walk_minutes?, distance_meters?, latitude?, longitude?}}
                                                   the place's position, never the caller's; walk_minutes only within a walk
```

`liked_by` carries names for the "Liked by Maya and Theo" line; the client switches to a count past 10. `liked_by`, photo tags, `comment_count` and comment lists leave out anyone blocked either way with the caller.
