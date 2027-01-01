-- ITBI Digital: banco, permissões e arquivos. Rodar inteiro no SQL Editor; pode rodar de novo.
-- Regra central: a Prefeitura (admin) vê tudo; cartório e contribuinte veem só o que é deles.
begin;

create schema if not exists privado;
revoke all on schema privado from public;

create table if not exists public.perfis (
  id        uuid primary key references auth.users (id) on delete cascade,
  email     text not null default '',
  nome      text not null default '',
  papel     text not null default 'contribuinte' check (papel in ('admin', 'cartorio', 'contribuinte')),
  ativo     boolean not null default true,
  principal boolean not null default false
);

create or replace function privado.ativo() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.perfis where id = auth.uid() and ativo)
$$;
create or replace function privado.admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.perfis where id = auth.uid() and ativo and papel = 'admin')
$$;
grant usage on schema privado to authenticated;
grant execute on all functions in schema privado to authenticated;

-- A primeira conta (quando ainda não há admin) nasce como a Prefeitura.
create or replace function privado.novo_perfil() returns trigger
language plpgsql security definer set search_path = '' as $$
declare primeiro boolean;
begin
  perform pg_advisory_xact_lock(727001);
  primeiro := not exists (select 1 from public.perfis where papel = 'admin');
  insert into public.perfis (id, email, nome, papel, principal)
  values (new.id, coalesce(new.email, ''), split_part(coalesce(new.email, ''), '@', 1),
          case when primeiro then 'admin' else 'contribuinte' end, primeiro);
  return new;
end $$;
drop trigger if exists itbi_novo_perfil on auth.users;
create trigger itbi_novo_perfil after insert on auth.users for each row execute function privado.novo_perfil();

create sequence if not exists public.protocolo_seq;
create table if not exists public.solicitacoes (
  id            uuid primary key default gen_random_uuid(),
  protocolo     text not null unique default '',
  dono          uuid not null default auth.uid() references auth.users (id),
  status        text not null default 'enviado'
                check (status in ('enviado','analise','docs','docs_encaminhado','calculado','guia','comprovante_pago','concluido','cancelado')),
  dados         jsonb not null check (jsonb_typeof(dados) = 'object' and pg_column_size(dados) < 500000),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default clock_timestamp()
);

-- Quem não é a Prefeitura só pode: enviar, responder com documentos e mandar o comprovante.
create or replace function privado.regras_solicitacao() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  adm boolean := privado.admin();
  valor numeric;
  chaves text[];
begin
  if tg_op = 'INSERT' then
    new.protocolo := 'ITBI-' || to_char(now() at time zone 'America/Sao_Paulo', 'YYYY') || '-' || lpad(nextval('public.protocolo_seq')::text, 6, '0');
    new.dono := auth.uid();
    new.status := 'enviado';
    new.criado_em := now();
    valor := coalesce((new.dados->>'valorTransacao')::numeric, 0);
    if valor <= 0 then raise exception 'Informe o valor declarado'; end if;
    new.dados := (new.dados - array['cnd','guiaInformacoes','certidaoQuitacao','comprovantePagamento','docsSolicitados','docsSolicitadosEm'])
      || jsonb_build_object('baseCalculo', valor, 'aliquota', 0.02, 'valorITBI', round(valor * 0.02, 2), 'createdAt', now(), 'updatedAt', now());
  else
    new.id := old.id; new.protocolo := old.protocolo; new.dono := old.dono; new.criado_em := old.criado_em;
    if not adm then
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
    end if;
  end if;
  new.atualizado_em := clock_timestamp();
  return new;
end $$;
drop trigger if exists itbi_regras on public.solicitacoes;
create trigger itbi_regras before insert or update on public.solicitacoes for each row execute function privado.regras_solicitacao();

create table if not exists public.cartorios (
  id        uuid primary key default gen_random_uuid(),
  dono      uuid not null default auth.uid() references auth.users (id),
  dados     jsonb not null check (jsonb_typeof(dados) = 'object' and pg_column_size(dados) < 20000),
  criado_em timestamptz not null default now()
);

alter table public.perfis       enable row level security;
alter table public.solicitacoes enable row level security;
alter table public.cartorios    enable row level security;

drop policy if exists ler on public.perfis;
create policy ler on public.perfis for select to authenticated using (id = (select auth.uid()) or (select privado.admin()));

drop policy if exists ler on public.solicitacoes;
drop policy if exists criar on public.solicitacoes;
drop policy if exists mudar on public.solicitacoes;
create policy ler on public.solicitacoes for select to authenticated
  using ((select privado.ativo()) and (dono = (select auth.uid()) or (select privado.admin())));
create policy criar on public.solicitacoes for insert to authenticated
  with check ((select privado.ativo()) and dono = (select auth.uid()));
create policy mudar on public.solicitacoes for update to authenticated
  using ((select privado.ativo()) and (dono = (select auth.uid()) or (select privado.admin())));

drop policy if exists tudo on public.cartorios;
create policy tudo on public.cartorios for all to authenticated
  using ((select privado.ativo()) and (dono = (select auth.uid()) or (select privado.admin())))
  with check ((select privado.ativo()) and (dono = (select auth.uid()) or (select privado.admin())));

revoke all on public.perfis, public.solicitacoes, public.cartorios from anon, authenticated;
grant select on public.perfis to authenticated;
grant select, insert, update on public.solicitacoes to authenticated;
grant select, insert, delete on public.cartorios to authenticated;
grant usage on sequence public.protocolo_seq to authenticated;
grant all on public.perfis, public.solicitacoes, public.cartorios to service_role;

-- Anexos: pasta = dono da solicitação. Sem alterar nem apagar.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('itbi', 'itbi', false, 10485760, array['application/pdf','image/jpeg','image/png'])
on conflict (id) do nothing;
drop policy if exists itbi_ler on storage.objects;
drop policy if exists itbi_enviar on storage.objects;
create policy itbi_ler on storage.objects for select to authenticated
  using (bucket_id = 'itbi' and (select privado.ativo()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select privado.admin())));
create policy itbi_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'itbi' and (select privado.ativo()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select privado.admin())));

-- Visita automática para o projeto grátis não pausar.
create or replace function public.no_ar() returns boolean language sql stable as $$ select true $$;
grant execute on function public.no_ar() to anon;

commit;
