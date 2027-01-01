-- ITBI Digital: banco, permissões e arquivos. Rodar inteiro no SQL Editor; pode rodar de novo.
-- Várias prefeituras. Cada pedido liga um cartório a uma prefeitura e só os dois (e o master) enxergam.
begin;

create schema if not exists privado;
revoke all on schema privado from public;

create table if not exists public.orgs (
  id        uuid primary key default gen_random_uuid(),
  tipo      text not null check (tipo in ('prefeitura', 'cartorio')),
  nome      text not null check (char_length(btrim(nome)) between 2 and 120),
  criado_em timestamptz not null default now(),
  unique (tipo, nome)
);

create table if not exists public.perfis (
  id        uuid primary key references auth.users (id) on delete cascade,
  email     text not null default '',
  nome      text not null default '',
  papel     text not null check (papel in ('master', 'pref_gestor', 'pref_atendente', 'cart_titular', 'cart_escrevente')),
  org_id    uuid references public.orgs (id),
  ativo     boolean not null default true,
  principal boolean not null default false
);

-- Papel e órgão de quem está chamando; nulo se não entrou ou está bloqueado.
create or replace function privado.papel() returns text
language sql stable security definer set search_path = '' as $$
  select papel from public.perfis where id = auth.uid() and ativo
$$;
create or replace function privado.org() returns uuid
language sql stable security definer set search_path = '' as $$
  select org_id from public.perfis where id = auth.uid() and ativo
$$;
grant usage on schema privado to authenticated;
grant execute on all functions in schema privado to authenticated;

-- A primeira conta (quando não há master) nasce master. As outras nascem sem acesso até a função "contas" definir.
create or replace function privado.novo_perfil() returns trigger
language plpgsql security definer set search_path = '' as $$
declare primeiro boolean;
begin
  perform pg_advisory_xact_lock(727001);
  primeiro := not exists (select 1 from public.perfis where papel = 'master');
  insert into public.perfis (id, email, nome, papel, principal, ativo)
  values (new.id, coalesce(new.email, ''), split_part(coalesce(new.email, ''), '@', 1),
          case when primeiro then 'master' else 'cart_escrevente' end, primeiro, primeiro);
  return new;
end $$;
drop trigger if exists itbi_novo_perfil on auth.users;
create trigger itbi_novo_perfil after insert on auth.users for each row execute function privado.novo_perfil();

create sequence if not exists public.protocolo_seq;
create table if not exists public.solicitacoes (
  id            uuid primary key default gen_random_uuid(),
  protocolo     text not null unique default '',
  dono          uuid not null default auth.uid() references auth.users (id),
  cartorio_id   uuid not null references public.orgs (id),
  prefeitura_id uuid not null references public.orgs (id),
  status        text not null default 'enviado'
                check (status in ('enviado','analise','docs','docs_encaminhado','calculado','guia','comprovante_pago','concluido','cancelado')),
  dados         jsonb not null check (jsonb_typeof(dados) = 'object' and pg_column_size(dados) < 500000),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default clock_timestamp()
);

create or replace function privado.regras_solicitacao() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  eu public.perfis;
  valor numeric;
  chaves text[];
