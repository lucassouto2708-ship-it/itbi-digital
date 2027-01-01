// Banco na nuvem, login e contas. O resto do sistema continua em index.html.
// As regras de quem pode o quê estão no servidor; aqui é só a tela.
const sb = window.supabase.createClient(window.ITBI_CONFIG.url, window.ITBI_CONFIG.chave, { auth: { detectSessionInUrl: false, storageKey: 'itbi_sessao' } });
const DOMINIO = '@usuario.invalid'; // o Supabase exige formato de e-mail; este domínio não existe, nada é enviado
let perfil = null;
let solicitacoes = [];
let cartorios = [];

function getRole() { return perfil && perfil.papel === 'admin' ? 'prefeitura' : 'public'; }

function paraLogin(t) {
  t = String(t || '').trim().toLowerCase();
  if (t.includes('@')) return t;
  t = t.normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/\s+/g, '.').replace(/[^a-z0-9._-]/g, '').replace(/^\.+|\.+$/g, '');
  return t ? t + DOMINIO : '';
}
function paraNome(e) { return String(e || '').replace(DOMINIO, ''); }

// Texto vindo do banco foi digitado por outra pessoa: tira o que poderia virar HTML na tela.
function limpar(v) {
  if (typeof v === 'string') return v.replace(/[<>]/g, '').replace(/"/g, '”');
  if (Array.isArray(v)) return v.map(limpar);
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, limpar(x)]));
  return v;
}
function doBanco(r) {
  const d = limpar(r.dados);
  if (d.certidaoQuitacao) d.certidaoQuitacao.qrUrl = r.dados.certidaoQuitacao.qrUrl; // só a Prefeitura grava
  return { ...d, id: r.id, protocolo: r.protocolo, status: r.status, dono: r.dono, versao: r.atualizado_em };
}
function paraBanco(s) {
  const { id, protocolo, status, dono, versao, ...dados } = s;
  return { status, dados: limpar(dados) }; // grava já limpo: o que volta é igual ao que foi
}

function falhou(erro, msg) {
  console.error(erro);
  toast(msg, 'error');
  throw erro;
}

async function recarregar() {
  const [a, b] = await Promise.all([
    sb.from('solicitacoes').select('*').order('criado_em', { ascending: false }),
    sb.from('cartorios').select('*').order('criado_em')
  ]);
  if (a.error || b.error) falhou(a.error || b.error, 'Sem conexão com o servidor. Tente de novo.');
  solicitacoes = a.data.map(doBanco);
  cartorios = b.data.map(r => ({ ...limpar(r.dados), id: r.id }));
}

function loadSolicitacoes() { return structuredClone(solicitacoes); }
function loadCartorios() { return structuredClone(cartorios); }

// Anexo novo chega como dataUrl: sobe para o armazenamento e fica só o caminho.
async function subirArquivos(item, dono) {
  const arquivos = [...(item.documentos || []), item.comprovantePagamento].filter(a => a && a.dataUrl);
  for (const a of arquivos) {
    const blob = await (await fetch(a.dataUrl)).blob();
    const ext = (a.name.match(/\.(pdf|jpe?g|png)$/i) || ['', 'pdf'])[1].toLowerCase();
    const caminho = `${dono}/${crypto.randomUUID()}.${ext}`;
    const { error } = await sb.storage.from('itbi').upload(caminho, blob, { contentType: blob.type });
    if (error) falhou(error, 'Não foi possível enviar o arquivo ' + a.name + ' (PDF, JPG ou PNG até 10 MB).');
    a.path = caminho;
    delete a.dataUrl;
  }
}

