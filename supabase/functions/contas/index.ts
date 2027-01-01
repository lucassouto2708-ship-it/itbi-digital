// Edge Function "contas": criar acesso, trocar senha e bloquear, de dentro do sistema.
// Master mexe em qualquer conta; gestor e titular só na equipe do próprio órgão.
// A função confere a sessão e o papel de quem chama; o que o navegador diz não vale.
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const responder = (corpo: unknown, status = 200) =>
  new Response(JSON.stringify(corpo), { status, headers: { ...cors, "Content-Type": "application/json" } });

function chaveDeServico() {
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ||
    String(Object.values(JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"))[0]);
}

const TIPO: Record<string, string | null> = { master: null, pref_gestor: "prefeitura", pref_atendente: "prefeitura", cart_titular: "cartorio", cart_escrevente: "cartorio" };
const EQUIPE: Record<string, string[]> = { pref_gestor: ["pref_gestor", "pref_atendente"], cart_titular: ["cart_titular", "cart_escrevente"] };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return responder({ erro: "Método não permitido." }, 405);
  try {
    const db = createClient(Deno.env.get("SUPABASE_URL")!, chaveDeServico(), { auth: { persistSession: false, autoRefreshToken: false } });

    const token = (req.headers.get("Authorization") || "").replace(/^Bearer /i, "");
    const { data: quem } = await db.auth.getUser(token);
    if (!quem?.user) return responder({ erro: "Sessão inválida. Entre de novo." }, 401);
    const { data: eu } = await db.from("perfis").select("papel,ativo,org_id").eq("id", quem.user.id).maybeSingle();
    const master = eu?.papel === "master";
    if (!eu || !eu.ativo || (!master && !EQUIPE[eu.papel])) return responder({ erro: "Seu acesso não mexe em contas." }, 403);

    const { acao, id, email, nome, senha, papel, org_id, ativo } = await req.json();

    if (acao === "listar") {
      let busca = db.from("perfis").select("id,email,nome,papel,org_id,ativo,principal").order("email");
      if (!master) busca = busca.eq("org_id", eu.org_id);
      const { data, error } = await busca;
      if (error) throw error;
      const { data: logins } = await db.auth.admin.listUsers({ page: 1, perPage: 1000 });
      const acesso = Object.fromEntries((logins?.users || []).map((u) => [u.id, u.last_sign_in_at || null]));
      return responder({ contas: data.map((c) => ({ ...c, ultimoAcesso: acesso[c.id] || null })) });
    }

    if ((acao === "criar" || acao === "senha") && (typeof senha !== "string" || senha.length < 8)) {
      return responder({ erro: "A senha precisa de pelo menos 8 caracteres." }, 400);
    }

    if (acao === "criar") {
      const novoEmail = String(email || "").trim().toLowerCase();
      if (!/^[^\s@]+@[^\s@]+$/.test(novoEmail)) return responder({ erro: "Usuário inválido. Use letras, números, ponto ou traço." }, 400);
      if (!(papel in TIPO) || (!master && !EQUIPE[eu.papel].includes(papel))) return responder({ erro: "Escolha o tipo de conta." }, 400);
      // quem não é master só cria no próprio órgão, diga o navegador o que disser
      const org = !master ? eu.org_id : TIPO[papel] ? String(org_id || "") : null;
      if (org) {
        const { data: o } = await db.from("orgs").select("tipo").eq("id", org).maybeSingle();
        if (o?.tipo !== TIPO[papel]) return responder({ erro: "Escolha a prefeitura ou o cartório da conta." }, 400);
      }
      // email_confirm: a conta já nasce liberada. Nenhum e-mail é enviado.
      const { data: novo, error } = await db.auth.admin.createUser({ email: novoEmail, password: senha, email_confirm: true });
      if (error) {
        if (/already|exists/i.test(error.message)) return responder({ erro: "Já existe uma conta com esse usuário." }, 400);
        if (/password/i.test(error.message)) return responder({ erro: "Senha recusada. Use letras e números." }, 400);
        throw error;
      }
      const dados: Record<string, unknown> = { papel, org_id: org, ativo: true };
      if (String(nome || "").trim()) dados.nome = String(nome).trim().slice(0, 120);
      const { error: e2 } = await db.from("perfis").update(dados).eq("id", novo.user.id);
      if (e2) {
        await db.auth.admin.deleteUser(novo.user.id); // não deixa conta pela metade
        throw e2;
      }
      return responder({ ok: true });
    }

    // Daqui para baixo mexe numa conta existente: nunca na própria nem na principal.
    const { data: alvo } = await db.from("perfis").select("id,principal,org_id,papel").eq("id", String(id || "")).maybeSingle();
    if (!alvo || (!master && (alvo.org_id !== eu.org_id || !EQUIPE[eu.papel].includes(alvo.papel)))) return responder({ erro: "Conta não encontrada." }, 404);
    if (alvo.id === quem.user.id) return responder({ erro: "Para a sua senha, use o botão Senha no topo." }, 403);
    if (alvo.principal) return responder({ erro: "A conta principal não pode ser alterada por outra pessoa." }, 403);

    if (acao === "senha") {
      const { error } = await db.auth.admin.updateUserById(alvo.id, { password: senha });
      if (error) return responder({ erro: "Senha recusada. Use letras e números." }, 400);
      return responder({ ok: true });
    }
    if (acao === "bloquear") {
      // ativo = false fecha os dados na hora; o ban impede novo login.
      const { error } = await db.from("perfis").update({ ativo: ativo === true }).eq("id", alvo.id);
      if (error) throw error;
      const { error: e2 } = await db.auth.admin.updateUserById(alvo.id, { ban_duration: ativo === true ? "none" : "876000h" });
      if (e2) throw e2;
      return responder({ ok: true });
    }
    return responder({ erro: "Ação desconhecida." }, 400);
  } catch (e) {
    console.error(e);
    return responder({ erro: "Erro no servidor. Tente de novo." }, 500);
  }
});
