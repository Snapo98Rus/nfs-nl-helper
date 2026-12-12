import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

function response(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), { status, headers: corsHeaders });
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

async function hmac(keyBytes: Uint8Array, value: string): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey("raw", keyBytes, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(value)));
}

function safeEqualHex(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function verifyTelegramInitData(initData: string, botToken: string) {
  const params = new URLSearchParams(initData);
  const receivedHash = params.get("hash") || "";
  const authDate = Number(params.get("auth_date") || 0);
  const userRaw = params.get("user");
  if (!receivedHash || !/^[a-f0-9]{64}$/i.test(receivedHash) || !userRaw || !Number.isFinite(authDate)) {
    throw new Error("invalid_init_data");
  }
  const now = Math.floor(Date.now() / 1000);
  if (authDate > now + 30 || now - authDate > 86400) throw new Error("expired_init_data");

  params.delete("hash");
  params.delete("signature");
  const checkString = Array.from(params.entries())
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([key, value]) => `${key}=${value}`)
    .join("\n");
  const secretKey = await hmac(new TextEncoder().encode("WebAppData"), botToken);
  const calculatedHash = bytesToHex(await hmac(secretKey, checkString));
  if (!safeEqualHex(calculatedHash.toLowerCase(), receivedHash.toLowerCase())) {
    throw new Error("telegram_signature_invalid");
  }
  const user = JSON.parse(userRaw);
  if (!user || !Number.isSafeInteger(Number(user.id)) || Number(user.id) <= 0) {
    throw new Error("telegram_user_invalid");
  }
  return { telegramUserId: String(user.id), authDate };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return response(405, { error: "method_not_allowed" });

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_PUBLISHABLE_KEY") || Deno.env.get("SUPABASE_ANON_KEY");
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const botToken = Deno.env.get("TELEGRAM_BOT_TOKEN");
    if (!supabaseUrl || !anonKey || !serviceRoleKey || !botToken) {
      return response(503, { error: "server_not_configured" });
    }

    const authorization = req.headers.get("Authorization") || "";
    const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1];
    if (!bearer) return response(401, { error: "missing_auth_session" });

    const userClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: `Bearer ${bearer}` } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: userData, error: userError } = await userClient.auth.getUser(bearer);
    if (userError || !userData.user) return response(401, { error: "invalid_auth_session" });

    const body = await req.json().catch(() => ({}));
    if (typeof body.initData !== "string" || body.initData.length > 8192) {
      return response(400, { error: "invalid_request" });
    }
    const verified = await verifyTelegramInitData(body.initData, botToken);

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { error: mapError } = await adminClient.rpc("register_telegram_identity", {
      p_auth_user_id: userData.user.id,
      p_telegram_user_id: verified.telegramUserId,
    });
    if (mapError) {
      const conflict = mapError.code === "23505" || /already_linked|identity_conflict/.test(mapError.message || "");
      return response(conflict ? 409 : 500, {
        error: conflict ? "profile_already_linked" : "identity_mapping_failed",
        code: mapError.code || null,
      });
    }

    return response(200, {
      ok: true,
      telegramUserId: verified.telegramUserId,
      authUserId: userData.user.id,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "unknown_error";
    const status = message === "invalid_request" ? 400 : 401;
    return response(status, { error: message });
  }
});
