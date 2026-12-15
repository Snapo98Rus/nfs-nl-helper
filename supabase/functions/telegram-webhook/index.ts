const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });

async function telegramCall(method: string, payload: Record<string, unknown>) {
  const token = Deno.env.get("TELEGRAM_BOT_TOKEN");
  if (!token) throw new Error("TELEGRAM_BOT_TOKEN is not configured");
  const response = await fetch(`https://api.telegram.org/bot${token}/${method}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(payload),
  });
  const result = await response.json();
  if (!response.ok || !result.ok) {
    throw new Error(`Telegram ${method} failed: HTTP ${response.status}`);
  }
  return result;
}

async function registerPrivateChat(user: Record<string, unknown>, chatId: string) {
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) {
    throw new Error("Supabase server credentials are not configured");
  }

  const response = await fetch(
    `${supabaseUrl}/rest/v1/telegram_notification_users?on_conflict=telegram_user_id`,
    {
      method: "POST",
      headers: {
        apikey: serviceKey,
        authorization: `Bearer ${serviceKey}`,
        "content-type": "application/json",
        prefer: "resolution=merge-duplicates,return=minimal",
      },
      body: JSON.stringify({
        telegram_user_id: String(user.id),
        chat_id: chatId,
        username: typeof user.username === "string" ? user.username : null,
        first_name: typeof user.first_name === "string" ? user.first_name : null,
        last_name: typeof user.last_name === "string" ? user.last_name : null,
        bot_started_at: new Date().toISOString(),
        updated_at: new Date().toISOString(),
      }),
    },
  );

  if (!response.ok) {
    const details = await response.text();
    console.error("Telegram user registration failed", response.status, details.slice(0, 500));
    throw new Error(`Supabase registration failed: HTTP ${response.status}`);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "GET") {
    return json({ ok: true, service: "telegram-webhook", webhook_ready: true });
  }
  if (req.method !== "POST") return json({ ok: false, error: "Method not allowed" }, 405);

  const expectedSecret = Deno.env.get("TELEGRAM_WEBHOOK_SECRET");
  const receivedSecret = req.headers.get("x-telegram-bot-api-secret-token");
  if (!expectedSecret || !receivedSecret || receivedSecret !== expectedSecret) {
    return json({ ok: false, error: "Unauthorized" }, 401);
  }

  try {
    const update = await req.json();
    const message = update?.message;
    if (!message || !message.from || !message.chat) return json({ ok: true, ignored: true });

    // Only private chats are valid for linking a player's personal notification channel.
    if (message.chat.type !== "private" || String(message.from.id) !== String(message.chat.id)) {
      return json({ ok: true, ignored: true });
    }

    const text = typeof message.text === "string" ? message.text.trim() : "";
    const command = text.split(/\s+/, 1)[0].split("@", 1)[0].toLowerCase();

    if (command === "/start") {
      await registerPrivateChat(message.from, String(message.chat.id));
      await telegramCall("sendMessage", {
        chat_id: String(message.chat.id),
        text: "Готово! Бот подключён. Теперь приложение сможет отправлять тебе уведомления.\n\nНастройки уведомлений появятся в приложении на следующем этапе.",
      });
      return json({ ok: true, handled: "start" });
    }

    if (command === "/help") {
      await telegramCall("sendMessage", {
        chat_id: String(message.chat.id),
        text: "Этот бот отправляет уведомления помощника NFS No Limits. Для подключения отправь /start. Настройки уведомлений будут доступны в приложении.",
      });
      return json({ ok: true, handled: "help" });
    }

    return json({ ok: true, ignored: true });
  } catch (error) {
    console.error("Telegram webhook error", error instanceof Error ? error.message : "unknown error");
    return json({ ok: false, error: "Webhook processing failed" }, 500);
  }
});
