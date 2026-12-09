# Ferry UDID service (optional)

Signing with a free Apple ID needs your iPhone's UDID, and iOS only tells it to a small
"Profile Service" profile that sends it to a web address. GitHub Pages can't receive that, so
this is a tiny, stateless Cloudflare Worker that does it and sends Safari back to your install
page with the UDID filled in.

1. Cloudflare dashboard › **Workers & Pages › Create › Worker**, paste `worker.js`, **Deploy**.
2. In your copy of Ferry: **Settings › Secrets and variables › Actions › Variables**, add
   `UDID_SERVICE_URL` = the worker's address (for example `https://ferry-udid.you.workers.dev`).
3. Run the **Install page** workflow once. **Find My UDID** on the page now uses your worker.

Without it, **Find My UDID** opens a public UDID site, and you paste the UDID yourself.
