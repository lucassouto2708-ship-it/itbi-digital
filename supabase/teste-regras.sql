-- Prova as permissões. Não grava nada: termina com uma exceção de propósito, que desfaz tudo.
-- A mensagem deve começar com RESULTADO e não ter nenhum FALHOU.
do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  s uuid; n int; r text := ''; x record;
begin
  insert into auth.users (id, email) values (a, 'a@usuario.invalid'), (b, 'b@usuario.invalid'), (c, 'c@usuario.invalid');
  r := r || case when (select count(*) from public.perfis where id in (a,b,c) and papel = 'admin') <= 1 then 'ok 1-um admin; ' else 'FALHOU 1; ' end;
  update public.perfis set papel = 'admin' where id = a;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  insert into public.solicitacoes (protocolo, dono, status, dados)
  values ('ITBI-FORJADO', c, 'concluido', '{"valorTransacao":100000,"valorITBI":1,"aliquota":0,"certidaoQuitacao":{"codigo":"X"},"historico":[{"e":1}]}')
  returning id into s;
  select * into x from public.solicitacoes where id = s;
  r := r || case when x.status = 'enviado' and x.dono = b and x.protocolo like 'ITBI-2%' and (x.dados->>'valorITBI')::numeric = 2000 and not x.dados ? 'certidaoQuitacao' then 'ok 2-envio nao forja; ' else 'FALHOU 2; ' end;

  begin
    update public.solicitacoes set status = 'concluido' where id = s;
    r := r || 'FALHOU 3; ';
  exception when others then r := r || 'ok 3-nao conclui; ';
  end;

  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  select count(*) into n from public.solicitacoes where id = s;
  r := r || case when n = 0 then 'ok 4-outro nao ve; ' else 'FALHOU 4; ' end;
  select count(*) into n from public.perfis;
  r := r || case when n = 1 then 'ok 5-so o proprio perfil; ' else 'FALHOU 5; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  update public.solicitacoes set status = 'docs' where id = s;
  get diagnostics n = row_count;
  r := r || case when n = 1 then 'ok 6-prefeitura pede docs; ' else 'FALHOU 6; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  update public.solicitacoes set status = 'docs_encaminhado', dados = dados || '{"documentos":[{"name":"x"}],"historico":[{"e":1},{"e":2}],"valorITBI":5}' where id = s;
  select * into x from public.solicitacoes where id = s;
  r := r || case when x.status = 'docs_encaminhado' and (x.dados->>'valorITBI')::numeric = 2000 then 'ok 7-responde sem mexer no valor; ' else 'FALHOU 7; ' end;

  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  update public.solicitacoes set status = 'guia' where id = s;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  begin
    update public.solicitacoes set status = 'comprovante_pago', dados = dados || '{"historico":[]}' where id = s;
    r := r || 'FALHOU 8; ';
  exception when others then r := r || 'ok 8-nao apaga historico; ';
  end;
  update public.solicitacoes set status = 'comprovante_pago', dados = dados || '{"comprovantePagamento":{"name":"c.pdf"}}' where id = s;
  r := r || case when (select status from public.solicitacoes where id = s) = 'comprovante_pago' then 'ok 9-comprovante; ' else 'FALHOU 9; ' end;

  reset role;
  set local role anon;
  begin
    select count(*) into n from public.solicitacoes;
    r := r || 'FALHOU 10; ';
  exception when others then r := r || 'ok 10-anonimo barrado; ';
  end;
  reset role;
  raise exception 'RESULTADO: %', r;
end $$;
