const corsHeaders = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "content-type, x-notification-worker-secret",
  "access-control-allow-methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "content-type": "application/json; charset=utf-8" },
  });

function getConfig() {
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const token = Deno.env.get("TELEGRAM_BOT_TOKEN");
  if (!url || !key || !token) throw new Error("worker_environment_not_configured");
  return { url: url.replace(/\/$/, ""), key, token };
}

async function rpc(name: string, args: Record<string, unknown> = {}) {
  const { url, key } = getConfig();
  const response = await fetch(`${url}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: {
      apikey: key,
      authorization: `Bearer ${key}`,
      "content-type": "application/json",
    },
    body: JSON.stringify(args),
  });
  const raw = await response.text();
  let data: unknown = null;
  if (raw) {
    try { data = JSON.parse(raw); } catch { data = raw; }
  }
  if (!response.ok) {
    const message = typeof data === "object" && data !== null && "message" in data
      ? String((data as { message: unknown }).message)
      : `rpc_http_${response.status}`;
    console.error("Notifications worker RPC failed", name, response.status, message.slice(0, 300));
    throw new Error("worker_database_operation_failed");
  }
  return data;
}

async function telegramSendMessage(chatId: string, text: string) {
  const { token } = getConfig();
  const response = await fetch(`https://api.telegram.org/bot${token}/sendMessage`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      chat_id: chatId,
      text: text.slice(0, 4096),
      disable_web_page_preview: true,
    }),
  });
  const result = await response.json().catch(() => null);
  if (!response.ok || !result?.ok) {
    const description = typeof result?.description === "string" ? result.description : `HTTP ${response.status}`;
    throw new Error(`telegram_send_failed: ${description.slice(0, 200)}`);
  }
}

async function finishDelivery(id: string, success: boolean, error: string | null) {
  await rpc("notification_finish_delivery", {
    p_delivery_id: id,
    p_success: success,
    p_error: error,
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });
  if (req.method === "GET") return json({ ok: true, service: "telegram-notifications-worker" });
  if (req.method !== "POST") return json({ ok: false, error: "method_not_allowed" }, 405);

  try {
    const candidate = req.headers.get("x-notification-worker-secret") || "";
    if (!candidate) return json({ ok: false, error: "unauthorized" }, 401);
    const verified = await rpc("notification_verify_worker_secret", { p_candidate: candidate });
    if (verified !== true) return json({ ok: false, error: "unauthorized" }, 401);

    const warnings = await rpc("notification_enqueue_ticket_warnings") as number;
    const recoveries = await rpc("notification_process_due_ticket_recoveries") as number;
    const storeUpdates = await rpc("notification_enqueue_store_updates") as number;
    const claimed = await rpc("notification_claim_deliveries");
    const deliveries = Array.isArray(claimed) ? claimed as Array<Record<string, unknown>> : [];

    let sent = 0;
    let failed = 0;
    for (const delivery of deliveries) {
      const id = String(delivery.id || "");
      const chatId = String(delivery.chat_id || "");
      const payload = delivery.payload && typeof delivery.payload === "object"
        ? delivery.payload as Record<string, unknown>
        : {};
      const message = typeof payload.text === "string" ? payload.text.trim() : "";

      if (!id || !chatId || !message) {
        failed += 1;
        if (id) {
          try { await finishDelivery(id, false, "Invalid delivery payload"); } catch (_) {}
        }
        continue;
      }

      try {
        await telegramSendMessage(chatId, message);
        await finishDelivery(id, true, null);
        sent += 1;
      } catch (error) {
        const reason = error instanceof Error ? error.message : "telegram_send_failed";
        try { await finishDelivery(id, false, reason); } catch (finishError) {
          console.error("Unable to update delivery status", finishError instanceof Error ? finishError.message : "unknown");
        }
        failed += 1;
      }
    }

    return json({
      ok: true,
      enqueued_ticket_warnings: Number(warnings) || 0,
      processed_ticket_recoveries: Number(recoveries) || 0,
      enqueued_store_updates: Number(storeUpdates) || 0,
      claimed_deliveries: deliveries.length,
      sent,
      failed,
    });
  } catch (error) {
    console.error("Telegram notifications worker error", error instanceof Error ? error.message : "unknown_error");
    return json({ ok: false, error: "worker_failed" }, 500);
  }
});
