// Local stand-in for the AWS community API (family, SOS, reports, demo desk) so the simulator can be
// tested without deploying. Memory only: everything resets when the process stops.
// Usage: npm run community:dev  → http://localhost:8787 (desk key: COMMUNITY_DESK_KEY or "demo")
// iOS: launch with `-NigeyoCommunityURL http://localhost:8787` (DEBUG builds only).
import { createServer } from "node:http";
import { createHash, timingSafeEqual } from "node:crypto";
import { communityHandler, memoryPhotos, memoryStore } from "../aws/community.mjs";

const port = Number(process.env.PORT ?? 8787);
const deskKey = process.env.COMMUNITY_DESK_KEY ?? "demo";
const digest = (value) => createHash("sha256").update(value).digest("hex");
const installations = new Map(); // id → credential hash, same derivation as aws/installation-store.mjs

const community = communityHandler({
  store: memoryStore(), photos: memoryPhotos(), deskKey,
  authenticate: async (bearer) => {
    const [id, credential] = bearer.split(".");
    const hash = installations.get(id);
    return hash && timingSafeEqual(Buffer.from(hash), Buffer.from(digest(credential))) ? id : null;
  },
  notify: async (ids, message) => console.log(`notify ${message.type} → ${ids.length} device(s)`),
});

createServer(async (req, res) => {
  const url = new URL(req.url, "http://localhost");
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > 2_000_000) { res.writeHead(413).end(); return; }
    chunks.push(chunk);
  }
  const body = Buffer.concat(chunks).toString("utf8");
  let result;
  if (url.pathname === "/v2/installations" && req.method === "PUT") {
    const bootstrap = req.headers.authorization?.match(/^Bearer ([a-f0-9]{64})$/)?.[1];
    if (!bootstrap) result = { statusCode: 403 };
    else {
      const id = digest("installation:" + bootstrap);
      const credential = digest("credential:" + bootstrap);
      installations.set(id, digest(credential));
      result = { statusCode: 200, headers: { "content-type": "application/json" }, body: JSON.stringify({ credential: `${id}.${credential}` }) };
    }
  } else {
    result = await community({
      rawPath: url.pathname, requestContext: { http: { method: req.method } }, headers: req.headers,
      queryStringParameters: Object.fromEntries(url.searchParams), body,
    });
  }
  res.writeHead(result.statusCode, result.headers ?? {});
  res.end(result.body === undefined ? undefined : result.isBase64Encoded ? Buffer.from(result.body, "base64") : result.body);
  console.log(`${req.method} ${url.pathname} → ${result.statusCode}`);
}).listen(port, () => console.log(`community dev server on http://localhost:${port} (desk key "${deskKey}")`));