begin
  select * into eu from public.perfis where id = auth.uid() and ativo;
  if eu.id is null then raise exception 'Alteração não permitida'; end if;
  if tg_op = 'INSERT' then
    if eu.papel not in ('cart_titular', 'cart_escrevente') then raise exception 'Só o cartório envia pedidos'; end if;
    if not exists (select 1 from public.orgs where id = new.prefeitura_id and tipo = 'prefeitura') then raise exception 'Escolha a prefeitura'; end if;
    new.protocolo := 'ITBI-' || to_char(now() at time zone 'America/Sao_Paulo', 'YYYY') || '-' || lpad(nextval('public.protocolo_seq')::text, 6, '0');
    new.dono := auth.uid();
    new.cartorio_id := eu.org_id;
    new.status := 'enviado';
    new.criado_em := now();
    valor := coalesce((new.dados->>'valorTransacao')::numeric, 0);
    if valor <= 0 then raise exception 'Informe o valor declarado'; end if;
    new.dados := (new.dados - array['cnd','guiaInformacoes','certidaoQuitacao','comprovantePagamento','docsSolicitados','docsSolicitadosEm'])
      || jsonb_build_object('baseCalculo', valor, 'aliquota', 0.02, 'valorITBI', round(valor * 0.02, 2), 'createdAt', now(), 'updatedAt', now(),
           'cartorio', (select upper(nome) from public.orgs where id = eu.org_id),
           'prefeitura', (select upper(nome) from public.orgs where id = new.prefeitura_id));
  else
    new.id := old.id; new.protocolo := old.protocolo; new.dono := old.dono; new.criado_em := old.criado_em;
    new.cartorio_id := old.cartorio_id; new.prefeitura_id := old.prefeitura_id;
    new.dados := new.dados || jsonb_build_object('cartorio', old.dados->'cartorio', 'prefeitura', old.dados->'prefeitura');
    if eu.papel in ('cart_titular', 'cart_escrevente') then
      if old.status = 'docs' and new.status = 'docs_encaminhado' then
        chaves := array['documentos','historico','updatedAt'];
      elsif old.status in ('guia','calculado') and new.status = 'comprovante_pago' then
        chaves := array['comprovantePagamento','historico','updatedAt'];
      else
        raise exception 'Alteração não permitida';
      end if;
      -- só acrescenta: o que já existia no histórico e nos documentos continua
      if not coalesce(new.dados->'historico', '[]') @> coalesce(old.dados->'historico', '[]')
         or ('documentos' = any(chaves) and not coalesce(new.dados->'documentos', '[]') @> coalesce(old.dados->'documentos', '[]')) then
        raise exception 'Alteração não permitida';
      end if;
      new.dados := old.dados || coalesce((select jsonb_object_agg(k, new.dados->k) from unnest(chaves) k where new.dados ? k), '{}');
    elsif eu.papel = 'pref_atendente' then
      if old.status in ('concluido','cancelado') or new.status in ('concluido','cancelado')
         or new.dados->'certidaoQuitacao' is distinct from old.dados->'certidaoQuitacao' then
        raise exception 'Só o gestor conclui ou cancela';
      end if;
    end if;
  end if;
  -- o histórico diz quem fez: só vale o nome que o banco escreve
  new.dados := new.dados || jsonb_build_object('historico', coalesce((
    select jsonb_agg(case when tg_op = 'UPDATE' and exists (select 1 from jsonb_array_elements(coalesce(old.dados->'historico', '[]')) o where o = e)
                          then e else e || jsonb_build_object('por', eu.nome) end order by n)
    from jsonb_array_elements(coalesce(new.dados->'historico', '[]')) with ordinality t(e, n)), '[]'));
  new.atualizado_em := clock_timestamp();
  return new;
end $$;
drop trigger if exists itbi_regras on public.solicitacoes;
create trigger itbi_regras before insert or update on public.solicitacoes for each row execute function privado.regras_solicitacao();

alter table public.orgs         enable row level security;
alter table public.perfis       enable row level security;
alter table public.solicitacoes enable row level security;

drop policy if exists ler on public.orgs;
drop policy if exists criar on public.orgs;
create policy ler on public.orgs for select to authenticated
  using ((select privado.papel()) is not null and (tipo = 'prefeitura' or id = (select privado.org()) or (select privado.papel()) = 'master'));
create policy criar on public.orgs for insert to authenticated with check ((select privado.papel()) = 'master');

drop policy if exists ler on public.perfis;
create policy ler on public.perfis for select to authenticated
  using (id = (select auth.uid()) or (select privado.papel()) = 'master'
         or ((select privado.papel()) in ('pref_gestor', 'cart_titular') and org_id = (select privado.org())));

drop policy if exists ler on public.solicitacoes;
drop policy if exists criar on public.solicitacoes;
drop policy if exists mudar on public.solicitacoes;
create policy ler on public.solicitacoes for select to authenticated
  using ((select privado.papel()) = 'master' or (select privado.org()) in (cartorio_id, prefeitura_id));
create policy criar on public.solicitacoes for insert to authenticated
  with check ((select privado.org()) = cartorio_id);
create policy mudar on public.solicitacoes for update to authenticated
  using ((select privado.papel()) = 'master' or (select privado.org()) in (cartorio_id, prefeitura_id));

revoke all on public.orgs, public.perfis, public.solicitacoes from anon, authenticated;
grant select, insert on public.orgs to authenticated;
grant select on public.perfis to authenticated;
grant select, insert, update on public.solicitacoes to authenticated;
grant usage on sequence public.protocolo_seq to authenticated;
grant all on public.orgs, public.perfis, public.solicitacoes to service_role;

-- Anexos em cartorio/prefeitura/arquivo: só os dois lados do pedido. Sem alterar nem apagar.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('itbi', 'itbi', false, 10485760, array['application/pdf','image/jpeg','image/png'])
on conflict (id) do nothing;
drop policy if exists itbi_ler on storage.objects;
drop policy if exists itbi_enviar on storage.objects;
create policy itbi_ler on storage.objects for select to authenticated
  using (bucket_id = 'itbi' and ((select privado.papel()) = 'master' or (select privado.org())::text in ((storage.foldername(name))[1], (storage.foldername(name))[2])));
create policy itbi_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'itbi' and ((select privado.papel()) = 'master' or (select privado.org())::text in ((storage.foldername(name))[1], (storage.foldername(name))[2])));

-- Visita automática para o projeto grátis não pausar.
create or replace function public.no_ar() returns boolean language sql stable as $$ select true $$;
grant execute on function public.no_ar() to anon;

commit;
