// sq8-voice-token: a short-lived LiveKit access token for the caller's group
// voice room. Pure logic and the request handler, with the network and the
// environment passed in, so the tests run without Supabase or LiveKit.
//
// Order: the caller's Supabase session (401), the request (400), the LiveKit
// secrets (503, "voice isn't set up"), squad membership under the caller's own
// row level security (403), an optional profile name, then a token for exactly
// one audio-only room.

/** Seconds a token lives. The app asks again before it runs out. */
export const TOKEN_TTL_SECONDS = 60 * 60;
/** Allowance for a phone clock that runs a little ahead of LiveKit's. */
export const CLOCK_SKEW_SECONDS = 30;

export type Env = (name: string) => string | undefined;
export type Fetch = (input: string, init?: RequestInit) => Promise<Response>;

export interface Deps {
  env: Env;
  fetch: Fetch;
  /** Seconds since the epoch. */
  now: () => number;
}

const jsonHeaders = { "content-type": "application/json" };

export function reply(status: number, body: Record<string, unknown>): Response {
  return new Response(JSON.stringify(body), { status, headers: jsonHeaders });
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** One room per group. LiveKit room names allow letters, digits, "-" and "_". */
export function roomFor(squadId: string): string {
  return `sq8-${squadId.toLowerCase()}`;
}

export function missingLiveKitSecrets(env: Env): string[] {
  return ["LIVEKIT_URL", "LIVEKIT_API_KEY", "LIVEKIT_API_SECRET"].filter((name) => !(env(name) ?? "").trim());
}

function base64url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function base64urlJSON(value: unknown): string {
  return base64url(new TextEncoder().encode(JSON.stringify(value)));
}

export interface LiveKitVideoGrant {
  roomJoin: true;
  room: string;
  canPublish: true;
  canSubscribe: true;
  canPublishData: false;
  canPublishSources: ["microphone"];
}

export interface LiveKitClaims {
  iss: string;
  sub: string;
  name?: string;
  nbf: number;
  iat: number;
  exp: number;
  video: LiveKitVideoGrant;
}

export function claimsFor(userId: string, squadId: string, now: number, name?: string, apiKey = ""): LiveKitClaims {
  const identity = userId.toLowerCase();
  const claims: LiveKitClaims = {
    iss: apiKey,
    sub: identity,
    nbf: now - CLOCK_SKEW_SECONDS,
    iat: now - CLOCK_SKEW_SECONDS,
    exp: now + TOKEN_TTL_SECONDS,
    video: {
      roomJoin: true,
      room: roomFor(squadId),
      canPublish: true,
      canSubscribe: true,
      canPublishData: false,
      canPublishSources: ["microphone"],
    },
  };
  const trimmed = (name ?? "").trim();
  if (trimmed) claims.name = trimmed;
  return claims;
}

/** HS256 JWT, signed with the LiveKit API secret. */
export async function signLiveKitToken(claims: LiveKitClaims, secret: string): Promise<string> {
  const head = base64urlJSON({ alg: "HS256", typ: "JWT" });
  const body = base64urlJSON(claims);
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${base64url(new Uint8Array(signature))}`;
}

function bearer(request: Request): string | null {
  const header = request.headers.get("Authorization") ?? "";
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  return match ? match[1].trim() : null;
}

/** The caller's user id from Supabase Auth, or null for no or a bad session. */
async function callerId(deps: Deps, url: string, anonKey: string, token: string): Promise<string | null> {
  const response = await deps.fetch(`${url}/auth/v1/user`, {
    headers: { apikey: anonKey, Authorization: `Bearer ${token}` },
  });
  if (!response.ok) return null;
  const user = await response.json().catch(() => null);
  return user && typeof user.id === "string" && UUID.test(user.id) ? user.id : null;
}

type Membership = "member" | "not_member" | "unknown";

/** Reads the caller's own sq8_squad_members row with the caller's token, so
 *  row level security (sq8_members_select) decides; no service role. */
async function membership(deps: Deps, url: string, anonKey: string, token: string, squadId: string, userId: string): Promise<Membership> {
  const query = new URLSearchParams({
    select: "user_id",
    squad_id: `eq.${squadId}`,
    user_id: `eq.${userId}`,
    limit: "1",
  });
  const response = await deps.fetch(`${url}/rest/v1/sq8_squad_members?${query}`, {
    headers: { apikey: anonKey, Authorization: `Bearer ${token}`, Accept: "application/json" },
  });
  if (!response.ok) return "unknown";
  const rows = await response.json().catch(() => null);
  if (!Array.isArray(rows)) return "unknown";
  return rows.length > 0 ? "member" : "not_member";
}

/** Display name from the caller's own profile. A failed or blank read is omitted. */
async function displayName(deps: Deps, url: string, anonKey: string, token: string, userId: string): Promise<string | undefined> {
  const query = new URLSearchParams({
    select: "display_name",
    id: `eq.${userId}`,
    limit: "1",
  });
  try {
    const response = await deps.fetch(`${url}/rest/v1/sq8_profiles?${query}`, {
      headers: { apikey: anonKey, Authorization: `Bearer ${token}`, Accept: "application/json" },
    });
    if (!response.ok) return undefined;
    const rows = await response.json().catch(() => null);
    if (!Array.isArray(rows) || rows.length === 0) return undefined;
    const name = rows[0] && typeof rows[0].display_name === "string" ? rows[0].display_name.trim() : "";
    return name || undefined;
  } catch {
    return undefined;
  }
}

export async function handle(request: Request, deps: Deps): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, { status: 204 });
  if (request.method !== "POST") return reply(405, { ok: false, reason: "method_not_allowed" });

  const url = (deps.env("SUPABASE_URL") ?? "").replace(/\/+$/, "");
  const anonKey = deps.env("SUPABASE_ANON_KEY") ?? "";
  const token = bearer(request);
  if (!token) return reply(401, { ok: false, reason: "signed_out" });
  if (!url || !anonKey) return reply(503, { ok: false, reason: "voice_not_configured" });

  const rawUserId = await callerId(deps, url, anonKey, token);
  if (!rawUserId) return reply(401, { ok: false, reason: "signed_out" });
  const userId = rawUserId.toLowerCase();

  const body = await request.json().catch(() => null);
  const squadId = body && typeof body.squad_id === "string" ? body.squad_id.trim() : "";
  if (!UUID.test(squadId)) return reply(400, { ok: false, reason: "bad_squad_id" });

  // Honest "not set up": never a token, never a pretend room. Before any DB read.
  if (missingLiveKitSecrets(deps.env).length > 0) {
    return reply(503, { ok: false, reason: "voice_not_configured" });
  }

  const member = await membership(deps, url, anonKey, token, squadId, userId);
  if (member === "not_member") return reply(403, { ok: false, reason: "not_a_member" });
  if (member === "unknown") return reply(502, { ok: false, reason: "membership_unreadable" });

  const now = Math.floor(deps.now());
  const apiKey = deps.env("LIVEKIT_API_KEY")!.trim();
  const name = await displayName(deps, url, anonKey, token, userId);
  const claims = claimsFor(userId, squadId, now, name, apiKey);
  const livekitToken = await signLiveKitToken(claims, deps.env("LIVEKIT_API_SECRET")!.trim());
  return reply(200, {
    ok: true,
    url: deps.env("LIVEKIT_URL")!.trim(),
    token: livekitToken,
    room: roomFor(squadId),
    identity: userId,
    expires_at: new Date(claims.exp * 1000).toISOString(),
  });
}
