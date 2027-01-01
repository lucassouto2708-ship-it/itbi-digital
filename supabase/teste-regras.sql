-- Prova as permissões. Não grava nada: termina com uma exceção de propósito, que desfaz tudo.
-- A mensagem deve começar com RESULTADO e não ter nenhum FALHOU.
do $$
declare
  ids uuid[]; m uuid; g uuid; at uuid; t uuid; e uuid; g2 uuid; t2 uuid;
  p1 uuid; p2 uuid; c1 uuid; c2 uuid; s uuid; n int; r text := ''; x record;
begin
  select array_agg(gen_random_uuid()) into ids from generate_series(1, 7);
  m := ids[1]; g := ids[2]; at := ids[3]; t := ids[4]; e := ids[5]; g2 := ids[6]; t2 := ids[7];
  insert into auth.users (id, email) select u, u || '@usuario.invalid' from unnest(ids) u;
  r := r || case when (select count(*) from public.perfis where id = any(ids) and not ativo) >= 6 then 'ok 1-conta nova nasce fechada; ' else 'FALHOU 1; ' end;
  insert into public.orgs (tipo, nome) values ('prefeitura', 'teste p1') returning id into p1;
  insert into public.orgs (tipo, nome) values ('prefeitura', 'teste p2') returning id into p2;
  insert into public.orgs (tipo, nome) values ('cartorio', 'teste c1') returning id into c1;
  insert into public.orgs (tipo, nome) values ('cartorio', 'teste c2') returning id into c2;
  update public.perfis set ativo = true, nome = 'n-' || left(id::text, 4),
    papel = case id when m then 'master' when g then 'pref_gestor' when at then 'pref_atendente' when g2 then 'pref_gestor' when e then 'cart_escrevente' else 'cart_titular' end,
    org_id = case id when g then p1 when at then p1 when g2 then p2 when t then c1 when e then c1 when t2 then c2 end
  where id = any(ids);

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', e)::text, true);
  insert into public.solicitacoes (protocolo, cartorio_id, prefeitura_id, status, dados)
  values ('FORJADO', c1, p1, 'concluido', '{"valorTransacao":100000,"valorITBI":1,"cartorio":"OUTRO","certidaoQuitacao":{},"historico":[{"e":1,"por":"outro"}]}')
  returning id into s;
  select * into x from public.solicitacoes where id = s;
  r := r || case when x.status = 'enviado' and x.protocolo like 'ITBI-2%' and (x.dados->>'valorITBI')::numeric = 2000 and x.dados->>'cartorio' = 'TESTE C1'
    and not x.dados ? 'certidaoQuitacao' and x.dados->'historico'->0->>'por' = 'n-' || left(e::text, 4) then 'ok 2-envio nao forja; ' else 'FALHOU 2; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', t)::text, true);
  select count(*) into n from public.solicitacoes where id = s;
  r := r || case when n = 1 then 'ok 3-titular ve o do cartorio; ' else 'FALHOU 3; ' end;
  perform set_config('request.jwt.claims', json_build_object('sub', t2)::text, true);
  select count(*) into n from public.solicitacoes where id = s;
  r := r || case when n = 0 then 'ok 4-outro cartorio nao ve; ' else 'FALHOU 4; ' end;
  perform set_config('request.jwt.claims', json_build_object('sub', g2)::text, true);
  update public.solicitacoes set status = 'analise' where id = s; get diagnostics n = row_count;
  r := r || case when n = 0 and not exists (select 1 from public.solicitacoes where id = s) then 'ok 5-outra prefeitura nao ve; ' else 'FALHOU 5; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', at)::text, true);
  update public.solicitacoes set status = 'guia' where id = s; get diagnostics n = row_count;
  r := r || case when n = 1 then 'ok 6-atendente emite guia; ' else 'FALHOU 6; ' end;
  begin update public.solicitacoes set status = 'cancelado' where id = s; r := r || 'FALHOU 7; ';
  exception when others then r := r || 'ok 7-atendente nao cancela; '; end;

  perform set_config('request.jwt.claims', json_build_object('sub', e)::text, true);
  begin update public.solicitacoes set status = 'concluido' where id = s; r := r || 'FALHOU 8; ';
  exception when others then r := r || 'ok 8-cartorio nao conclui; '; end;
  update public.solicitacoes set status = 'comprovante_pago', dados = dados || '{"comprovantePagamento":{"name":"c"},"valorITBI":5}' where id = s;
  select * into x from public.solicitacoes where id = s;
  r := r || case when x.status = 'comprovante_pago' and (x.dados->>'valorITBI')::numeric = 2000 then 'ok 9-comprovante; ' else 'FALHOU 9; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', g)::text, true);
  update public.solicitacoes set status = 'concluido' where id = s; get diagnostics n = row_count;
  r := r || case when n = 1 then 'ok 10-gestor conclui; ' else 'FALHOU 10; ' end;
  select count(*) into n from public.perfis;
  r := r || case when n = 2 then 'ok 11-gestor ve so a equipe; ' else 'FALHOU 11; ' end;
  begin insert into public.orgs (tipo, nome) values ('prefeitura', 'teste p3'); r := r || 'FALHOU 12; ';
  exception when others then r := r || 'ok 12-so master cria orgao; '; end;

  reset role; set local role anon;
  begin select count(*) into n from public.solicitacoes; r := r || 'FALHOU 13; ';
  exception when others then r := r || 'ok 13-anonimo barrado; '; end;
  reset role;
  raise exception 'RESULTADO: %', r;
end $$;