// Recebe a lista como o sistema sempre fez e grava só o que mudou.
async function saveSolicitacoes(lista) {
  for (const item of lista) {
    const antes = solicitacoes.find(s => s.id === item.id);
    if (antes && JSON.stringify(antes) === JSON.stringify(item)) continue;
    await subirArquivos(item, antes ? antes.dono : perfil.id);
    const consulta = antes
      ? sb.from('solicitacoes').update(paraBanco(item)).eq('id', item.id).eq('atualizado_em', antes.versao)
      : sb.from('solicitacoes').insert(paraBanco(item));
    const { data, error } = await consulta.select();
    if (error) falhou(error, 'Não foi possível gravar. Tente de novo.');
    if (!data.length) {
      await recarregar();
      falhou(new Error('versão antiga'), 'Esta solicitação mudou em outro computador. Abra de novo.');
    }
    const salvo = doBanco(data[0]);
    Object.assign(item, salvo);
    if (antes) Object.assign(antes, structuredClone(salvo));
    else solicitacoes.unshift(structuredClone(salvo));
  }
}

async function saveCartorios(lista) {
  const novos = lista.filter(c => !cartorios.some(x => x.id === c.id));
  const fora = cartorios.filter(x => !lista.some(c => c.id === x.id));
  for (const { id, ...dados } of novos) {
    const { error } = await sb.from('cartorios').insert({ dados });
    if (error) falhou(error, 'Não foi possível gravar o cartório.');
  }
  for (const c of fora) {
    const { error } = await sb.from('cartorios').delete().eq('id', c.id);
    if (error) falhou(error, 'Não foi possível excluir o cartório.');
  }
  await recarregar();
}

async function baixarArquivo(caminho, nome) {
  const { data, error } = await sb.storage.from('itbi').createSignedUrl(caminho, 60, { download: nome || true });
  if (error) falhou(error, 'Não foi possível baixar o arquivo.');
  const a = document.createElement('a');
  a.href = data.signedUrl;
  document.body.appendChild(a);
  a.click();
  a.remove();
}

// ---------- Entrada e saída ----------
async function abrirSessao() {
  const { data } = await sb.auth.getSession();
  if (!data.session) return mostrarLogin();
  const p = await sb.from('perfis').select('*').eq('id', data.session.user.id).maybeSingle();
  if (p.error) return mostrarLogin('Sem conexão com o servidor. Tente de novo.');
  if (!p.data || !p.data.ativo) {
    await sb.auth.signOut({ scope: 'local' });
    return mostrarLogin('Este acesso está bloqueado. Fale com a Prefeitura.');
  }
  perfil = limpar(p.data);
  await recarregar();
  document.body.classList.remove('role-public', 'role-prefeitura');
  document.body.classList.add('role-' + getRole());
  document.getElementById('roleBadge').textContent = perfil.nome || paraNome(perfil.email);
  document.querySelector('.hero-actions').innerHTML = getRole() === 'prefeitura'
    ? `<button class="btn btn-primary btn-lg" onclick="navigate('prefeitura')">Área da Prefeitura</button>
       <button class="btn btn-secondary btn-lg" onclick="navigate('consultar')">Consultar Protocolo</button>`
    : `<button class="btn btn-primary btn-lg" onclick="navigate('solicitar')">+ Nova Solicitação</button>
       <button class="btn btn-secondary btn-lg" onclick="navigate('consultar')">Minhas solicitações</button>`;
  document.getElementById('accessGate').classList.add('hidden');
  navigate(getRole() === 'prefeitura' ? 'prefeitura' : 'home');
}

function mostrarLogin(erro) {
  document.getElementById('accessGate').classList.remove('hidden');
  const el = document.getElementById('loginErro');
  el.textContent = erro || '';
  el.classList.toggle('show', !!erro);
}

async function entrar(e) {
  e.preventDefault();
  const botao = document.getElementById('btnEntrar');
  botao.disabled = true;
  const { error } = await sb.auth.signInWithPassword({
    email: paraLogin(document.getElementById('loginUsuario').value),
    password: document.getElementById('loginSenha').value
  });
  botao.disabled = false;
  if (error) {
    return mostrarLogin(/banned/i.test(error.message) ? 'Este acesso está bloqueado. Fale com a Prefeitura.'
      : /invalid/i.test(error.message) ? 'Usuário ou senha incorretos.' : 'Não foi possível entrar. Verifique a internet.');
  }
  document.getElementById('formLogin').reset();
  mostrarLogin();
  await abrirSessao();
}

