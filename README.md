# AI ATC for Infinite Flight

Realistic Groq-powered ATC for Infinite Flight. Reads your callsign, position and radio frequency live over the Connect API v2 and switches controller when you change frequency. Runs in the background with hands-free voice, so Infinite Flight can stay full screen.

## Get the app
Every push to `main` builds an unsigned `AIATC.ipa` on GitHub's Mac (Actions tab) and puts it in **Releases**. Install it with SideStore or AltStore using your Apple ID.

## Use it
1. Infinite Flight: Settings > General > Infinite Flight Connect ON. Start a flight.
2. Open AI ATC, paste your Groq key in Settings, fill departure, arrival, cruise.
3. Connect (host `127.0.0.1` on the same iPad, or the iPad's Wi-Fi IP).
4. Leave Hands-free on, switch to Infinite Flight, and just talk. A short pause sends your call.
5. Change frequency in IF and ATC switches controller automatically.
