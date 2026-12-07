const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require('typescript');
const fs = require('node:fs');
const {NextRequest} = require('next/server');

function load(file) {
  const js = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions:{module:ts.ModuleKind.CommonJS, target:ts.ScriptTarget.ES2020}
  }).outputText;
  const result = {};
  new Function('exports','require',js)(result, name => name === './lib/maintenance' ? load('lib/maintenance.ts') : require(name));
  return result;
}
test('Pausa somente comercial preserva planos, login, histórico e webhook',async () => {
  const {middleware} = load('middleware.ts');
  const previous = process.env.MAINTENANCE_MODE;
  const request = (path,method='GET') => middleware(new NextRequest('https://example.org'+path,{method}));
  try {
    process.env.MAINTENANCE_MODE='true';
    for(const path of ['/','/loja','/cardapio','/produto/1','/pagamento/sucesso','/checkout']) {
      const html=await request(path).text();
      assert.match(html,/href="\/dieta"/);
      assert.match(html,/href="\/meu-treino"/);
    }
    for(const path of ['/dieta','/dieta/plano-nutri','/meu-treino','/login?next=/meu-treino','/perfil','/pedidos','/api/premium/me','/nav-icons/treino.png','/sw.js'])
      assert.equal(request(path).headers.get('x-middleware-next'),'1',path);
    for(const path of ['gerar-plano-nutri','gerar-plano-treino','mercadopago/webhook','creditos/liberar'])
      assert.equal(request('/api/'+path,'POST').headers.get('x-middleware-next'),'1',path);
    for(const path of ['mercadopago/pix','mercadopago/preference','cielo/payment','cielo/voucher','creditos/aplicar','premium/checkout/'])
      assert.equal(request('/api/'+path,'POST').status,503,path);
    process.env.MAINTENANCE_MODE='false';
    assert.equal(request('/').headers.get('x-middleware-next'),'1');
  } finally {
    if(previous === undefined) delete process.env.MAINTENANCE_MODE;
    else process.env.MAINTENANCE_MODE=previous;
  }
});
