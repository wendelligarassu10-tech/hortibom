import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, apikey, authorization",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Método não permitido." }, 405);

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json({ error: "Serviço temporariamente indisponível." }, 500);

  try {
    const raw = await req.text();
    if (raw.length > 20000) return json({ error: "Pedido muito grande." }, 413);
    const body = JSON.parse(raw);

    const requestId = String(body.request_id ?? "");
    const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
    if (!uuidPattern.test(requestId)) return json({ error: "Identificador inválido." }, 400);

    const name = String(body.customer_name ?? "").trim();
    const phone = String(body.customer_phone ?? "").trim();
    const payment = String(body.payment_method ?? "");
    const items = body.items;

    if (name.length < 2 || name.length > 120) return json({ error: "Informe seu nome." }, 400);
    if (phone.length < 8 || phone.length > 30) return json({ error: "Informe um telefone válido." }, 400);
    if (!["pix", "dinheiro", "cartao"].includes(payment)) return json({ error: "Escolha a forma de pagamento." }, 400);
    if (!Array.isArray(items) || items.length < 1 || items.length > 50) return json({ error: "Carrinho inválido." }, 400);

    const normalized = items.map((item: any) => ({
      product_id: Number(item.product_id),
      quantity: Number(item.quantity),
    }));
    if (normalized.some((item: any) =>
      !Number.isSafeInteger(item.product_id) || item.product_id <= 0 ||
      !Number.isFinite(item.quantity) || item.quantity <= 0 || item.quantity > 1000
    )) return json({ error: "Há produto ou quantidade inválida no carrinho." }, 400);

    const admin = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data, error } = await admin.rpc("criar_pedido_cliente", {
      p_request_id: requestId,
      p_customer_name: name,
      p_customer_phone: phone,
      p_payment_method: payment,
      p_items: normalized,
    });
    if (error) {
      console.error("Erro ao registrar pedido:", error.message);
      return json({ error: error.message.includes("Estoque insuficiente")
        ? "Um ou mais produtos não têm estoque suficiente."
        : "Não foi possível registrar o pedido. Confira os dados e tente novamente." }, 400);
    }

    return json({ success: true, order: data });
  } catch (error) {
    console.error("Pedido inválido:", error);
    return json({ error: "Não foi possível processar o pedido." }, 400);
  }
});
