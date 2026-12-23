import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

function safeEqual(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function validSignature(secret: string, signature: string, requestId: string, dataId: string) {
  const parts = Object.fromEntries(signature.split(",").map((part) => {
    const [key, ...rest] = part.trim().split("=");
    return [key, rest.join("=")];
  }));
  if (!parts.ts || !parts.v1) return false;
  const manifest = `id:${dataId};request-id:${requestId};ts:${parts.ts};`;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(manifest));
  const hex = [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return safeEqual(hex, parts.v1);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "Método não permitido." }, 405);
  const accessToken = Deno.env.get("MERCADOPAGO_ACCESS_TOKEN");
  const webhookSecret = Deno.env.get("MERCADOPAGO_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const secretKeys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
  const serviceKey = secretKeys.default;
  if (!accessToken || !webhookSecret || !supabaseUrl || !serviceKey) return json({ error: "Configuração ausente." }, 503);

  try {
    const payload = await req.json();
    const dataId = String(new URL(req.url).searchParams.get("data.id") ?? payload?.data?.id ?? "");
    const requestId = req.headers.get("x-request-id") ?? "";
    const signature = req.headers.get("x-signature") ?? "";
    if (!dataId || !requestId || !signature || !(await validSignature(webhookSecret, signature, requestId, dataId))) {
      return json({ error: "Assinatura inválida." }, 401);
    }

    const response = await fetch(`https://api.mercadopago.com/v1/orders/${encodeURIComponent(dataId)}`, {
      headers: { "Authorization": `Bearer ${accessToken}` },
    });
    const order = await response.json();
    if (!response.ok) {
      console.error("Falha ao consultar ordem MP:", response.status, order);
      return json({ error: "Não foi possível validar a ordem." }, 502);
    }
    if (String(order.id) !== dataId) return json({ error: "Ordem divergente." }, 400);

    const db = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const localOrderId = Number(order.external_reference);
    if (!Number.isSafeInteger(localOrderId) || localOrderId <= 0) return json({ received: true });
    const { data: localOrder, error: lookupError } = await db.from("customer_orders")
      .select("id,mp_order_id,payment_status,total").eq("id", localOrderId).maybeSingle();
    if (lookupError) throw lookupError;
    if (!localOrder || localOrder.mp_order_id !== String(order.id)) return json({ received: true });
    if (localOrder.payment_status === "approved") return json({ received: true });

    const cents = (value: unknown) => Math.round(Number(value) * 100);
    if (String(order.currency ?? "").toUpperCase() !== "BRL" ||
        !Number.isFinite(cents(order.total_amount)) ||
        cents(order.total_amount) !== cents(localOrder.total)) {
      console.error("Divergência de moeda ou valor na ordem:", localOrderId);
      return json({ error: "Valor ou moeda da ordem divergente." }, 409);
    }

    if (order.status === "processed" && order.status_detail === "accredited" &&
        cents(order.total_paid_amount) >= cents(localOrder.total)) {
      const payments = order.transactions?.payments ?? [];
      const methodId = String(payments[0]?.payment_method?.id ?? "").toLowerCase();
      const salePayment = methodId === "pix" ? "pix" : "cartao";
      const { error } = await db.rpc("confirmar_pedido_mp_pago", {
        p_order_id: localOrderId,
        p_mp_order_id: String(order.id),
        p_sale_payment: salePayment,
      });
      if (error) {
        console.error("Pagamento aprovado, mas não foi possível concluir a venda:", error.message);
        return json({ error: "Pagamento recebido; pedido requer conferência da loja." }, 500);
      }
    } else if (order.status === "failed" || order.status === "canceled") {
      const finalStatus = order.status === "failed" ? "rejected" : "cancelled";
      const { error } = await db.rpc("liberar_reserva_pedido", {
        p_order_id: localOrderId,
        p_final_status: finalStatus,
      });
      if (error) throw error;
    }
    return json({ received: true });
  } catch (error) {
    console.error("Erro no webhook:", error);
    return json({ error: "Falha ao processar notificação." }, 500);
  }
});
