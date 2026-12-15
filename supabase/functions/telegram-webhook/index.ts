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

  const now = new Date().toISOString();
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
        bot_started_at: now,
        updated_at: now,
      }),
    },
  );

  if (!response.ok) {
    const details = await response.text();
    console.error("Telegram user registration failed", response.status, details.slice(0, 500));
    throw new Error(`Supabase registration failed: HTTP ${response.status}`);
  }
}


async function serviceRest(path: string, method = "GET", body?: unknown) {
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) throw new Error("Supabase server credentials are not configured");
  const response = await fetch(`${supabaseUrl}/rest/v1/${path}`, {
    method,
    headers: {
      apikey: serviceKey,
      authorization: `Bearer ${serviceKey}`,
      "content-type": "application/json",
      prefer: "return=representation",
    },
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
    throw new Error(message);
  }
  return data;
}

async function getBotTicketState(telegramUserId: string) {
  const rows = await serviceRest(
    `telegram_ticket_state?select=current_tickets,max_tickets,next_ticket_at,last_accelerated_at&telegram_user_id=eq.${encodeURIComponent(telegramUserId)}&limit=1`,
  );
  return Array.isArray(rows) && rows.length ? rows[0] as Record<string, unknown> : null;
}

async function getBotTimezone(telegramUserId: string): Promise<string> {
  const rows = await serviceRest(
    `telegram_notification_settings?select=timezone&telegram_user_id=eq.${encodeURIComponent(telegramUserId)}&limit=1`,
  );
  const timezone = Array.isArray(rows) && rows.length ? rows[0]?.timezone : null;
  return typeof timezone === "string" ? timezone : "UTC";
}

function formatTicketState(state: Record<string, unknown>, timezone: string): string {
  const current = Number(state.current_tickets);
  const maximum = Number(state.max_tickets);
  const lines = [`Билеты: ${current}/${maximum}`];
  if (current >= maximum) {
    lines.push("Запас полный — восстановление остановлено.");
  } else if (typeof state.next_ticket_at === "string") {
    const next = new Date(state.next_ticket_at);
    if (Number.isNaN(next.getTime())) {
      lines.push("Время следующего восстановления не распознано. Синхронизируй билеты в приложении.");
    } else {
      const formatted = new Intl.DateTimeFormat("ru-RU", {
        timeZone: timezone,
        dateStyle: "short",
        timeStyle: "short",
      }).format(next);
      lines.push(`Следующий билет: ${formatted} (${timezone}).`);
    }
  } else {
    lines.push("Таймер восстановления не задан. Синхронизируй билеты в приложении.");
  }
  return lines.join("\n");
}

async function handleTicketCommand(
  command: string,
  telegramUserId: string,
  chatId: string,
  updateId: number,
) {
  if (command === "/tickets") {
    const state = await getBotTicketState(telegramUserId);
    if (!state) {
      await telegramCall("sendMessage", {
        chat_id: chatId,
        text: "Сначала открой приложение, укажи текущее количество и максимум билетов. После синхронизации я смогу показывать таймер.",
      });
      return;
    }
    const timezone = await getBotTimezone(telegramUserId);
    await telegramCall("sendMessage", { chat_id: chatId, text: formatTicketState(state, timezone) });
    return;
  }

  const rpcName = command === "/spent"
    ? "notification_spend_ticket_once"
    : "notification_accelerate_ticket_once";
  try {
    const result = await serviceRest(`rpc/${rpcName}`, "POST", {
      p_telegram_user_id: telegramUserId,
      p_source: "bot",
      p_telegram_update_id: updateId,
    }) as Record<string, unknown>;
    const timezone = await getBotTimezone(telegramUserId);
    const heading = command === "/spent"
      ? "Билет отмечен как потраченный."
      : "Ускорение подтверждено: оставшееся время сокращено на 25%.";
    await telegramCall("sendMessage", {
      chat_id: chatId,
      text: `${heading}\n${formatTicketState(result, timezone)}`,
    });
  } catch (error) {
    const reason = error instanceof Error ? error.message : "";
    const messages: Record<string, string> = {
      ticket_state_not_initialized: "Сначала синхронизируй количество билетов в приложении.",
      ticket_maximum_not_initialized: "Сначала укажи максимум билетов в приложении.",
      no_tickets_available: "Нельзя списать билет: сейчас доступных билетов нет.",
      ticket_recovery_not_running: "Запас уже полный — ускорять нечего.",
      ticket_timer_not_initialized: "Таймер ещё не запущен. Сначала потрать билет или синхронизируй состояние.",
      ticket_due_already: "Время восстановления уже наступило. Обнови состояние билетов в приложении.",
    };
    await telegramCall("sendMessage", {
      chat_id: chatId,
      text: messages[reason] || "Не удалось обновить билеты. Попробуй ещё раз или синхронизируй их в приложении.",
    });
  }
}

