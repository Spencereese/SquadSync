import { assert, assertEquals } from "jsr:@std/assert@1";
import {
  CLOCK_SKEW_SECONDS,
  claimsFor,
  type Deps,
  handle,
  missingLiveKitSecrets,
  roomFor,
  signLiveKitToken,
  TOKEN_TTL_SECONDS,
} from "./voice.ts";

const SQUAD = "11111111-2222-4333-8444-555555555555";
const USER = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
const NOW = 1_800_000_000;
// Test-only values; nothing real.
const TEST_SECRET = "test-secret-not-real";
const TEST_KEY = "testkey";
const TEST_URL = "wss://example.livekit.cloud";
const DISPLAY_NAME = "Spencer";

type Seen = { url: string; auth: string | null }[];

function deps(options: {
  env?: Record<string, string | undefined>;
  user?: string | null;
  rows?: unknown;
  rowsStatus?: number;
  profile?: unknown;
  profileStatus?: number;
  seen?: Seen;
}): Deps {
  const env: Record<string, string | undefined> = {
    SUPABASE_URL: "https://example.supabase.co",
    SUPABASE_ANON_KEY: "anon",
    LIVEKIT_URL: TEST_URL,
    LIVEKIT_API_KEY: TEST_KEY,
    LIVEKIT_API_SECRET: TEST_SECRET,
    ...options.env,
  };
  return {
    env: (name) => env[name],
    now: () => NOW,
    fetch: (input, init) => {
      const headers = new Headers(init?.headers);
      options.seen?.push({ url: input, auth: headers.get("Authorization") });
      if (input.endsWith("/auth/v1/user")) {
        const user = options.user === undefined ? USER : options.user;
        return Promise.resolve(
          user ? Response.json({ id: user }) : Response.json({ msg: "invalid JWT" }, { status: 401 }),
        );
      }
      if (input.includes("/rest/v1/sq8_squad_members?")) {
        return Promise.resolve(Response.json(options.rows ?? [{ user_id: USER }], { status: options.rowsStatus ?? 200 }));
      }
      if (input.includes("/rest/v1/sq8_profiles?")) {
        if (options.profileStatus && options.profileStatus !== 200) {
          return Promise.resolve(Response.json(options.profile ?? { message: "boom" }, { status: options.profileStatus }));
        }
        return Promise.resolve(Response.json(options.profile ?? [{ display_name: DISPLAY_NAME }]));
      }
      return Promise.resolve(new Response("unexpected", { status: 500 }));
    },
  };
}

function post(body: unknown = { squad_id: SQUAD }, auth: string | null = "Bearer user-jwt"): Request {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (auth) headers.Authorization = auth;
  return new Request("https://fn.test/sq8-voice-token", { method: "POST", headers, body: JSON.stringify(body) });
}

function decode(part: string): Record<string, unknown> {
  const padded = part.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((part.length + 3) % 4);
  return JSON.parse(atob(padded));
}

Deno.test("no Authorization header: 401 and nothing is fetched", async () => {
  const seen: Seen = [];
  const response = await handle(post(undefined, null), deps({ seen }));
  assertEquals(response.status, 401);
  assertEquals(await response.json(), { ok: false, reason: "signed_out" });
  assertEquals(seen.length, 0);
});

Deno.test("a session Supabase Auth rejects: 401", async () => {
  const response = await handle(post(), deps({ user: null }));
  assertEquals(response.status, 401);
  assertEquals((await response.json()).reason, "signed_out");
});

Deno.test("the LiveKit secrets missing: 503 voice_not_configured, no token, no membership or profile read", async () => {
  for (const env of [
    { LIVEKIT_URL: undefined, LIVEKIT_API_KEY: undefined, LIVEKIT_API_SECRET: undefined },
    { LIVEKIT_API_SECRET: undefined },
    { LIVEKIT_API_KEY: "  " },
    { LIVEKIT_URL: "  " },
  ]) {
    const seen: Seen = [];
    const response = await handle(post(), deps({ env, seen }));
    assertEquals(response.status, 503);
    const body = await response.json();
    assertEquals(body, { ok: false, reason: "voice_not_configured" });
    assertEquals("token" in body, false);
    assertEquals(seen.some((s) => s.url.includes("sq8_squad_members")), false);
    assertEquals(seen.some((s) => s.url.includes("sq8_profiles")), false);
  }
});

Deno.test("missingLiveKitSecrets names only what is missing", () => {
  assertEquals(missingLiveKitSecrets(() => undefined), ["LIVEKIT_URL", "LIVEKIT_API_KEY", "LIVEKIT_API_SECRET"]);
  assertEquals(missingLiveKitSecrets((n) => (n === "LIVEKIT_URL" ? "wss://x" : n === "LIVEKIT_API_KEY" ? "k" : undefined)), [
    "LIVEKIT_API_SECRET",
  ]);
});

Deno.test("a squad id that isn't a uuid: 400", async () => {
  for (const body of [{}, { squad_id: "abc" }, { squad_id: 42 }]) {
    const response = await handle(post(body), deps({}));
    assertEquals(response.status, 400);
    assertEquals((await response.json()).reason, "bad_squad_id");
  }
});

