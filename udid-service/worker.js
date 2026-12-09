// Ferry UDID service: tells the install page this iPhone's UDID, which iOS only reveals to a
// "Profile Service" profile. Stateless: nothing is stored or logged by this code.
//
//   GET  /profile?return=<install page URL>   the profile to install (Safari asks to allow it)
//   POST /enroll?return=<install page URL>    iOS sends the device's details here; we send
//                                             Safari back to the page with #udid=<UDID>
//
// Deploy: Cloudflare dashboard › Workers › Create › paste this file › Deploy. Then set the
// repository variable UDID_SERVICE_URL in your copy of Ferry to the worker's address.
// Optional variable ALLOWED_RETURN_HOSTS (comma-separated) limits where it sends people back
// to; by default any *.github.io page.

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const back = safeReturn(url.searchParams.get("return"), env);
    if (!back) return new Response("Missing or unsupported return address.", { status: 400 });

    if (request.method === "GET" && url.pathname === "/profile") {
      const enroll = `${url.origin}/enroll?return=${encodeURIComponent(back)}`;
      return new Response(profile(enroll), {
        headers: {
          "Content-Type": "application/x-apple-aspen-config",
          "Content-Disposition": 'attachment; filename="Ferry-UDID.mobileconfig"',
          "Cache-Control": "no-store",
        },
      });
    }

    if (request.method === "POST" && url.pathname === "/enroll") {
      // The body is a signed property list; the UDID is readable in it as plain text.
      const body = new TextDecoder("latin1").decode(await request.arrayBuffer());
      const match = /<key>UDID<\/key>\s*<string>([0-9A-Fa-f-]{25,40})<\/string>/.exec(body);
      if (!match) return new Response("No UDID received.", { status: 400 });
      return Response.redirect(`${back}#udid=${match[1].toUpperCase()}`, 301);
    }

    return new Response("Not found.", { status: 404 });
  },
};

function safeReturn(value, env) {
  try {
    const target = new URL(value || "");
    if (target.protocol !== "https:") return null;
    const allowed = (env.ALLOWED_RETURN_HOSTS || "").split(",").map((h) => h.trim().toLowerCase()).filter(Boolean);
    const host = target.hostname.toLowerCase();
    const ok = allowed.length ? allowed.includes(host) : host.endsWith(".github.io");
    return ok ? target.origin + target.pathname : null;
  } catch {
    return null;
  }
}

function profile(enrollURL) {
  const uuid = crypto.randomUUID().toUpperCase();
  const escaped = enrollURL.replace(/&/g, "&amp;").replace(/</g, "&lt;");
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadContent</key>
  <dict>
    <key>URL</key>
    <string>${escaped}</string>
    <key>DeviceAttributes</key>
    <array>
      <string>UDID</string>
      <string>PRODUCT</string>
    </array>
  </dict>
  <key>PayloadOrganization</key>
  <string>Ferry</string>
  <key>PayloadDisplayName</key>
  <string>Ferry: Find This iPhone's UDID</string>
  <key>PayloadDescription</key>
  <string>Sends this iPhone's UDID back to your Ferry install page. Nothing is installed.</string>
  <key>PayloadIdentifier</key>
  <string>ferry.udid.${uuid}</string>
  <key>PayloadUUID</key>
  <string>${uuid}</string>
  <key>PayloadType</key>
  <string>Profile Service</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
</dict>
</plist>
`;
}
