import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const TABLES = [
  "profiles",
  "products",
  "cash_sessions",
  "cash_movements",
  "sales",
  "sale_items",
  "product_price_history",
  "suppliers",
  "purchases",
  "purchase_items",
  "expenses",
];

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-backup-secret",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  const triggerSecret = Deno.env.get("BACKUP_TRIGGER_SECRET");
  if (!triggerSecret || req.headers.get("x-backup-secret") !== triggerSecret) {
    return new Response("Unauthorized", { status: 401 });
  }

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) {
    return new Response("Supabase server configuration is incomplete", { status: 500 });
  }

  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  try {
    const bucket = "hortibom-backups";
    const { data: buckets, error: listError } = await admin.storage.listBuckets();
    if (listError) throw listError;
    if (!buckets.some((item) => item.name === bucket)) {
      const { error } = await admin.storage.createBucket(bucket, { public: false });
      if (error) throw error;
    }

    const snapshot: Record<string, unknown> = {
      app: "HortiBom",
      created_at: new Date().toISOString(),
      tables: {},
    };

    for (const table of TABLES) {
      const rows: unknown[] = [];
      const pageSize = 1000;
      for (let start = 0; ; start += pageSize) {
        const { data, error } = await admin
          .from(table)
          .select("*")
          .range(start, start + pageSize - 1);
        if (error) throw new Error(`Tabela ${table}: ${error.message}`);
        rows.push(...(data ?? []));
        if (!data || data.length < pageSize) break;
      }
      (snapshot.tables as Record<string, unknown>)[table] = rows;
    }

    const stamp = new Date().toISOString().replaceAll(":", "-");
    const path = `daily/hortibom-${stamp}.json`;
    const body = new TextEncoder().encode(JSON.stringify(snapshot));
    const { error: uploadError } = await admin.storage
      .from(bucket)
      .upload(path, body, { contentType: "application/json", upsert: false });
    if (uploadError) throw uploadError;

    return new Response(JSON.stringify({
      success: true,
      bucket,
      path,
      tables: TABLES.length,
      bytes: body.length,
    }), { headers: { ...corsHeaders, "Content-Type": "application/json" } });
  } catch (error) {
    console.error("HortiBom backup failed:", error);
    return new Response(JSON.stringify({
      success: false,
      error: error instanceof Error ? error.message : "Unknown backup error",
    }), { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }
});