Deno.test("not in the squad: 403, read with the caller's own token (row level security)", async () => {
  const seen: Seen = [];
  const response = await handle(post(), deps({ rows: [], seen }));
  assertEquals(response.status, 403);
  assertEquals((await response.json()).reason, "not_a_member");
  const read = seen.find((s) => s.url.includes("sq8_squad_members"))!;
  assertEquals(read.auth, "Bearer user-jwt");
  assert(read.url.includes(`squad_id=eq.${SQUAD}`) && read.url.includes(`user_id=eq.${USER}`));
});

Deno.test("membership can't be read: 502, never a token", async () => {
  const response = await handle(post(), deps({ rowsStatus: 500, rows: { message: "boom" } }));
  assertEquals(response.status, 502);
  const body = await response.json();
  assertEquals(body.reason, "membership_unreadable");
  assertEquals("token" in body, false);
});

Deno.test("a member gets a LiveKit token for exactly this group's room", async () => {
  const seen: Seen = [];
  const response = await handle(post(), deps({ seen }));
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(body.ok, true);
  assertEquals(body.url, TEST_URL);
  assertEquals(body.identity, USER);
  assertEquals(body.room, `sq8-${SQUAD}`);
  assertEquals(body.expires_at, new Date((NOW + TOKEN_TTL_SECONDS) * 1000).toISOString());
  assertEquals("api_key" in body, false);
  const [head, claims, signature] = body.token.split(".");
  assertEquals(decode(head), { alg: "HS256", typ: "JWT" });
  const payload = decode(claims);
  assertEquals(payload.iss, TEST_KEY);
  assertEquals(payload.sub, USER);
  assertEquals(payload.name, DISPLAY_NAME);
  assertEquals(payload.nbf, NOW - CLOCK_SKEW_SECONDS);
  assertEquals(payload.iat, NOW - CLOCK_SKEW_SECONDS);
  assertEquals(payload.exp, NOW + TOKEN_TTL_SECONDS);
  const video = payload.video as Record<string, unknown>;
  assertEquals(video.roomJoin, true);
  assertEquals(video.room, `sq8-${SQUAD}`);
  assertEquals(video.canPublish, true);
  assertEquals(video.canSubscribe, true);
  assertEquals(video.canPublishData, false);
  assertEquals(video.canPublishSources, ["microphone"]);
  assert(signature.length > 20);
  const dumped = JSON.stringify(body);
  assertEquals(dumped.includes(TEST_SECRET), false, "the secret never leaves");
  assertEquals(dumped.includes("LIVEKIT_API_SECRET"), false);
  const profile = seen.find((s) => s.url.includes("sq8_profiles"))!;
  assertEquals(profile.auth, "Bearer user-jwt");
});

Deno.test("an unreadable profile still mints a token, without a name", async () => {
  const response = await handle(post(), deps({ profileStatus: 500, profile: { message: "boom" } }));
  assertEquals(response.status, 200);
  const body = await response.json();
  const payload = decode(body.token.split(".")[1]);
  assertEquals("name" in payload, false);
  assertEquals(payload.sub, USER);
});

Deno.test("a blank profile name is omitted from the token", async () => {
  const response = await handle(post(), deps({ profile: [{ display_name: "   " }] }));
  assertEquals(response.status, 200);
  const payload = decode((await response.json()).token.split(".")[1]);
  assertEquals("name" in payload, false);
});

Deno.test("the caller id is lowercased in the token and the answer", async () => {
  const mixed = USER.toUpperCase();
  const response = await handle(post(), deps({ user: mixed }));
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(body.identity, USER);
  const payload = decode(body.token.split(".")[1]);
  assertEquals(payload.sub, USER);
});

Deno.test("the signature is HS256 over header.payload with the secret", async () => {
  const claims = claimsFor(USER, SQUAD, NOW, DISPLAY_NAME);
  const token = await signLiveKitToken(claims, TEST_SECRET);
  const [head, body, signature] = token.split(".");
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(TEST_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  const raw = Uint8Array.from(atob(signature.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((signature.length + 3) % 4)), (c) => c.charCodeAt(0));
  assert(await crypto.subtle.verify("HMAC", key, raw, new TextEncoder().encode(`${head}.${body}`)));
  const other = await signLiveKitToken(claims, "another-secret");
  assert(other !== token);
});

Deno.test("only POST", async () => {
  const response = await handle(new Request("https://fn.test/x", { method: "GET" }), deps({}));
  assertEquals(response.status, 405);
});

Deno.test("OPTIONS is allowed for CORS preflight", async () => {
  const response = await handle(new Request("https://fn.test/x", { method: "OPTIONS" }), deps({}));
  assertEquals(response.status, 204);
});

Deno.test("room names are lowercase sq8-<uuid>", () => {
  const id = roomFor(SQUAD.toUpperCase());
  assertEquals(id, `sq8-${SQUAD}`);
  assert(/^[a-z0-9_-]{1,64}$/.test(id));
});

Deno.test("claimsFor omits a missing display name", () => {
  const claims = claimsFor(USER, SQUAD, NOW);
  assertEquals("name" in claims, false);
  assertEquals(claims.video.canPublishSources, ["microphone"]);
});
