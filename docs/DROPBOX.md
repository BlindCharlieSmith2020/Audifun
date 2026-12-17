# Dropbox import in AudiFun — honest design

## What works today (v0.3.0, no AudiFun login)

AudiFun imports through Apple's document picker, which shows every
location enabled in the Files app: On My iPhone, iCloud Drive, Dropbox,
Google Drive, OneDrive and others. So Dropbox import already works:

1. Install the Dropbox app from the App Store and sign in.
2. Open Files → Browse → More (…) → Edit, turn on Dropbox, tap Done.
3. In AudiFun tap "Import files from Files, iCloud or Dropbox" (or
   "Import a folder"), choose the Dropbox location, pick files/folder.

Files are copied into AudiFun's library (Music/MIDI/Soundfonts, or
Imports/ for folders and extracted zips), so they keep working offline
and after the Dropbox app is removed. This is the recommended route:
no extra account, no tokens stored by AudiFun, VoiceOver behaviour is
Apple's own picker.

## Native Dropbox OAuth (optional, not built)

A built-in Dropbox browser would need Charlie to register his own app
in the Dropbox App Console (dropbox.com/developers) to get an app key,
add a URL scheme + `LSApplicationQueriesSchemes`, and implement OAuth
(ASWebAuthenticationSession) plus the Dropbox HTTP API (list_folder,
download) with token storage in the Keychain. That is doable, but:

- the app key is Charlie's credential — it must come from him, never
  be invented or borrowed;
- it duplicates what the Files provider already does, with more
  surface for VoiceOver and token-expiry bugs;
- Dropbox's own SDK (SwiftyDropbox) would be another dependency to
  audit for a sideloaded build.

Decision: ship the Files-provider route; add native OAuth only if
Charlie registers a Dropbox app and asks for it, using his app key
entered in Settings (never committed to this repo).