async function sair() {
  await sb.auth.signOut({ scope: 'local' });
  location.reload(); // não deixa dado de um usuário na tela do próximo
}

// ---------- Contas (a função "contas" no servidor confere se quem pede é a Prefeitura) ----------
async function contas(acao, dados) {
  const r = await sb.functions.invoke('contas', { body: { acao, ...dados } });
  if (!r.error) return r.data;
  let msg;
  try { msg = (await r.error.context.json()).erro; } catch (e) {}
  falhou(r.error, msg || 'Não foi possível falar com o servidor.');
}

const PAPEIS = { admin: 'Prefeitura', cartorio: 'Cartório', contribuinte: 'Contribuinte' };
let listaContas = [];

async function renderUsuarios() {
  const { contas: lista } = await contas('listar');
  listaContas = lista.map(limpar);
  document.getElementById('tabelaUsuarios').innerHTML = listaContas.map(c => `
    <tr>
      <td><strong>${paraNome(c.email)}</strong></td>
      <td>${c.nome || '—'}</td>
      <td>${PAPEIS[c.papel]}</td>
      <td>${c.ativo ? 'Ativo' : 'Bloqueado'}</td>
      <td>${c.ultimoAcesso ? new Date(c.ultimoAcesso).toLocaleString('pt-BR') : 'Nunca'}</td>
      <td>${c.id === perfil.id || c.principal ? '—' : `
        <button class="btn btn-sm btn-secondary" onclick="abrirSenha('${c.id}')">Nova senha</button>
        <button class="btn btn-sm btn-secondary" onclick="bloquear('${c.id}')">${c.ativo ? 'Bloquear' : 'Liberar'}</button>`}</td>
    </tr>`).join('');
}

async function criarUsuario(e) {
  e.preventDefault();
  const v = id => document.getElementById(id).value;
  const email = paraLogin(v('novoUsuario'));
  if (!email) return toast('Informe o usuário (letras, números, ponto ou traço)', 'error');
  await contas('criar', { email, nome: v('novoNome').trim(), senha: v('novaSenha'), papel: v('novoPapel') });
  document.getElementById('formUsuario').reset();
  toast('Conta criada', 'success');
  renderUsuarios();
}

async function bloquear(id) {
  const c = listaContas.find(x => x.id === id);
  if (c.ativo && !confirm('Bloquear o acesso de ' + paraNome(c.email) + '?')) return;
  await contas('bloquear', { id, ativo: !c.ativo });
  renderUsuarios();
}

// Sem id troca a própria senha; com id, a de outra conta.
function abrirSenha(id) {
  const c = listaContas.find(x => x.id === id);
  document.getElementById('modalTitle').textContent = c ? 'Nova senha — ' + paraNome(c.email) : 'Trocar minha senha';
  document.getElementById('modalBody').innerHTML = `<div class="field"><label>Nova senha (mínimo 8 caracteres)</label>
    <input type="password" id="senhaNova" autocomplete="new-password"></div>`;
  document.getElementById('modalFooter').innerHTML = `<button class="btn btn-secondary" onclick="closeModal()">Cancelar</button>
    <button class="btn btn-primary" onclick="salvarSenha(${c ? `'${c.id}'` : ''})">Salvar</button>`;
  document.getElementById('modal').classList.add('open');
}

async function salvarSenha(id) {
  const senha = document.getElementById('senhaNova').value;
  if (senha.length < 8) return toast('A senha precisa de pelo menos 8 caracteres', 'error');
  if (id) await contas('senha', { id, senha });
  else {
    const { error } = await sb.auth.updateUser({ password: senha });
    if (error) return toast('Não foi possível trocar a senha. Use outra, com letras e números.', 'error');
  }
  closeModal();
  toast('Senha alterada', 'success');
}
