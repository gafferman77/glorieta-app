import { PostgrestClient } from "npm:@supabase/postgrest-js@1.19.4";

const photos = "/photos";
const bucket = "glorieta-photos";
const types: Record<string, string> = {
  jpg: "image/jpeg", jpeg: "image/jpeg", png: "image/png", webp: "image/webp",
  html: "text/html; charset=utf-8", js: "text/javascript; charset=utf-8",
  css: "text/css; charset=utf-8", svg: "image/svg+xml", webmanifest: "application/manifest+json",
};
const fileType = (path: string) => types[path.split(".").at(-1)?.toLowerCase() ?? ""];
const validPhoto = (path: string) =>
  path.length < 1024 && path.split("/").every((part) => part !== "." && part !== ".." && /^[\w.-]+$/.test(part))
  && !!fileType(path)?.startsWith("image/") && !path.toLowerCase().endsWith(".svg");
const secret = Deno.readTextFileSync("/run/photo-signing-key").trim();
if (secret.length < 64) throw new Error("Missing photo signing key");
const encoder = new TextEncoder();
const signingKey = await crypto.subtle.importKey(
  "raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"],
);
const claims = (path: string, expires: number) => encoder.encode(JSON.stringify([path, expires]));

const storage = {
  from(name: string) {
    if (name !== bucket) throw new Error("Unknown bucket");
    return {
      async createSignedUrl(path: string, seconds: number) {
        if (!validPhoto(path)) return { data: null, error: new Error("Foto inválida") };
        const expires = Math.floor(Date.now() / 1000) + seconds;
        const signature = new Uint8Array(await crypto.subtle.sign("HMAC", signingKey, claims(path, expires)));
        const token = Array.from(signature, (byte) => byte.toString(16).padStart(2, "0")).join("");
        const url = new URLSearchParams({ path, expires: String(expires), token });
        return { data: { signedUrl: "/photos?" + url }, error: null };
      },
      async upload(path: string, bytes: Uint8Array, options: { contentType: string; upsert: boolean }) {
        try {
          if (!validPhoto(path) || path.includes("/") || options.contentType !== fileType(path) || options.upsert) {
            throw new Error("Foto inválida");
          }
          await Deno.writeFile(photos + "/" + path, bytes, { createNew: true, mode: 0o600 });
          return { error: null };
        } catch (error) {
          return { error };
        }
      },
    };
  },
};

const postgrest = new PostgrestClient(Deno.env.get("GLORIETA_POSTGREST") ?? "http://glorieta-rest:3000");
Object.assign(globalThis, {
  glorietaRootsDb: {
    from: postgrest.from.bind(postgrest),
    rpc: postgrest.rpc.bind(postgrest),
    storage,
  },
});

const routes = new Map([
  ["/functions/v1/glorieta-api", (await import("../supabase/functions/glorieta-api/index.ts")).handle],
  ["/functions/v1/glorieta-monitor", (await import("../supabase/functions/glorieta-monitor/index.ts")).handle],
  ["/functions/v1/glorieta-remito", (await import("../supabase/functions/glorieta-remito/index.ts")).handle],
  ["/functions/v1/glorieta-pedido", (await import("../supabase/functions/glorieta-pedido/index.ts")).handle],
]);
const staticFiles = new Set([
  "index.html", "monitor.html", "remito.html", "cloud.js", "monitor-cart.js", "pedidos.js",
  "remitos.js", "visual-match.js", "style.css", "favicon.svg", "manifest.webmanifest",
  "monitor.webmanifest", "glorieta-icon-180.png", "glorieta-icon-192.png", "glorieta-icon-512.png",
]);

Deno.serve({ port: 8080 }, async (req) => {
  const url = new URL(req.url);
  const handle = routes.get(url.pathname);
  if (handle) return handle(req);
  if (req.method !== "GET" && req.method !== "HEAD") return new Response(null, { status: 405 });
  if (url.pathname === "/photos") {
    const path = url.searchParams.get("path") ?? "";
    const expires = Number(url.searchParams.get("expires"));
    const token = url.searchParams.get("token") ?? "";
    if (!validPhoto(path) || !Number.isSafeInteger(expires) || expires <= Date.now() / 1000 || !/^[a-f0-9]{64}$/.test(token)) {
      return new Response(null, { status: 403 });
    }
    const signature = Uint8Array.from(token.match(/../g)!, (byte) => parseInt(byte, 16));
    if (!await crypto.subtle.verify("HMAC", signingKey, signature, claims(path, expires))) {
      return new Response(null, { status: 403 });
    }
    return serveFile(photos + "/" + path, req.method, "private, no-store");
  }
  const file = url.pathname === "/" ? "index.html" : url.pathname.slice(1);
  return staticFiles.has(file)
    ? serveFile("/app/" + file, req.method, "no-cache")
    : new Response(null, { status: 404 });
});

async function serveFile(path: string, method: string, cache: string) {
  try {
    const info = await Deno.stat(path);
    if (!info.isFile) return new Response(null, { status: 404 });
    const file = method === "HEAD" ? null : (await Deno.open(path)).readable;
    return new Response(file, {
      headers: {
        "content-type": fileType(path) ?? "application/octet-stream",
        "content-length": String(info.size),
        "cache-control": cache,
        "x-content-type-options": "nosniff",
      },
    });
  } catch (error) {
    if (error instanceof Deno.errors.NotFound) return new Response(null, { status: 404 });
    console.error("File read failed", error instanceof Error ? error.name : "unknown");
    return new Response(null, { status: 500 });
  }
}
