# Deng Link Mobile App

## Run locally

Start MySQL, then start the API from the repository's `backend` directory:

```powershell
pip install -r requirements.txt
uvicorn main:app --host 0.0.0.0 --port 8000
```

In another terminal, run Flutter from `mobile_app`:

```powershell
flutter pub get
flutter run
```

The app uses `https://deng-link-api.onrender.com` as its default backend.
WebSocket connections derive the secure `wss://deng-link-api.onrender.com`
address from that API URL and reconnect with periodic keep-alive messages.

## Backend configuration

The backend defaults to local MySQL (`DB_HOST=127.0.0.1`, `DB_PORT=3306`,
`DB_USER=root`, `DB_NAME=deng_link_db`, and an empty `DB_PASSWORD`). Set
`JWT_SECRET` to a stable, private value before deployment and configure
`ALLOWED_ORIGINS` as a comma-separated origin allowlist. Port `4000` enables
MySQL TLS for managed TiDB-compatible databases.

Email verification and password-reset codes use `SMTP_HOST`, `SMTP_USER`, and
`SMTP_PASS` when configured; `SMTP_PORT` defaults to 587 and `SMTP_FROM` can
set the sender address. Without SMTP credentials, the API returns a development
code for local testing. Phone OTP delivery can be integrated with
`SMS_GATEWAY_URL` and `SMS_GATEWAY_TOKEN`.

WebRTC uses the configured `STUN_URL` or public Google STUN defaults. For
reliable connections across restrictive networks, configure all of
`TURN_URL`, `TURN_USERNAME`, and `TURN_CREDENTIAL`; credentials are returned
only to authenticated app clients. Cloudinary is the preferred media storage:
set `CLOUDINARY_CLOUD_NAME`, `CLOUDINARY_API_KEY`, and
`CLOUDINARY_API_SECRET` to upload images, audio, and videos as permanent HTTPS
URLs. Without Cloudinary credentials, Cloudflare R2 can be configured with
`R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET_NAME`,
and an HTTPS `R2_PUBLIC_URL`; existing S3-compatible `S3_BUCKET`,
`S3_ENDPOINT`, and `CDN_BASE_URL` settings remain supported. Set `MEDIA_DIR`
to a writable persistent volume for local storage or fallback with R2.
Uploaded media supports byte-range responses and uploads up to 150 MB.

Annual Blue Tick pricing, the founder revenue share, and HTTPS checkout links
are managed in Settings > Developer Controls > Blue Tick Subscription Pricing.
Payment references and optional receipt images are reviewed by an administrator;
the Blue Tick is granted for one year when a payment is approved. Configure
merchant credentials in deployment settings and never store card details in
Deng Link.

Profile and account information is saved through `PUT /me`; profile and cover
photos use the authenticated multipart endpoint `POST /me/photos`.
The Edit Profile sheet can add or update phone and email independently.

Successful sign-ins and registrations save the auth token in
`shared_preferences`. On launch, the app validates saved sessions with `GET /me`
and opens the Link Stream when the session is valid; **Log Out** removes the
saved token. The app also checks `GET /app-version` in the background without
interrupting startup.

The login screen's **Forgot password?** flow sends an expiring verification code
to the registered email, exchanges the verified code for a short-lived reset
token, then changes the password. Password reset revokes existing sessions;
the user signs in again with the new password. Configure email delivery in the
backend process using the settings above. Phone-based reset is unavailable until
an SMS delivery provider is configured.

On backend startup, accounts matching `FOUNDER_EMAILS` or `FOUNDER_PHONES` are
promoted to founder and verified; `/me` also ensures the authenticated founder
account has those roles. Other public registrations are regular members.
Startup clears admin flags without a current explicit grant in the admin action
history; grants made through the founder-only controls remain active.

The **Developer / Admin Login** requires a pre-designated administrator account
(`users.is_admin = 1`) and a server-only secret of at least 32 characters. Set
`FOUNDER_BOOTSTRAP_SECRET` to use it for this login, or use
`DENG_LINK_DEVELOPER_SECRET` as a fallback. Never put either secret in the
Flutter app or use a well-known default. Admin credentials unlock
**Creator Display → Admin Center**.

## Live video

**Go Live** opens the camera studio. Starting a broadcast publishes a live
notification and viewer count over `/ws/{user_id}`; comments are persisted and
broadcast in real time. Viewers can open active broadcasts from the Watch tab;
live audio/video is peer-to-peer WebRTC with host-to-viewer room signaling. The
studio also records locally and publishes the replay when the broadcast ends.
If camera or recording permissions are unavailable, the studio remains usable
and saves a text update.
Video posts and Link Clips use the standard `video_player` path, start with
sound enabled, and provide a Mute/Unmute control.

## Deng Link spaces

- **Link Stream** is the community feed; **Daily Moments** are story posts;
  **Link Clips** are vertical video posts.
- **Connections** is the people and requests area; **Link Chat** contains
  real-time conversations, voice notes, and calls.
- **Link Hub** brings together Community Circles, real Juba Local Market listings,
  and **Saved Links**. Saved posts are stored in MySQL.
- The top-left menu opens **My Chronicle**. Wallet, Help Desk, privacy policy,
  account export, and password-confirmed account deletion are available from
  Settings & Privacy.

The backend no longer creates demo accounts or links new registrations to
sample users. On the first startup after this update, legacy accounts using the
`@denglink.demo` domain and their associated sample content are removed; real
registered accounts are preserved.

The GitHub Actions APK workflow publishes `DengLink-v1.1.apk` to the `latest`
GitHub Release.

## Audio and video calls

Calls use peer-to-peer WebRTC with public STUN defaults. For reliable calls
across restrictive NATs and firewalls, run a TURN service such as coturn and
set `TURN_URL`, `TURN_USERNAME`, and `TURN_CREDENTIAL` in the backend process.
Do not put TURN credentials in the Flutter app. Without a configured TURN
service, some networks will not be able to establish calls.
