/**
 * Shared helpers for parental consent Edge Functions.
 * Project: icvegtgayxjqtwpyhqpm
 *
 * INTERIM guardian verification: server issues a soft verification reference
 * after field checks. Replace with Kgodisho's approved verification design
 * before live student rollout.
 */

import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";

export const ALLOWED_ORIGINS = [
  "https://www.querycrest.com",
  "https://querycrest.com",
];

export const CONSENT_DESTINATION_BASE =
  "https://www.querycrest.com/account/parental-consent";

export const TOKEN_HEX_RE = /^[0-9a-f]{64}$/;

const NO_STORE = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
};

export function svc(): SupabaseClient {
  return createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
}

export function corsHeaders(origin: string | null): Record<string, string> {
  const allowed =
    origin && ALLOWED_ORIGINS.includes(origin) ? origin : ALLOWED_ORIGINS[0];
  return {
    "Access-Control-Allow-Origin": allowed,
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, origin",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Access-Control-Allow-Credentials": "true",
    ...NO_STORE,
  };
}

export function json(
  body: unknown,
  status = 200,
  origin: string | null = null,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders(origin),
      "Content-Type": "application/json",
    },
  });
}

export function genericError(
  status: number,
  origin: string | null,
  message = "Request could not be completed.",
  extra: Record<string, unknown> = {},
): Response {
  return json({ error: message, ...extra }, status, origin);
}

export function originAllowed(origin: string | null): boolean {
  if (!origin) return true;
  return ALLOWED_ORIGINS.includes(origin);
}

export async function requireDashboardUser(
  req: Request,
  client: SupabaseClient,
): Promise<{ userId: string; email: string } | Response> {
  const origin = req.headers.get("origin");
  let token = req.headers.get("Authorization")?.replace(/^Bearer\s+/i, "").trim();
  if (!token) {
    const cookies = req.headers.get("cookie") ?? "";
    const match = cookies.match(/(?:^|;\s*)access_token=([^;]+)/);
    token = match?.[1]?.trim();
  }
  if (!token) return genericError(401, origin, "Unauthorized");

  const { data: { user }, error } = await client.auth.getUser(token);
  if (error || !user) return genericError(401, origin, "Unauthorized");
  return { userId: user.id, email: user.email ?? "" };
}

export function generateOpaqueToken(): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) =>
    b.toString(16).padStart(2, "0"),
  ).join("");
}

export async function sha256Hex(token: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(token),
  );
  return Array.from(new Uint8Array(digest), (b) =>
    b.toString(16).padStart(2, "0"),
  ).join("");
}

export function cleanText(val: unknown, maxLen = 200): string {
  if (val == null) return "";
  return String(val)
    .replace(/<[^>]*>/g, "")
    .replace(/[\x00-\x08\x0B\x0C\x0E-\x1F]/g, "")
    .trim()
    .slice(0, maxLen);
}

const buckets = new Map<string, { count: number; reset: number }>();

export function rateLimit(
  key: string,
  limit: number,
  windowMs: number,
): boolean {
  const now = Date.now();
  const row = buckets.get(key);
  if (!row || now > row.reset) {
    buckets.set(key, { count: 1, reset: now + windowMs });
    return true;
  }
  if (row.count >= limit) return false;
  row.count += 1;
  return true;
}

export function clientIp(req: Request): string {
  return (
    req.headers.get("x-forwarded-for")?.split(",")[0]?.trim() ||
    req.headers.get("x-real-ip") ||
    "unknown"
  );
}

/**
 * INTERIM soft verification — replace with Kgodisho approved step.
 * Returns a server-issued reference; never trust a client-supplied ref alone.
 */
export async function issueInterimVerificationRef(parts: {
  email: string;
  phone: string;
  signature: string;
}): Promise<string> {
  const material = `${parts.email}|${parts.phone}|${parts.signature}|${Date.now()}`;
  const hash = await sha256Hex(material);
  return `interim:${hash.slice(0, 32)}`;
}
