/**
 * submitParentalConsent — custom consent token only (no student JWT).
 * POST — guardian fields + confirmations → { success: true } after commit.
 *
 * INTERIM: server issues soft verification_reference until Kgodisho design lands.
 */
import {
  TOKEN_HEX_RE,
  cleanText,
  clientIp,
  corsHeaders,
  genericError,
  issueInterimVerificationRef,
  json,
  originAllowed,
  rateLimit,
  sha256Hex,
  svc,
} from "../_shared/parental-consent.ts";

const RELATIONSHIPS = new Set([
  "parent",
  "legal_guardian",
  "other_authorised",
]);

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");

  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders(origin) });
  }
  if (req.method !== "POST") {
    return genericError(405, origin, "Method not allowed");
  }
  if (!originAllowed(origin)) {
    return genericError(403, origin, "Origin not allowed");
  }

  const ip = clientIp(req);
  if (!rateLimit(`submit-ip:${ip}`, 10, 60 * 1000)) {
    return genericError(429, origin, "Too many requests. Please wait before trying again.");
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return genericError(400, origin, "Invalid request.");
  }

  const token = String(body.token ?? "").trim().toLowerCase();
  if (!TOKEN_HEX_RE.test(token)) {
    return genericError(401, origin, "Session expired or invalid.");
  }

  const confirmations = (body.confirmations ?? {}) as Record<string, unknown>;
  if (
    confirmations.authority !== true ||
    confirmations.declaration_read !== true ||
    confirmations.voluntary !== true
  ) {
    return genericError(422, origin, "All confirmations are required.");
  }

  const guardian_first_name = cleanText(body.guardian_first_name, 100);
  const guardian_last_name = cleanText(body.guardian_last_name, 100);
  const relationship = cleanText(body.relationship, 40);
  const email = cleanText(body.email, 254).toLowerCase();
  const phone = cleanText(body.phone, 32);
  const signature_name = cleanText(body.signature_name, 200);
  const consent_version = cleanText(body.consent_version, 64);

  if (
    !guardian_first_name ||
    !guardian_last_name ||
    !RELATIONSHIPS.has(relationship) ||
    !email.includes("@") ||
    phone.replace(/\D/g, "").length < 10 ||
    signature_name.length < 2 ||
    !consent_version
  ) {
    return genericError(422, origin, "Invalid fields.");
  }

  try {
    const client = svc();
    const tokenHash = await sha256Hex(token);

    const { data: declRows, error: declErr } = await client.rpc(
      "qc_parental_consent_declaration",
    );
    if (declErr || !declRows?.length) {
      return genericError(500, origin, "Request could not be completed.");
    }
    const decl = Array.isArray(declRows) ? declRows[0] : declRows;
    if (consent_version !== decl.consent_version) {
      return genericError(422, origin, "Invalid consent version.");
    }

    const verification_reference = await issueInterimVerificationRef({
      email,
      phone,
      signature: signature_name,
    });

    const { data: ok, error: rpcErr } = await client.rpc(
      "qc_submit_parental_consent",
      {
        p_token_hash: tokenHash,
        p_guardian_first_name: guardian_first_name,
        p_guardian_last_name: guardian_last_name,
        p_relationship: relationship,
        p_email: email,
        p_phone: phone,
        p_signature_name: signature_name,
        p_consent_version: consent_version,
        p_declaration_snapshot: decl.declaration,
        p_verification_reference: verification_reference,
      },
    );

    if (rpcErr) {
      const msg = String(rpcErr.message || "");
      if (msg.includes("invalid_token") || msg.includes("not_eligible")) {
        return genericError(401, origin, "Session expired or invalid.");
      }
      if (msg.includes("verification_required")) {
        return genericError(
          422,
          origin,
          "Guardian verification is required before consent can be approved.",
          { code: "verification_required" },
        );
      }
      if (
        msg.includes("invalid_consent_version") ||
        msg.includes("invalid_fields") ||
        msg.includes("invalid_relationship")
      ) {
        return genericError(422, origin, "Invalid fields.");
      }
      return genericError(400, origin, "Request could not be completed.");
    }

    if (ok !== true) {
      return genericError(400, origin, "Request could not be completed.");
    }

    return json({ success: true }, 200, origin);
  } catch {
    return genericError(500, origin, "Request could not be completed.");
  }
});
