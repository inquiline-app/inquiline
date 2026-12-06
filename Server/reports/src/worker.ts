// Problem reports Inquiline sends when the person who uses it says so ("Report a Problem…", or
// the question after a crash). The body is the zip Inquiline made, its logs already cleaned of
// names, addresses and numbers on the Mac (Private.redact). Kept 30 days, then gone. The sender's
// IP address is only the rate limiter's key; it is never stored.

interface Env {
  REPORTS: KVNamespace;
  REPORT_LIMIT?: { limit(o: { key: string }): Promise<{ success: boolean }> };
}

const KEEP_SECONDS = 30 * 24 * 3600;
const MAX_ZIP = 20 * 1024 * 1024; // KV holds up to 25 MiB a value.
const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
const field = (req: Request, name: string, max: number) => {
  try {
    return decodeURIComponent(req.headers.get(name) ?? "").slice(0, max);
  } catch {
    return "";
  }
};

function newCode(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(8));
  const c = Array.from(bytes, (x) => CODE_ALPHABET[x % 32]).join("");
  return `${c.slice(0, 4)}-${c.slice(4)}`;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    if (new URL(req.url).pathname !== "/report") return reply(404, { error: "not found" });
    if (req.method !== "POST") return reply(405, { error: "post only" });
    if (env.REPORT_LIMIT) {
      const ok = await env.REPORT_LIMIT.limit({ key: req.headers.get("CF-Connecting-IP") ?? "x" });
      if (!ok.success) return reply(429, { error: "too many reports, try again in a minute" });
    }
    const length = Number(req.headers.get("Content-Length") ?? "0");
    if (length > MAX_ZIP) return reply(413, { error: "too big" });
    const zip = await req.arrayBuffer();
    if (zip.byteLength === 0 || zip.byteLength > MAX_ZIP) return reply(zip.byteLength ? 413 : 400, { error: "bad size" });
    // A zip starts with "PK".
    const head = new Uint8Array(zip, 0, 2);
    if (head[0] !== 0x50 || head[1] !== 0x4b) return reply(400, { error: "not a zip" });
    const code = newCode();
    const metadata = {
      at: Date.now(),
      version: field(req, "X-Inquiline-Version", 40),
      mac: field(req, "X-Inquiline-Mac", 120),
      macos: field(req, "X-Inquiline-macOS", 60),
      kind: field(req, "X-Inquiline-Kind", 20),
      // The whole note is note.txt in the zip; KV keeps at most 1 KB of metadata.
      note: field(req, "X-Inquiline-Note", 160),
      size: zip.byteLength,
    };
    await env.REPORTS.put("r:" + code, zip, { metadata, expirationTtl: KEEP_SECONDS });
    return reply(200, { code });
  },
};