Deno.serve(async (req: Request) => {
  const url = new URL(req.url);

  if (req.method === "GET") {
    return json({ ok: true, service: "telegram-webhook", webhook_ready: true });
  }
  if (req.method !== "POST") return json({ ok: false, error: "Method not allowed" }, 405);

  const expectedSecret = Deno.env.get("TELEGRAM_WEBHOOK_SECRET");
  if (!expectedSecret || expectedSecret.length < 32 || !/^[A-Za-z0-9_-]+$/.test(expectedSecret)) {
    return json({ ok: false, error: "TELEGRAM_WEBHOOK_SECRET is not configured correctly" }, 503);
  }

  // One-time setup route: it is protected by the same high-entropy secret
  // that Telegram will send in X-Telegram-Bot-Api-Secret-Token on each update.
  if (url.pathname.endsWith("/setup")) {
    if (req.headers.get("x-webhook-setup-secret") !== expectedSecret) {
      return json({ ok: false, error: "Unauthorized" }, 401);
    }
    try {
      const supabaseUrl = Deno.env.get("SUPABASE_URL");
      if (!supabaseUrl) throw new Error("SUPABASE_URL is not configured");
      const webhookUrl = `${supabaseUrl}/functions/v1/telegram-webhook`;
      const result = await telegramCall("setWebhook", {
        url: webhookUrl,
        secret_token: expectedSecret,
        allowed_updates: ["message"],
        drop_pending_updates: false,
      });
      return json({ ok: true, webhook_url: webhookUrl, telegram_result: result.result });
    } catch (error) {
      console.error("Webhook setup failed", error instanceof Error ? error.message : "unknown error");
      return json({ ok: false, error: "Telegram webhook setup failed" }, 502);
    }
  }

  if (req.headers.get("x-telegram-bot-api-secret-token") !== expectedSecret) {
    return json({ ok: false, error: "Unauthorized" }, 401);
  }

  try {
    const update = await req.json();
    const message = update?.message;
    if (!message || !message.from || !message.chat) return json({ ok: true, ignored: true });

    if (message.chat.type !== "private" || String(message.from.id) !== String(message.chat.id)) {
      return json({ ok: true, ignored: true });
    }

    const text = typeof message.text === "string" ? message.text.trim() : "";
    const command = text.split(/\s+/, 1)[0].split("@", 1)[0].toLowerCase();

    if (command === "/start") {
      await registerPrivateChat(message.from, String(message.chat.id));
      await telegramCall("sendMessage", {
        chat_id: String(message.chat.id),
        text: "Готово! Бот подключён. Теперь приложение сможет отправлять тебе уведомления.\n\nКоманды: /tickets — состояние билетов; /spent — отметить потраченный билет; /accelerate — ускорить ближайшее восстановление на 25%. Сначала синхронизируй билеты в приложении.",
      });
      return json({ ok: true, handled: "start" });
    }

    if (command === "/help") {
      await telegramCall("sendMessage", {
        chat_id: String(message.chat.id),
        text: "Команды помощника NFS No Limits:\n/start — подключить бота\n/tickets — состояние билетов\n/spent — отметить потраченный билет\n/accelerate — ускорить ближайшее восстановление на 25%.\n\nПервичную синхронизацию количества билетов выполни в приложении.",
      });
      return json({ ok: true, handled: "help" });
    }


    if (["/tickets", "/spent", "/accelerate"].includes(command)) {
      const updateId = Number(update?.update_id);
      if (!Number.isSafeInteger(updateId) || updateId < 0) {
        return json({ ok: false, error: "Invalid Telegram update id" }, 400);
      }
      await handleTicketCommand(command, String(message.from.id), String(message.chat.id), updateId);
      return json({ ok: true, handled: command.slice(1) });
    }

    return json({ ok: true, ignored: true });
  } catch (error) {
    console.error("Telegram webhook error", error instanceof Error ? error.message : "unknown error");
    return json({ ok: false, error: "Webhook processing failed" }, 500);
  }
});
