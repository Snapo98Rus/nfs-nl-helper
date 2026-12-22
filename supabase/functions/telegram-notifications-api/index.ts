const corsHeaders = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "content-type, x-telegram-init-data",
  "access-control-allow-methods": "GET, POST, OPTIONS",
  "access-control-max-age": "86400",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "content-type": "application/json; charset=utf-8" },
  });

const encoder = new TextEncoder();
const MAX_INIT_DATA_AGE_SECONDS = 24 * 60 * 60;
const SETTINGS_FIELDS = [
  "timezone",
  "ticket_notifications_enabled",
  "ticket_each_warning_minutes",
  "ticket_full_warning_minutes",
  "ticket_dnd_enabled",
  "ticket_dnd_start",
  "ticket_dnd_end",
  "store_notifications_enabled",
  "store_window_start",
  "store_window_end",
] as const;

type SettingsField = typeof SETTINGS_FIELDS[number];

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function hexToBytes(value: string): Uint8Array {
  const bytes = new Uint8Array(value.length / 2);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = Number.parseInt(value.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

function safeEqualHex(a: string, b: string): boolean {
  if (!/^[0-9a-f]{64}$/i.test(a) || !/^[0-9a-f]{64}$/i.test(b)) return false;
  const left = hexToBytes(a.toLowerCase());
  const right = hexToBytes(b.toLowerCase());
  let difference = 0;
  for (let i = 0; i < left.length; i++) difference |= left[i] ^ right[i];
  return difference === 0;
}

async function hmacSha256(keyBytes: Uint8Array, message: string): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey(
    "raw",
    keyBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  return new Uint8Array(await crypto.subtle.sign("HMAC", key, encoder.encode(message)));
}

async function verifyTelegramInitData(raw: string): Promise<{ id: string }> {
  const token = Deno.env.get("TELEGRAM_BOT_TOKEN");
  if (!token) throw new Error("telegram_token_not_configured");
  if (!raw || raw.length > 16_384) throw new Error("invalid_init_data");

  const params = new URLSearchParams(raw);
  const entries = Array.from(params.entries());
  if (new Set(entries.map(([key]) => key)).size !== entries.length) {
    throw new Error("duplicate_init_data_field");
  }
  const hashes = params.getAll("hash");
  const authDates = params.getAll("auth_date");
  const users = params.getAll("user");
  if (hashes.length !== 1 || authDates.length !== 1 || users.length !== 1) {
    throw new Error("invalid_init_data_fields");
  }

  const suppliedHash = hashes[0];
  if (!/^[0-9a-f]{64}$/i.test(suppliedHash)) throw new Error("invalid_init_data_hash");

  const authDate = Number(authDates[0]);
  const nowSeconds = Math.floor(Date.now() / 1000);
  if (!Number.isSafeInteger(authDate) || authDate > nowSeconds + 60 ||
      nowSeconds - authDate > MAX_INIT_DATA_AGE_SECONDS) {
    throw new Error("init_data_expired");
  }

  const checkString = entries
    .filter(([key]) => key !== "hash")
    .sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
    .map(([key, value]) => `${key}=${value}`)
    .join("\n");

  // Telegram Mini Apps: secret_key = HMAC_SHA256(key="WebAppData", message=bot_token)
  const secretKey = await hmacSha256(encoder.encode("WebAppData"), token);
  const calculatedHash = bytesToHex(await hmacSha256(secretKey, checkString));
  if (!safeEqualHex(calculatedHash, suppliedHash)) throw new Error("invalid_init_data_signature");

  let user: Record<string, unknown>;
  try {
    user = JSON.parse(users[0]);
  } catch {
    throw new Error("invalid_init_data_user");
  }
  if ((typeof user.id !== "number" && typeof user.id !== "string") ||
      !/^\d{1,20}$/.test(String(user.id))) {
    throw new Error("invalid_init_data_user_id");
  }
  return { id: String(user.id) };
}

function getServerConfig() {
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("supabase_server_credentials_not_configured");
  return { url: url.replace(/\/$/, ""), key };
}

async function dbRequest(path: string, method = "GET", body?: unknown, prefer?: string) {
  const { url, key } = getServerConfig();
  const headers: Record<string, string> = {
    apikey: key,
    authorization: `Bearer ${key}`,
    "content-type": "application/json",
  };
  if (prefer) headers.prefer = prefer;
  const response = await fetch(`${url}/rest/v1/${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const raw = await response.text();
  let data: unknown = null;
  if (raw) {
    try { data = JSON.parse(raw); } catch { data = raw; }
  }
  if (!response.ok) {
    const message = typeof data === "object" && data !== null && "message" in data
      ? String((data as { message: unknown }).message)
      : `database_http_${response.status}`;
    console.error("Notification API database request failed", response.status, message.slice(0, 300));
    const safeRpcErrors = new Set([
      "invalid_ticket_counts", "invalid_minutes_until_next", "ticket_state_not_initialized",
      "no_tickets_available", "ticket_maximum_not_initialized", "ticket_recovery_not_running",
      "ticket_timer_not_initialized", "ticket_due_already",
    ]);
    if (safeRpcErrors.has(message)) throw new Error(message);
    throw new Error("database_request_failed");
  }
  return data;
}

async function ensureRegistered(telegramUserId: string): Promise<void> {
  const rows = await dbRequest(
    `telegram_notification_users?select=telegram_user_id&telegram_user_id=eq.${encodeURIComponent(telegramUserId)}&limit=1`,
  );
  if (!Array.isArray(rows) || rows.length !== 1) throw new Error("telegram_bot_start_required");
}

async function getSettings(telegramUserId: string) {
  const query = `telegram_notification_settings?select=*&telegram_user_id=eq.${encodeURIComponent(telegramUserId)}&limit=1`;
  const rows = await dbRequest(query);
  if (Array.isArray(rows) && rows.length) return rows[0];

  const inserted = await dbRequest(
    "telegram_notification_settings?on_conflict=telegram_user_id",
    "POST",
    { telegram_user_id: telegramUserId },
    "resolution=merge-duplicates,return=representation",
  );
  return Array.isArray(inserted) ? inserted[0] : inserted;
}

async function getTicketState(telegramUserId: string) {
  const rows = await dbRequest(
    `telegram_ticket_state?select=*&telegram_user_id=eq.${encodeURIComponent(telegramUserId)}&limit=1`,
  );
  return Array.isArray(rows) && rows.length ? rows[0] : null;
}

function isBoolean(value: unknown): value is boolean {
  return typeof value === "boolean";
}

function validateTime(value: unknown): boolean {
  return typeof value === "string" && /^(?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d)?$/.test(value);
}

function validateSettingsPatch(input: unknown, current: Record<string, unknown>) {
  if (!input || typeof input !== "object" || Array.isArray(input)) {
    throw new Error("invalid_settings_payload");
  }
  const patch = input as Record<string, unknown>;
  const allowed = new Set<string>(SETTINGS_FIELDS);
  for (const key of Object.keys(patch)) {
    if (!allowed.has(key)) throw new Error("unknown_settings_field");
  }

  const merged: Record<string, unknown> = { ...current };
  for (const field of SETTINGS_FIELDS) {
    if (Object.prototype.hasOwnProperty.call(patch, field)) merged[field] = patch[field];
  }

  if (typeof merged.timezone !== "string" || merged.timezone.length < 1 || merged.timezone.length > 100) {
    throw new Error("invalid_timezone");
  }
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: merged.timezone }).format(new Date());
  } catch {
    throw new Error("invalid_timezone");
  }

  for (const field of [
    "ticket_notifications_enabled",
    "ticket_dnd_enabled",
    "store_notifications_enabled",
  ] as const) {
    if (!isBoolean(merged[field])) throw new Error("invalid_boolean_setting");
  }

  for (const field of ["ticket_each_warning_minutes", "ticket_full_warning_minutes"] as const) {
    const value = merged[field];
    if (value !== null && value !== undefined &&
        (!Number.isInteger(value) || Number(value) < 0 || Number(value) > 180)) {
      throw new Error("invalid_warning_minutes");
    }
  }

  for (const field of ["ticket_dnd_start", "ticket_dnd_end", "store_window_start", "store_window_end"] as const) {
    const value = merged[field];
    if (value !== null && value !== undefined && !validateTime(value)) {
      throw new Error("invalid_time_window");
    }
  }

  const dndStart = merged.ticket_dnd_start;
  const dndEnd = merged.ticket_dnd_end;
  const dndHasAny = dndStart !== null && dndStart !== undefined || dndEnd !== null && dndEnd !== undefined;
  if (merged.ticket_dnd_enabled === true &&
      (!validateTime(dndStart) || !validateTime(dndEnd) || dndStart === dndEnd)) {
    throw new Error("ticket_dnd_window_required");
  }
  if (merged.ticket_dnd_enabled !== true && dndHasAny &&
      (!validateTime(dndStart) || !validateTime(dndEnd) || dndStart === dndEnd)) {
    throw new Error("ticket_dnd_window_required");
  }

  const storeStart = merged.store_window_start;
  const storeEnd = merged.store_window_end;
  const storeHasAny = storeStart !== null && storeStart !== undefined || storeEnd !== null && storeEnd !== undefined;
  if (storeHasAny &&
      (!validateTime(storeStart) || !validateTime(storeEnd) || storeStart === storeEnd)) {
    throw new Error("store_window_required");
  }

  const result: Record<string, unknown> = { updated_at: new Date().toISOString() };
  for (const field of SETTINGS_FIELDS) {
    if (Object.prototype.hasOwnProperty.call(patch, field)) result[field] = patch[field];
  }
  return result;
}

async function readJsonBody(req: Request): Promise<Record<string, unknown>> {
  const raw = await req.text();
  if (raw.length > 32_768) throw new Error("request_body_too_large");
  let value: unknown;
  try { value = raw ? JSON.parse(raw) : {}; } catch { throw new Error("invalid_json"); }
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("invalid_json_object");
  }
  return value as Record<string, unknown>;
}

async function callRpc(name: string, args: Record<string, unknown>) {
  return await dbRequest(`rpc/${name}`, "POST", args);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });

  const url = new URL(req.url);
  const path = url.pathname.replace(/\/$/, "").split("/").pop() || "";

  if (req.method === "GET" && path === "health") {
    return json({ ok: true, service: "telegram-notifications-api" });
  }
  if (req.method !== "GET" && req.method !== "POST") {
    return json({ ok: false, error: "method_not_allowed" }, 405);
  }

  try {
    const initData = req.headers.get("x-telegram-init-data") || "";
    const telegramUser = await verifyTelegramInitData(initData);
    await ensureRegistered(telegramUser.id);

    if (path === "settings" && req.method === "GET") {
      return json({ ok: true, settings: await getSettings(telegramUser.id) });
    }

    if (path === "settings" && req.method === "POST") {
      const current = await getSettings(telegramUser.id);
      const patch = validateSettingsPatch(await readJsonBody(req), current);
      const rows = await dbRequest(
        `telegram_notification_settings?on_conflict=telegram_user_id&telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}`,
        "POST",
        { telegram_user_id: telegramUser.id, ...patch },
        "resolution=merge-duplicates,return=representation",
      );
      if (patch.ticket_notifications_enabled === false) {
        await dbRequest(
          `telegram_notification_deliveries?telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}&category=in.(ticket_cycle_started,ticket_restored_warning,ticket_full_warning)&status=in.(queued,failed)`,
          "DELETE",
          undefined,
          "return=minimal",
        );
      }
      if (patch.store_notifications_enabled === false) {
        await dbRequest(
          `telegram_notification_deliveries?telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}&category=eq.store_update&status=in.(queued,failed)`,
          "DELETE",
          undefined,
          "return=minimal",
        );
      }
      if (patch.ticket_dnd_enabled !== undefined ||
          patch.ticket_dnd_start !== undefined ||
          patch.ticket_dnd_end !== undefined) {
        await dbRequest(
          `telegram_notification_deliveries?telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}&category=in.(ticket_cycle_started,ticket_restored_warning,ticket_full_warning)&status=in.(queued,failed)`,
          "PATCH",
          { next_attempt_at: new Date().toISOString(), updated_at: new Date().toISOString() },
          "return=minimal",
        );
      }
      return json({ ok: true, settings: Array.isArray(rows) ? rows[0] : rows });
    }


    if (path === "events-snapshot" && req.method === "POST") {
      const body = await readJsonBody(req);
      const carId = body.car_id;
      const eventId = body.event_id;
      const carName = body.car_name;
      const eventName = body.event_name;
      const isActive = body.is_active;
      const snapshot = body.snapshot;
      if (typeof carId !== "string" || !carId.trim() || carId.length > 160 ||
          typeof eventId !== "string" || !eventId.trim() || eventId.length > 160 ||
          typeof carName !== "string" || !carName.trim() || carName.length > 160 ||
          typeof eventName !== "string" || !eventName.trim() || eventName.length > 160 ||
          typeof isActive !== "boolean" || !snapshot || typeof snapshot !== "object" || Array.isArray(snapshot)) {
        return json({ ok: false, error: "invalid_event_snapshot" }, 400);
      }
      const message = (snapshot as Record<string, unknown>).message;
      if (isActive && (typeof message !== "string" || !message.trim() || message.length > 3500)) {
        return json({ ok: false, error: "invalid_event_snapshot_message" }, 400);
      }
      const rows = await dbRequest(
        "telegram_notification_event_snapshots?on_conflict=telegram_user_id,car_id,event_id",
        "POST",
        {
          telegram_user_id: telegramUser.id,
          car_id: carId,
          event_id: eventId,
          car_name: carName,
          event_name: eventName,
          snapshot,
          is_active: isActive,
          calculated_at: new Date().toISOString(),
          updated_at: new Date().toISOString(),
        },
        "resolution=merge-duplicates,return=representation",
      );
      return json({ ok: true, snapshot: Array.isArray(rows) ? rows[0] : rows });
    }


    if (path === "event-state" && req.method === "GET") {
      const carId = url.searchParams.get("car_id") || "";
      const eventId = url.searchParams.get("event_id") || "";
      if (!carId.trim() || carId.length > 160 || !eventId.trim() || eventId.length > 160) {
        return json({ ok: false, error: "invalid_event_identity" }, 400);
      }
      const rows = await dbRequest(
        `telegram_event_notification_state?select=*&telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}&car_id=eq.${encodeURIComponent(carId)}&event_id=eq.${encodeURIComponent(eventId)}&limit=1`,
      );
      return json({ ok: true, event: Array.isArray(rows) && rows.length ? rows[0] : null });
    }

    if (path === "event-state" && req.method === "POST") {
      const body = await readJsonBody(req);
      const carId = body.car_id, eventId = body.event_id;
      const startedAt = body.event_started_at;
      const days = body.event_days;
      if (typeof carId !== "string" || !carId.trim() || carId.length > 160 ||
          typeof eventId !== "string" || !eventId.trim() || eventId.length > 160 ||
          (startedAt !== null && (typeof startedAt !== "string" || !Number.isFinite(Date.parse(startedAt)))) ||
          ![5, 6, 7].includes(days)) {
        return json({ ok: false, error: "invalid_event_schedule" }, 400);
      }
      const existing = await dbRequest(
        `telegram_event_notification_state?select=event_started_at,last_notified_day&telegram_user_id=eq.${encodeURIComponent(telegramUser.id)}&car_id=eq.${encodeURIComponent(carId)}&event_id=eq.${encodeURIComponent(eventId)}&limit=1`,
      );
      const previous = Array.isArray(existing) && existing.length ? existing[0] : null;
      const previousStart = previous?.event_started_at ? Date.parse(String(previous.event_started_at)) : null;
      const nextStart = startedAt ? Date.parse(startedAt) : null;
      const changed = previousStart !== nextStart;
      const rows = await dbRequest(
        "telegram_event_notification_state?on_conflict=telegram_user_id,car_id,event_id",
        "POST",
        {
          telegram_user_id: telegramUser.id, car_id: carId, event_id: eventId,
          event_started_at: startedAt, event_days: days,
          last_notified_day: changed ? 0 : (previous?.last_notified_day || 0),
          updated_at: new Date().toISOString()
        },
        "resolution=merge-duplicates,return=representation",
      );
      return json({ ok: true, event: Array.isArray(rows) ? rows[0] : rows });
    }

    if (path === "event-tickets-sync" && req.method === "POST") {
      const body = await readJsonBody(req);
      const { car_id: carId, event_id: eventId, current_tickets: current, max_tickets: maximum } = body;
      const hasSeconds = Object.prototype.hasOwnProperty.call(body, "seconds_until_next");
      const legacyMinutes = body.minutes_until_next;
      const secondsUntilNext = hasSeconds
        ? body.seconds_until_next
        : legacyMinutes === undefined || legacyMinutes === null
          ? null
          : Number(legacyMinutes) * 60;
      if (typeof carId !== "string" || !carId.trim() || carId.length > 160 ||
          typeof eventId !== "string" || !eventId.trim() || eventId.length > 160 ||
          !Number.isInteger(current) || !Number.isInteger(maximum) ||
          current < 0 || maximum < 1 || current > maximum ||
          (hasSeconds && legacyMinutes !== undefined) ||
          (secondsUntilNext !== null && (!Number.isInteger(secondsUntilNext) || secondsUntilNext < 0 || secondsUntilNext > 3300))) {
        return json({ ok: false, error: "invalid_ticket_counts" }, 400);
      }
      const tickets = await callRpc("notification_sync_event_ticket_state_seconds", {
        p_telegram_user_id: telegramUser.id, p_car_id: carId, p_event_id: eventId,
        p_current_tickets: current, p_max_tickets: maximum, p_seconds_until_next: secondsUntilNext
      });
      return json({ ok: true, tickets });
    }

    if (path === "event-tickets-spend" && req.method === "POST") {
      const body = await readJsonBody(req);
      if (typeof body.car_id !== "string" || typeof body.event_id !== "string" ||
          !body.car_id.trim() || !body.event_id.trim()) return json({ ok: false, error: "invalid_event_identity" }, 400);
      const tickets = await callRpc("notification_spend_event_ticket", {
        p_telegram_user_id: telegramUser.id, p_car_id: body.car_id, p_event_id: body.event_id, p_source: "app"
      });
      return json({ ok: true, tickets });
    }

    if (path === "event-tickets-accelerate" && req.method === "POST") {
      const body = await readJsonBody(req);
      if (typeof body.car_id !== "string" || typeof body.event_id !== "string" ||
          !body.car_id.trim() || !body.event_id.trim()) return json({ ok: false, error: "invalid_event_identity" }, 400);
      const tickets = await callRpc("notification_accelerate_event_ticket", {
        p_telegram_user_id: telegramUser.id, p_car_id: body.car_id, p_event_id: body.event_id
      });
      return json({ ok: true, tickets, acceleration: "remaining_time_reduced_by_25_percent" });
    }

    if (path === "tickets" && req.method === "GET") {
      return json({ ok: true, tickets: await getTicketState(telegramUser.id) });
    }

    if (path === "tickets-sync" && req.method === "POST") {
      const body = await readJsonBody(req);
      const current = body.current_tickets;
      const maximum = body.max_tickets;
      const minutes = body.minutes_until_next;
      if (!Number.isInteger(current) || !Number.isInteger(maximum) ||
          Number(current) < 0 || Number(maximum) < 1 || Number(current) > Number(maximum)) {
        return json({ ok: false, error: "invalid_ticket_counts" }, 400);
      }
      if (minutes !== undefined && minutes !== null &&
          (!Number.isInteger(minutes) || Number(minutes) < 0 || Number(minutes) > 55)) {
        return json({ ok: false, error: "invalid_minutes_until_next" }, 400);
      }
      const tickets = await callRpc("notification_sync_ticket_state", {
        p_telegram_user_id: telegramUser.id,
        p_current_tickets: current,
        p_max_tickets: maximum,
        p_minutes_until_next: minutes ?? null,
      });
      return json({ ok: true, tickets });
    }

    if (path === "tickets-spend" && req.method === "POST") {
      const body = await readJsonBody(req);
      if (Object.keys(body).length) return json({ ok: false, error: "empty_body_expected" }, 400);
      const tickets = await callRpc("notification_spend_ticket", {
        p_telegram_user_id: telegramUser.id,
        p_source: "app",
      });
      return json({ ok: true, tickets });
    }

    if (path === "tickets-accelerate" && req.method === "POST") {
      const body = await readJsonBody(req);
      if (Object.keys(body).length) return json({ ok: false, error: "empty_body_expected" }, 400);
      const tickets = await callRpc("notification_accelerate_ticket", {
        p_telegram_user_id: telegramUser.id,
        p_source: "app",
      });
      return json({ ok: true, tickets, acceleration: "remaining_time_reduced_by_25_percent" });
    }

    return json({ ok: false, error: "not_found" }, 404);
  } catch (error) {
    const message = error instanceof Error ? error.message : "unknown_error";
    const authErrors = new Set([
      "invalid_init_data", "invalid_init_data_fields", "invalid_init_data_hash",
      "init_data_expired", "invalid_init_data_signature", "invalid_init_data_user",
      "invalid_init_data_user_id", "duplicate_init_data_field", "telegram_bot_start_required",
    ]);
    if (authErrors.has(message)) return json({ ok: false, error: message }, 401);

    const clientErrors = new Set([
      "invalid_settings_payload", "unknown_settings_field", "invalid_timezone",
      "invalid_boolean_setting", "invalid_warning_minutes", "invalid_time_window",
      "ticket_dnd_window_required", "store_window_required", "request_body_too_large",
      "invalid_json", "invalid_json_object", "invalid_event_snapshot", "invalid_event_snapshot_message", "ticket_state_not_initialized",
      "no_tickets_available", "ticket_maximum_not_initialized", "ticket_recovery_not_running",
      "ticket_timer_not_initialized", "ticket_due_already", "invalid_ticket_counts",
      "invalid_minutes_until_next", "empty_body_expected",
    ]);
    if (clientErrors.has(message)) return json({ ok: false, error: message }, 400);

    console.error("Telegram notifications API error", message);
    return json({ ok: false, error: "internal_error" }, 500);
  }
});
