import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ error: "Método não permitido." }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const secretKeys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
  const serviceKey = secretKeys.default;
  const accessToken = Deno.env.get("MERCADOPAGO_ACCESS_TOKEN");
  if (!supabaseUrl || !serviceKey || !accessToken) return reply({ error: "Checkout temporariamente indisponível." }, 503);

  try {
    const raw = await req.text();
    if (raw.length > 24000) return reply({ error: "Pedido muito grande." }, 413);
    const body = JSON.parse(raw);
    const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
    const requestId = String(body.request_id ?? "");
    const name = String(body.customer_name ?? "").trim();
    const phone = String(body.customer_phone ?? "").trim();
    const email = String(body.customer_email ?? "").trim().toLowerCase();
    const deliveryType = String(body.delivery_type ?? "");
    const payment = String(body.payment_method ?? "online");
    const items = body.items;

    if (!uuid.test(requestId)) return reply({ error: "Identificador do pedido inválido." }, 400);
    if (name.length < 2 || name.length > 120) return reply({ error: "Informe seu nome." }, 400);
    if (phone.length < 8 || phone.length > 30) return reply({ error: "Informe um telefone válido." }, 400);
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply({ error: "Informe um e-mail válido para o pagamento." }, 400);
    if (!["entrega", "retirada"].includes(deliveryType)) return reply({ error: "Escolha entrega ou retirada." }, 400);
    if (deliveryType === "entrega" && !String(body.address ?? "").trim()) return reply({ error: "Informe o endereço de entrega." }, 400);
    if (payment !== "online") return reply({ error: "Este checkout aceita pagamento online." }, 400);
    if (!Array.isArray(items) || items.length < 1 || items.length > 50) return reply({ error: "Carrinho inválido." }, 400);

    const rawItems = items.map((item: any) => ({
      product_id: Number(item.product_id),
      quantity: Number(item.quantity),
    }));
    if (rawItems.some((x: any) => !Number.isSafeInteger(x.product_id) || x.product_id <= 0 ||
      !Number.isFinite(x.quantity) || x.quantity <= 0 || x.quantity > 1000)) {
      return reply({ error: "Há produto ou quantidade inválida no carrinho." }, 400);
    }
    // Consolidar linhas repetidas evita validar ou baixar o mesmo estoque duas vezes.
    const grouped = new Map<number, number>();
    for (const item of rawItems) grouped.set(item.product_id, (grouped.get(item.product_id) ?? 0) + item.quantity);
    const normalized = [...grouped].map(([product_id, quantity]) => ({ product_id, quantity }));
    if (normalized.some((x) => x.quantity > 1000)) return reply({ error: "Quantidade total inválida para um produto." }, 400);

    const db = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: order, error } = await db.rpc("criar_pedido_checkout", {
      p_request_id: requestId,
      p_customer_name: name,
      p_customer_phone: phone,
      p_delivery_type: deliveryType,
      p_address: String(body.address ?? ""),
      p_address_complement: String(body.address_complement ?? ""),
      p_neighborhood: String(body.neighborhood ?? ""),
      p_city: String(body.city ?? "Igarassu"),
      p_customer_notes: String(body.customer_notes ?? ""),
      p_items: normalized,
    });
    if (error) {
      console.error("Erro ao criar pedido:", error.message);
      const msg = error.message.includes("Estoque insuficiente")
        ? "Um ou mais produtos estão sem estoque suficiente."
        : "Não foi possível preparar o pedido. Confira os dados e tente novamente.";
      return reply({ error: msg }, 409);
    }

    if (order.payment_status !== "pending") {
      return reply({
        error: "Esta tentativa de pedido foi encerrada. Clique novamente em Continuar para pagamento para iniciar uma nova tentativa.",
        retry_new_request: true,
      }, 409);
    }
    if (order.checkout_url) return reply({ success: true, order_id: order.order_id, checkout_url: order.checkout_url });

    if (!Array.isArray(order.items) || !order.items.length) {
      return reply({ error: "Pedido criado, mas precisa ser retomado pelo atendimento. Não tente pagar novamente." }, 409);
    }

    const mpItems = order.items.map((x: any) => ({
      title: String(x.product_name).slice(0, 200),
      quantity: Number(x.quantity),
      unit_price: Number(x.unit_price).toFixed(2),
    }));
    if (Number(order.delivery_fee) > 0) {
      mpItems.push({
        title: "Taxa de entrega",
        quantity: 1,
        unit_price: Number(order.delivery_fee).toFixed(2),
      });
    }
    const mpResponse = await fetch("https://api.mercadopago.com/v1/orders", {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${accessToken}`,
        "Content-Type": "application/json",
        "X-Idempotency-Key": requestId,
      },
      body: JSON.stringify({
        type: "online",
        processing_mode: "manual",
        total_amount: Number(order.total).toFixed(2),
        external_reference: String(order.order_id),
        expiration_time: "PT20M",
        payer: { email },
        items: mpItems,
      }),
    });
    const mpOrder = await mpResponse.json();
    if (!mpResponse.ok) {
      const mpError = {
        message: typeof mpOrder?.message === "string" ? mpOrder.message : undefined,
        error: typeof mpOrder?.error === "string" ? mpOrder.error : undefined,
        cause: Array.isArray(mpOrder?.cause) ? mpOrder.cause.map((item: any) => ({
          code: item?.code,
          description: item?.description,
          data: item?.data,
        })) : undefined,
      };
      console.error("Mercado Pago recusou a criação da ordem. HTTP:", mpResponse.status, JSON.stringify(mpError));
      await db.rpc("liberar_reserva_pedido", { p_order_id: order.order_id, p_final_status: "rejected" });
      return reply({ error: "Não foi possível abrir o pagamento agora. Seu pedido foi liberado; tente novamente mais tarde." }, 502);
    }

    const checkoutUrl = mpOrder.checkout_url ?? mpOrder.integration_data?.redirect_url;
    if (!mpOrder.id || !checkoutUrl) {
      console.error("Mercado Pago retornou uma resposta incompleta para a ordem.");
      await db.rpc("liberar_reserva_pedido", { p_order_id: order.order_id, p_final_status: "rejected" });
      return reply({ error: "Não foi possível gerar o link de pagamento. A reserva foi liberada." }, 502);
    }
    const { error: saveError } = await db.rpc("definir_checkout_mp", {
      p_order_id: order.order_id,
      p_mp_order_id: String(mpOrder.id),
      p_checkout_url: String(checkoutUrl),
    });
    if (saveError) {
      console.error("Não foi possível salvar a referência do pagamento:", saveError.message);
      return reply({ error: "O pagamento foi iniciado, mas a loja precisa conferir o pedido antes de uma nova tentativa." }, 502);
    }
    return reply({ success: true, order_id: order.order_id, checkout_url: checkoutUrl });
  } catch (error) {
    console.error("Falha no checkout:", error);
    return reply({ error: "Não foi possível processar o checkout." }, 400);
  }
});
